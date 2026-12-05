#!/usr/bin/env bash
#
# Using a PostgreSQL the customer already runs.
#
#   tests/external-db.sh
#
# The previous version once shipped a compose file that set the database address in its
# `environment:` block, which outranks `env_file:`, so a connection string
# written into .env was read, ignored, and silently replaced with the bundled
# container's. Nothing failed; the installation simply used the wrong database.
#
# Here the bundled database is the bundled-postgres profile: remove it from
# COMPOSE_PROFILES, set DATABASE_URL, and the database container is not part of
# the project at all. These check that against `docker compose config` (what
# the daemon would be handed; no daemon needed) and against the scripts' own
# idea of which kind of install this is. The last check needs a real
# PostgreSQL image and runs only where a daemon is.

# shellcheck disable=SC2016  # the single-quoted snippets run in another shell

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

printf '\nan external PostgreSQL\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"; docker rm -f ts-empty-auth >/dev/null 2>&1 || true' EXIT

THEIRS="postgres://tasksense:pw@pg-0.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem"
external() { fixture_env "$1" "COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD=" "DATABASE_URL=$2"; }

# ── 1. compose: theirs is used, and ours is not part of the project ──────────
if compose_cli; then
  cfg() { TASKSENSE_ENV_FILE="$1" docker compose -f "${ROOT}/compose/docker-compose.yml" --env-file "$1" config "${@:2}" 2>/dev/null; }
  url_of() { cfg "$1" | awk '/DATABASE_URL:/ { $1=""; sub(/^ /,""); print; exit }'; }

  fixture_env "${WORK}/bundled.env"
  check "without DATABASE_URL the bundled database is addressed" \
    "postgres://tasksense:${FIXTURE_PG_PASSWORD}@postgres:5432/tasksense?sslmode=disable" "$(url_of "${WORK}/bundled.env")"

  external "${WORK}/theirs.env" "${THEIRS}"
  check "with DATABASE_URL set, theirs is used" "${THEIRS}" "$(url_of "${WORK}/theirs.env")"
  check "and the bundled host is nowhere in it" "0" "$(url_of "${WORK}/theirs.env" | grep -c '@postgres:5432')"
  # Sorted: compose lists the services in no fixed order.
  check "the database container is not in the project" "app migrate sync" \
    "$(cfg "${WORK}/theirs.env" --services | sort | tr '\n' ' ' | sed 's/ $//')"
  cfg "${WORK}/theirs.env" -q
  check "and the project is valid without it — depends_on is required: false" "0" "$?"

  # A server that authenticates by client certificate is a connection string
  # with no password in it — and POSTGRES_PASSWORD left empty must not make
  # compose refuse the project, as a `${POSTGRES_PASSWORD:?}` would.
  CERTAUTH="postgres://tasksense@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem&sslcert=/certs/client.crt&sslkey=/certs/client.key"
  external "${WORK}/certauth.env" "${CERTAUTH}"
  cfg "${WORK}/certauth.env" -q
  check "an external database needs no bundled credentials" "0" "$?"
  check "and a passwordless connection string reaches the application" "${CERTAUTH}" "$(url_of "${WORK}/certauth.env")"
else
  printf '  (the compose CLI is not installed — compose checks skipped)\n'
fi

# ── 2. the scripts know which kind of install it is ──────────────────────────
which_db() {
  TASKSENSE_ENV_FILE="$1" bash -c '. "$1/scripts/lib.sh"
    if bundled_postgres_enabled; then printf bundled; else printf external; fi
    if external_database; then printf " url"; fi
    printf " %s" "$(pg_db_name)"' _ "${ROOT}" 2>&1
}
external "${WORK}/theirs.env" "${THEIRS}"
check "profile off + URL: external, the URL's database" "external url tasksense" "$(which_db "${WORK}/theirs.env")"
fixture_env "${WORK}/bundled.env"
check "the default: bundled" "bundled tasksense" "$(which_db "${WORK}/bundled.env")"

# The credentials for a database somebody else administers are not ours to
# demand — the previous version's install.sh once refused to start without them.
sandbox "${WORK}/sb"
printf '#!/usr/bin/env bash\nexit 0\n' > "${SANDBOX}/scripts/preflight.sh"
external "${SANDBOX}/compose/.env" "${THEIRS}"
out="$("${SANDBOX}/scripts/install.sh" 2>&1)"; rc=$?
check "install.sh accepts an external database without POSTGRES_PASSWORD" "0" "${rc}"
lacks "and starts it without a --no-deps special case" "--no-deps" "$(docker_calls)"
contains "and fetches the pg_dump image backups will need" "postgres:17-alpine" "$(docker_calls)"
fixture_env "${SANDBOX}/compose/.env" "POSTGRES_PASSWORD="
out="$("${SANDBOX}/scripts/install.sh" 2>&1)"
contains "while the bundled database still refuses to start without a password" "missing required values: POSTGRES_PASSWORD" "${out}"
PATH="${PATH//"${WORK}/sb/bin:"/}"

# ── 3. an empty password does not open the bundled database ──────────────────
#
# POSTGRES_PASSWORD has no `:?` guard (see §1). Asserted rather than assumed
# that this is safe: the postgres image refuses to initialise a database with
# no superuser password at all, so the failure is a container that does not
# start rather than an open database. Needs a daemon and postgres:17-alpine.
if docker_usable && { docker image inspect postgres:17-alpine >/dev/null 2>&1 || docker pull -q postgres:17-alpine >/dev/null 2>&1; }; then
  docker rm -f ts-empty-auth >/dev/null 2>&1
  docker run -d --name ts-empty-auth -e POSTGRES_USER=tasksense -e POSTGRES_PASSWORD= -e POSTGRES_DB=tasksense \
    postgres:17-alpine >/dev/null 2>&1
  for _ in $(seq 1 20); do
    [ "$(docker inspect -f '{{.State.Running}}' ts-empty-auth 2>/dev/null)" = "false" ] && break
    sleep 1
  done
  out="$(docker logs ts-empty-auth 2>&1)"
  running="$(docker inspect -f '{{.State.Running}}' ts-empty-auth 2>/dev/null)"
  docker rm -f ts-empty-auth >/dev/null 2>&1
  check "an unconfigured bundled database does not start, rather than start open" "false" "${running}"
  contains "and says why" "superuser password is not specified" "${out}"
else
  printf '  (no container daemon or no postgres:17-alpine — the empty-password check is skipped)\n'
fi

finish
