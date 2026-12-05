#!/usr/bin/env bash
#
# The helpers in scripts/lib.sh (and lib-v1.sh) that every operator script
# leans on, how a configuration of the previous version (Node.js + MongoDB) is
# told apart by its data store, and its refusal.
#
#   tests/lib-helpers.sh
#
# Plain bash with no container: lib.sh is bash 3.2 compatible on purpose, so
# this runs on a Mac as well as in CI, and needs nothing installed.

# shellcheck disable=SC2016  # the single-quoted snippets run in another shell

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

printf '\nlib.sh helpers\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
sandbox "${WORK}"

# Run a snippet with lib.sh sourced, against a given configuration file.
lib() {  # lib <env-file> <snippet>
  TASKSENSE_ENV_FILE="$1" bash -c '. "$1/scripts/lib.sh"; eval "$2"' _ "${SANDBOX}" "$2" 2>&1
}
# The same, with lib-v1.sh too and the (fake) runtime detected.
libv1() {  # libv1 <env-file> <snippet>
  TASKSENSE_ENV_FILE="$1" bash -c '. "$1/scripts/lib.sh"; . "$1/scripts/lib-v1.sh"; detect_runtime; eval "$2"' _ "${SANDBOX}" "$2" 2>&1
}

# ── versions ─────────────────────────────────────────────────────────────────
check "1.2.0 > 1.1.9"              "1"  "$(lib /dev/null 'version_cmp 1.2.0 1.1.9')"
check "1.10.0 > 1.9.0 (numeric)"   "1"  "$(lib /dev/null 'version_cmp 1.10.0 1.9.0')"
check "1.1.0-rc.1 < 1.1.0"         "-1" "$(lib /dev/null 'version_cmp 1.1.0-rc.1 1.1.0')"
check "equal"                      "0"  "$(lib /dev/null 'version_cmp v1.1.0 1.1.0')"
check "the first release on PostgreSQL is 1.1.0" "1.1.0" "$(lib /dev/null 'echo "${MIN_APP_VERSION}"')"
check "the version these files ship with is the example's" "$(example_version)" "$(lib /dev/null 'release_version')"
check "compose 2.19.1 is not >= 2.20.0" "no" "$(lib /dev/null 'version_ge 2.19.1 2.20.0 && echo yes || echo no')"
check "semver_valid refuses latest" "no" "$(lib /dev/null 'semver_valid latest && echo yes || echo no')"

# ── connection strings, handled without the password reaching argv ───────────
check "PostgreSQL: host and port" "pg-0.acme.invalid 6432" \
  "$(lib /dev/null 'printf "%s %s" "$(uri_host "postgres://u:p@pg-0.acme.invalid:6432/x?sslmode=require")" "$(uri_port "postgres://u:p@pg-0.acme.invalid:6432/x?sslmode=require" 5432)"')"
check "PostgreSQL: the default port is 5432" "5432" "$(lib /dev/null 'uri_port "postgres://u:p@pg.acme.invalid/x" 5432')"
check "an IPv6 literal" "::1 5433" \
  "$(lib /dev/null 'printf "%s %s" "$(uri_host "postgres://u:p@[::1]:5433/x")" "$(uri_port "postgres://u:p@[::1]:5433/x" 5432)"')"
check "credentials and query redacted for messages" "postgres://***@pg.acme.invalid:5432/tasksense" \
  "$(lib /dev/null 'uri_redacted "postgres://u:s3cret@pg.acme.invalid:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/ca.pem"')"
check "the import from the previous version: a MongoDB URI without its database" \
  "mongodb://u:p@h/?tls=true&authSource=mydb" \
  "$(lib /dev/null 'mongo_uri_without_db "mongodb://u:p@h/mydb?tls=true"')"
check "and its first host" "mongo-0.acme.invalid 27018" \
  "$(lib /dev/null 'printf "%s %s" "$(uri_host "mongodb://u:p@mongo-0.acme.invalid:27018,m1:27017/x")" "$(uri_port "mongodb://u:p@mongo-0.acme.invalid:27018,m1:27017/x")"')"

# ── reading and writing .env ─────────────────────────────────────────────────
printf 'A=1\nQUOTED="two words"\nCRLF=yes\r\n#OPT=commented\nA=2\n' > "${WORK}/read.env"
check "the last definition wins, as in compose" "2" "$(lib "${WORK}/read.env" 'env_value A')"
check "surrounding quotes are removed" "two words" "$(lib "${WORK}/read.env" 'env_value QUOTED')"
check "a Windows line ending is removed" "yes" "$(lib "${WORK}/read.env" 'env_value CRLF')"
check "a commented line is not a value" "" "$(lib "${WORK}/read.env" 'env_value OPT')"
check "an absent file is nothing configured, not an error" "ok" \
  "$(lib "${WORK}/nope.env" 'set -e; v="$(env_value A)"; echo ok')"

printf 'KEEP=1\nSET=old\n#UNCOMMENT=example\n' > "${WORK}/set.env"
chmod 600 "${WORK}/set.env"
lib /dev/null "env_set '${WORK}/set.env' SET 'p@ss/w&rd\\with=chars'; env_set '${WORK}/set.env' UNCOMMENT here; env_set '${WORK}/set.env' NEW appended" >/dev/null
check "env_set replaces in place, any characters intact" 'p@ss/w&rd\with=chars' "$(lib "${WORK}/set.env" 'env_value SET')"
check "env_set uncomments the documented line" "UNCOMMENT=here" "$(sed -n '3p' "${WORK}/set.env")"
check "env_set appends what is not there" "NEW=appended" "$(tail -n1 "${WORK}/set.env")"
check "env_set keeps the file's mode" "600" "$(mode_of "${WORK}/set.env")"
check "env_set touches nothing else" "KEEP=1" "$(head -n1 "${WORK}/set.env")"

# env_rename: SWAGGER_ENABLED, API_DOCS_ENABLED's name in the previous version.
printf 'KEEP=1\nSWAGGER_ENABLED=false\nAPI_DOCS_ENABLED=\n#SWAGGER_ENABLED=true\n' > "${WORK}/rename.env"
chmod 600 "${WORK}/rename.env"
lib /dev/null "env_rename '${WORK}/rename.env' SWAGGER_ENABLED API_DOCS_ENABLED" >/dev/null
check "env_rename: the old line becomes the new one, in place, value kept" "KEEP=1|API_DOCS_ENABLED=false|#SWAGGER_ENABLED=true" \
  "$(tr '\n' '|' < "${WORK}/rename.env" | sed 's/|$//')"
check "env_rename keeps the file's mode" "600" "$(mode_of "${WORK}/rename.env")"
lib /dev/null "env_rename '${WORK}/rename.env' SWAGGER_ENABLED API_DOCS_ENABLED" >/dev/null
check "env_rename twice changes nothing" "KEEP=1|API_DOCS_ENABLED=false|#SWAGGER_ENABLED=true" \
  "$(tr '\n' '|' < "${WORK}/rename.env" | sed 's/|$//')"
printf 'SWAGGER_ENABLED=true\nAPI_DOCS_ENABLED=false\n' > "${WORK}/rename-both.env"
lib /dev/null "env_rename '${WORK}/rename-both.env' SWAGGER_ENABLED API_DOCS_ENABLED" >/dev/null
check "env_rename: the new name, already set, wins; the ignored old line goes" "API_DOCS_ENABLED=false" "$(cat "${WORK}/rename-both.env")"

# ── placeholders and required values ─────────────────────────────────────────
cp "${ROOT}/compose/.env.example" "${WORK}/example.env"
check "the example's placeholders are found" "APP_URL FIRST_ADMIN_EMAIL STORAGE_SECRET POSTGRES_PASSWORD" \
  "$(lib "${WORK}/example.env" 'placeholder_keys "$ENV_FILE"' | tr '\n' ' ' | sed 's/ $//')"
check "every example placeholder uses the one marker" "4" "$(grep -c '^[A-Z_]*=<CHANGE_ME_[A-Z_]*>$' "${ROOT}/compose/.env.example")"
fixture_env "${WORK}/filled.env"
check "a filled-in file has none" "" "$(lib "${WORK}/filled.env" 'placeholder_keys "$ENV_FILE"')"
check "and nothing unfinished" "" "$(lib "${WORK}/filled.env" 'unfinished_keys "$ENV_FILE"')"
fixture_env "${WORK}/ext-unfinished.env" "COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD="
check "your own PostgreSQL needs DATABASE_URL, not POSTGRES_PASSWORD" "DATABASE_URL" \
  "$(lib "${WORK}/ext-unfinished.env" 'unfinished_keys "$ENV_FILE"')"

# ── topology ─────────────────────────────────────────────────────────────────
check "no configuration yet means the default: bundled" "bundled" \
  "$(lib "${WORK}/none.env" 'bundled_postgres_enabled && echo bundled || echo external')"
check "the profile decides once it is set" "external" \
  "$(lib "${WORK}/ext-unfinished.env" 'bundled_postgres_enabled && echo bundled || echo external')"
printf 'TASKSENSE_VERSION=1.1.0\nDATABASE_URL=postgres://u:p@pg.acme.invalid/tasks\n' > "${WORK}/noprofiles.env"
check "a file without COMPOSE_PROFILES: DATABASE_URL decides" "external" \
  "$(lib "${WORK}/noprofiles.env" 'bundled_postgres_enabled && echo bundled || echo external')"
check "and the database is the URL's" "tasks" "$(lib "${WORK}/noprofiles.env" 'pg_db_name')"
check "the bundled role and database default to tasksense" "tasksense tasksense" "$(lib "${WORK}/filled.env" 'echo "$(pg_user) $(pg_db_name)"')"
fixture_env "${WORK}/worker.env" "COMPOSE_PROFILES=bundled-postgres, import-worker"
check "profiles tolerate a space after the comma" "yes" \
  "$(lib "${WORK}/worker.env" 'import_worker_enabled && echo yes || echo no')"
check "the configured images" "registry.meiksense.com/tasksense/mks-tasksense:$(example_version) postgres:17-alpine mongo:7" \
  "$(lib "${WORK}/filled.env" 'echo "$(app_image) $(postgres_image) $(mongo_image)"')"
check "memory sizes" "6144 1536 2048" "$(lib /dev/null 'echo "$(size_to_mb 6g) $(size_to_mb 1536mb) $(size_to_mb 2G)"')"

# ── the schema version, as `tasksense-migrate version` reports it ────────────
fixture_env "${SANDBOX}/compose/.env"
check "schema_version reads the migrate tool's answer" "12" \
  "$(FAKE_SCHEMA_VERSION=12 lib "${SANDBOX}/compose/.env" 'detect_runtime; schema_version')"
printf '13 true\n' > "${FAKE_LOG}.schema"
check "and says when a migration stopped half-way" "13-dirty" \
  "$(lib "${SANDBOX}/compose/.env" 'detect_runtime; schema_version')"
rm -f "${FAKE_LOG}.schema"

# ── a configuration of the previous version ──────────────────────────────────
# Both lines number their releases 1.1.x: the data store decides, never the
# version (env_is_v1).
printf '\n  the previous version, told by its data store\n'

is_v1() { lib "$1" 'env_is_v1 && echo previous || echo new'; }
v1file() {  # v1file <name> <lines…> — a configuration as the previous version's files left it
  local f="${WORK}/$1"; shift
  printf '%s\n' "$@" > "${f}"; printf '%s' "${f}"
}
check "1.1.6 with the bundled MongoDB (bundled-mongo): previous" "previous" \
  "$(is_v1 "$(v1file b.env TASKSENSE_VERSION=1.1.6 COMPOSE_PROFILES=bundled-mongo,jira-sync MONGO_USER=tasksense MONGO_PASSWORD=abc MONGODB_DB=tasksense)")"
check "1.1.6 with its own MongoDB (MONGODB_URI), no PostgreSQL: previous" "previous" \
  "$(is_v1 "$(v1file e.env TASKSENSE_VERSION=1.1.6 COMPOSE_PROFILES=jira-sync 'MONGODB_URI=mongodb://u:p@mongo.acme.invalid/?authSource=admin' MONGODB_DB=tasksense)")"
check "… and a DATABASE_URL added ahead of the upgrade: still previous" "previous" \
  "$(is_v1 "$(v1file ed.env TASKSENSE_VERSION=1.1.6 COMPOSE_PROFILES=jira-sync 'MONGODB_URI=mongodb://u:p@mongo.acme.invalid/' 'DATABASE_URL=postgres://u:p@pg.acme.invalid/tasksense' SWAGGER_ENABLED=false)")"
check "the previous version's image alone: previous" "previous" \
  "$(is_v1 "$(v1file i.env TASKSENSE_VERSION=1.1.4 TASKSENSE_IMAGE=ghcr.io/yurdtech/tasksense 'DATABASE_URL=postgres://u:p@pg.acme.invalid/tasksense')")"
fixture_env "${WORK}/go.env"
check "this repository's .env.example ($(example_version), bundled-postgres): new" "new" "$(is_v1 "${WORK}/go.env")"
fixture_env "${WORK}/go116.env" "TASKSENSE_VERSION=1.1.6"
check "the same at 1.1.6 — the number does not decide: new" "new" "$(is_v1 "${WORK}/go116.env")"
fixture_env "${WORK}/go-import.env" "COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD=" \
  "DATABASE_URL=postgres://u:p@pg.acme.invalid/tasksense" "MONGODB_URI=mongodb://u:p@mongo.acme.invalid/"
check "your own PostgreSQL plus MONGODB_URI for import-v1.sh: new" "new" "$(is_v1 "${WORK}/go-import.env")"
conv="$(v1file conv.env TASKSENSE_VERSION=1.1.0 COMPOSE_PROFILES=jira-sync 'MONGODB_URI=mongodb://u:p@mongo.acme.invalid/' 'DATABASE_URL=postgres://u:p@pg.acme.invalid/tasksense' '' '# ── Converted from 1.1.6 on 20261205-120000Z (scripts/upgrade.sh --from-v1) ──')"
check "a configuration upgrade.sh --from-v1 converted (MONGO_* kept): new" "new" "$(is_v1 "${conv}")"
check "no configuration at all: not the previous version's" "new" "$(is_v1 "${WORK}/none.env")"

printf '\n  a configuration of the previous version is refused\n'

printf 'TASKSENSE_VERSION=1.1.6\nCOMPOSE_PROFILES=bundled-mongo,jira-sync\nMONGO_USER=tasksense\nMONGO_PASSWORD=abc\n' > "${SANDBOX}/compose/.env"
chmod 600 "${SANDBOX}/compose/.env"
before="$(cat "${SANDBOX}/compose/.env")"
out="$(lib "${SANDBOX}/compose/.env" 'migrate_legacy_env; echo carried-on')"
check "is recognised" "yes" "$(lib "${SANDBOX}/compose/.env" 'env_is_v1 && echo yes || echo no')"
contains "is refused, naming the version" "is a TaskSense 1.1.6 configuration" "${out}"
contains "as the previous version's" "configuration of the previous version (Node.js + MongoDB)" "${out}"
contains "with the command that upgrades it" "./scripts/upgrade.sh $(example_version) --from-v1" "${out}"
lacks "and nothing carries on past it" "carried-on" "${out}"
check "the file is not touched" "${before}" "$(cat "${SANDBOX}/compose/.env")"
check "upgrade.sh's own way through (ALLOW_V1_ENV=1)" "carried-on" \
  "$(ALLOW_V1_ENV=1 lib "${SANDBOX}/compose/.env" 'migrate_legacy_env; echo carried-on')"
fixture_env "${SANDBOX}/compose/.env"
before="$(cat "${SANDBOX}/compose/.env")"
check "a configuration of TaskSense $(example_version) passes" "carried-on" "$(lib "${SANDBOX}/compose/.env" 'migrate_legacy_env; echo carried-on')"
check "and is never touched" "${before}" "$(cat "${SANDBOX}/compose/.env")"

# ── PostgreSQL credentials: environment, never argv ──────────────────────────
# What runs inside the postgres tools container, run here by sh: the URL goes
# from the environment into PGUSER / PGPASSWORD, percent-decoded, and a URL
# without credentials.
out="$(TS_DATABASE_URL='postgres://ts:p%40ss%2Fw%3Ard@pg.acme.invalid:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/ca.pem' \
  sh -c "$(lib /dev/null 'printf "%s" "$PG_ENV_FROM_URL"')"'
printf "user=%s\npass=%s\nurl=%s\n" "$PGUSER" "$PGPASSWORD" "$PG_URL"' 2>&1)"
contains "PGUSER from the URL" "user=ts" "${out}"
contains "PGPASSWORD percent-decoded" "pass=p@ss/w:rd" "${out}"
contains "and a URL with no credentials, its TLS options kept" \
  "url=postgres://pg.acme.invalid:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/ca.pem" "${out}"

# The import's target, from the bundled settings or your URL — the password
# split off for PGPASSWORD.
fixture_env "${WORK}/import.env"
check "the import reaches the bundled PostgreSQL by its service name" \
  "postgres://tasksense@postgres:5432/tasksense?sslmode=disable ${FIXTURE_PG_PASSWORD}" \
  "$(libv1 "${WORK}/import.env" 'v1_target_url; printf "%s %s" "$PG_IMPORT_URL" "$PG_IMPORT_PASSWORD"')"
fixture_env "${WORK}/import-own.env" "COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD=" \
  "DATABASE_URL=postgres://ts:p%40ss@pg.acme.invalid:5432/tasks?sslmode=require"
check "or your own, with an encoded password decoded" \
  "postgres://ts@pg.acme.invalid:5432/tasks?sslmode=require p@ss" \
  "$(libv1 "${WORK}/import-own.env" 'v1_target_url; printf "%s %s" "$PG_IMPORT_URL" "$PG_IMPORT_PASSWORD"')"

# ── the in-container credential file (the previous version's backup) ─────────
out="$(TS_MONGO_URI="mongodb://u:it's%2Fpw@h/" sh -c "$(lib /dev/null 'printf "%s" "$MONGO_CFG_FROM_URI"')"'
cat "$CFG"; ls -l "$CFG" | cut -c1-10' 2>&1)"
contains "the URI lands in a tools config, quotes doubled" "uri: 'mongodb://u:it''s%2Fpw@h/'" "${out}"
contains "readable by its owner only" "-rw-------" "${out}"

finish
