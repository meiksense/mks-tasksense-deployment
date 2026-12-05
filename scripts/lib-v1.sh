#!/usr/bin/env bash
# The previous version's side of the upgrade (Node.js + MongoDB → TaskSense
# 1.1.0 and later): its backup, its MongoDB, the import.
# Sourced by upgrade.sh, import-v1.sh and rollback.sh, after lib.sh; not meant
# to be run directly. Bash 3.2 compatible, like lib.sh.
#
# Nothing here writes to MongoDB. mongodump and tasksense-mongo-import only
# read, and the previous version's bundled MongoDB runs on the volume it left —
# so a rollback to it finds its database exactly as it was.

# ── The previous version's MongoDB ───────────────────────────────────────────

# Is the previous version's database somebody else's? MONGODB_URI set: the import reads that.
v1_external_mongo() { [ -n "$(env_value MONGODB_URI)" ]; }

# Is there a bundled MongoDB volume of the previous version on this host?
v1_mongo_volume_exists() { "${RUNTIME}" volume inspect "${MONGO_VOLUME}" >/dev/null 2>&1; }

# Compose with the two upgrade-only profiles switched on. The services are
# always named on the command line, so nothing else starts with them.
compose_v1() { compose --profile v1-mongo --profile v1-import "$@"; }

V1_STARTED_MONGO=0
# Start the previous version's bundled MongoDB for the import (a no-op with your own).
v1_mongo_start() {
  v1_external_mongo && return 0
  v1_mongo_volume_exists || die "no MongoDB of the previous version on this host: the ${MONGO_VOLUME} volume does not exist" \
    "With your own MongoDB, set MONGODB_URI (and MONGODB_DB) in ${ENV_FILE}." \
    "Or skip the import: --no-import (an empty TaskSense, then Jira re-sync — docs/08-UPGRADE.md, path C)."
  [ -n "$(env_value MONGO_USER)" ] && [ -n "$(env_value MONGO_PASSWORD)" ] || die "MONGO_USER and MONGO_PASSWORD are not set in ${ENV_FILE}" \
    "They are the previous version's — copy them from its configuration; the import signs in with them."
  container_running "${MONGO_CONTAINER}" && return 0
  note "starting the previous version's MongoDB (${MONGO_VOLUME}) for the import"
  compose_v1 up -d --wait mongo >/dev/null || die "the previous version's MongoDB did not start" "${COMPOSE[*]} --profile v1-mongo logs mongo"
  V1_STARTED_MONGO=1
}

v1_mongo_stop() {
  [ "${V1_STARTED_MONGO}" = "1" ] || return 0
  "${RUNTIME}" stop -t 60 "${MONGO_CONTAINER}" >/dev/null 2>&1 || true
  V1_STARTED_MONGO=0
}

# ── The previous version's backup ────────────────────────────────────────────
#
# The archive the previous version's backup.sh writes, in its format:
# mongodb.archive.gz, app-data.tar.gz (paths data/…), env, manifest.json with
# its version — so its own restore.sh restores it. Taken with every writer stopped.
#
#   v1_backup <version> <record-file>
v1_backup() {
  local version="$1" record="$2" stamp name archive stage db uri mode source bytes
  stamp="$(date -u +%Y%m%d-%H%M%SZ)"
  name="tasksense-pre-v2-${stamp}.tar.gz"
  archive="${BACKUPS_DIR}/${name}"
  ( umask 077; mkdir -p "${BACKUPS_DIR}" )
  stage="$(mktemp -d "${BACKUPS_DIR}/.tasksense-v1-backup.XXXXXX")"
  db="$(mongo_db_name)"

  if v1_external_mongo; then
    mode=external
    uri="$(env_value MONGODB_URI)"
    source="$(uri_redacted "${uri}")"
    note "the previous version's database: your own MongoDB ${source}, via $(mongo_image)"
    # shellcheck disable=SC2016  # $CFG and $TS_DB expand inside the container
    TS_DB="${db}" with_mongo_tools "$(mongo_uri_without_db "${uri}")" \
      "${MONGO_CFG_FROM_URI}"$'\n''mongodump --quiet --config "$CFG" --db "$TS_DB" --archive --gzip' \
      > "${stage}/mongodb.archive.gz" \
      || { rm -rf "${stage}"; die "mongodump of the previous version's database failed — nothing was changed" \
             "The account needs read on ${db}; the output above names the cause."; }
  else
    mode=bundled
    source=bundled
    v1_mongo_start
    # shellcheck disable=SC2016  # expanded inside the container
    compose_v1 exec -T -e TS_DB="${db}" mongo sh -c \
      "${MONGO_CFG_FROM_ROOT_PASSWORD}"$'\n''mongodump --quiet --config "$CFG" --username "$MONGO_INITDB_ROOT_USERNAME" --authenticationDatabase admin --db "$TS_DB" --archive --gzip' \
      > "${stage}/mongodb.archive.gz" \
      || { rm -rf "${stage}"; die "mongodump of the previous version's database failed — nothing was changed" "${COMPOSE[*]} --profile v1-mongo logs mongo"; }
  fi
  bytes="$(wc -c < "${stage}/mongodb.archive.gz" | tr -d ' ')"
  [ "${bytes}" -gt 256 ] || { rm -rf "${stage}"; die "the dump of ${db} is only ${bytes} bytes — is MONGODB_DB the database the previous version used?"; }
  ok "the previous version's database dumped ($((bytes / 1024)) KB compressed)"

  "${RUNTIME}" volume inspect "${APP_VOLUME}" >/dev/null 2>&1 \
    || { rm -rf "${stage}"; die "there is no ${APP_VOLUME} volume — is this the host the previous version ran on?"; }
  "${RUNTIME}" run --rm --network none --entrypoint tar -v "${APP_VOLUME}:/backup/data:ro" "$(postgres_image)" \
    czf - -C /backup --exclude=data/tmp data > "${stage}/app-data.tar.gz" \
    || { rm -rf "${stage}"; die "could not archive the ${APP_VOLUME} volume"; }
  ok "the previous version's files archived"

  cp "${ENV_FILE}" "${stage}/env"
  cat > "${stage}/manifest.json" <<EOF
{
  "createdAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "version": "${version}",
  "host": "$(hostname)",
  "dbMode": "${mode}",
  "database": "${db}",
  "dbSource": "${source}",
  "consistent": true,
  "includesConfig": true,
  "contents": ["mongodb.archive.gz", "app-data.tar.gz", "env"],
  "takenBy": "mks-tasksense-deployment upgrade.sh --from-v1",
  "runningVersion": null
}
EOF
  tar czf "${archive}" -C "${stage}" .
  chmod 600 "${archive}"
  rm -rf "${stage}"
  if command -v sha256sum >/dev/null 2>&1; then ( cd "${BACKUPS_DIR}" && sha256sum "${name}" > "${name}.sha256" )
  else ( cd "${BACKUPS_DIR}" && shasum -a 256 "${name}" > "${name}.sha256" ); fi
  printf '%s\n' "${archive}" > "${record}"
  ok "${archive}"
  warn "it holds STORAGE_SECRET and the database credentials in clear text"
}

# ── The import ───────────────────────────────────────────────────────────────

# DATABASE_URL as the import reaches it from inside the compose network, split
# so the password travels in the environment (PGPASSWORD) and never on a
# command line: sets PG_IMPORT_URL (no password) and PG_IMPORT_PASSWORD.
v1_target_url() {
  local url user pw rest scheme cred
  if external_database; then
    url="$(env_value DATABASE_URL)"
  else
    url="postgres://$(pg_user):$(env_value POSTGRES_PASSWORD)@postgres:5432/$(pg_db_name)?sslmode=disable"
  fi
  scheme="${url%%://*}"; rest="${url#*://}"; cred=""
  case "${rest%%/*}" in *@*) cred="${rest%%@*}"; rest="${rest#*@}" ;; esac
  user="${cred%%:*}"; pw=""
  case "${cred}" in *:*) pw="${cred#*:}" ;; esac
  # Percent-decoded: libpq-style URLs encode reserved characters.
  # shellcheck disable=SC2059
  PG_IMPORT_PASSWORD="$(printf "${pw//%/\\x}")"
  PG_IMPORT_URL="${scheme}://${user:+${user}@}${rest}"
}

# One run of tasksense-mongo-import. Reports go to $REPORTS (a host directory).
#   v1_import_run <command> [flags…]   → its exit code
v1_import_run() {
  local rc=0
  v1_target_url
  PGPASSWORD="${PG_IMPORT_PASSWORD}" compose_v1 run --rm -T --no-deps \
    --user "$(id -u):0" -e PGPASSWORD -v "${REPORTS}:/reports" \
    mongo-import "$@" || rc=$?
  return "${rc}"
}

# preflight → load → reconcile, stopping at a blocking finding (unless
# accepted) and at a reconcile mismatch. Sets REPORTS. drop-first-admin-seed 1
# lets the load remove the administrator an installation started before the
# import wrote.
#   v1_import <accept-findings 0|1> [drop-first-admin-seed 0|1]
v1_import() {
  local accept="$1" drop_seed="${2:-0}" rc
  local seed_flag=()
  if [ "${drop_seed}" = "1" ]; then seed_flag=(--drop-first-admin-seed); fi
  REPORTS="${BACKUPS_DIR}/v1-import-$(date -u +%Y%m%d-%H%M%SZ)"
  ( umask 077; mkdir -p "${REPORTS}" )
  note "reports: ${REPORTS}"
  v1_mongo_start

  step "Import preflight (reads MongoDB only)"
  rc=0; v1_import_run preflight --out /reports/preflight.json --md /reports/preflight.md || rc=$?
  case "${rc}" in
    0) ok "no blocking finding" ;;
    2) if [ "${accept}" = "1" ]; then
         warn "blocking findings — accepted (--accept-findings): those rows are recorded as rejects, not loaded"
       else
         die "the preflight found blocking classes — nothing was imported" \
             "Read ${REPORTS}/preflight.md. Fix them in the previous version, or accept the loader's defaults with --accept-findings" \
             "(every row not loaded is listed in the mongo_import_rejects table). docs/08-UPGRADE.md"
       fi ;;
    *) die "the import preflight failed (exit ${rc}) — nothing was imported" \
           "Is the previous version's MongoDB reachable with MONGODB_URI / MONGO_USER + MONGO_PASSWORD?" ;;
  esac

  step "Import: load into PostgreSQL"
  v1_target_url
  v1_import_run load --pg-url "${PG_IMPORT_URL}" ${seed_flag[@]+"${seed_flag[@]}"} --out /reports/load.json --md /reports/load.md \
    || die "the import load failed — the output above names the cause" \
           "It is resumable: run the upgrade (or ./scripts/import-v1.sh) again; finished collections are skipped with --resume."
  ok "loaded"

  step "Import: reconcile"
  rc=0; v1_import_run reconcile --pg-url "${PG_IMPORT_URL}" --out /reports/reconcile.json --md /reports/reconcile.md || rc=$?
  case "${rc}" in
    0) ok "every count equation, spot check and read-model check holds" ;;
    2) die "the reconciliation found mismatches — see ${REPORTS}/reconcile.md" ;;
    *) die "the reconciliation failed (exit ${rc})" ;;
  esac
  v1_mongo_stop
}
