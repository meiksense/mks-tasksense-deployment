#!/usr/bin/env bash
#
# Restores an installation from a backup archive taken by backup.sh.
#
#   ./scripts/restore.sh backups/tasksense-20261016-120000Z.tar.gz
#   ./scripts/restore.sh <archive> --yes                 no questions (automation, upgrade.sh)
#   ./scripts/restore.sh <archive> --no-safety-backup    skip the copy of the current state
#
# This REPLACES the database and the uploaded files. In order:
#
#   1. stop the app and the worker — nothing writes while data is replaced
#   2. take a safety backup of the current state (unless --no-safety-backup),
#      so a restore aimed at the wrong host or the wrong archive is recoverable
#   3. pg_restore --clean --if-exists: every object of the dump is dropped and
#      recreated — the bundled PostgreSQL, or your own (DATABASE_URL) through
#      a tools container. Objects the dump does not have (a later migration's
#      tables) are dropped with the schema first, so nothing newer is left
#      behind
#   4. replace the uploaded files on the data volume
#   5. start: the migrate step brings an older backup's schema forward, then
#      the application starts on it
#
# compose/.env is never overwritten. If the archive's configuration differs
# where it matters (STORAGE_SECRET), it is saved beside the backups for you to
# reconcile, and the restore says so.
#
# Archives of the previous version (a mongodump) are refused — told by their
# contents, never by the version number: they restore into that version only.

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

ARCHIVE=""
SAFETY=1
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y)           ASSUME_YES=1; shift ;;
    --no-safety-backup) SAFETY=0; shift ;;
    -h|--help)          sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)                 die "unknown option: $1" "Run with --help." ;;
    *)                  [ -z "${ARCHIVE}" ] || die "one archive at a time"; ARCHIVE="$1"; shift ;;
  esac
done
[ -n "${ARCHIVE}" ] || die "usage: restore.sh <archive.tar.gz> [--yes] [--no-safety-backup]" \
  "List available backups:  ls -lt ${BACKUPS_DIR}"
[ -f "${ARCHIVE}" ] || die "no such file: ${ARCHIVE}"
ARCHIVE="$(cd "$(dirname "${ARCHIVE}")" && pwd)/$(basename "${ARCHIVE}")"

detect_runtime
require_env_file
migrate_legacy_env

# The checksum backup.sh wrote beside it, when it is there: an archive that was
# copied off-host and back is worth checking before it replaces anything.
if [ -f "${ARCHIVE}.sha256" ]; then
  EXPECTED="$(awk '{print $1}' "${ARCHIVE}.sha256")"
  if command -v sha256sum >/dev/null 2>&1; then ACTUAL="$(sha256sum "${ARCHIVE}" | awk '{print $1}')"
  else ACTUAL="$(shasum -a 256 "${ARCHIVE}" | awk '{print $1}')"; fi
  [ "${EXPECTED}" = "${ACTUAL}" ] || die "${ARCHIVE} does not match its .sha256 — it is damaged or was changed" \
    "Use another copy. Nothing has been touched."
  ok "archive matches its checksum"
fi

umask 077
mkdir -p "${BACKUPS_DIR}"
STAGE="$(mktemp -d "${BACKUPS_DIR}/.tasksense-restore.XXXXXX")"
trap 'rm -rf "${STAGE}"' EXIT
tar xzf "${ARCHIVE}" -C "${STAGE}" || die "could not read ${ARCHIVE} — is it a TaskSense backup?"
[ -f "${STAGE}/manifest.json" ] || [ -f "${STAGE}/app-data.tar.gz" ] \
  || die "${ARCHIVE} does not look like a TaskSense backup"

# `head -n1` matters: the manifest embeds the /version response too, which has
# its own "version" key, so an unrestricted match returns two values.
manifest_value() {
  sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p" "${STAGE}/manifest.json" 2>/dev/null | head -n1
}
BACKUP_VERSION="$(manifest_value version)"; BACKUP_VERSION="${BACKUP_VERSION:-unknown}"
BACKUP_DATE="$(manifest_value createdAt)"; BACKUP_DATE="${BACKUP_DATE:-unknown}"
SRC_DB="$(manifest_value database)"; SRC_DB="${SRC_DB:-tasksense}"
if [ -f "${STAGE}/mongodb.archive.gz" ] || [ "$(manifest_value engine)" != "postgresql" ]; then
  die "${ARCHIVE} is a TaskSense ${BACKUP_VERSION} backup (MongoDB) — an archive of the previous version (Node.js + MongoDB); it restores into that version only" \
      "To go back to the previous version with it: ./scripts/rollback.sh (after an upgrade from it), or its own restore.sh." \
      "To bring its data into this version: ./scripts/upgrade.sh $(release_version) --from-v1, or ./scripts/import-v1.sh. docs/08-UPGRADE.md"
fi
CONSISTENT="$(sed -n 's/.*"consistent": *\([a-z]*\).*/\1/p' "${STAGE}/manifest.json" 2>/dev/null | head -n1)"
CURRENT_VERSION="$(env_value TASKSENSE_VERSION)"
DB="$(pg_db_name)"
HAS_DUMP=0; [ -f "${STAGE}/postgres.dump" ] && HAS_DUMP=1

if external_database; then
  TARGET_DESC="your own PostgreSQL $(uri_redacted "$(env_value DATABASE_URL)"), database ${DB}"
else
  TARGET_DESC="the bundled PostgreSQL, database ${DB}"
fi

step "Restore"
cat <<EOF
  Archive     ${ARCHIVE}
  Taken       ${BACKUP_DATE}$([ "${CONSISTENT}" = "false" ] && echo "  (live — the application was running)")
  From        TaskSense ${BACKUP_VERSION}, database ${SRC_DB}
  Into        TaskSense ${CURRENT_VERSION}, ${TARGET_DESC}
EOF

# Old data into a newer application is normal — the migrate step brings it
# forward. The reverse is not: a newer backup can hold shapes the older code
# does not understand, and it will not fail loudly, it will misbehave.
if [ "${BACKUP_VERSION}" != "unknown" ] && [ "${BACKUP_VERSION}" != "${CURRENT_VERSION}" ]; then
  if [ "$(version_cmp "${BACKUP_VERSION}" "${CURRENT_VERSION}")" = "1" ]; then
    die "the backup is from ${BACKUP_VERSION}, newer than the configured ${CURRENT_VERSION}" \
        "Upgrade first, then restore:" \
        "  ./scripts/upgrade.sh ${BACKUP_VERSION}"
  fi
  note "the backup predates ${CURRENT_VERSION} — its migrations run when the application starts"
fi

if [ "${HAS_DUMP}" = "0" ]; then
  warn "this archive has no database dump — only the uploaded files will be restored; the database stays as it is"
fi

printf '\n'
warn "this replaces $([ "${HAS_DUMP}" = "1" ] && echo "database ${DB} and ")the uploaded files"
if [ "${HAS_DUMP}" = "1" ] && external_database; then
  warn "every table of database ${DB} on your own PostgreSQL is DROPPED and recreated from the archive"
fi
confirm "Continue?" || { info "cancelled — nothing was changed"; exit 0; }
confirm "This host runs ${CURRENT_VERSION}. Overwrite its data with the archive from ${BACKUP_DATE}?" \
  || { info "cancelled — nothing was changed"; exit 0; }

# ── 1. Stop writers ──────────────────────────────────────────────────────────
step "Stopping the application"
stop_app_tier
ok "app and workers stopped"
RESTARTED=0
on_exit() {
  local rc=$?
  rm -rf "${STAGE}"
  if [ "${rc}" -ne 0 ] && [ "${RESTARTED}" = "0" ]; then
    printf '\n' >&2
    warn "the application is left STOPPED — the data may be half restored"
    [ -n "${SAFETY_ARCHIVE:-}" ] && warn "the state before this restore is in ${SAFETY_ARCHIVE}"
  fi
  return "${rc}"
}
trap on_exit EXIT

# ── 2. Safety net ────────────────────────────────────────────────────────────
SAFETY_ARCHIVE=""
if [ "${SAFETY}" = "1" ]; then
  step "Saving the current state first"
  RECORD="${STAGE}/safety-path"
  if "${SCRIPT_DIR}/backup.sh" --output "${BACKUPS_DIR}" --label pre-restore --keep 5 --record "${RECORD}" >/dev/null 2>&1; then
    SAFETY_ARCHIVE="$(cat "${RECORD}")"
    ok "current state saved: ${SAFETY_ARCHIVE}"
  else
    warn "could not back up the current state (is the database reachable?)"
    confirm "Proceed WITHOUT a safety backup?" || { info "cancelled — the application is stopped; start it with ./tasksense or ./scripts/install.sh"; RESTARTED=1; exit 0; }
  fi
else
  note "no safety backup (--no-safety-backup)"
fi

# ── 3. Database ──────────────────────────────────────────────────────────────
# The public schema is emptied first, then the dump restored into it: a later
# migration's tables (when the archive is older than the database) would
# otherwise survive a --clean, which drops only what the dump has. The dump
# recreates the extensions (citext, pg_trgm, fuzzystrmatch) with the schema.
# shellcheck disable=SC2016  # expanded inside the container
RESET_SQL='SET client_min_messages = warning; DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public;'
# shellcheck disable=SC2016  # expanded inside the container
RESTORE_ARGS='--no-owner --no-privileges --exit-on-error --single-transaction'

if [ "${HAS_DUMP}" = "1" ]; then
  step "Database ${DB}"
  if external_database; then
    # shellcheck disable=SC2016  # expanded inside the container
    INNER="${PG_ENV_FROM_URL}"$'\n''psql -v ON_ERROR_STOP=1 -q --dbname="$PG_URL" -c "'"${RESET_SQL}"'" && exec pg_restore '"${RESTORE_ARGS}"' --dbname="$PG_URL"'
    with_pg_tools "$(env_value DATABASE_URL)" "${INNER}" < "${STAGE}/postgres.dump" \
      || die "restoring into your PostgreSQL failed — the application is still stopped" \
             "The role in DATABASE_URL must own the schema public (or be allowed to drop and create it) — see docs/16-EXTERNAL-DATABASES.md; the output above names the cause." \
             "${SAFETY_ARCHIVE:+The state before this restore: ${SAFETY_ARCHIVE}}"
  else
    if ! container_running "${POSTGRES_CONTAINER}"; then
      compose up -d --wait postgres >/dev/null || die "could not start the bundled PostgreSQL" "${COMPOSE[*]} logs postgres"
    fi
    # shellcheck disable=SC2016  # expanded inside the container
    compose exec -T postgres sh -c \
      'export PGPASSWORD="$POSTGRES_PASSWORD"; psql -v ON_ERROR_STOP=1 -q -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "'"${RESET_SQL}"'" && exec pg_restore '"${RESTORE_ARGS}"' -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
      < "${STAGE}/postgres.dump" \
      || die "pg_restore failed — the application is still stopped" \
             "${SAFETY_ARCHIVE:+The state before this restore: ${SAFETY_ARCHIVE}}"
  fi
  ok "database ${DB} restored"
fi

# ── 4. Files ─────────────────────────────────────────────────────────────────
if [ -f "${STAGE}/app-data.tar.gz" ]; then
  step "Files"
  # Into the volume through a throwaway container (the PostgreSQL image: the
  # application image has no shell or tar). Everything is replaced except
  # data/tmp, the upload staging area; ownership stays the application's
  # (uid 1001, group 0), as the archive recorded it.
  # shellcheck disable=SC2016  # runs inside the container
  "${RUNTIME}" run --rm -i --network none --user 0 --entrypoint sh -v "${APP_VOLUME}:/restore/data" "$(postgres_image)" -c \
    'set -e; find /restore/data -mindepth 1 -maxdepth 1 ! -name tmp -exec rm -rf {} +; tar xzpf - -C /restore --numeric-owner' \
    < "${STAGE}/app-data.tar.gz" \
    || die "could not restore the uploaded files — the database is restored, the application is still stopped" \
           "See docs/10-TROUBLESHOOTING.md."
  ok "uploaded files restored"
fi

# ── Configuration ────────────────────────────────────────────────────────────
if [ -f "${STAGE}/env" ]; then
  if [ "$(env_value STORAGE_SECRET "${STAGE}/env")" != "$(env_value STORAGE_SECRET)" ]; then
    KEPT="${BACKUPS_DIR}/env-from-$(basename "${ARCHIVE}" .tar.gz)"
    cp "${STAGE}/env" "${KEPT}"
    chmod 600 "${KEPT}"
    warn "STORAGE_SECRET in the archive differs from ${ENV_FILE}"
    note "credentials stored in the database were encrypted with the archive's value and will not decrypt"
    note "the archive's configuration is saved at ${KEPT} — put its STORAGE_SECRET into ${ENV_FILE}, then restart"
  fi
fi

# ── 5. Start ─────────────────────────────────────────────────────────────────
step "Starting"
RESTARTED=1
compose_up || {
  compose logs --tail 40 migrate app 2>/dev/null || true
  die "the stack did not start — the log above names the cause" \
      "${SAFETY_ARCHIVE:+The state before this restore: ${SAFETY_ARCHIVE}}"
}

step "Verifying"
if wait_for_health 240; then
  running_version | sed 's/^/  /'
  step "Restored"
  ok "data from ${BACKUP_DATE} is live"
  if [ -n "${SAFETY_ARCHIVE}" ]; then note "the state before this restore: ${SAFETY_ARCHIVE}"; fi
else
  compose logs --tail 40 app || true
  die "the application did not come back healthy" \
      "${SAFETY_ARCHIVE:+The state before this restore: ${SAFETY_ARCHIVE}}"
fi
