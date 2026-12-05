#!/usr/bin/env bash
#
# Builds the offline bundle for a Helm install in a network that cannot reach
# registry.meiksense.com: the chart package, every image the chart references (the TaskSense
# image and the postgres image the backup Jobs run pg_dump from — plus, for the
# upgrade from the previous version, the mongo image its mongodump Job uses), the OpenShift
# overlay, the loader, a manifest with image digests, and SHA-256 checksums of
# all of it.
#
#   scripts/helm-airgap-bundle.sh [--version 1.1.0] [--platform linux/amd64] [-o dist]
#
#   --version <v>         TaskSense version to bundle (default: the chart's appVersion)
#   --chart-version <v>   chart version to stamp into the package (default: Chart.yaml)
#   --from-oci            pull the published chart (oci://registry.meiksense.com/tasksense/charts/tasksense)
#                         instead of packaging ./helm/tasksense
#   --backup-image <ref>  pg_dump image (default: backup.image in values.yaml, postgres:17-alpine)
#   --with-v1-tools       also the image of the previous version's backup Job (default:
#                         upgrade.mongoImage in values.yaml, mongo:7) — only for `helm upgrade`
#                         of a release of the previous version with upgrade.fromV1=true (docs/08-UPGRADE.md)
#   --mongo-image <ref>   that image, explicitly (implies --with-v1-tools)
#   --platform <p>        image platform (default linux/amd64 — what the cluster nodes run)
#   -o, --out <dir>       where the bundle goes (default ./dist)
#
# Run it on a machine with internet access that is signed in to the registry
# with your robot account (single quotes keep the `$` in its name):
#   echo "$TOKEN" | docker login registry.meiksense.com -u 'robot$<customer>' --password-stdin
#   echo "$TOKEN" | helm registry login registry.meiksense.com -u 'robot$<customer>' --password-stdin   (--from-oci)
#
# Inside the network, scripts/helm-airgap-load.sh (shipped in the bundle) checks
# the checksums and pushes the images to your registry under the same paths the
# chart's global.imageRegistry expects. docs/02-INSTALL-KUBERNETES.md, "Air-gapped".

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART_DIR="${ROOT_DIR}/helm/tasksense"
# REGISTRY_HOST, DEFAULT_IMAGE and registry_user_hint. Sourced before this
# script's own die and step, which replace lib.sh's.
# shellcheck source=lib.sh
. "${ROOT_DIR}/scripts/lib.sh"
OCI_CHART="oci://${REGISTRY_HOST}/tasksense/charts/tasksense"
APP_IMAGE_REPO="${DEFAULT_IMAGE}"

VERSION=""
CHART_VERSION=""
FROM_OCI=0
BACKUP_IMAGE=""
WITH_V1=0
MONGO_IMAGE=""
PLATFORM="linux/amd64"
OUT_DIR="${ROOT_DIR}/dist"

die() { printf 'helm-airgap-bundle: %s\n' "$1" >&2; shift; for l in "$@"; do printf '  %s\n' "$l" >&2; done; exit 1; }
step() { printf '==> %s\n' "$*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --version)       VERSION="${2:?--version needs a value}"; VERSION="${VERSION#v}"; shift 2 ;;
    --chart-version) CHART_VERSION="${2:?--chart-version needs a value}"; shift 2 ;;
    --from-oci)      FROM_OCI=1; shift ;;
    --backup-image)  BACKUP_IMAGE="${2:?--backup-image needs a value}"; shift 2 ;;
    --with-v1-tools) WITH_V1=1; shift ;;
    --mongo-image)   MONGO_IMAGE="${2:?--mongo-image needs a value}"; WITH_V1=1; shift 2 ;;
    --platform)      PLATFORM="${2:?--platform needs a value}"; shift 2 ;;
    -o|--out)        OUT_DIR="${2:?--out needs a value}"; shift 2 ;;
    -h|--help)       sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)               die "unknown argument: $1" "Run with --help." ;;
  esac
done

command -v helm >/dev/null 2>&1 || die "helm is required" "Install Helm 3.8+ (OCI support)."
command -v docker >/dev/null 2>&1 || die "docker is required" "It pulls and saves the images."
if command -v sha256sum >/dev/null 2>&1; then SHA=(sha256sum); else SHA=(shasum -a 256); fi

# ── versions ─────────────────────────────────────────────────────────────────

chart_field() { awk -v k="$1" '$1 == k":" { v = $2; gsub(/"/, "", v); print v; exit }' "${CHART_DIR}/Chart.yaml"; }

[ -n "${CHART_VERSION}" ] || CHART_VERSION="$(chart_field version)"
[ -n "${VERSION}" ] || VERSION="$(chart_field appVersion)"
if [ -z "${CHART_VERSION}" ] || [ -z "${VERSION}" ]; then
  die "could not read version/appVersion from ${CHART_DIR}/Chart.yaml"
fi

# <section>.<key>.{repository,tag} in values.yaml — the image the chart renders
# when nothing overrides it. Two levels deep: backup.image, upgrade.mongoImage.
values_image() {  # values_image <section> <key>
  awk -v sec="$1" -v key="$2" '
    $0 ~ "^" sec ":" { s = 1; next }
    /^[^ #]/         { s = 0 }
    s && $0 ~ "^  " key ":" { i = 1; next }
    s && i && /^  [^ ]/ { i = 0 }
    s && i && /^    repository:/ { r = $2; gsub(/"/, "", r) }
    s && i && /^    tag:/ { t = $2; gsub(/"/, "", t) }
    END { if (r != "" && t != "") print r ":" t }
  ' "${CHART_DIR}/values.yaml"
}

if [ -z "${BACKUP_IMAGE}" ]; then
  BACKUP_IMAGE="$(values_image backup image)"
  [ -n "${BACKUP_IMAGE}" ] || die "could not read backup.image from ${CHART_DIR}/values.yaml" "Pass --backup-image postgres:17-alpine."
fi
if [ "${WITH_V1}" = "1" ] && [ -z "${MONGO_IMAGE}" ]; then
  MONGO_IMAGE="$(values_image upgrade mongoImage)"
  [ -n "${MONGO_IMAGE}" ] || die "could not read upgrade.mongoImage from ${CHART_DIR}/values.yaml" "Pass --mongo-image mongo:7."
fi

IMAGES=("${APP_IMAGE_REPO}:${VERSION}" "${BACKUP_IMAGE}")
[ "${WITH_V1}" = "1" ] && IMAGES+=("${MONGO_IMAGE}")

STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT
mkdir -p "${OUT_DIR}"

step "TaskSense ${VERSION}, chart ${CHART_VERSION}, platform ${PLATFORM}$([ "${WITH_V1}" = "1" ] && printf ', with the tools for the upgrade from the previous version')"

# ── chart ────────────────────────────────────────────────────────────────────

CHART_TGZ="tasksense-${CHART_VERSION}.tgz"
if [ "${FROM_OCI}" = "1" ]; then
  step "pull ${OCI_CHART} --version ${CHART_VERSION}"
  helm pull "${OCI_CHART}" --version "${CHART_VERSION}" -d "${STAGE}" >/dev/null \
    || die "helm pull failed" "Sign in first: helm registry login ${REGISTRY_HOST} -u '$(registry_user_hint)' --password-stdin"
else
  step "package ${CHART_DIR}"
  helm lint "${CHART_DIR}" -f "${CHART_DIR}/ci/default-values.yaml" >/dev/null \
    || die "the chart does not lint" "Run: helm lint ${CHART_DIR} -f ${CHART_DIR}/ci/default-values.yaml"
  helm package "${CHART_DIR}" --version "${CHART_VERSION}" --app-version "${VERSION}" -d "${STAGE}" >/dev/null
fi
[ -f "${STAGE}/${CHART_TGZ}" ] || die "expected ${CHART_TGZ} after packaging"

# The overlay must sit next to the chart: `-f values-openshift.yaml` needs a file.
cp "${CHART_DIR}/values-openshift.yaml" "${STAGE}/values-openshift.yaml"
cp "${ROOT_DIR}/scripts/helm-airgap-load.sh" "${STAGE}/helm-airgap-load.sh"
chmod 755 "${STAGE}/helm-airgap-load.sh"

# ── images ───────────────────────────────────────────────────────────────────

for image in "${IMAGES[@]}"; do
  step "pull ${image} (${PLATFORM})"
  docker pull --quiet --platform "${PLATFORM}" "${image}" >/dev/null \
    || die "docker pull ${image} failed" \
      "Signed in?  echo \"\$TOKEN\" | docker login ${REGISTRY_HOST} -u '$(registry_user_hint)' --password-stdin" \
      "No robot account yet? Ask ${SUPPORT_EMAIL} (docs/13-REGISTRY-ACCESS.md)."
done

step "save images.tar"
docker save -o "${STAGE}/images.tar" "${IMAGES[@]}"

# ── manifest + checksums ─────────────────────────────────────────────────────

{
  printf 'bundle: tasksense-helm-airgap\n'
  printf 'version: %s\n' "${VERSION}"
  printf 'chart: %s\n' "${CHART_TGZ}"
  printf 'chartVersion: %s\n' "${CHART_VERSION}"
  printf 'platform: %s\n' "${PLATFORM}"
  printf 'v1UpgradeTools: %s\n' "$([ "${WITH_V1}" = "1" ] && echo true || echo false)"
  printf 'created: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'images:\n'
  for image in "${IMAGES[@]}"; do printf '  - %s\n' "${image}"; done
  # Registry digests, for comparing against the release notes / cosign out of band.
  printf 'digests:\n'
  for image in "${IMAGES[@]}"; do
    digest="$(docker image inspect --format '{{join .RepoDigests " "}}' "${image}" 2>/dev/null || true)"
    printf '  %s: "%s"\n' "${image}" "${digest}"
  done
} > "${STAGE}/manifest.yaml"

(cd "${STAGE}" && "${SHA[@]}" images.tar "${CHART_TGZ}" values-openshift.yaml helm-airgap-load.sh manifest.yaml > checksums.sha256)

BUNDLE="${OUT_DIR}/tasksense-helm-airgap-${VERSION}.tar.gz"
tar -czf "${BUNDLE}" -C "${STAGE}" .
(cd "${OUT_DIR}" && "${SHA[@]}" "$(basename "${BUNDLE}")" > "$(basename "${BUNDLE}").sha256")

step "${BUNDLE}"
cat <<EOF

  $(du -h "${BUNDLE}" | cut -f1)  ${BUNDLE}
  $(cut -d' ' -f1 "${BUNDLE}.sha256")  (sha256, also in ${BUNDLE}.sha256)
  images: ${IMAGES[*]}

  Carry both files inside. There:

    sha256sum -c $(basename "${BUNDLE}").sha256
    mkdir tasksense-bundle && tar -xzf $(basename "${BUNDLE}") -C tasksense-bundle
    cd tasksense-bundle && ./helm-airgap-load.sh harbor.corp.internal

EOF
if [ "${WITH_V1}" = "0" ]; then
  printf '  Upgrading a release of the previous version in place? Build it again with\n'
  printf '  --with-v1-tools: its backup Job runs from the mongo image (docs/08-UPGRADE.md).\n\n'
fi
