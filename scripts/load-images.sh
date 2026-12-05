#!/usr/bin/env bash
#
# Gets the container images — TaskSense, PostgreSQL, and the load balancer of
# the replicas profile — onto a host, or into your own registry, when this host
# cannot pull from our registry and Docker Hub.
#
#   ./scripts/load-images.sh --offline
#       Load ./images/*.tar from the offline bundle into this host's runtime.
#
#   ./scripts/load-images.sh --offline --registry harbor.corp.internal/tasksense
#       Load them, then push them into your registry — for an air-gapped site
#       with a Harbor, Nexus or Quay inside.
#
#   ./scripts/load-images.sh --registry harbor.corp.internal/tasksense [--version 1.1.0]
#       Copy them straight from our registry and Docker Hub into your registry. Run it
#       from a machine that reaches both; it needs no compose/.env.
#
# Options:
#   --version V           the TaskSense version (default: compose/.env, else the
#                         version this bundle was released with)
#   --postgres-version T  the PostgreSQL tag (default: POSTGRES_VERSION in .env,
#                         else 17-alpine)
#   --with-v1-tools       also MongoDB (--mongo-version M, default MONGO_VERSION
#                         in .env, else 7): only the upgrade from the previous
#                         version needs it — its database is read for the
#                         import and dumped for its backup. Included on its own
#                         when the configuration here is the previous version's,
#                         or names its database (MONGO_PASSWORD / MONGODB_URI).
#   --with-redis          also Redis. Kept from the previous version and not
#                         used by TaskSense; included on its own when COMPOSE_PROFILES has
#                         bundled-redis.
#   --dir DIR             where the image archives are (default ./images)
#   --update-env          also write TASKSENSE_IMAGE, POSTGRES_IMAGE, CADDY_IMAGE
#                         (and REDIS_IMAGE, MONGO_IMAGE when copied) into
#                         compose/.env
#
# The images land as <registry>/mks-tasksense:<version>, <registry>/postgres:<tag>,
# <registry>/caddy:<tag> (and <registry>/redis:<tag>, <registry>/mongo:<tag>) —
# what TASKSENSE_IMAGE, POSTGRES_IMAGE, CADDY_IMAGE (REDIS_IMAGE, MONGO_IMAGE)
# =<registry>/<name> point at. Caddy is copied always, though only the replicas
# profile runs it: a mirror missing it is found out the day someone turns that
# profile on. The Caddy and Redis tags are CADDY_VERSION and REDIS_VERSION in
# .env, else the ones docker-compose.replicas.yml defaults to.
# See docs/13-REGISTRY-ACCESS.md. (For a cluster, scripts/helm-airgap-bundle.sh.)

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

OFFLINE=0
MIRROR=""
VERSION=""
PG_TAG=""
MONGO_TAG=""
WITH_V1=0
WITH_REDIS=0
UPDATE_ENV=0
IMAGE_DIR="${ROOT_DIR}/images"
while [ $# -gt 0 ]; do
  case "$1" in
    --offline)          OFFLINE=1; shift ;;
    --registry)         MIRROR="${2:?--registry needs <host>/<path>}"; shift 2 ;;
    --version)          VERSION="${2:?--version needs a version}"; VERSION="${VERSION#v}"; shift 2 ;;
    --postgres-version) PG_TAG="${2:?--postgres-version needs a tag}"; shift 2 ;;
    --with-v1-tools)    WITH_V1=1; shift ;;
    --mongo-version)    MONGO_TAG="${2:?--mongo-version needs a tag}"; WITH_V1=1; shift 2 ;;
    --with-redis)       WITH_REDIS=1; shift ;;
    --dir)              IMAGE_DIR="${2:?--dir needs a directory}"; shift 2 ;;
    --update-env)       UPDATE_ENV=1; shift ;;
    -h|--help)          sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                  die "unknown option: $1" "Run with --help." ;;
  esac
done
[ "${OFFLINE}" = "1" ] || [ -n "${MIRROR}" ] || die "choose --offline, --registry <host/path>, or both" "Run with --help."
MIRROR="${MIRROR%/}"
case "${MIRROR}" in */*|"") ;; *) die "--registry takes <host>/<path>, e.g. harbor.corp.internal/tasksense" ;; esac

detect_runtime

# A configuration of the previous version names its version and image, neither
# of which exists for this one — so it is read for what it says about the
# upgrade (its database), not for the version to copy.
V1_CONFIG=0
env_is_v1 && V1_CONFIG=1
if [ "${V1_CONFIG}" = "1" ] || [ -n "$(env_value MONGO_PASSWORD)" ] || [ -n "$(env_value MONGODB_URI)" ]; then
  WITH_V1=1
fi
bundled_redis_enabled && WITH_REDIS=1

# The version: asked for, configured, or the one this bundle ships with — the
# release stamps it into .env.example, so a fresh bundle needs no .env at all.
[ -n "${VERSION}" ] || [ "${V1_CONFIG}" = "1" ] || VERSION="$(env_value TASKSENSE_VERSION)"
[ -n "${VERSION}" ] || VERSION="$(env_value TASKSENSE_VERSION "${EXAMPLE_FILE}")"
[ -n "${PG_TAG}" ] || PG_TAG="$(env_value POSTGRES_VERSION)"
PG_TAG="${PG_TAG:-${POSTGRES_DEFAULT_TAG}}"
[ -n "${MONGO_TAG}" ] || MONGO_TAG="$(env_value MONGO_VERSION)"
MONGO_TAG="${MONGO_TAG:-7}"
REDIS_TAG="$(env_value REDIS_VERSION)"; REDIS_TAG="${REDIS_TAG:-${REDIS_DEFAULT_TAG}}"
CADDY_TAG="$(env_value CADDY_VERSION)"; CADDY_TAG="${CADDY_TAG:-${CADDY_DEFAULT_TAG}}"
APP_NAME="$(basename "${DEFAULT_IMAGE}")"

MIRROR_PAIRS=(
  "${DEFAULT_IMAGE}:${VERSION}|${MIRROR}/${APP_NAME}:${VERSION}"
  "docker.io/library/postgres:${PG_TAG}|${MIRROR}/postgres:${PG_TAG}"
  "docker.io/library/caddy:${CADDY_TAG}|${MIRROR}/caddy:${CADDY_TAG}"
)
WHAT="TaskSense ${VERSION}, PostgreSQL ${PG_TAG}, Caddy ${CADDY_TAG}"
if [ "${WITH_REDIS}" = "1" ]; then
  MIRROR_PAIRS+=("docker.io/library/redis:${REDIS_TAG}|${MIRROR}/redis:${REDIS_TAG}")
  WHAT="${WHAT}, Redis ${REDIS_TAG}"
fi
if [ "${WITH_V1}" = "1" ]; then
  MIRROR_PAIRS+=("docker.io/library/mongo:${MONGO_TAG}|${MIRROR}/mongo:${MONGO_TAG}")
  WHAT="${WHAT}, MongoDB ${MONGO_TAG} (the upgrade from the previous version)"
fi

push_pair() {  # push_pair <local-ref> <destination-ref>
  printf '  %s → %s\n' "$1" "$2"
  "${RUNTIME}" tag "$1" "$2" || die "could not tag $1"
  "${RUNTIME}" push "$2" >/dev/null || die "could not push $2" \
    "Sign in to the registry first:  ${RUNTIME} login ${MIRROR%%/*}"
}

# ── From the offline bundle ──────────────────────────────────────────────────
if [ "${OFFLINE}" = "1" ]; then
  step "Loading images from ${IMAGE_DIR}"
  [ -d "${IMAGE_DIR}" ] || die "no ${IMAGE_DIR} directory" \
    "This mode expects the offline bundle's layout:" \
    "  tar xzf tasksense-onprem-<version>.tar.gz" \
    "  cd tasksense-onprem-<version> && ./scripts/install.sh --offline"

  shopt -s nullglob
  ARCHIVES=("${IMAGE_DIR}"/*.tar "${IMAGE_DIR}"/*.tar.gz)
  shopt -u nullglob
  [ ${#ARCHIVES[@]} -gt 0 ] || die "no image archives in ${IMAGE_DIR}"

  # The bundle carries linux/amd64. Loading it on arm64 succeeds and then fails
  # at start with "exec format error", which reads as a broken image rather than
  # a wrong one. Say it here, where the fix is obvious.
  HOST_ARCH="$("${RUNTIME}" info --format '{{.Architecture}}' 2>/dev/null || uname -m)"
  case "${HOST_ARCH}" in
    x86_64 | amd64) : ;;
    *)
      BUNDLED="$(sed -n 's/^bundledArch=//p' "${ROOT_DIR}/VERSION" 2>/dev/null || true)"
      die "this host is ${HOST_ARCH}, and the offline bundle carries ${BUNDLED:-linux/amd64}" \
          "The images would load and then fail to start." \
          "" \
          "The registry serves both architectures. Either pull from it:" \
          "  docker login ${REGISTRY_HOST} -u '$(registry_user_hint)' && ./scripts/install.sh" \
          "" \
          "or mirror the right architecture into your own registry from a machine" \
          "that can reach ${REGISTRY_HOST}:" \
          "  ./scripts/load-images.sh --registry <your-registry>/tasksense"
      ;;
  esac

  LOADED=()
  for archive in "${ARCHIVES[@]}"; do
    printf '  loading %s ... ' "$(basename "${archive}")"
    out="$("${RUNTIME}" load -i "${archive}" 2>&1)" || { printf 'failed\n'; die "failed to load ${archive}" "${out}"; }
    printf 'done\n'
    while IFS= read -r ref; do
      [ -n "${ref}" ] && LOADED+=("${ref}")
    done < <(printf '%s\n' "${out}" | sed -n 's/^Loaded image[^:]*: *//p')
  done
  ok "${#ARCHIVES[@]} image archive(s) loaded"
  [ "${#LOADED[@]}" -eq 0 ] || for ref in "${LOADED[@]}"; do note "${ref}"; done

  if [ -n "${MIRROR}" ]; then
    step "Pushing into ${MIRROR}"
    PUSHED=0
    PUSHED_NAMES=" "
    [ "${#LOADED[@]}" -gt 0 ] || die "the archives named no image to push"
    for ref in "${LOADED[@]}"; do
      name="${ref##*/}"            # mks-tasksense:1.1.0, postgres:17-alpine, caddy:2.10-alpine, mongo:7
      case "${name%%:*}" in
        "${APP_NAME}"|postgres|caddy|redis|mongo)
          push_pair "${ref}" "${MIRROR}/${name}"
          PUSHED=$((PUSHED + 1)); PUSHED_NAMES="${PUSHED_NAMES}${name%%:*} " ;;
      esac
    done
    [ "${PUSHED}" -gt 0 ] || die "nothing to push — the archives named no ${APP_NAME}, postgres, caddy, redis or mongo image"
    ok "${PUSHED} image(s) pushed"
    # What --update-env may point at: only what is actually in the mirror now.
    case "${PUSHED_NAMES}" in *" redis "*) WITH_REDIS=1 ;; *) WITH_REDIS=0 ;; esac
    case "${PUSHED_NAMES}" in *" mongo "*) WITH_V1=1 ;; *) WITH_V1=0 ;; esac
  fi
else
  # ── Straight from the public registries into the mirror ──────────────────
  [ -n "${VERSION}" ] || die "which version? Pass --version, e.g. --version $(release_version)"
  step "Mirroring ${WHAT} into ${MIRROR}"

  # skopeo copies registry to registry without a local daemon and keeps the
  # multi-architecture index; pull/tag/push would flatten it to whichever
  # architecture this machine happens to be.
  if command -v skopeo >/dev/null 2>&1; then
    for pair in "${MIRROR_PAIRS[@]}"; do
      src="${pair%%|*}"; dst="${pair##*|}"
      printf '  %s → %s\n' "${src}" "${dst}"
      skopeo copy --all "docker://${src}" "docker://${dst}" \
        || die "skopeo copy failed for ${src}" \
               "Signed in to both?  skopeo login ${REGISTRY_HOST} -u '$(registry_user_hint)'  and  skopeo login ${MIRROR%%/*}"
    done
  else
    warn "skopeo not found — falling back to pull/tag/push (this machine's architecture only)"
    ensure_registry_login "${REGISTRY_HOST}"
    for pair in "${MIRROR_PAIRS[@]}"; do
      src="${pair%%|*}"; dst="${pair##*|}"
      "${RUNTIME}" pull "${src}" >/dev/null || die "could not pull ${src}"
      push_pair "${src}" "${dst}"
    done
  fi
fi

if [ -n "${MIRROR}" ]; then
  if [ "${UPDATE_ENV}" = "1" ]; then
    require_env_file
    # The previous version's configuration is what a rollback puts back:
    # pointing it at this version's image would leave it nothing to start.
    [ "${V1_CONFIG}" = "0" ] || die "${ENV_FILE} is a TaskSense $(env_value TASKSENSE_VERSION) configuration of the previous version — not changed" \
      "It is what a rollback to the previous version restores, so it keeps that version's images. Upgrade first:" \
      "  ./scripts/upgrade.sh $(release_version) --from-v1   (it keeps a custom TASKSENSE_IMAGE — docs/08-UPGRADE.md)" \
      "then run this again with --update-env."
    env_set "${ENV_FILE}" TASKSENSE_IMAGE "${MIRROR}/${APP_NAME}"
    env_set "${ENV_FILE}" POSTGRES_IMAGE "${MIRROR}/postgres"
    env_set "${ENV_FILE}" CADDY_IMAGE "${MIRROR}/caddy"
    [ "${PG_TAG}" != "${POSTGRES_DEFAULT_TAG}" ] && env_set "${ENV_FILE}" POSTGRES_VERSION "${PG_TAG}"
    WRITTEN="TASKSENSE_IMAGE=${MIRROR}/${APP_NAME}, POSTGRES_IMAGE=${MIRROR}/postgres, CADDY_IMAGE=${MIRROR}/caddy"
    if [ "${WITH_REDIS}" = "1" ]; then
      env_set "${ENV_FILE}" REDIS_IMAGE "${MIRROR}/redis"; WRITTEN="${WRITTEN}, REDIS_IMAGE=${MIRROR}/redis"
    fi
    if [ "${WITH_V1}" = "1" ]; then
      env_set "${ENV_FILE}" MONGO_IMAGE "${MIRROR}/mongo"; WRITTEN="${WRITTEN}, MONGO_IMAGE=${MIRROR}/mongo"
      [ "${MONGO_TAG}" != "7" ] && env_set "${ENV_FILE}" MONGO_VERSION "${MONGO_TAG}"
    fi
    ok "${ENV_FILE}: ${WRITTEN}"
  else
    step "Mirrored"
    cat <<EOF

  Point the installation at your mirror — these lines, in compose/.env (Caddy
  matters with the replicas profile only):

    TASKSENSE_IMAGE=${MIRROR}/${APP_NAME}
    POSTGRES_IMAGE=${MIRROR}/postgres
$([ "${PG_TAG}" != "${POSTGRES_DEFAULT_TAG}" ] && printf '    POSTGRES_VERSION=%s\n' "${PG_TAG}")
    CADDY_IMAGE=${MIRROR}/caddy
$([ "${WITH_REDIS}" = "1" ] && printf '    REDIS_IMAGE=%s/redis\n' "${MIRROR}")
$([ "${WITH_V1}" = "1" ] && printf '    MONGO_IMAGE=%s/mongo                # the upgrade from the previous version only\n' "${MIRROR}")
$([ "${WITH_V1}" = "1" ] && [ "${MONGO_TAG}" != "7" ] && printf '    MONGO_VERSION=%s\n' "${MONGO_TAG}")

  (or run this again with --update-env). Then:  ./scripts/install.sh
EOF
  fi
fi
