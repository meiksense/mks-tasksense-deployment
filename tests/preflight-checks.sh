#!/usr/bin/env bash
#
# Does preflight block what must be blocked, warn about what is merely unwise,
# and pass a good configuration?
#
#   tests/preflight-checks.sh
#
# Against a sandbox copy of the repository with a fake docker (whose `compose
# config` is the real one when the CLI is installed — it needs no daemon), so
# it is offline and safe to run anywhere. Lines are matched on preflight's
# ASCII marks: "x" blocks, "!" warns.

# shellcheck disable=SC2016  # the single-quoted snippets run in another shell

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

printf '\npreflight\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
sandbox "${WORK}"
ENV="${SANDBOX}/compose/.env"

RC=0
OUT=""
run_preflight() { OUT="$("${SANDBOX}/scripts/preflight.sh" --offline "$@" 2>&1)"; RC=$?; }

# Blocking lines outside the host's own resources, which depend on the machine
# running the test rather than on anything under test.
blockers() { printf '%s\n' "${OUT}" | grep '^  x ' | grep -vE 'CPU cores|GB memory|free on /' || true; }

blocks() {  # blocks <name> <expected text> [fixture overrides…]
  local name="$1" text="$2"; shift 2
  fixture_env "${ENV}" "$@"
  run_preflight
  check "${name}: exit 1" "1" "${RC}"
  contains "${name}: says why" "x ${text}" "${OUT}"
}

warns() {  # warns <name> <expected text> [fixture overrides…]
  local name="$1" text="$2"; shift 2
  fixture_env "${ENV}" "$@"
  run_preflight
  contains "${name}" "! ${text}" "${OUT}"
  check "${name}: and that alone blocks nothing" "" "$(blockers)"
}

passes() {  # passes <name> [fixture overrides…]
  local name="$1"; shift
  fixture_env "${ENV}" "$@"
  run_preflight
  check "${name}" "" "$(blockers)"
}

# Read as the previous version's (its data store), so refused before any check
# with the command that upgrades it.
refused_as_v1() {  # refused_as_v1 <name> [fixture overrides…]
  local name="$1"; shift
  fixture_env "${ENV}" "$@"
  run_preflight
  check "${name}: exit 1" "1" "${RC}"
  contains "${name}: as the previous version's configuration" "configuration of the previous version (Node.js + MongoDB)" "${OUT}"
  contains "${name}: with the way forward" "./scripts/upgrade.sh $(example_version) --from-v1" "${OUT}"
}

OWN=("COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD=")

# ── a good configuration passes ──────────────────────────────────────────────
fixture_env "${ENV}"
run_preflight
check "the example, filled in, has no blocking problem" "" "$(blockers)"
contains "it checks the compose file with this configuration" "docker-compose.yml is valid" "${OUT}"
contains "and names the bundled database" "+ bundled PostgreSQL (postgres:17-alpine), database tasksense, role tasksense" "${OUT}"
contains "and the image" "+ application: registry.meiksense.com/tasksense/mks-tasksense:$(example_version)" "${OUT}"
contains "and the connection budget" "connection budget" "${OUT}"
lacks "and has nothing to say about the API reference" "! the API reference" "${OUT}"
lacks "or sessions" "! SESSION_TTL_HOURS" "${OUT}"
lacks "nor about Redis, which TaskSense does not need" "Redis" "${OUT}"

passes "the import worker with WORKER_ROLE=api passes" "COMPOSE_PROFILES=bundled-postgres,jira-sync,import-worker" "WORKER_ROLE=api"

mkdir -p "${SANDBOX}/compose/certs"
printf -- '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n' > "${SANDBOX}/compose/certs/corp-ca.pem"
fixture_env "${ENV}" "${OWN[@]}" \
  "DATABASE_URL=postgres://ts:pw@pg-0.acme.invalid:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem"
run_preflight
check "your own PostgreSQL with TLS and your CA passes" "" "$(blockers)"
contains "it is named, without its password" "+ your own PostgreSQL: postgres://***@pg-0.acme.invalid:5432/tasksense" "${OUT}"
contains "the CA file is found" "+ sslrootcert /certs/corp-ca.pem is in compose/certs/" "${OUT}"
contains "TLS is verified" "+ sslmode=verify-full" "${OUT}"
contains "the CA is trusted by every container" "+ 1 certificate file(s) in compose/certs" "${OUT}"
contains "and the budget is the DBA's to allow" "your PostgreSQL's max_connections must allow" "${OUT}"
lacks "and the password never appears in what it prints" ":pw@" "${OUT}"

# ── the configuration file ───────────────────────────────────────────────────
blocks "a placeholder left in" "these still hold a <CHANGE_ME_…> placeholder: STORAGE_SECRET" \
  "STORAGE_SECRET=<CHANGE_ME_STORAGE_SECRET>"
fixture_env "${ENV}"; printf 'POSTGRES_USER=other\n' >> "${ENV}"
run_preflight
contains "a key defined twice" "x POSTGRES_USER is defined more than once" "${OUT}"
fixture_env "${ENV}"; sed 's/$/\r/' "${ENV}" > "${ENV}.crlf" && mv "${ENV}.crlf" "${ENV}"
run_preflight
contains "Windows line endings" "x the file has Windows (CRLF) line endings" "${OUT}"
blocks "a short STORAGE_SECRET" "STORAGE_SECRET is 10 characters" "STORAGE_SECRET=0123456789"
passes "LOG_LEVEL=info is a level of this version" "LOG_LEVEL=info"
passes "and the previous version's log is still accepted" "LOG_LEVEL=log"
blocks "a level the application does not know" "LOG_LEVEL=loud is not accepted" "LOG_LEVEL=loud"
# The application reads an empty value as unset: the default applies, nothing refuses it.
passes "an enum set to nothing takes the default" "LOG_FORMAT="
passes "a number set to nothing takes the default" "SMTP_PORT="
passes "an optional URL set to nothing is unset" "OIDC_ISSUER="
blocks "a number that is not one" "SMTP_PORT=twenty-five must be a positive whole number" "SMTP_PORT=twenty-five"
blocks "an optional URL that is not one" "OIDC_ISSUER=sso.acme.invalid must be a full URL" "OIDC_ISSUER=sso.acme.invalid"
blocks "a duration the application cannot read" "DB_STATEMENT_TIMEOUT=30 seconds is not a duration" "DB_STATEMENT_TIMEOUT=30 seconds"
passes "a Go duration, or milliseconds" "DB_STATEMENT_TIMEOUT=1m30s" "DB_CONNECT_TIMEOUT=15000"
blocks "a pool whose minimum exceeds its maximum" "DB_MIN_CONNS=30 is more than DB_MAX_CONNS=20" "DB_MIN_CONNS=30"
blocks "a switch that is neither true nor false" "API_DOCS_ENABLED=nope must be true or false" "API_DOCS_ENABLED=nope"
blocks "the switch's old name, read alone, is checked too" "SWAGGER_ENABLED=nope must be true or false" "-API_DOCS_ENABLED" "SWAGGER_ENABLED=nope"
blocks "latest instead of a version" "TASKSENSE_VERSION=latest" "TASKSENSE_VERSION=latest"
fixture_env "${ENV}"
run_preflight --target-version 1.2.0
contains "a target version is checked instead of the configured one" "+ TaskSense 1.2.0 (target; $(example_version) configured now)" "${OUT}"
run_preflight --target-version 1.0.9
contains "a version below 1.1.0 — only the previous version had one — is not these files' business" "x TaskSense 1.0.9 is older than these deployment files support (1.1.0+, PostgreSQL)" "${OUT}"
run_preflight --target-version 1.1.6
contains "1.1.6 is a release of this line too: the number alone refuses nothing" "+ TaskSense 1.1.6 (target; $(example_version) configured now)" "${OUT}"
run_preflight --target-version 1.1.0-rc.1
contains "a pre-release of 1.1.0 is 1.1.0" "+ TaskSense 1.1.0-rc.1 (target;" "${OUT}"
blocks "a configured version below 1.1.0" "TaskSense 1.0.9 is older than these deployment files support" "TASKSENSE_VERSION=1.0.9"

# Settings the previous version had and this one does not read are named, and
# never block.
fixture_env "${ENV}" "RATE_LIMIT_STORE=redis" "NODE_OPTIONS=--max-old-space-size=4096" "JIRA_BACKUP_MAX_GB=40"
run_preflight
check "the previous version's settings block nothing" "" "$(blockers)"
contains "they are named as safe to delete" "not read by this version and safe to delete: NODE_OPTIONS RATE_LIMIT_STORE JIRA_BACKUP_MAX_GB" "${OUT}"

# ── a configuration of the previous version is refused, with the way forward ─
printf 'TASKSENSE_VERSION=1.1.6\nCOMPOSE_PROFILES=bundled-mongo,jira-sync\nMONGO_USER=tasksense\nMONGO_PASSWORD=0123456789abcdef\nSTORAGE_SECRET=0123456789abcdefghijABCDEFGHIJ0123456789\n' > "${ENV}"
chmod 600 "${ENV}"
before="$(cat "${ENV}")"
run_preflight
check "the previous version's configuration: exit 1" "1" "${RC}"
contains "says what it is" "is a TaskSense 1.1.6 configuration of the previous version (Node.js + MongoDB)" "${OUT}"
contains "and how to upgrade it" "./scripts/upgrade.sh $(example_version) --from-v1" "${OUT}"
check "and changes nothing" "${before}" "$(cat "${ENV}")"

# ── security posture ─────────────────────────────────────────────────────────
blocks "AGENT_EXECUTOR=on" "AGENT_EXECUTOR=on — no execution sandbox ships on-premise" "AGENT_EXECUTOR=on"
blocks "AGENT_EXECUTOR=auto" "AGENT_EXECUTOR=auto" "AGENT_EXECUTOR=auto"
blocks "AGENT_EXECUTOR=unsafe-host" "AGENT_EXECUTOR=unsafe-host would run model-authored commands" "AGENT_EXECUTOR=unsafe-host"
blocks "demo sign-in" "AUTH_DEMO_LOGIN is on" "AUTH_DEMO_LOGIN=true"
blocks "a cloud mail API" "RESEND_API_KEY is set" "RESEND_API_KEY=re_0123456789"
warns "sessions that never expire" "SESSION_TTL_HOURS=0 — sessions never expire" "SESSION_TTL_HOURS=0"
warns "the 30-day default" "SESSION_TTL_HOURS is unset" "-SESSION_TTL_HOURS"
warns "the API reference left to the application's default (on)" "the API reference is ON at /api-docs" "-API_DOCS_ENABLED"
# SWAGGER_ENABLED, API_DOCS_ENABLED's name in the previous version: still read while the new
# name is unset, with advice to rename it; beside the new name, ignored and said so.
fixture_env "${ENV}" "-API_DOCS_ENABLED" "SWAGGER_ENABLED=false"
run_preflight
check "the old name alone blocks nothing" "" "$(blockers)"
contains "and keeps the reference off" "SWAGGER_ENABLED=false — the API reference (/api-docs) is not served" "${OUT}"
contains "with advice to rename it" "! SWAGGER_ENABLED is the old name of API_DOCS_ENABLED, still read while API_DOCS_ENABLED is unset" "${OUT}"
warns "the old name saying true" "the API reference is ON at /api-docs" "-API_DOCS_ENABLED" "SWAGGER_ENABLED=true"
fixture_env "${ENV}" "SWAGGER_ENABLED=nope"
run_preflight
check "beside the new name the old one is not read, so not checked" "" "$(blockers)"
contains "it is said to be ignored" "! SWAGGER_ENABLED is the old name of API_DOCS_ENABLED and is ignored while API_DOCS_ENABLED is set" "${OUT}"
contains "and the new name decides" "API_DOCS_ENABLED=false — the API reference (/api-docs) is not served" "${OUT}"
warns "metrics without a token" "METRICS_ENABLED is on but METRICS_TOKEN is empty" "METRICS_ENABLED=true"
warns "a non-loopback bind address" "BIND_ADDRESS=0.0.0.0" "BIND_ADDRESS=0.0.0.0"

# ── database ─────────────────────────────────────────────────────────────────
blocks "bundled-postgres and DATABASE_URL both" "DATABASE_URL is set AND bundled-postgres is in COMPOSE_PROFILES" \
  "DATABASE_URL=postgres://ts:pw@pg.acme.invalid/tasksense"
blocks "neither" "no database: bundled-postgres is not in COMPOSE_PROFILES and DATABASE_URL is not set" "${OWN[@]}"
blocks "a profile typo" "COMPOSE_PROFILES names 'bundled_postgres'" "COMPOSE_PROFILES=bundled_postgres"
refused_as_v1 "bundled-mongo, the previous version's database profile" "COMPOSE_PROFILES=bundled-mongo,jira-sync"
blocks "an upgrade-only profile" "COMPOSE_PROFILES names v1-mongo" "COMPOSE_PROFILES=bundled-postgres,jira-sync,v1-mongo"
blocks "a bundled password that breaks the URL" "POSTGRES_PASSWORD contains characters a connection string would have to encode" \
  "POSTGRES_PASSWORD=ab/cd+ef=="
blocks "the bundled database without a password" "POSTGRES_PASSWORD is empty" "POSTGRES_PASSWORD="
blocks "another PostgreSQL major" "POSTGRES_VERSION=16-alpine is PostgreSQL 16" "POSTGRES_VERSION=16-alpine"
blocks "a moving tag" "the PostgreSQL image tag is 'latest'" "POSTGRES_VERSION=latest"
passes "a full 17.x tag" "POSTGRES_VERSION=17.6-alpine"
blocks "a URL that is not PostgreSQL's" "DATABASE_URL must start with postgres:// or postgresql://" \
  "${OWN[@]}" "DATABASE_URL=mysql://ts:pw@db.acme.invalid/tasksense"
blocks "an unencoded @ in the password" "DATABASE_URL has more than one @ before the host" \
  "${OWN[@]}" "DATABASE_URL=postgres://ts:p@ss@db.acme.invalid/tasksense?sslmode=verify-full"
blocks "a CA named in the URL but missing" "DATABASE_URL names sslrootcert=/certs/missing.pem, but compose/certs/missing.pem does not exist" \
  "${OWN[@]}" "DATABASE_URL=postgres://u:p@db.acme.invalid/tasksense?sslmode=verify-full&sslrootcert=/certs/missing.pem"
blocks "a CA outside /certs" "sslrootcert=/etc/ssl/ca.pem is not under /certs" \
  "${OWN[@]}" "DATABASE_URL=postgres://u:p@db.acme.invalid/tasksense?sslmode=verify-full&sslrootcert=/etc/ssl/ca.pem"
blocks "localhost from inside a container" "DATABASE_URL points at localhost" \
  "${OWN[@]}" "DATABASE_URL=postgres://u:p@localhost:5432/tasksense"
warns "no TLS to a database across the network" "DATABASE_URL does not require TLS (sslmode=unset)" \
  "${OWN[@]}" "DATABASE_URL=postgres://u:p@db.acme.invalid/tasksense"
fixture_env "${ENV}" "${OWN[@]}" "DATABASE_URL=postgres://u:p@db.acme.invalid:6432/tasksense?sslmode=verify-full"
run_preflight
contains "PgBouncer's port: session mode is named" "PgBouncer's — it must pool in SESSION mode" "${OUT}"
fixture_env "${ENV}" "MONGO_PASSWORD=0123456789abcdef"
run_preflight
contains "the import settings are explained, not refused" "MONGO_* / MONGODB_* are read only by the import from the previous version" "${OUT}"
check "and block nothing" "" "$(blockers)"

# The bundled database already running: its credentials are tried, the
# password handed over in the environment.
fixture_env "${ENV}"
: > "${FAKE_LOG}"; rm -f "${FAKE_LOG}.env"
FAKE_RUNNING="tasksense-postgres" run_preflight
contains "a running bundled PostgreSQL is asked whether it accepts the password" \
  "+ the running bundled PostgreSQL accepts POSTGRES_USER / POSTGRES_PASSWORD" "${OUT}"
lacks "the password is on no command line" "${FIXTURE_PG_PASSWORD}" "$(docker_calls)"
contains "it travelled in the environment" "PGPASSWORD=${FIXTURE_PG_PASSWORD}" "$(cat "${FAKE_LOG}.env" 2>/dev/null)"
FAKE_RUNNING="tasksense-postgres" FAKE_PG_AUTH_RC=2 run_preflight
check "one that refuses it: exit 1" "1" "${RC}"
contains "and why: the volume kept the first password" "x the existing bundled PostgreSQL does NOT accept POSTGRES_USER / POSTGRES_PASSWORD" "${OUT}"

# ── workers ──────────────────────────────────────────────────────────────────
blocks "the import worker beside an API that also imports" "the import-worker profile is on but WORKER_ROLE=all" \
  "COMPOSE_PROFILES=bundled-postgres,jira-sync,import-worker"
blocks "WORKER_ROLE=api with nothing to import" "WORKER_ROLE=api but neither import-worker nor replicas" "WORKER_ROLE=api"
blocks "WORKER_ROLE=worker for the API" "WORKER_ROLE=worker is not accepted" "WORKER_ROLE=worker"
blocks "the sync worker with the API running the sync too" "the jira-sync profile is on but JIRA_SYNC_RUNNER=inline" "JIRA_SYNC_RUNNER=inline"
blocks "an external runner and no sync worker" "JIRA_SYNC_RUNNER=external but the jira-sync profile is off" \
  "COMPOSE_PROFILES=bundled-postgres" "JIRA_SYNC_RUNNER=external"
blocks "GOMEMLIMIT at the container's limit" "APP_HEAP_MB=2048 is not below APP_MEMORY_LIMIT (2048 MB)" "APP_HEAP_MB=2048"
warns "GOMEMLIMIT close to it" "APP_HEAP_MB=1900 is over 90% of the API (and the migrate step)'s 2048 MB limit" "APP_HEAP_MB=1900"

# ── several API processes (the replicas profile) — no Redis ──────────────────
REPL="COMPOSE_PROFILES=bundled-postgres,jira-sync,replicas"
fixture_env "${ENV}" "${REPL}" "WORKER_ROLE=api" "APP_REPLICAS=4"
run_preflight
check "replicas without Redis and without the import worker passes" "" "$(blockers)"
contains "it says how many, and behind what" "+ 4 API process(es) behind tasksense-lb" "${OUT}"
contains "and checks both compose files together" "docker-compose.yml with docker-compose.replicas.yml is valid" "${OUT}"
contains "and counts every copy into the connection budget" "4 API process(es) x (DB_MAX_CONNS 20 + 7) + 1 worker(s) x (DB_MAX_CONNS 20 + 1)" "${OUT}"
blocks "replicas with WORKER_ROLE=all" "the replicas profile is on but WORKER_ROLE=all" "${REPL}"
blocks "more than 20 copies" "APP_REPLICAS=21 — at most 20 API processes are supported" "${REPL}" "WORKER_ROLE=api" "APP_REPLICAS=21"
blocks "APP_REPLICAS without the profile" "APP_REPLICAS=3 but the replicas profile is off" "APP_REPLICAS=3"
blocks "one proxy hop where there are two" "TRUST_PROXY=1 with the replicas profile" "${REPL}" "WORKER_ROLE=api" "TRUST_PROXY=1"
warns "more connections than the bundled server allows" "10 API process(es) x (DB_MAX_CONNS 20 + 7) + 1 worker(s) x (DB_MAX_CONNS 20 + 1) + 2 for the migrate step = 293 connections, more than POSTGRES_MAX_CONNECTIONS=100" \
  "${REPL}" "WORKER_ROLE=api" "APP_REPLICAS=10" "POSTGRES_MAX_CONNECTIONS=100"
fixture_env "${ENV}" "${REPL}" "WORKER_ROLE=api"
OUT="$(FAKE_COMPOSE_VERSION=2.24.3 "${SANDBOX}/scripts/preflight.sh" --offline 2>&1)"; RC=$?
check "replicas on a compose without !reset: exit 1" "1" "${RC}"
contains "and says which version it needs" "x docker compose 2.24.3 is too old for the replicas profile — 2.24.4 or newer is required" "${OUT}"

# Redis: kept from the previous version, not used. Only what stops the stack is refused.
RPW="BUNDLED_REDIS_PASSWORD=0123456789abcdef0123456789abcdef0123456789abcdef"
fixture_env "${ENV}" "${REPL},bundled-redis" "WORKER_ROLE=api" "${RPW}"
run_preflight
check "the kept bundled Redis, with its password, passes" "" "$(blockers)"
contains "and is said to be unused" "TaskSense does not use it" "${OUT}"
blocks "the bundled Redis without its password" "BUNDLED_REDIS_PASSWORD is empty" "${REPL},bundled-redis" "WORKER_ROLE=api"
blocks "a REDIS_URL the application refuses at boot" "REDIS_URL must start with redis:// or rediss://" "REDIS_URL=http://redis.acme.invalid:6379"
warns "bundled-redis without replicas" "bundled-redis is in COMPOSE_PROFILES without replicas" \
  "COMPOSE_PROFILES=bundled-postgres,jira-sync,bundled-redis" "${RPW}"

# ── images and certificates ──────────────────────────────────────────────────
refused_as_v1 "the previous version's image" "TASKSENSE_IMAGE=ghcr.io/meiksense/tasksense"
refused_as_v1 "the previous version's image under its earlier name" "TASKSENSE_IMAGE=ghcr.io/yurdtech/tasksense"
warns "a mirror for the app but Docker Hub for the database" "TASKSENSE_IMAGE comes from your registry, but POSTGRES_IMAGE is unset" \
  "TASKSENSE_IMAGE=harbor.acme.invalid/tasksense/mks-tasksense"
printf 'not a certificate\n' > "${SANDBOX}/compose/certs/junk.pem"
blocks "a file in compose/certs that is not a PEM certificate" "compose/certs/junk.pem is not a PEM certificate"
rm -f "${SANDBOX}/compose/certs/junk.pem"
fixture_env "${ENV}" "NODE_EXTRA_CA_CERTS=/certs/corp-ca.pem"
run_preflight
contains "the previous version's NODE_EXTRA_CA_CERTS: every certificate there is trusted now" "no setting names it any more" "${OUT}"
check "and it blocks nothing" "" "$(blockers)"
warns "the previous version's CA file left behind in its directory" "/certs/left-behind.pem is named (the previous version's settings) but compose/certs/left-behind.pem is not here" \
  "NODE_EXTRA_CA_CERTS=/certs/left-behind.pem"

# ── the host's tools ─────────────────────────────────────────────────────────
fixture_env "${ENV}"
OUT="$(FAKE_COMPOSE_VERSION=2.17.3 "${SANDBOX}/scripts/preflight.sh" --offline 2>&1)"; RC=$?
check "compose older than 2.20: exit 1" "1" "${RC}"
contains "compose older than 2.20: says why" "x docker compose 2.17.3 is too old — 2.20.0 or newer is required" "${OUT}"

if [ -n "${FAKE_REAL_DOCKER}" ] && "${FAKE_REAL_DOCKER}" compose version >/dev/null 2>&1; then
  fixture_env "${ENV}" "TASKSENSE_VERSION="
  run_preflight
  contains "a configuration compose cannot read is reported with compose's words" "set TASKSENSE_VERSION in .env" "${OUT}"
fi

# ── a container already holding one of the stack's names ─────────────────────
# Left over from an earlier attempt: `up` would stop halfway on "Conflict. The
# container name … is already in use", after pulling and creating volumes.
fixture_env "${ENV}"
run_preflight
contains "no other container: said so" "no other container holds the stack's names" "${OUT}"
FAKE_FOREIGN="tasksense-postgres=" run_preflight
check "a plain docker-run container named tasksense-postgres: exit 1" "1" "${RC}"
contains "names it, and that Compose did not make it" "x a container named tasksense-postgres already exists (not made by Compose)" "${OUT}"
contains "and how to keep it out of the way" "rename tasksense-postgres tasksense-postgres-old" "${OUT}"
FAKE_FOREIGN="tasksense-app=other-product" run_preflight
contains "one from another Compose project: names the project" "(Compose project \"other-product\")" "${OUT}"
FAKE_RUNNING="tasksense-app tasksense-mongo" run_preflight
lacks "the stack's own running containers are no clash — the previous version's MongoDB included" "x a container named" "${OUT}"

# ── before any configuration exists ──────────────────────────────────────────
rm -f "${ENV}"
run_preflight
check "no .env at all: exit 1" "1" "${RC}"
contains "and how to make one" "x no configuration at" "${OUT}"
OUT="$("${SANDBOX}/scripts/preflight.sh" --offline --host-only 2>&1)"; RC=$?
check "--host-only checks the host alone" "" "$(blockers)"
contains "and says that is what it did" "host checks only" "${OUT}"

finish
