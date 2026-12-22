#!/usr/bin/env bash
#
# The helpers in scripts/lib.sh that every operator script leans on.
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

# ── versions ─────────────────────────────────────────────────────────────────
check "1.2.0 > 1.1.9"              "1"  "$(lib /dev/null 'version_cmp 1.2.0 1.1.9')"
check "1.10.0 > 1.9.0 (numeric)"   "1"  "$(lib /dev/null 'version_cmp 1.10.0 1.9.0')"
check "1.1.0-rc.1 < 1.1.0"         "-1" "$(lib /dev/null 'version_cmp 1.1.0-rc.1 1.1.0')"
check "equal"                      "0"  "$(lib /dev/null 'version_cmp v1.1.0 1.1.0')"
check "the oldest release these files run is 1.1.0" "1.1.0" "$(lib /dev/null 'echo "${MIN_APP_VERSION}"')"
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
check "several hosts: the first one" "pg-0.acme.invalid 5433" \
  "$(lib /dev/null 'printf "%s %s" "$(uri_host "postgres://u:p@pg-0.acme.invalid:5433,pg-1.acme.invalid:5432/x")" "$(uri_port "postgres://u:p@pg-0.acme.invalid:5433,pg-1.acme.invalid:5432/x")"')"
check "with no default named, the port is 5432" "5432" "$(lib /dev/null 'uri_port "postgres://u:p@pg.acme.invalid/x"')"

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
check "the configured images" "registry.meiksense.com/tasksense/mks-tasksense:$(example_version) postgres:17-alpine" \
  "$(lib "${WORK}/filled.env" 'echo "$(app_image) $(postgres_image)"')"
check "memory sizes" "6144 1536 2048" "$(lib /dev/null 'echo "$(size_to_mb 6g) $(size_to_mb 1536mb) $(size_to_mb 2G)"')"

# ── the schema version, as `tasksense-migrate version` reports it ────────────
fixture_env "${SANDBOX}/compose/.env"
check "schema_version reads the migrate tool's answer" "12" \
  "$(FAKE_SCHEMA_VERSION=12 lib "${SANDBOX}/compose/.env" 'detect_runtime; schema_version')"
printf '13 true\n' > "${FAKE_LOG}.schema"
check "and says when a migration stopped half-way" "13-dirty" \
  "$(lib "${SANDBOX}/compose/.env" 'detect_runtime; schema_version')"
rm -f "${FAKE_LOG}.schema"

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

finish
