#!/usr/bin/env bash
#
# The upgrade from the previous version (Node.js + MongoDB): upgrade.sh
# --from-v1, import-v1.sh, and the way back, driven through the real scripts
# against a fake docker.
#
#   tests/upgrade-v1.sh
#
# What is under test is the part an operator cannot undo: that a configuration
# of the previous version is told by its data store (both lines are 1.1.x) and
# never treated as this version's unless the upgrade is asked for, that its
# 1.1.6 goes to 1.1.0 although the number is lower while a configuration of
# this version keeps the ordinary path and its refusals, that 1.0 is sent to
# 1.1 first, that the conversion keeps what the import and the rollback need,
# that the previous version is backed up in its own format before anything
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

printf '\nthe upgrade from the previous version\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
CASE=0
V2="$(example_version)"
MONGO_PW="m0ng0pa55w0rd0123456789abcdef"
SECRET="0123456789abcdefghijABCDEFGHIJ0123456789"

# A 1.1.x configuration as the previous version's files left it: the bundled
# MongoDB, the sync worker, its own image name and a setting this version no
# longer reads.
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

fresh() {  # fresh [extra lines…] — a new sandbox holding a configuration of the previous version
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
printf '  a configuration of the previous version is never read as this version'"'"'s\n'

fresh
ORIGINAL="$(cat "${SANDBOX}/compose/.env")"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --yes 2>&1)"; rc=$?
check "upgrade.sh without --from-v1: refused" "1" "${rc}"
contains "saying it is the upgrade from the previous version" "is a TaskSense 1.1.6 configuration of the previous version (Node.js + MongoDB)" "${out}"
contains "and how to ask for it" "./scripts/upgrade.sh ${V2} --from-v1" "${out}"
for s in install.sh backup.sh restore.sh rollback.sh import-v1.sh; do
  case "${s}" in
    install.sh|backup.sh) out="$("${SANDBOX}/scripts/${s}" 2>&1)"; rc=$? ;;
    restore.sh)           out="$("${SANDBOX}/scripts/${s}" "${SANDBOX}/compose/.env" --yes 2>&1)"; rc=$? ;;
    *)                    out="$("${SANDBOX}/scripts/${s}" --yes 2>&1)"; rc=$? ;;
  esac
  check "${s} refuses it too" "1" "${rc}"
  contains "${s} points at the upgrade" "upgrade.sh ${V2} --from-v1" "${out}"
done
check "nothing touched the file" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
check "and nothing touched a container" "0" "$(grep -cE '^(stop|run|compose .* (up|run|exec))' "${FAKE_LOG}" || true)"

fresh
sed -i.bak 's/^TASKSENSE_VERSION=.*/TASKSENSE_VERSION=1.0.9/' "${SANDBOX}/compose/.env" && rm -f "${SANDBOX}/compose/.env.bak"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "1.0 → ${V2}: refused" "1" "${rc}"
contains "first to 1.1.x" "the upgrade from the previous version starts from its 1.1.x" "${out}"
contains "its last release named" "Upgrade it to 1.1.6, its last release" "${out}"
check "and nothing was kept, because nothing was started" "" "$(ls "${SANDBOX}"/backups/env-v1-* 2>/dev/null)"

fresh
out="$("${SANDBOX}/scripts/upgrade.sh" 1.0.9 --from-v1 --yes 2>&1)"; rc=$?
check "--from-v1 to a version below 1.1.0 (only the previous version had one): refused" "1" "${rc}"
contains "saying what it upgrades to" "--from-v1 upgrades to TaskSense 1.1.0 or later (got 1.0.9)" "${out}"
check "and nothing was kept, because nothing was started" "" "$(ls "${SANDBOX}"/backups/env-v1-* 2>/dev/null)"

# Preflight of the converted configuration fails: nothing has changed.
fresh
printf '#!/usr/bin/env bash\necho "  x something the operator must fix"\nexit 1\n' > "${SANDBOX}/scripts/preflight.sh"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "a failing preflight stops it: exit 1" "1" "${rc}"
contains "saying nothing was changed" "nothing was changed" "${out}"
check "the previous version's configuration is as it was" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
check "the draft of the new configuration is gone" "no" "$([ -f "${SANDBOX}/compose/.env.v2-draft" ] && echo yes || echo no)"
check "and the previous version was never stopped" "0" "$(grep -c '^stop' "${FAKE_LOG}" || true)"

# ══ the in-place upgrade ═════════════════════════════════════════════════════
printf '\n  upgrade.sh %s --from-v1\n' "${V2}"

fresh
export FAKE_RUNNING="tasksense-app tasksense-sync" FAKE_PENDING=40 FAKE_SCHEMA_VERSION=0
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "1.1.6 (MongoDB) → ${V2}: upgrades, although the number is lower" "0" "${rc}"
[ "${rc}" = "0" ] || printf '%s\n' "${out}" | tail -n 25 | sed 's/^/        /'
check "the target is lower than the previous version's number" "-1" "$(bash -c '. "$1/scripts/lib.sh"; version_cmp "$2" 1.1.6' _ "${SANDBOX}" "${V2}")"
contains "and is called what it is" "Upgrade 1.1.6 → ${V2}, the previous version (MongoDB) → PostgreSQL" "${out}"
lacks "never a rollback" "that is a rollback" "${out}"

# The conversion.
V1_COPY="$(ls "${SANDBOX}"/backups/env-v1-* 2>/dev/null | head -n1)"
check "the previous version's configuration is kept as it was" "${ORIGINAL}" "$(cat "${V1_COPY}" 2>/dev/null)"
check "readable by its owner only" "600" "$(mode_of "${V1_COPY}")"
check "the configuration is ${V2}'s now" "${V2}" "$(envv TASKSENSE_VERSION)"
check "bundled-mongo became bundled-postgres; the rest kept" "bundled-postgres,jira-sync" "$(envv COMPOSE_PROFILES)"
PGPW="$(envv POSTGRES_PASSWORD)"
check "with a generated PostgreSQL password, hex" "ok" "$(printf '%s' "${PGPW}" | grep -Eq '^[0-9a-f]{48}$' && echo ok || echo "got '${PGPW}'")"
check "the previous version's default image name is dropped" "" "$(envv TASKSENSE_IMAGE)"
check "SWAGGER_ENABLED=false became API_DOCS_ENABLED=false — the reference stays hidden" "false" "$(envv API_DOCS_ENABLED)"
check "and the old name is gone" "no" "$(grep -q '^SWAGGER_ENABLED=' "${SANDBOX}/compose/.env" && echo yes || echo no)"
check "STORAGE_SECRET is the previous version's, unchanged" "${SECRET}" "$(envv STORAGE_SECRET)"
check "MONGO_USER / MONGO_PASSWORD stay, for the import" "tasksense ${MONGO_PW}" "$(envv MONGO_USER) $(envv MONGO_PASSWORD)"
check "the file stays readable by its owner only" "600" "$(mode_of "${SANDBOX}/compose/.env")"
contains "and says where it came from" "Converted from 1.1.6" "$(cat "${SANDBOX}/compose/.env")"
check "the draft became the configuration" "no" "$([ -f "${SANDBOX}/compose/.env.v2-draft" ] && echo yes || echo no)"

# The previous version's backup, in its format.
B="$(newest 'tasksense-pre-v2-*Z.tar.gz')"
check "the previous version is backed up in its format" "./app-data.tar.gz ./env ./manifest.json ./mongodb.archive.gz" \
  "$(tar tzf "${B}" 2>/dev/null | grep -v '^\./$' | sort | tr '\n' ' ' | sed 's/ $//')"
contains "labelled with its version" "\"version\": \"1.1.6\"" "$(tar xzOf "${B}" ./manifest.json 2>/dev/null)"
check "holding its configuration" "${ORIGINAL}" "$(tar xzOf "${B}" ./env 2>/dev/null)"

# The order: nothing writes to MongoDB from the moment it is dumped.
before "the new images are fetched while the previous version still serves" "^image inspect registry.meiksense.com/tasksense/mks-tasksense:${V2}" "^stop -t 45 tasksense-app"
before "its app is stopped before its database is dumped" "^stop -t 45 tasksense-app" "mongodump"
before "and its sync worker" "^stop -t 45 tasksense-sync" "mongodump"
before "the dump comes before the new schema" "mongodump" "run --rm -T migrate$"
before "the pre-build (nothing to do on the new database) comes before the schema" "tasksense-migrate prebuild$" "run --rm -T migrate$"
before "and after the previous version's dump" "mongodump" "tasksense-migrate prebuild$"
contains "with the new image" "prebuild with ${V2}" "$(docker_calls)"
before "the schema before the import" "run --rm -T migrate$" "mongo-import preflight"
before "the import's preflight, then the load" "mongo-import preflight" "mongo-import load"
before "then the reconciliation" "mongo-import load" "mongo-import reconcile"
before "and only then does ${V2} start" "mongo-import reconcile" " up -d$"
contains "the previous version's MongoDB is started for the import only" "--profile v1-mongo --profile v1-import up -d --wait mongo" "$(docker_calls)"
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
contains "naming what this version no longer reads" "RATE_LIMIT_STORE" "${pf}"
check "and is read as this version's, its MONGO_* kept" "new" \
  "$(TASKSENSE_ENV_FILE="${SANDBOX}/compose/.env" bash -c '. "$1/scripts/lib.sh"; env_is_v1 && echo previous || echo new' _ "${SANDBOX}")"

# ── back to the previous version ─────────────────────────────────────────────
: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/rollback.sh" --yes 2>&1)"; rc=$?
check "rollback.sh goes back to the previous version" "0" "${rc}"
check "its configuration is back, exactly" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
contains "this version's containers are removed" "down --remove-orphans" "$(docker_calls)"
check "and no volume with them — the previous version's MongoDB and files are still there" "0" "$(grep -cE 'down .*-v( |$)|volume rm' "${FAKE_LOG}" || true)"
contains "and the operator is told how to start it" "./scripts/install.sh" "${out}"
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
contains "the previous version is dumped through a throwaway tools container" "--entrypoint sh mongo:7 -c" "$(docker_calls)"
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
check "and ${V2} was not started" "0" "$(grep -c ' up -d$' "${FAKE_LOG}" || true)"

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
check "--no-import: an empty ${V2}" "0" "${rc}"
check "with no import at all" "0" "$(grep -c 'mongo-import' "${FAKE_LOG}" || true)"
contains "but the previous version is still backed up first" "mongodump" "$(docker_calls)"

# ══ told by the data store, never by the number ══════════════════════════════
# Both lines number their releases 1.1.x. A configuration of the previous
# version goes to this one with --from-v1 even though its 1.1.6 is the higher
# number; a configuration of this version keeps the ordinary path — and its
# refusals — at any number, whatever MongoDB settings it still carries.
printf '\n  the previous version or this one: the data store decides\n'

# The previous version with its own MongoDB and a DATABASE_URL added ahead of
# the upgrade, under no image name of its own: still the previous version's.
fresh "DATABASE_URL=postgres://ts:Pg5ecret@pg.acme.invalid:5432/tasksense?sslmode=verify-full"
sed -i.bak -e 's/^COMPOSE_PROFILES=.*/COMPOSE_PROFILES=jira-sync/' -e '/^MONGO_USER=/d' -e '/^MONGO_PASSWORD=/d' \
  -e '/^TASKSENSE_IMAGE=/d' "${SANDBOX}/compose/.env" && rm -f "${SANDBOX}/compose/.env.bak"
printf 'MONGODB_URI=mongodb://ts:%s@mongo-0.acme.invalid:27017/?authSource=admin\n' "${MONGO_PW}" >> "${SANDBOX}/compose/.env"
ORIGINAL="$(cat "${SANDBOX}/compose/.env")"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --yes 2>&1)"; rc=$?
check "1.1.6 on its own MongoDB, DATABASE_URL set ahead: the upgrade must be asked for" "1" "${rc}"
contains "as the previous version's" "is a TaskSense 1.1.6 configuration of the previous version (Node.js + MongoDB)" "${out}"
check "and nothing changed" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"
export FAKE_RUNNING="tasksense-app"
out="$("${SANDBOX}/scripts/upgrade.sh" "${V2}" --from-v1 --yes 2>&1)"; rc=$?
check "with --from-v1 it upgrades to ${V2}" "0" "${rc}"
[ "${rc}" = "0" ] || printf '%s\n' "${out}" | tail -n 25 | sed 's/^/        /'
check "and the converted file is this version's, MONGODB_URI kept" "new ${V2}" \
  "$(TASKSENSE_ENV_FILE="${SANDBOX}/compose/.env" bash -c '. "$1/scripts/lib.sh"; env_is_v1 && echo previous || echo new' _ "${SANDBOX}") $(envv TASKSENSE_VERSION)"
contains "kept for the import" "MONGODB_URI=mongodb://ts:" "$(cat "${SANDBOX}/compose/.env")"
: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/rollback.sh" 1.1.6 --yes 2>&1)"; rc=$?
check "rollback.sh 1.1.6 — the recorded previous version, a higher number — goes back to it" "0" "${rc}"
check "its configuration is back, exactly" "${ORIGINAL}" "$(cat "${SANDBOX}/compose/.env")"

# This version's configuration, at 1.1.0 (the example's version): the ordinary
# path, never the upgrade from the previous version.
gofresh() {  # gofresh [fixture overrides…] — a sandbox with this version's configuration
  CASE=$((CASE + 1))
  sandbox "${WORK}/case-${CASE}"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${SANDBOX}/scripts/preflight.sh"
  fixture_env "${SANDBOX}/compose/.env" "$@"
  unset FAKE_RUNNING FAKE_PENDING FAKE_DUMP_FAIL FAKE_IMAGE_RC FAKE_VOLUMES FAKE_IMPORT_RC
}
gofresh
out="$("${SANDBOX}/scripts/upgrade.sh" 1.0.9 --yes 2>&1)"; rc=$?
check "${V2} → 1.0.9, a lower number: refused, as before" "1" "${rc}"
contains "as a rollback" "1.0.9 is older than the installed ${V2} — that is a rollback, not an upgrade" "${out}"
lacks "never as the previous version's" "configuration of the previous version" "${out}"
gofresh "TASKSENSE_VERSION=1.2.0"
out="$("${SANDBOX}/scripts/upgrade.sh" 1.1.6 --yes 2>&1)"; rc=$?
check "1.2.0 → 1.1.6: refused — 1.1.6 is a lower number on this line too" "1" "${rc}"
contains "as a rollback" "1.1.6 is older than the installed 1.2.0 — that is a rollback, not an upgrade" "${out}"
gofresh "MONGO_USER=tasksense" "MONGO_PASSWORD=${MONGO_PW}" "MONGODB_DB=tasksense"
out="$("${SANDBOX}/scripts/upgrade.sh" 1.2.0 --from-v1 --yes 2>&1)"; rc=$?
check "--from-v1 on this version's configuration with MONGO_* still in it: refused" "1" "${rc}"
contains "saying what it is for" "--from-v1 is for a configuration of the previous version (MongoDB)" "${out}"
check "and nothing changed" "${V2}" "$(envv TASKSENSE_VERSION)"
gofresh "MONGO_USER=tasksense" "MONGO_PASSWORD=${MONGO_PW}"
export FAKE_RUNNING="tasksense-app tasksense-sync tasksense-postgres" FAKE_PENDING=2 FAKE_IMAGE_RC=1
out="$("${SANDBOX}/scripts/upgrade.sh" 1.2.0 --yes 2>&1)"; rc=$?
check "${V2} → 1.2.0: the ordinary upgrade" "0" "${rc}"
[ "${rc}" = "0" ] || printf '%s\n' "${out}" | tail -n 25 | sed 's/^/        /'
contains "named as one" "Upgrade ${V2} → 1.2.0" "${out}"
lacks "not the one from the previous version" "the previous version (MongoDB) → PostgreSQL" "${out}"
check "TASKSENSE_VERSION is switched" "1.2.0" "$(envv TASKSENSE_VERSION)"
contains "with the pre-upgrade backup of PostgreSQL" "pg_dump" "$(docker_calls)"
lacks "and no mongodump" "mongodump" "$(docker_calls)"

# ══ import-v1.sh, into a TaskSense that already runs ═════════════════════════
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
before "and TaskSense starts again afterwards" "mongo-import reconcile" " up -d$"
lacks "the source's password is in no command line" "${MONGO_PW}" "$(docker_calls)"
contains "it names the source, without its password" "mongodb://***@mongo-0.acme.invalid:27017" "${out}"
lacks "the first-admin seed is kept unless asked" "--drop-first-admin-seed" "$(docker_calls)"

: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/import-v1.sh" --drop-first-admin-seed --yes 2>&1)"; rc=$?
check "--drop-first-admin-seed imports" "0" "${rc}"
check "and hands the flag to the load only" "1" "$(grep -c -- '--drop-first-admin-seed' "${FAKE_LOG}" || true)"
contains "on its command line" "mongo-import load --pg-url" "$(grep -- '--drop-first-admin-seed' "${FAKE_LOG}" || true)"

finish
