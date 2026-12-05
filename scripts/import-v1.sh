#!/usr/bin/env bash
#
# Imports the data of an installation of the previous version (Node.js +
# MongoDB) into this installation (PostgreSQL), without the rest of the
# in-place upgrade.
#
#   ./scripts/import-v1.sh                          the previous version's bundled MongoDB on this host (MONGO_USER / MONGO_PASSWORD)
#   ./scripts/import-v1.sh --mongo-uri 'mongodb://…' the previous version's MongoDB elsewhere (or MONGODB_URI in .env)
#   ./scripts/import-v1.sh --db tasksense           its database name (default MONGODB_DB, else tasksense)
#   ./scripts/import-v1.sh --accept-findings        import past the preflight's blocking findings
#   ./scripts/import-v1.sh --drop-first-admin-seed  first remove the administrator this installation's first start wrote (only that)
#   ./scripts/import-v1.sh --yes                    no questions
#
# For the side-by-side path (docs/08-UPGRADE.md, path B): a rehearsal into a
# fresh installation, then the final run once the previous version is frozen — a re-run copies only what
# changed. And to finish an in-place upgrade that stopped during its import.
# A fresh installation already holds the administrator its first start wrote
# (FIRST_ADMIN_EMAIL): the first import into it needs --drop-first-admin-seed,
# which removes exactly that. One that holds anything more is refused.
#
# In order: the app tier is stopped (nothing writes while rows land), the
# schema is brought to this version (`tasksense-migrate up`), then
# tasksense-mongo-import preflight, load and reconcile — reading MongoDB only —
# and the application starts again. Reports: backups/v1-import-<stamp>/.
#
# The import upserts: rows that changed in the previous version since the last
# run are rewritten, the rest are not touched. Rows created here meanwhile are
# kept, but a row edited on both sides takes the previous version's.
# STORAGE_SECRET must be the previous version's value.

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# shellcheck source=lib-v1.sh
. "${SCRIPT_DIR}/lib-v1.sh"

ACCEPT=0
DROP_SEED=0
MONGO_URI_ARG=""
MONGO_DB_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mongo-uri)       MONGO_URI_ARG="${2:?--mongo-uri needs a URI}"; shift 2 ;;
    --db)              MONGO_DB_ARG="${2:?--db needs a name}"; shift 2 ;;
    --accept-findings) ACCEPT=1; shift ;;
    --drop-first-admin-seed) DROP_SEED=1; shift ;;
    --yes|-y)          ASSUME_YES=1; shift ;;
    -h|--help)         sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                 die "unknown option: $1" "Run with --help." ;;
  esac
done

detect_runtime
require_env_file
migrate_legacy_env

# A URI or database named here wins over .env, for this run only: the
# environment outranks the file in compose's interpolation.
[ -n "${MONGO_URI_ARG}" ] && export MONGODB_URI="${MONGO_URI_ARG}"
[ -n "${MONGO_DB_ARG}" ] && export MONGODB_DB="${MONGO_DB_ARG}"
v1_external_mongo() { [ -n "${MONGODB_URI:-}" ] || [ -n "$(env_value MONGODB_URI)" ]; }
mongo_db_name() { local db="${MONGODB_DB:-$(env_value MONGODB_DB)}"; printf '%s' "${db:-tasksense}"; }

step "Import from the previous version into TaskSense $(env_value TASKSENSE_VERSION)"
if v1_external_mongo; then
  note "source: $(uri_redacted "${MONGODB_URI:-$(env_value MONGODB_URI)}"), database $(mongo_db_name) — read only"
else
  note "source: the previous version's bundled MongoDB on this host (${MONGO_VOLUME}), database $(mongo_db_name) — read only"
fi
note "target: $(if external_database; then uri_redacted "$(env_value DATABASE_URL)"; else echo "the bundled PostgreSQL"; fi), database $(pg_db_name)"
warn "STORAGE_SECRET must be the previous version's value, or credentials it stored will not open here"
confirm "Stop the application for the import and continue?" || { info "cancelled — nothing was changed"; exit 0; }

WAS_RUNNING=0
app_tier_running && WAS_RUNNING=1
finish() {
  local rc=$?
  v1_mongo_stop
  if [ "${WAS_RUNNING}" = "1" ]; then
    step "Starting the application again"
    { compose_up >/dev/null && wait_for_health 180; } || warn "the application did not come back healthy — ./scripts/install.sh"
  fi
  return "${rc}"
}
trap finish EXIT

stop_app_tier
step "Schema"
run_migrations || die "tasksense-migrate up failed — the output above names the cause"
ok "schema $(schema_version)"

v1_import "${ACCEPT}" "${DROP_SEED}"
step "Imported"
note "reports: ${REPORTS}"
