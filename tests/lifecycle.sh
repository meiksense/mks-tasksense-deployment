#!/usr/bin/env bash
#
# install → backup → upgrade → (failure and recovery) → rollback → restore,
# driven through the real scripts against a fake docker.
#
#   tests/lifecycle.sh
#
# What is under test is what the scripts DO, in what order, and what they SAY:
# that a backup is taken with the application stopped, that a failure after the
# migrations restores the data instead of claiming nothing was lost, that a
# restore empties the schema before restoring into it, and that no password
# ever reaches a command line — the fake records every argv, which is exactly
# what `ps` on the host would have shown.
#
# Offline, no daemon, bash 3.2 or newer. Each case runs in a fresh sandbox copy
# of the repository; preflight is replaced there by a stub that passes, because
# its own suite (tests/preflight-checks.sh) covers it and the host running this
# should not decide whether an upgrade test passes. The upgrade from the previous version has its
# own suite, tests/upgrade-v1.sh.

# shellcheck disable=SC2016,SC2012  # the single-quoted snippets run in another shell; backups are listed by our own names

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

printf '\nlifecycle: install, backup, upgrade, rollback, restore\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
CASE=0
PASSWORD="${FIXTURE_PG_PASSWORD}"
SECRET="0123456789abcdefghijABCDEFGHIJ0123456789"
CUR="$(example_version)"
NEXT="$(printf '%s' "${CUR}" | awk -F. '{ printf "%d.%d.0", $1, $2 + 1 }')"
SKIP="$(printf '%s' "${CUR}" | awk -F. '{ printf "%d.%d.0", $1, $2 + 3 }')"
THEIRS="postgres://ts:Sup3rS3cret@db.acme.invalid:5432/tasks_prod?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem"
OWN=("COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD=" "DATABASE_URL=${THEIRS}")

fresh() {  # fresh [fixture overrides…] — a new sandbox with a configured .env
  CASE=$((CASE + 1))
  sandbox "${WORK}/case-${CASE}"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${SANDBOX}/scripts/preflight.sh"
  fixture_env "${SANDBOX}/compose/.env" "$@"
  unset FAKE_RUNNING FAKE_PENDING FAKE_BAD_VERSION FAKE_BAD_STAGE FAKE_DUMP_FAIL FAKE_IMAGE_RC FAKE_SCHEMA FAKE_APP_REPLICAS FAKE_VOLUMES FAKE_PREBUILD
}
envv() { sed -n "s/^$1=//p" "${SANDBOX}/compose/.env" | tail -n1; }
# $1 is a glob on purpose (tasksense-*Z.tar.gz) — quoting it would match nothing.
# shellcheck disable=SC2086
newest() { ls -1t "${SANDBOX}"/backups/$1 2>/dev/null | head -n1; }
manifest() { tar xzOf "$1" ./manifest.json; }
before() {  # before <name> <regex-a> <regex-b> — the first call to a precedes the first to b
  local a b; a="$(call_line "$2")"; b="$(call_line "$3")"
  check "$1" "yes" "$([ "${a}" -gt 0 ] && [ "${b}" -gt 0 ] && [ "${a}" -lt "${b}" ] && echo yes || echo "no (lines ${a} and ${b})")"
}
migrations_run() { grep -c 'run --rm -T migrate$' "${FAKE_LOG}" || true; }

# ══ install ══════════════════════════════════════════════════════════════════
printf '  install\n'

fresh
out="$("${SANDBOX}/scripts/install.sh" 2>&1)"; rc=$?
check "bundled: installs" "0" "${rc}"
contains "bundled: pulls what the profiles use" "compose --env-file ${SANDBOX}/compose/.env pull" "$(docker_calls)"
contains "bundled: brings the stack up with compose up -d" "compose --env-file ${SANDBOX}/compose/.env up -d" "$(docker_calls)"
contains "bundled: says which database" "database: bundled PostgreSQL container (postgres:17-alpine)" "${out}"
lacks "bundled: the password is in no command line" "${PASSWORD}" "$(docker_calls)"

fresh "${OWN[@]}"
export FAKE_RUNNING="tasksense-postgres" FAKE_IMAGE_RC=1
out="$("${SANDBOX}/scripts/install.sh" 2>&1)"; rc=$?
check "external: installs without POSTGRES_PASSWORD" "0" "${rc}"
before "external: a bundled PostgreSQL left running from before is stopped first" "^stop -t 45 tasksense-postgres" " up -d$"
contains "external: the pg_dump image backups need is fetched" "pull postgres:17-alpine" "$(docker_calls)"
lacks "external: the password is in no command line" "Sup3rS3cret" "$(docker_calls)"
lacks "external: nor in what it says" "Sup3rS3cret" "${out}"

fresh
export FAKE_RUNNING="tasksense-worker tasksense-mongo"
"${SANDBOX}/scripts/install.sh" >/dev/null 2>&1
before "a worker whose profile was switched off is stopped" "^stop -t 45 tasksense-worker" " up -d$"
before "and the previous version's MongoDB, which runs only for an import" "^stop -t 45 tasksense-mongo" " up -d$"

fresh "POSTGRES_PASSWORD="
out="$("${SANDBOX}/scripts/install.sh" 2>&1)"; rc=$?
check "bundled without a password: refused" "1" "${rc}"
contains "naming it" "missing required values: POSTGRES_PASSWORD" "${out}"

# ══ backup ═══════════════════════════════════════════════════════════════════
printf '\n  backup\n'

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres"
out="$("${SANDBOX}/scripts/backup.sh" 2>&1)"; rc=$?
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
check "bundled: a backup is written" "0" "${rc}"
check "readable by its owner only" "600" "$(mode_of "${A}")"
check "with a checksum beside it" "ok" "$(cd "$(dirname "${A}")" && { sha256sum -c "$(basename "${A}").sha256" >/dev/null 2>&1 || shasum -a 256 -c "$(basename "${A}").sha256" >/dev/null 2>&1; } && echo ok)"
check "holding the dump, the files, the configuration and a manifest" "./app-data.tar.gz ./env ./manifest.json ./postgres.dump" \
  "$(tar tzf "${A}" | grep -v '^\./$' | sort | tr '\n' ' ' | sed 's/ $//')"
M="$(manifest "${A}")"
contains "manifest: version" "\"version\": \"${CUR}\"" "${M}"
contains "manifest: PostgreSQL" "\"engine\": \"postgresql\"" "${M}"
contains "manifest: the bundled database, by name" "\"dbMode\": \"bundled\"" "${M}"
contains "manifest: which database" "\"database\": \"tasksense\"" "${M}"
contains "manifest: the schema version" "\"schemaVersion\": \"12\"" "${M}"
contains "manifest: taken live — the app was running" "\"consistent\": false" "${M}"
contains "the dump runs inside the postgres container" "exec -T postgres sh -c" "$(docker_calls)"
contains "in pg_dump's custom format" "pg_dump --format=custom" "$(docker_calls)"
contains "the files come from the volume, read-only, with no network" "run --rm --network none --entrypoint tar -v tasksense-app-data:/backup/data:ro postgres:17-alpine" "$(docker_calls)"
contains "the upload staging area is left out" "--exclude=data/tmp" "$(docker_calls)"
lacks "no password in any command line" "${PASSWORD}" "$(docker_calls)"
lacks "nor the storage secret" "${SECRET}" "$(docker_calls)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-worker tasksense-sync tasksense-postgres"
"${SANDBOX}/scripts/backup.sh" --stop-app >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
contains "--stop-app: consistent" "\"consistent\": true" "$(manifest "${A}")"
before "--stop-app: the import worker is stopped before the dump" "^stop -t 45 tasksense-worker" "pg_dump"
before "--stop-app: and the sync worker" "^stop -t 45 tasksense-sync" "pg_dump"
before "--stop-app: and the app" "^stop -t 45 tasksense-app" "pg_dump"
before "--stop-app: and all started again after" "pg_dump" " up -d$"

# The replicas profile: the copies have no fixed name, so stopping
# `tasksense-app` alone would stop nothing and dump beside live writers.
REPLICAS_ENV="COMPOSE_PROFILES=bundled-postgres,replicas"
fresh "${REPLICAS_ENV}" "WORKER_ROLE=api"
export FAKE_RUNNING="tasksense-postgres" FAKE_APP_REPLICAS="c0ffee01 c0ffee02 c0ffee03"
"${SANDBOX}/scripts/backup.sh" >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
contains "replicas: running copies make a live backup say so" "\"consistent\": false" "$(manifest "${A}")"
fresh "${REPLICAS_ENV}" "WORKER_ROLE=api"
export FAKE_RUNNING="tasksense-postgres" FAKE_APP_REPLICAS="c0ffee01 c0ffee02 c0ffee03"
"${SANDBOX}/scripts/backup.sh" --stop-app >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
contains "replicas --stop-app: consistent" "\"consistent\": true" "$(manifest "${A}")"
before "replicas --stop-app: every copy is stopped before the dump" \
  "^compose -f docker-compose.yml -f docker-compose.replicas.yml --env-file .* stop -t 45 app$" "pg_dump"
before "replicas --stop-app: and the stack started again with the override" "pg_dump" \
  "^compose -f docker-compose.yml -f docker-compose.replicas.yml --env-file .* up -d$"

fresh "${OWN[@]}"
out="$("${SANDBOX}/scripts/backup.sh" 2>&1)"; rc=$?
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
check "external: a backup is written" "0" "${rc}"
contains "external: dumped through a throwaway tools container" \
  "run --rm -i -e TS_DATABASE_URL -e TS_DB -v ${SANDBOX}/compose/certs:/certs:ro --entrypoint sh postgres:17-alpine -c" "$(docker_calls)"
lacks "external: the password is in no command line" "Sup3rS3cret" "$(docker_calls)"
contains "external: the URL travelled in the environment instead" "TS_DATABASE_URL=${THEIRS}" "$(cat "${FAKE_LOG}.env" 2>/dev/null)"
M="$(manifest "${A}")"
contains "manifest: external, the database named by the URL" "\"database\": \"tasks_prod\"" "${M}"
contains "manifest: and where it came from" "\"dbSource\": \"postgres://***@db.acme.invalid:5432/tasks_prod\"" "${M}"
lacks "manifest: no password in it" "Sup3rS3cret" "${M}"

fresh
export FAKE_RUNNING="tasksense-postgres" FAKE_DUMP_FAIL=1
out="$("${SANDBOX}/scripts/backup.sh" 2>&1)"; rc=$?
check "a failed dump fails the backup" "1" "${rc}"
check "and leaves no archive that looks like one" "" "$(newest 'tasksense-*.tar.gz')"

fresh
export FAKE_RUNNING="tasksense-postgres"
"${SANDBOX}/scripts/backup.sh" --label pre-upgrade >/dev/null 2>&1
for _ in 1 2 3; do "${SANDBOX}/scripts/backup.sh" --keep 2 >/dev/null 2>&1; sleep 1; done
check "--keep 2 keeps two" "2" "$(ls -1 "${SANDBOX}"/backups/tasksense-[0-9]*Z.tar.gz | wc -l | tr -d ' ')"
check "and their checksums only" "2" "$(ls -1 "${SANDBOX}"/backups/tasksense-[0-9]*Z.tar.gz.sha256 | wc -l | tr -d ' ')"
check "and never touches a different kind" "1" "$(ls -1 "${SANDBOX}"/backups/tasksense-pre-upgrade-*Z.tar.gz | wc -l | tr -d ' ')"

# ══ restore ══════════════════════════════════════════════════════════════════
printf '\n  restore\n'

fresh "COMPOSE_PROFILES=bundled-postgres,jira-sync,import-worker" "WORKER_ROLE=api"
export FAKE_RUNNING="tasksense-postgres"
"${SANDBOX}/scripts/backup.sh" >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
: > "${FAKE_LOG}"
export FAKE_RUNNING="tasksense-app tasksense-worker tasksense-postgres"
out="$("${SANDBOX}/scripts/restore.sh" "${A}" --yes --no-safety-backup 2>&1)"; rc=$?
check "restores" "0" "${rc}"
before "1. the worker stops first" "^stop -t 45 tasksense-worker" "^stop -t 45 tasksense-app"
before "2. then the app, before the database is touched" "^stop -t 45 tasksense-app" "pg_restore"
contains "3. the schema is emptied and the dump restored in one go" \
  'DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public;" && exec pg_restore --no-owner --no-privileges --exit-on-error --single-transaction' "$(docker_calls)"
before "4. the database before the files" "pg_restore" "tar xzpf"
before "5. and only then does anything start" "tar xzpf" " up -d$"
lacks "no password in any command line" "${PASSWORD}" "$(docker_calls)"

fresh
export FAKE_RUNNING="tasksense-postgres"
"${SANDBOX}/scripts/backup.sh" >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
"${SANDBOX}/scripts/restore.sh" "${A}" --yes >/dev/null 2>&1
check "a safety backup of the current state is taken by default" "1" "$(ls -1 "${SANDBOX}"/backups/tasksense-pre-restore-*Z.tar.gz 2>/dev/null | wc -l | tr -d ' ')"

fresh
export FAKE_RUNNING="tasksense-postgres"
"${SANDBOX}/scripts/backup.sh" >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
fixture_env "${SANDBOX}/compose/.env" "STORAGE_SECRET=a-different-secret-that-is-at-least-32-chars"
out="$("${SANDBOX}/scripts/restore.sh" "${A}" --yes --no-safety-backup 2>&1)"
contains "a different STORAGE_SECRET is called out" "STORAGE_SECRET in the archive differs" "${out}"
check "and the archive's configuration kept for reconciling" "1" "$(ls -1 "${SANDBOX}"/backups/env-from-* 2>/dev/null | wc -l | tr -d ' ')"
check "while compose/.env is left alone" "a-different-secret-that-is-at-least-32-chars" "$(envv STORAGE_SECRET)"

printf 'garbage' > "${A}.bad.tar.gz"; cp "${A}.sha256" "${A}.bad.tar.gz.sha256"
out="$("${SANDBOX}/scripts/restore.sh" "${A}.bad.tar.gz" --yes 2>&1)"; rc=$?
check "an archive that fails its checksum is refused before anything happens" "1" "${rc}"

fresh "TASKSENSE_VERSION=${NEXT}"
export FAKE_RUNNING="tasksense-postgres"
"${SANDBOX}/scripts/backup.sh" >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
fixture_env "${SANDBOX}/compose/.env"
out="$("${SANDBOX}/scripts/restore.sh" "${A}" --yes 2>&1)"; rc=$?
check "a backup from a newer version is refused" "1" "${rc}"
contains "with the way forward" "Upgrade first, then restore" "${out}"

# An archive of the previous version (a mongodump) restores into that version
# only — told by its contents, not by its 1.1.6.
mkdir -p "${WORK}/v1-archive"
printf 'dump' > "${WORK}/v1-archive/mongodb.archive.gz"
printf '{\n  "version": "1.1.6",\n  "dbMode": "bundled"\n}\n' > "${WORK}/v1-archive/manifest.json"
tar czf "${SANDBOX}/backups/tasksense-pre-v2-20261201-000000Z.tar.gz" -C "${WORK}/v1-archive" .
: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/restore.sh" "${SANDBOX}/backups/tasksense-pre-v2-20261201-000000Z.tar.gz" --yes 2>&1)"; rc=$?
check "an archive of the previous version is refused" "1" "${rc}"
contains "saying it restores into that version only" "an archive of the previous version (Node.js + MongoDB); it restores into that version only" "${out}"
check "before anything was stopped" "0" "$(grep -c '^stop' "${FAKE_LOG}" || true)"

fresh "${OWN[@]}"
"${SANDBOX}/scripts/backup.sh" >/dev/null 2>&1
A="$(newest 'tasksense-[0-9]*Z.tar.gz')"
: > "${FAKE_LOG}"; rm -f "${FAKE_LOG}.env"
out="$("${SANDBOX}/scripts/restore.sh" "${A}" --yes --no-safety-backup 2>&1)"; rc=$?
check "external: restores into your PostgreSQL" "0" "${rc}"
contains "external: the schema is emptied and restored in one tools container" "DROP SCHEMA IF EXISTS public CASCADE" "$(docker_calls)"
contains "external: by pg_restore" "exec pg_restore" "$(docker_calls)"
lacks "external: the password is in no command line" "Sup3rS3cret" "$(docker_calls)"

# ══ upgrade ══════════════════════════════════════════════════════════════════
printf '\n  upgrade\n'

fresh
out="$("${SANDBOX}/scripts/upgrade.sh" 1.0.9 2>&1)"; rc=$?
check "a lower version is refused" "1" "${rc}"
contains "and pointed at rollback.sh" "that is a rollback, not an upgrade" "${out}"
out="$("${SANDBOX}/scripts/upgrade.sh" "${CUR}" 2>&1)"; rc=$?
check "the same version is refused" "1" "${rc}"
out="$("${SANDBOX}/scripts/upgrade.sh" next 2>&1)"; rc=$?
check "a non-version is refused" "1" "${rc}"
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" --from-v1 2>&1)"; rc=$?
check "--from-v1 on a configuration of this version is refused" "1" "${rc}"
contains "saying what it is for" "--from-v1 is for a configuration of the previous version (MongoDB)" "${out}"
check "and none of them changed anything" "${CUR}" "$(envv TASKSENSE_VERSION)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-sync tasksense-postgres" FAKE_PENDING=2 FAKE_IMAGE_RC=1
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "upgrades" "0" "${rc}"
check "TASKSENSE_VERSION is switched" "${NEXT}" "$(envv TASKSENSE_VERSION)"
before "the new image is fetched while the old version still serves" "^pull registry.meiksense.com/tasksense/mks-tasksense:${NEXT}" "^stop -t 45 tasksense-app"
before "the new indexes are pre-built after the new image is there" "^pull registry.meiksense.com/tasksense/mks-tasksense:${NEXT}" "tasksense-migrate prebuild$"
before "and while the old version still serves" "tasksense-migrate prebuild$" "^stop -t 45 tasksense-app"
contains "by the new version's image" "prebuild with ${NEXT}" "$(docker_calls)"
contains "showing what it builds" "prebuild: done in" "${out}"
before "the app is stopped before the backup" "^stop -t 45 tasksense-app" "pg_dump"
before "the backup is taken before the migrations" "pg_dump" "run --rm -T migrate$"
before "the migrations run before the app starts" "run --rm -T migrate$" " up -d$"
B="$(newest 'tasksense-pre-upgrade-*Z.tar.gz')"
contains "the pre-upgrade backup is exact" "\"consistent\": true" "$(manifest "${B}")"
check "the way back is recorded" "${CUR} backup=${B}" "$(tr '\n' ' ' < "${SANDBOX}/.previous-version" | sed 's/ $//')"
contains "and named" "./scripts/rollback.sh" "${out}"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=2 FAKE_PREBUILD=fail
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "a failed pre-build stops the upgrade" "1" "${rc}"
contains "saying so" "the pre-build of ${NEXT}'s indexes failed" "${out}"
contains "with the database's own words" "No space left on device" "${out}"
contains "and that the old version never stopped" "${CUR} is still serving" "${out}"
contains "and the way past it" "--no-prebuild" "${out}"
check "nothing was stopped" "0" "$(grep -c '^stop' "${FAKE_LOG}" || true)"
check "no backup was taken" "0" "$(grep -c 'pg_dump' "${FAKE_LOG}" || true)"
check "no migration ran" "0" "$(migrations_run)"
check "the version is untouched" "${CUR}" "$(envv TASKSENSE_VERSION)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=2 FAKE_PREBUILD=unsupported
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "a release without the pre-build step upgrades" "0" "${rc}"
contains "saying its migrations build their own indexes" "${NEXT} has no pre-build step" "${out}"
check "its migrations ran" "1" "$(migrations_run)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=2
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" --no-prebuild 2>&1)"; rc=$?
check "--no-prebuild upgrades" "0" "${rc}"
lacks "without the pre-build" "tasksense-migrate prebuild" "$(docker_calls)"
contains "and says where the indexes are built instead" "the migrations build the new indexes while the application is stopped" "${out}"

fresh
out="$(FAKE_PENDING=0 "${SANDBOX}/scripts/upgrade.sh" "${SKIP}" 2>&1)"; rc=$?
check "skipping releases is allowed" "0" "${rc}"
contains "and explained" "every migration in between is applied, in order" "${out}"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=3 FAKE_BAD_VERSION="${NEXT}" FAKE_BAD_STAGE=up
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "a version that fails after its migrations: exit 1" "1" "${rc}"
contains "the data is restored, not left migrated" "with the database restored" "${out}"
contains "and the claim that nothing was lost says why it is true" "the application was stopped before the backup was taken" "${out}"
before "the pre-upgrade backup is what is restored" "run --rm -T migrate$" "pg_restore"
check "the previous version is configured again" "${CUR}" "$(envv TASKSENSE_VERSION)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=1 FAKE_BAD_VERSION="${NEXT}" FAKE_BAD_STAGE=migrate
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "a failed migration: exit 1" "1" "${rc}"
contains "names the failure" "the migrations of ${NEXT} failed" "${out}"
contains "and restores the backup — a half-applied migration changed the schema" "with the database restored" "${out}"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=0 FAKE_BAD_VERSION="${NEXT}" FAKE_BAD_STAGE=up
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "a failure with nothing migrated: exit 1" "1" "${rc}"
contains "says nothing was lost, and why that is true" "no migration ran, so the database is as ${CUR} left it" "${out}"
lacks "and restores nothing it does not need to" "pg_restore" "$(docker_calls)"
check "the previous version is configured again" "${CUR}" "$(envv TASKSENSE_VERSION)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_DUMP_FAIL=1
out="$("${SANDBOX}/scripts/upgrade.sh" "${NEXT}" 2>&1)"; rc=$?
check "a failed backup stops the upgrade" "1" "${rc}"
contains "before anything changed" "the backup failed, so nothing was upgraded" "${out}"
check "the version is untouched" "${CUR}" "$(envv TASKSENSE_VERSION)"
check "and no migration ran" "0" "$(migrations_run)"

# ══ rollback ═════════════════════════════════════════════════════════════════
printf '\n  rollback\n'

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=2
"${SANDBOX}/scripts/upgrade.sh" "${NEXT}" >/dev/null 2>&1
B="$(newest 'tasksense-pre-upgrade-*Z.tar.gz')"
: > "${FAKE_LOG}"
out="$("${SANDBOX}/scripts/rollback.sh" --yes 2>&1)"; rc=$?
check "rolls back" "0" "${rc}"
check "to the recorded version" "${CUR}" "$(envv TASKSENSE_VERSION)"
contains "with the data: the pre-upgrade backup is restored" "Restores    ${B}" "${out}"
contains "after saying what that costs" "everything users changed since" "${out}"
contains "the restore ran" "pg_restore" "$(docker_calls)"
check "a safety copy of the newer state is taken first" "1" "$(ls -1 "${SANDBOX}"/backups/tasksense-pre-restore-*Z.tar.gz 2>/dev/null | wc -l | tr -d ' ')"
check "and the record is consumed" "no" "$([ -f "${SANDBOX}/.previous-version" ] && echo yes || echo no)"

fresh
export FAKE_RUNNING="tasksense-app tasksense-postgres" FAKE_PENDING=2
"${SANDBOX}/scripts/upgrade.sh" "${NEXT}" >/dev/null 2>&1
: > "${FAKE_LOG}"
out="$(FAKE_SCHEMA=ahead "${SANDBOX}/scripts/rollback.sh" --app-only --yes 2>&1)"; rc=$?
check "--app-only rolls the application back" "0" "${rc}"
contains "with an explicit warning" "APPLICATION ONLY: the database stays as ${NEXT} left it" "${out}"
contains "and the schema state reported" "schema as AHEAD of ${CUR}" "${out}"
lacks "and no data restored" "pg_restore" "$(docker_calls)"

fresh "TASKSENSE_VERSION=${NEXT}"
printf '%s\n' "${CUR}" > "${SANDBOX}/.previous-version"
out="$("${SANDBOX}/scripts/rollback.sh" --yes 2>&1)"; rc=$?
check "no recorded backup: refused" "1" "${rc}"
contains "with both ways forward named" "--app-only" "${out}"

fresh
out="$("${SANDBOX}/scripts/rollback.sh" 1.0.9 --app-only --yes 2>&1)"; rc=$?
check "back to a version below 1.1.0 without an upgrade from it recorded: refused" "1" "${rc}"
contains "because only the previous version had one, and it runs on MongoDB, from its own files" "is a release of the previous version: it runs on MongoDB" "${out}"

out="$("${SANDBOX}/scripts/rollback.sh" "${NEXT}" --app-only --yes 2>&1)"; rc=$?
check "a newer version is not a rollback" "1" "${rc}"

finish
