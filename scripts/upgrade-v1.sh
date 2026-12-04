#!/usr/bin/env bash
# shellcheck disable=SC2154  # TARGET, CURRENT, OFFLINE, NO_IMPORT, ACCEPT_FINDINGS come from upgrade.sh
#
# The upgrade from 1.1.x (MongoDB) to 2.x (PostgreSQL). Sourced by upgrade.sh
# for `./scripts/upgrade.sh 2.0.0 --from-v1`; not meant to be run directly.
#
# In order — and nothing before step 5 changes anything 1.x could notice:
#
#   1. checks: 1.1.x → 2.x only; the 1.x configuration is kept as it is
#      (backups/env-v1-<stamp>) and a 2.0 one is prepared beside it
#   2. preflight of the 2.0 configuration; the 2.0 and PostgreSQL images are
#      fetched while 1.x still serves
#   3. 1.x's app, workers and load balancer are stopped
#   4. 1.x's backup, in 1.x's own format (backups/tasksense-pre-v2-*.tar.gz):
#      the MongoDB dump, the files, the configuration — 1.x's restore.sh
#      restores it
#   5. the 2.0 configuration takes the place of the 1.x one; PostgreSQL starts
#      and `tasksense-migrate up` builds the schema (after the pre-build of
#      upgrade.sh's step 3, which has nothing to do on this new database)
#   6. unless --no-import: tasksense-mongo-import preflight, load, reconcile —
#      reading the 1.x MongoDB, never writing to it
#   7. 2.0 starts, and is checked healthy
#
# Rollback at any point: ./scripts/rollback.sh — 2.0 stops, the 1.x
# configuration comes back, and 1.x starts from its own deployment files on
# the MongoDB it left.

case "${CURRENT}" in
  1.1.*) ;;
  *) die "${CURRENT} → ${TARGET} is not supported: the upgrade to 2.0 starts from 1.1.x" \
         "Upgrade 1.x to 1.1.6 with the 1.x deployment files first, then run this again." ;;
esac
[ "${TARGET%%.*}" = "2" ] || die "--from-v1 upgrades to 2.x (got ${TARGET})"

STAMP="$(date -u +%Y%m%d-%H%M%SZ)"
( umask 077; mkdir -p "${BACKUPS_DIR}" )
V1_ENV_COPY="${BACKUPS_DIR}/env-v1-${STAMP}"
V2_ENV="${ENV_FILE}.v2-draft"
( umask 077; cp "${ENV_FILE}" "${V1_ENV_COPY}" )

step "Upgrade ${CURRENT} → ${TARGET}, MongoDB → PostgreSQL"
cat <<EOF
  1.x configuration   kept at ${V1_ENV_COPY}
  1.x database        $(if v1_external_mongo; then uri_redacted "$(env_value MONGODB_URI)"; else echo "the bundled MongoDB (${MONGO_VOLUME})"; fi) — read, never written
  import              $([ "${NO_IMPORT}" = "1" ] && echo "NO (--no-import): 2.0 starts empty" || echo "preflight, load, reconcile")

  Not in 2.0: the service desk, ITSM and ITAM. If you use them, stop here and
  stay on 1.x until a later 2.x release brings them (docs/08-UPGRADE.md).
EOF
confirm "Continue?" || { info "cancelled — nothing was changed"; rm -f "${V1_ENV_COPY}"; exit 0; }

# ── 1. The 2.0 configuration, prepared beside the 1.x one ────────────────────
( umask 077; cp "${ENV_FILE}" "${V2_ENV}" )
PROFILES_V1="$(env_profiles)"
PROFILES_V2=""
for p in $(printf '%s' "${PROFILES_V1}" | tr ',' ' '); do
  case "${p}" in bundled-mongo) ;; *) PROFILES_V2="${PROFILES_V2:+${PROFILES_V2},}${p}" ;; esac
done
if [ -z "$(env_value DATABASE_URL)" ]; then
  PROFILES_V2="bundled-postgres${PROFILES_V2:+,${PROFILES_V2}}"
  [ -n "$(env_value POSTGRES_PASSWORD)" ] || env_set "${V2_ENV}" POSTGRES_PASSWORD "$(openssl rand -hex 24)"
  [ -n "$(env_value POSTGRES_USER)" ] || env_set "${V2_ENV}" POSTGRES_USER tasksense
  [ -n "$(env_value POSTGRES_DB)" ] || env_set "${V2_ENV}" POSTGRES_DB tasksense
fi
env_set "${V2_ENV}" COMPOSE_PROFILES "${PROFILES_V2}"
env_set "${V2_ENV}" TASKSENSE_VERSION "${TARGET}"
CUSTOM_IMAGE="$(env_value TASKSENSE_IMAGE)"
if [ "${CUSTOM_IMAGE}" = "${V1_DEFAULT_IMAGE}" ]; then env_set "${V2_ENV}" TASKSENSE_IMAGE ""; CUSTOM_IMAGE=""; fi
# 1.x's switch for its API browser is 2.0's for the API reference at /api-docs.
env_rename "${V2_ENV}" SWAGGER_ENABLED API_DOCS_ENABLED
{
  printf '\n# ── Converted from %s on %s (scripts/upgrade.sh --from-v1) ──\n' "${CURRENT}" "${STAMP}"
  printf '# The 1.x original: %s. MONGO_* / MONGODB_* stay for the import from\n' "${V1_ENV_COPY}"
  printf '# 1.x and can go once it is signed off; NODE_*, MONGODB_*_POOL_SIZE,\n'
  printf '# RATE_LIMIT_STORE, MIGRATE_ON_BOOT and REDIS_* are ignored by 2.0.\n'
} >> "${V2_ENV}"
ok "2.0 configuration prepared: COMPOSE_PROFILES=${PROFILES_V2}$([ -z "$(env_value DATABASE_URL)" ] && echo ", bundled PostgreSQL (POSTGRES_PASSWORD generated)")"
if [ -n "${CUSTOM_IMAGE}" ]; then
  note "TASKSENSE_IMAGE=${CUSTOM_IMAGE} (your mirror): it must hold the 2.0 image, $(basename "${DEFAULT_IMAGE}"):${TARGET}"
fi

# Everything below reads the 2.0 configuration, until step 5 makes it the real one.
V1_ENV_FILE="${ENV_FILE}"
ENV_FILE="${V2_ENV}"

STAGE_V1=prepared
BACKUP=""
on_exit_v1() {
  local rc=$?
  v1_mongo_stop
  if [ "${rc}" -ne 0 ]; then
    printf '\n' >&2
    case "${STAGE_V1}" in
      prepared|fetched)
        rm -f "${V2_ENV}"
        warn "nothing was changed — 1.x is as it was" ;;
      stopped|backed-up)
        rm -f "${V2_ENV}"
        warn "1.x is STOPPED; its configuration and data are unchanged${BACKUP:+ (backup: ${BACKUP})}"
        warn "start it again from the 1.x deployment files: ./scripts/install.sh there" ;;
      *)
        warn "the upgrade stopped after 2.0 took over the configuration (stage: ${STAGE_V1}); 1.x's MongoDB is untouched"
        warn "back to 1.x:  ./scripts/rollback.sh        (1.x backup: ${BACKUP:-none})"
        warn "or fix the cause above and finish forward — the configuration is 2.0's now:"
        warn "  ./scripts/import-v1.sh   (the import is resumable), then ./scripts/install.sh" ;;
    esac
  fi
  return "${rc}"
}
trap on_exit_v1 EXIT

# ── 2. Preflight and images, while 1.x serves ────────────────────────────────
PREFLIGHT_ARGS=(--target-version "${TARGET}")
[ "${OFFLINE}" = "1" ] && PREFLIGHT_ARGS+=(--offline)
TASKSENSE_ENV_FILE="${V2_ENV}" "${SCRIPT_DIR}/preflight.sh" "${PREFLIGHT_ARGS[@]}" \
  || die "preflight of the 2.0 configuration failed — nothing was changed" "Fix the lines marked ${MARK_BAD} above (in ${V1_ENV_FILE}) and run the upgrade again."

step "Fetching ${TARGET}"
TARGET_IMAGE="$(app_image "${TARGET}")"
if [ "${OFFLINE}" = "1" ]; then
  TASKSENSE_ENV_FILE="${V2_ENV}" "${SCRIPT_DIR}/load-images.sh" --offline || die "could not load the images — nothing was changed"
  "${RUNTIME}" image inspect "${TARGET_IMAGE}" >/dev/null 2>&1 || die "the offline bundle does not contain ${TARGET_IMAGE}"
else
  ensure_registry_login
  ensure_image "${TARGET_IMAGE}" || die "could not pull ${TARGET_IMAGE} — nothing was changed" \
    "${CUSTOM_IMAGE:+Your mirror ${CUSTOM_IMAGE} must hold the 2.0 image: ./scripts/load-images.sh --registry … first.}"
fi
ensure_image "$(postgres_image)" || die "could not fetch $(postgres_image) — nothing was changed"
ensure_image "$(mongo_image)" >/dev/null 2>&1 || warn "$(mongo_image) is not on this host — 1.x's backup needs it"
ok "${TARGET_IMAGE}"
STAGE_V1=fetched

# ── 3. Stop 1.x ──────────────────────────────────────────────────────────────
step "Stopping 1.x"
stop_app_tier
stop_container "${LB_CONTAINER}"
STAGE_V1=stopped
ok "1.x's app and workers stopped — nothing writes to MongoDB from here"

# ── 4. 1.x's backup ──────────────────────────────────────────────────────────
step "Backup of 1.x (1.x's format)"
RECORD="$(mktemp)"
ENV_FILE="${V1_ENV_FILE}" v1_backup "${CURRENT}" "${RECORD}"
BACKUP="$(cat "${RECORD}")"; rm -f "${RECORD}"
STAGE_V1=backed-up

# ── 5. 2.0 takes over the configuration; the schema ──────────────────────────
step "PostgreSQL"
mv "${V2_ENV}" "${V1_ENV_FILE}"
ENV_FILE="${V1_ENV_FILE}"
chmod 600 "${ENV_FILE}"
record_upgrade_state "${CURRENT}" "${BACKUP}"
printf 'from-v1=%s\n' "${V1_ENV_COPY}" >> "${STATE_FILE}"
STAGE_V1=switched
if postgres_volume_exists; then
  note "${POSTGRES_VOLUME} exists already (an earlier attempt?) — the import upserts into it"
fi
# The pre-build (upgrade.sh's step 3) does not matter here; it runs so that
# both paths take the same steps. The 2.0 database is new, so `up` builds
# every index on empty tables in seconds (the import fills them after), and
# nothing serves on PostgreSQL that a build could hold up — 1.x runs on
# MongoDB. It says "fresh database" and returns; on the volume of an earlier
# attempt it finds the indexes there, or builds what a newer target adds
# while nothing waits on it.
run_prebuild "${TARGET}" || die "tasksense-migrate prebuild failed — the output above names the cause"
run_migrations || die "tasksense-migrate up failed — the output above names the cause"
ok "schema $(schema_version)"

# ── 6. Import ────────────────────────────────────────────────────────────────
if [ "${NO_IMPORT}" = "1" ]; then
  note "no import (--no-import): 2.0 starts empty; connect Jira again in Admin → Integrations"
else
  ENV_FILE="${V1_ENV_FILE}" v1_import "${ACCEPT_FINDINGS}"
fi
STAGE_V1=imported

# ── 7. Start 2.0 ─────────────────────────────────────────────────────────────
step "Starting ${TARGET}"
compose_up || die "${TARGET} did not start — ${COMPOSE[*]} logs app"
wait_for_health 240 || { compose logs --tail 40 app || true; die "${TARGET} did not become healthy within 240s"; }
STAGE_V1="done"
running_version | sed 's/^/  /'
step "Upgraded ${CURRENT} → ${TARGET}"
note "1.x backup (1.x's format):   ${BACKUP}"
note "1.x configuration:           ${V1_ENV_COPY}"
[ "${NO_IMPORT}" = "1" ] || note "import reports:              ${REPORTS}"
note "1.x's MongoDB volume (${MONGO_VOLUME}) is untouched; keep it until 2.0 is signed off"
note "back to 1.x:  ./scripts/rollback.sh"
