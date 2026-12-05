#!/usr/bin/env bash
#
# Upgrades to a newer version, with a consistent backup first and a way back
# if the new version fails.
#
#   ./scripts/upgrade.sh 1.2.0
#   ./scripts/upgrade.sh 1.2.0 --offline    load the images from ./images (offline bundle)
#   ./scripts/upgrade.sh 1.2.0 --yes        no questions; on failure, restore automatically
#   ./scripts/upgrade.sh 1.2.0 --no-prebuild  leave the new release's large indexes
#                                           to its migrations (built while stopped)
#
#   ./scripts/upgrade.sh 1.1.0 --from-v1    from the previous version (Node.js + MongoDB,
#                                           its 1.1.x) to 1.1.0 or later (PostgreSQL):
#        [--no-import]                      an empty TaskSense (then Jira re-sync) instead of the import
#        [--accept-findings]                import past the preflight's blocking findings
#   The previous version is told by its data store, not its number (both are
#   1.1.x; scripts/lib.sh, env_is_v1), so 1.1.6 → 1.1.0 is this upgrade, not a
#   downgrade. Its steps are in scripts/upgrade-v1.sh and docs/08-UPGRADE.md:
#   keep the previous version's configuration, back it up the way it does,
#   migrate PostgreSQL, import from its MongoDB (read only), start the new
#   version. Its data is never modified: ./scripts/rollback.sh goes back to it.
#
# In order:
#
#   1. preflight against the target version
#   2. fetch the target images — while the old version is still serving
#   3. pre-build the target's large indexes (`tasksense-migrate prebuild` from
#      its image, CREATE INDEX CONCURRENTLY) — still while the old version
#      serves, so its migrations skip them instead of building them during
#      the outage; on a large database this is most of the migration time
#   4. stop the app and the worker, then back up (database, files, .env), so
#      the copy is exact: nothing writes after it is taken
#   5. switch TASKSENSE_VERSION and run the target's migrations (one-shot)
#   6. start, and wait for health
#
# If anything fails before step 5, the old version is started again and
# nothing has changed but the indexes step 3 finished, which the old version
# ignores and the next attempt reuses. If it fails after the migrations ran,
# the database may already be in the new version's shape, which the old one
# may not read — so the pre-upgrade backup is restored together with the old
# version (asked, default yes; automatic with --yes). Skipping releases is
# fine: migrations apply in order. Going back to an older version is
# rollback.sh, not this.

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=lib-v1.sh
. "${SCRIPT_DIR}/lib-v1.sh"

TARGET=""
OFFLINE=0
FROM_V1=0
NO_IMPORT=0
ACCEPT_FINDINGS=0
NO_PREBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --offline) OFFLINE=1; shift ;;
    --yes|-y)  ASSUME_YES=1; shift ;;
    --from-v1) FROM_V1=1; shift ;;
    --no-import) NO_IMPORT=1; shift ;;
    --accept-findings) ACCEPT_FINDINGS=1; shift ;;
    --no-prebuild) NO_PREBUILD=1; shift ;;
    -h|--help) sed -n '2,43p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)        die "unknown option: $1" "Run with --help." ;;
    *)         [ -z "${TARGET}" ] || die "one version at a time"; TARGET="${1#v}"; shift ;;
  esac
done
[ -n "${TARGET}" ] || die "usage: upgrade.sh <version> [--offline] [--yes] [--no-prebuild] [--from-v1 [--no-import] [--accept-findings]]" \
  "Releases: https://github.com/meiksense/mks-tasksense-deployment/releases"
semver_valid "${TARGET}" || die "${TARGET} is not a release number" "Use the version from the release page, e.g. $(release_version) — without a leading v."

detect_runtime
require_env_file
CURRENT="$(env_value TASKSENSE_VERSION)"

# ── From the previous version (Node.js + MongoDB) ────────────────────────────
# Told by the data store (env_is_v1), never by the number: the previous
# version's 1.1.6 goes to 1.1.0 although the number is lower.
if env_is_v1; then
  [ "${FROM_V1}" = "1" ] || die "${ENV_FILE} is a TaskSense ${CURRENT} configuration of the previous version (Node.js + MongoDB); ${TARGET} runs on PostgreSQL" \
    "This is the upgrade from the previous version, and it has to be asked for:" \
    "  ./scripts/upgrade.sh ${TARGET} --from-v1        (read docs/08-UPGRADE.md first)"
  # shellcheck source=upgrade-v1.sh
  . "${SCRIPT_DIR}/upgrade-v1.sh"
  exit 0
fi
[ "${FROM_V1}" = "0" ] || die "--from-v1 is for a configuration of the previous version (MongoDB); ${ENV_FILE} is TaskSense ${CURRENT} on PostgreSQL" \
  "Upgrade it the ordinary way:  ./scripts/upgrade.sh ${TARGET}"
migrate_legacy_env

step "Upgrade ${CURRENT} → ${TARGET}"

[ "${CURRENT}" != "${TARGET}" ] || die "already on ${TARGET}"
semver_valid "${CURRENT}" || die "TASKSENSE_VERSION=${CURRENT} in ${ENV_FILE} is not a release number" \
  "Set it to the version that is actually installed, then run this again."
case "$(version_cmp "${TARGET}" "${CURRENT}")" in
  -1) die "${TARGET} is older than the installed ${CURRENT} — that is a rollback, not an upgrade" \
          "  ./scripts/rollback.sh            back to the version before the last upgrade, with its data" \
          "  ./scripts/rollback.sh ${TARGET}" ;;
esac
if [ "${CURRENT%%.*}" != "${TARGET%%.*}" ]; then
  warn "this crosses a major version — read the release notes for ${TARGET} before continuing"
  confirm "Continue?" || { info "cancelled — nothing was changed"; exit 0; }
fi
CUR_MINOR="$(printf '%s' "${CURRENT}" | cut -d. -f2)"; TGT_MINOR="$(printf '%s' "${TARGET}" | cut -d. -f2)"
if [ "${CURRENT%%.*}" = "${TARGET%%.*}" ] && [ $((TGT_MINOR - CUR_MINOR)) -gt 1 ] 2>/dev/null; then
  note "skipping releases is fine — every migration in between is applied, in order"
fi

# What has happened so far, so the message on the way out is the truth.
STAGE_REACHED=checks       # checks → prebuild → checks → stopped → backed-up → switched → migrating → starting → done
SCHEMA_BEFORE=""
BACKUP=""
RECORD="$(mktemp)"

on_exit() {
  local rc=$?
  rm -f "${RECORD}"
  if [ "${rc}" -ne 0 ] && [ "${STAGE_REACHED}" != "done" ] && [ "${STAGE_REACHED}" != "reported" ]; then
    printf '\n' >&2
    warn "the upgrade stopped at: ${STAGE_REACHED}"
    case "${STAGE_REACHED}" in
      checks)     warn "nothing was changed" ;;
      prebuild)   warn "nothing was stopped or migrated — ${CURRENT} is still serving; indexes the pre-build finished stay, and the next attempt reuses them" ;;
      stopped)    warn "the application is stopped; nothing else changed — start it: ./tasksense, or ${COMPOSE[*]} up -d" ;;
      backed-up)  warn "the application is stopped; the database is untouched. Backup: ${BACKUP}" ;;
      *)          warn "TASKSENSE_VERSION may be ${TARGET} and migrations may have run. Backup: ${BACKUP:-none}"
                  warn "to go back with that data: ./scripts/rollback.sh" ;;
    esac
  fi
  return "${rc}"
}
trap on_exit EXIT

# ── 1. Preflight ─────────────────────────────────────────────────────────────
PREFLIGHT_ARGS=(--target-version "${TARGET}")
[ "${OFFLINE}" = "1" ] && PREFLIGHT_ARGS+=(--offline)
"${SCRIPT_DIR}/preflight.sh" "${PREFLIGHT_ARGS[@]}" || die "preflight failed — nothing was changed" \
  "Fix the lines marked ${MARK_BAD} above and run the upgrade again."

# ── 2. Images, while the old version still serves ────────────────────────────
step "Fetching ${TARGET}"
TARGET_IMAGE="$(app_image "${TARGET}")"
if [ "${OFFLINE}" = "1" ]; then
  "${SCRIPT_DIR}/load-images.sh" --offline || die "could not load the images — nothing was changed"
  "${RUNTIME}" image inspect "${TARGET_IMAGE}" >/dev/null 2>&1 || die "the offline bundle does not contain ${TARGET_IMAGE}" \
    "Unpack the bundle for ${TARGET} here (its images/ directory), then run this again."
else
  ensure_registry_login
  ensure_image "${TARGET_IMAGE}" || die "could not pull ${TARGET_IMAGE} — nothing was changed" \
    "Check the version exists, or use --offline with the offline bundle."
fi
# The bundled server, or the tools that back up your own PostgreSQL.
ensure_image "$(postgres_image)" >/dev/null 2>&1 || warn "$(postgres_image) is not on this host — the backup step needs it"
ok "${TARGET_IMAGE}"

# ── 3. The new indexes, while the old version still serves ───────────────────
# CREATE INDEX CONCURRENTLY: no write waits on it, so users keep working. What
# it builds the migrations find (CREATE INDEX IF NOT EXISTS) instead of
# building it after the stop below — on a large database, most of the outage.
# It reads every row of the tables it indexes: on a busy system it competes
# for I/O, and it needs the indexes' size free on the database's disk.
if [ "${NO_PREBUILD}" = "1" ]; then
  note "no pre-build (--no-prebuild): the migrations build the new indexes while the application is stopped"
else
  step "Pre-building ${TARGET}'s new indexes (${CURRENT} keeps serving)"
  STAGE_REACHED=prebuild
  run_prebuild "${TARGET}" || die "the pre-build of ${TARGET}'s indexes failed" \
    "The output above names the cause — free disk on the database is the usual one." \
    "Run the upgrade again once it is fixed, or with --no-prebuild to let the migrations build them while the application is stopped."
  STAGE_REACHED=checks
fi

# ── 4. Stop, then back up ────────────────────────────────────────────────────
step "Stopping the application"
stop_app_tier
STAGE_REACHED=stopped
ok "app and workers stopped — the backup that follows is exact"

restart_current() {
  env_set "${ENV_FILE}" TASKSENSE_VERSION "${CURRENT}"
  compose_up >/dev/null 2>&1 && wait_for_health 240
}

step "Backup"
if ! "${SCRIPT_DIR}/backup.sh" --output "${BACKUPS_DIR}" --label pre-upgrade --keep 5 --record "${RECORD}"; then
  STAGE_REACHED=reported
  if restart_current; then
    die "the backup failed, so nothing was upgraded — ${CURRENT} is running again" \
        "Nothing was changed. An upgrade without a restore point is not worth the risk; fix the cause above first."
  fi
  die "the backup failed, and ${CURRENT} did not come back up" \
      "Nothing was migrated. Start it and read why:  ${COMPOSE[*]} up -d && ${COMPOSE[*]} logs app"
fi
BACKUP="$(cat "${RECORD}")"
record_upgrade_state "${CURRENT}" "${BACKUP}"
STAGE_REACHED=backed-up

# ── 5. Switch and migrate ────────────────────────────────────────────────────
step "Switching to ${TARGET}"
cp "${ENV_FILE}" "${ENV_FILE}.bak"
env_set "${ENV_FILE}" TASKSENSE_VERSION "${TARGET}"
STAGE_REACHED=switched
ok "TASKSENSE_VERSION=${TARGET}"

step "Migrations"
SCHEMA_BEFORE="$(schema_version)"
note "schema version before: ${SCHEMA_BEFORE:-unknown}"
STAGE_REACHED=migrating
MIGRATE_OK=1
run_migrations || MIGRATE_OK=0

# ── Failure after the switch ─────────────────────────────────────────────────
recover() {
  local what="$1"
  STAGE_REACHED=reported
  printf '\n'
  warn "${what}"
  compose logs --tail 40 migrate app 2>/dev/null || true
  stop_app_tier || true

  if [ -n "${SCHEMA_BEFORE}" ] && [ "$(schema_version)" = "${SCHEMA_BEFORE}" ]; then
    # The schema is where it was, so no migration touched the database.
    if restart_current; then
      rm -f "${ENV_FILE}.bak"
      die "the upgrade to ${TARGET} failed; ${CURRENT} is running again" \
          "Nothing was lost: no migration ran, so the database is as ${CURRENT} left it." \
          "The log above should say why ${TARGET} would not start. Backup from just before: ${BACKUP}"
    fi
    die "the upgrade to ${TARGET} failed, AND ${CURRENT} did not come back" \
        "No migration ran, so the data is ${CURRENT}'s. Start it and read the log:  ${COMPOSE[*]} up -d; ${COMPOSE[*]} logs app" \
        "Backup from just before: ${BACKUP}"
  fi

  printf '\n'
  warn "${TARGET}'s migrations ran (schema ${SCHEMA_BEFORE:-?} → $(schema_version || true)) — the database may already be in a shape ${CURRENT} cannot read"
  note "the backup taken just before, with the application stopped, has every change users made: ${BACKUP}"
  if confirm_yes "Restore that backup and go back to ${CURRENT}?"; then
    env_set "${ENV_FILE}" TASKSENSE_VERSION "${CURRENT}"
    if "${SCRIPT_DIR}/restore.sh" --yes --no-safety-backup "${BACKUP}"; then
      rm -f "${ENV_FILE}.bak"
      die "the upgrade to ${TARGET} failed; ${CURRENT} is running again with the database restored" \
          "Nothing was lost: the application was stopped before the backup was taken, and no user could write after it." \
          "The log above should say why ${TARGET} failed. Send it with ./scripts/collect-diagnostics.sh to ${SUPPORT_EMAIL}."
    fi
    die "the upgrade to ${TARGET} failed, and restoring the backup failed too" \
        "The application is stopped. Restore by hand once the cause above is fixed:" \
        "  ./scripts/restore.sh ${BACKUP}"
  fi
  die "the upgrade to ${TARGET} failed — left as it is, for investigation" \
      "The application is stopped, TASKSENSE_VERSION=${TARGET}, and the database has ${TARGET}'s migrations." \
      "Back to ${CURRENT} with the data from before:  ./scripts/rollback.sh" \
      "Or retry once the cause is fixed:  ${COMPOSE[*]} up -d"
}

[ "${MIGRATE_OK}" = "1" ] || recover "the migrations of ${TARGET} failed"
ok "schema migrated"

# ── 6. Start and verify ──────────────────────────────────────────────────────
step "Starting ${TARGET}"
STAGE_REACHED=starting
compose_up || recover "${TARGET} did not start"

step "Verifying"
wait_for_health 240 || recover "${TARGET} did not become healthy within 240s"

STAGE_REACHED="done"
running_version | sed 's/^/  /'
case "$(schema_state)" in
  ahead) warn "the application reports the schema as AHEAD of ${TARGET} — tell ${SUPPORT_EMAIL}" ;;
esac
rm -f "${ENV_FILE}.bak"
step "Upgraded to ${TARGET}"
note "backup from just before: ${BACKUP}"
note "back to ${CURRENT}, with that backup's data:  ./scripts/rollback.sh"
