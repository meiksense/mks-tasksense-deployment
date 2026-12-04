#!/usr/bin/env bash
#
# The upgrade from 1.x: upgrade.sh --from-v1, import-v1.sh, and the way back,
# driven through the real scripts against a fake docker.
#
#   tests/upgrade-v1.sh
#
# What is under test is the part an operator cannot undo: that a 1.x
# configuration is never treated as a 2.0 one unless the upgrade is asked for,
# that 1.0 is sent to 1.1 first, that the conversion keeps what the import and
# the rollback need, that 1.x is backed up in 1.x's own format before anything
# changes, that nothing writes to MongoDB, and that no password reaches a
# command line. The importer itself is the image's, and is faked here.
#
# Offline, no daemon, bash 3.2 or newer. Preflight is stubbed where the host
# running this would otherwise decide the outcome; the converted configuration
# gets the real preflight separately.

# shellcheck disable=SC2016,SC2012  # the single-quoted snippets run in another shell; backups are listed by our own names

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

printf '\nthe upgrade from 1.x\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
CASE=0
V2="$(example_version)"
MONGO_PW="m0ng0pa55w0rd0123456789abcdef"
SECRET="0123456789abcdefghijABCDEFGHIJ0123456789"

# A 1.1.x configuration as 1.x's files left it: the bundled MongoDB, the sync
# worker, 1.x's own image name and a setting 2.0 no longer reads.
v1_env() {  # v1_env <file> [extra KEY=VALUE lines…]
  local out="$1"; shift
  {
    printf 'TASKSENSE_VERSION=1.1.6\n'
    printf 'TASKSENSE_IMAGE=ghcr.io/meiksense/tasksense\n'
    printf 'COMPOSE_PROFILES=bundled-mongo,jira-sync\n'
    printf 'WORKER_ROLE=all\nJIRA_SYNC_RUNNER=external\n'
    printf 'BIND_ADDRESS=127.0.0.1\nHTTP_PORT=39317\n'
    printf 'APP_URL=https://tasksense.acme.invalid\nFIRST_ADMIN_EMAIL=admin@corp.internal\n'
    printf 'STORAGE_SECRET=%s\n' "${SECRET}"
    printf 'MONGO_USER=tasksense\nMONGO_PASSWORD=%s\n' "${MONGO_PW}"
    printf 'RATE_LIMIT_STORE=mongo\nLOG_LEVEL=log\nSESSION_TTL_HOURS=12\nSWAGGER_ENABLED=false\nAGENT_EXECUTOR=off\n'
    for line in "$@"; do printf '%s\n' "${line}"; done
  } > "${out}"
  chmod 600 "${out}"
}

fresh() {  # fresh [extra lines…] — a new sandbox holding a 1.x configuration
  CASE=$((CASE + 1))
  sandbox "${WORK}/case-${CASE}"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${SANDBOX}/scripts/preflight.sh"
  v1_env "${SANDBOX}/compose/.env" "$@"
  unset FAKE_RUNNING FAKE_PENDING FAKE_DUMP_FAIL FAKE_IMAGE_RC FAKE_VOLUMES FAKE_IMPORT_RC
}
envv() { sed -n "s/^$1=//p" "${SANDBOX}/compose/.env" | tail -n1; }
# shellcheck disable=SC2086  # $1 is a glob on purpose
newest() { ls -1t "${SANDBOX}"/backups/$1 2>/dev/null | head -n1; }
before() {  # before <name> <regex-a> <regex-b> — the first call to a precedes the first to b
  local a b; a="$(call_line "$2")"; b="$(call_line "$3")"
  check "$1" "yes" "$([ "${a}" -gt 0 ] && [ "${b}" -gt 0 ] && [ "${a}" -lt "${b}" ] && echo yes || echo "no (lines ${a} and ${b})")"
}

# ══ refusals ═════════════════════════════════════════════════════════════════
printf '  a 1.x configuration is never read as a 2.0 one\n'

fresh
ORIGINAL="$(cat "${SANDBOX}/compose/.env")"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --yes 2>&1)"; rc=$?
check "upgrade.sh without --from-v1: refused" "1" "${rc}"
contains "saying it is the upgrade from 1.x" "is a TaskSense 1.1.6 configuration (MongoDB)" "${out}"
contains "and how to ask for it" "./scripts/upgrade.sh ${V2} --from-v1" "${out}"
for s in install.sh backup.sh restore.sh rollback.sh import-v1.sh; do
  case "${s}" in
    install.sh|backup.sh) out="$("${SANDBOX}/scripts/${s}" 2>&1)"; rc=$? ;;
    restore.sh)           out="$("${SANDBOX}/scripts/${s}" "${SANDBOX}/compose/.env" --yes 2>&1)"; rc=$? ;;
    *)                    out="$("${SANDBOX}/scripts/${s}" --yes 2>&1)"; rc=$? ;;
  esac
  check "${s} refuses it too" "1" "${rc}"
  contains "${s} points at the upgrade" "upgrade.sh 2.0.0 --from-v1" "${out}"
done
check "nothing touched the file" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
check "and nothing touched a container" "0" "$(grep -cE '^(stop|run|compose .* (up|run|exec))' "${FAKE_LOG}" || true)"

fresh
sed -i.bak 's/^TASKSENSE_VERSION=.*/TASKSENSE_VERSION=1.0.9/' "${SANDBOX}/compose/.env" && rm -f "${SANDBOX}/compose/.env.bak"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "1.0 → 2.0: refused" "1" "${rc}"
contains "first to 1.1.x" "the upgrade to 2.0 starts from 1.1.x" "${out}"
check "and nothing was kept, because nothing was started" "" "$(ls "${SANDBOX}"/backups/env-v1-* 2>/dev/null)"

fresh
out="$("${SANDBOX}/scripts/upgrade.sh" 1.2.0 --from-v1 --yes 2>&1)"; rc=$?
check "--from-v1 to a 1.x version: refused" "1" "${rc}"

# Preflight of the converted configuration fails: nothing has changed.
fresh
printf '#!/usr/bin/env bash\necho "  x something the operator must fix"\nexit 1\n' > "${SANDBOX}/scripts/preflight.sh"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "a failing preflight stops it: exit 1" "1" "${rc}"
contains "saying nothing was changed" "nothing was changed" "${out}"
check "1.x's configuration is as it was" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
check "the 2.0 draft is gone" "no" "$([ -f "${SANDBOX}/compose/.env.v2-draft" ] && echo yes || echo no)"
check "and 1.x was never stopped" "0" "$(grep -c '^stop' "${FAKE_LOG}" || true)"

# ══ the in-place upgrade ═════════════════════════════════════════════════════
printf '\n  upgrade.sh %s --from-v1\n' "${V2}"

fresh
export FAKE_RUNNING="tasksense-app tasksense-sync" FAKE_PENDING=40 FAKE_SCHEMA_VERSION=0
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "upgrades" "0" "${rc}"
[ "${rc}" = "0" ] || printf '%s\n' "${out}" | tail -n 25 | sed 's/^/        /'

# The conversion.
V1_COPY="$(ls "${SANDBOX}"/backups/env-v1-* 2>/dev/null | head -n1)"
check "1.x's configuration is kept as it was" "${ORIGINAL}" "$(cat "${V1_COPY}" 2>/dev/null)"
check "readable by its owner only" "600" "$(mode_of "${V1_COPY}")"
check "the configuration is 2.0's now" "${V2}" "$(envv TASKSENSE_VERSION)"
check "bundled-mongo became bundled-postgres; the rest kept" "bundled-postgres,jira-sync" "$(envv COMPOSE_PROFILES)"
PGPW="$(envv POSTGRES_PASSWORD)"
check "with a generated PostgreSQL password, hex" "ok" "$(printf '%s' "${PGPW}" | grep -Eq '^[0-9a-f]{48}$' && echo ok || echo "got '${PGPW}'")"
check "1.x's default image name is dropped" "" "$(envv TASKSENSE_IMAGE)"
check "SWAGGER_ENABLED=false became API_DOCS_ENABLED=false — the reference stays hidden" "false" "$(envv API_DOCS_ENABLED)"
check "and the old name is gone" "no" "$(grep -q '^SWAGGER_ENABLED=' "${SANDBOX}/compose/.env" && echo yes || echo no)"
check "STORAGE_SECRET is 1.x's, unchanged" "${SECRET}" "$(envv STORAGE_SECRET)"
check "MONGO_USER / MONGO_PASSWORD stay, for the import" "tasksense ${MONGO_PW}" "$(envv MONGO_USER) $(envv MONGO_PASSWORD)"
check "the file stays readable by its owner only" "600" "$(mode_of "${SANDBOX}/compose/.env")"
contains "and says where it came from" "Converted from 1.1.6" "$(cat "${SANDBOX}/compose/.env")"
check "the draft became the configuration" "no" "$([ -f "${SANDBOX}/compose/.env.v2-draft" ] && echo yes || echo no)"

# 1.x's backup, in 1.x's format.
B="$(newest 'tasksense-pre-v2-*Z.tar.gz')"
check "1.x is backed up in 1.x's format" "./app-data.tar.gz ./env ./manifest.json ./mongodb.archive.gz" \
  "$(tar tzf "${B}" 2>/dev/null | grep -v '^\./$' | sort | tr '\n' ' ' | sed 's/ $//')"
contains "labelled with 1.x's version" "\"version\": \"1.1.6\"" "$(tar xzOf "${B}" ./manifest.json 2>/dev/null)"
check "holding 1.x's configuration" "${ORIGINAL}" "$(tar xzOf "${B}" ./env 2>/dev/null)"

# The order: nothing writes to MongoDB from the moment it is dumped.
before "the 2.0 images are fetched while 1.x still serves" "^image inspect ghcr.io/meiksense/mks-tasksense:${V2}" "^stop -t 45 tasksense-app"
before "1.x's app is stopped before its database is dumped" "^stop -t 45 tasksense-app" "mongodump"
before "and its sync worker" "^stop -t 45 tasksense-sync" "mongodump"
before "the dump comes before the 2.0 schema" "mongodump" "run --rm -T migrate$"
before "the pre-build (nothing to do on the new database) comes before the schema" "tasksense-migrate prebuild$" "run --rm -T migrate$"
before "and after 1.x's dump" "mongodump" "tasksense-migrate prebuild$"
contains "with the 2.0 image" "prebuild with ${V2}" "$(docker_calls)"
before "the schema before the import" "run --rm -T migrate$" "mongo-import preflight"
before "the import's preflight, then the load" "mongo-import preflight" "mongo-import load"
before "then the reconciliation" "mongo-import load" "mongo-import reconcile"
before "and only then does 2.0 start" "mongo-import reconcile" " up -d$"
contains "1.x's MongoDB is started for the import only" "--profile v1-mongo --profile v1-import up -d --wait mongo" "$(docker_calls)"
contains "and stopped again" "stop -t 60 tasksense-mongo" "$(docker_calls)"
lacks "nothing restores into MongoDB" "mongorestore" "$(docker_calls)"
lacks "nothing drops anything in it" "dropDatabase" "$(docker_calls)"

# Secrets.
lacks "MongoDB's password is in no command line" "${MONGO_PW}" "$(docker_calls)"
lacks "nor PostgreSQL's" "${PGPW}" "$(docker_calls)"
lacks "nor the storage secret" "${SECRET}" "$(docker_calls)"
contains "the import's PostgreSQL password travelled in the environment" "PGPASSWORD=${PGPW}" "$(cat "${FAKE_LOG}.env" 2>/dev/null)"
contains "named on the command line, not valued" "-e PGPASSWORD" "$(docker_calls)"

# What rollback.sh needs.
contains "the way back is recorded" "from-v1=${V1_COPY}" "$(cat "${SANDBOX}/.previous-version" 2>/dev/null)"
contains "and named" "./scripts/rollback.sh" "${out}"
contains "the import's reports are named" "backups/v1-import-" "${out}"

# The converted configuration passes the real preflight (the host's own
# resources aside: they are the machine running this, not the upgrade).
cp "${ROOT}/scripts/preflight.sh" "${WORK}/preflight.sh"
cp "${WORK}/preflight.sh" "${SANDBOX}/scripts/preflight.sh"
pf="$("${SANDBOX}/scripts/preflight.sh" --offline 2>&1)"
check "the converted configuration passes preflight" "" \
  "$(printf '%s\n' "${pf}" | grep '^  x ' | grep -vE 'CPU cores|GB memory|free on /' || true)"
contains "naming what 2.0 no longer reads" "RATE_LIMIT_STORE" "${pf}"

# ── back to 1.x ──────────────────────────────────────────────────────────────
: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/rollback.sh" --yes 2>&1)"; rc=$?
check "rollback.sh goes back to 1.x" "0" "${rc}"
check "1.x's configuration is back, exactly" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
contains "2.0's containers are removed" "down --remove-orphans" "$(docker_calls)"
check "and no volume with them — 1.x's MongoDB and files are still there" "0" "$(grep -cE 'down .*-v( |$)|volume rm' "${FAKE_LOG}" || true)"
contains "and the operator is told how to start 1.x" "./scripts/install.sh" "${out}"
check "the record is consumed" "no" "$([ -f "${SANDBOX}/.previous-version" ] && echo yes || echo no)"

# ══ your own databases ═══════════════════════════════════════════════════════
printf '\n  your own MongoDB, and your own PostgreSQL\n'

THEIR_MONGO="mongodb://ts:${MONGO_PW}@mongo-0.acme.invalid:27017/?replicaSet=rs0&authSource=admin"
THEIR_PG="postgres://ts:Pg5ecret@pg.acme.invalid:5432/tasksense?sslmode=verify-full"
fresh "DATABASE_URL=${THEIR_PG}"
sed -i.bak -e 's/^COMPOSE_PROFILES=.*/COMPOSE_PROFILES=jira-sync/' -e '/^MONGO_USER=/d' -e '/^MONGO_PASSWORD=/d' "${SANDBOX}/compose/.env" && rm -f "${SANDBOX}/compose/.env.bak"
printf 'MONGODB_URI=%s\n' "${THEIR_MONGO}" >> "${SANDBOX}/compose/.env"
export FAKE_RUNNING="tasksense-app"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "upgrades" "0" "${rc}"
[ "${rc}" = "0" ] || printf '%s\n' "${out}" | tail -n 25 | sed 's/^/        /'
check "no bundled database is added" "jira-sync" "$(envv COMPOSE_PROFILES)"
check "and no PostgreSQL password is generated" "" "$(envv POSTGRES_PASSWORD)"
check "your DATABASE_URL is the target" "${THEIR_PG}" "$(envv DATABASE_URL)"
contains "1.x is dumped through a throwaway tools container" "--entrypoint sh mongo:7 -c" "$(docker_calls)"
lacks "your MongoDB is never started or stopped here" "up -d --wait mongo" "$(docker_calls)"
lacks "its password is in no command line" "${MONGO_PW}" "$(docker_calls)"
lacks "nor PostgreSQL's" "Pg5ecret" "$(docker_calls)"
contains "the import loads into your PostgreSQL without its password on the line" "--pg-url postgres://ts@pg.acme.invalid:5432/tasksense?sslmode=verify-full" "$(docker_calls)"

# ── the import's own verdicts stop it ────────────────────────────────────────
fresh
export FAKE_RUNNING="tasksense-app" FAKE_IMPORT_RC="preflight:2"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "a blocking preflight finding stops the upgrade" "1" "${rc}"
contains "naming the report" "preflight.md" "${out}"
contains "and the way back" "./scripts/rollback.sh" "${out}"
check "nothing was loaded" "0" "$(grep -c 'mongo-import load' "${FAKE_LOG}" || true)"
check "and 2.0 was not started" "0" "$(grep -c ' up -d$' "${FAKE_LOG}" || true)"

fresh
export FAKE_RUNNING="tasksense-app" FAKE_IMPORT_RC="preflight:2"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --accept-findings --yes 2>&1)"; rc=$?
check "--accept-findings goes past them" "0" "${rc}"
contains "and says so" "accepted (--accept-findings)" "${out}"

fresh
export FAKE_RUNNING="tasksense-app" FAKE_IMPORT_RC="reconcile:2"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "a reconciliation mismatch stops it" "1" "${rc}"
contains "naming the report" "reconcile.md" "${out}"

fresh
export FAKE_RUNNING="tasksense-app"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --no-import --yes 2>&1)"; rc=$?
check "--no-import: an empty 2.0" "0" "${rc}"
check "with no import at all" "0" "$(grep -c 'mongo-import' "${FAKE_LOG}" || true)"
contains "but 1.x is still backed up first" "mongodump" "$(docker_calls)"

# ══ import-v1.sh, into a 2.0 that already runs ═══════════════════════════════
printf '\n  import-v1.sh\n'

CASE=$((CASE + 1))
sandbox "${WORK}/case-${CASE}"
fixture_env "${SANDBOX}/compose/.env" "MONGODB_URI=${THEIR_MONGO}"
out="$("${SANDBOX}/scripts/import-v1.sh" --bogus 2>&1)"; rc=$?
check "an unknown option is refused" "1" "${rc}"
export FAKE_RUNNING="tasksense-app tasksense-postgres"
out="$("${SANDBOX}/scripts/import-v1.sh" --yes 2>&1)"; rc=$?
check "imports" "0" "${rc}"
before "the app is stopped while rows land" "^stop -t 45 tasksense-app" "mongo-import preflight"
before "the schema is brought to this version first" "run --rm -T migrate$" "mongo-import preflight"
before "and 2.0 starts again afterwards" "mongo-import reconcile" " up -d$"
lacks "the source's password is in no command line" "${MONGO_PW}" "$(docker_calls)"
contains "it names the source, without its password" "mongodb://***@mongo-0.acme.invalid:27017" "${out}"
lacks "the first-admin seed is kept unless asked" "--drop-first-admin-seed" "$(docker_calls)"

: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/import-v1.sh" --drop-first-admin-seed --yes 2>&1)"; rc=$?
check "--drop-first-admin-seed imports" "0" "${rc}"
check "and hands the flag to the load only" "1" "$(grep -c -- '--drop-first-admin-seed' "${FAKE_LOG}" || true)"
contains "on its command line" "mongo-import load --pg-url" "$(grep -- '--drop-first-admin-seed' "${FAKE_LOG}" || true)"

finish
