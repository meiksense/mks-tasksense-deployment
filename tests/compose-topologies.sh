#!/usr/bin/env bash
#
# The shapes the compose files have to take, checked against what compose
# would actually hand the daemon.
#
#   tests/compose-topologies.sh
#
#   bundled    COMPOSE_PROFILES=bundled-postgres,jira-sync      (the default)
#   external   COMPOSE_PROFILES=jira-sync  + DATABASE_URL       (your own PostgreSQL)
#   worker     COMPOSE_PROFILES=bundled-postgres,import-worker  (+ WORKER_ROLE=api)
#   replicas   COMPOSE_PROFILES=bundled-postgres,replicas       (+ WORKER_ROLE=api)
#              with docker-compose.replicas.yml — no Redis; and the kept,
#              unused bundled-redis / REDIS_URL settings
#
# `docker compose config` needs the CLI and its compose plugin, not a daemon,
# and pulls nothing — so this runs offline. The configuration lives in a
# temporary file the compose file is pointed at through TASKSENSE_ENV_FILE;
# compose/.env is never written.

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

compose_cli || skip "the docker CLI with the compose plugin is not installed"
command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

printf '\ncompose topologies\n\n'

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
COMPOSE_FILE_PATH="${ROOT}/compose/docker-compose.yml"

render() {  # render <env-file> → JSON on stdout, exit code of compose
  TASKSENSE_ENV_FILE="$1" docker compose -f "${COMPOSE_FILE_PATH}" --env-file "$1" config --format json 2>"${WORK}/err"
}
# The replicas profile: the same, with the override the scripts add for it.
render_replicas() {
  TASKSENSE_ENV_FILE="$1" docker compose -f "${COMPOSE_FILE_PATH}" -f "${ROOT}/compose/docker-compose.replicas.yml" \
    --env-file "$1" config --format json 2>"${WORK}/err"
}
# The upgrade from the previous version: its two profiles switched on, as lib-v1.sh does.
render_v1() {
  TASKSENSE_ENV_FILE="$1" docker compose -f "${COMPOSE_FILE_PATH}" --env-file "$1" \
    --profile v1-mongo --profile v1-import config --format json 2>"${WORK}/err"
}

# q <json-file> <python expression over `c`, the rendered project>
q() {
  python3 -c '
import json, sys
c = json.load(open(sys.argv[1]))
s = c.get("services", {})
def env(svc, key): return (s.get(svc, {}).get("environment") or {}).get(key)
v = eval(sys.argv[2])
print(" ".join(map(str, v)) if isinstance(v, (list, tuple)) else v)
' "$1" "$2" 2>&1
}

ENV_PRESENT_BEFORE=0; [ -f "${ROOT}/compose/.env" ] && ENV_PRESENT_BEFORE=1
PW="${FIXTURE_PG_PASSWORD}"

THEIRS="postgres://ts:pw@pg-0.acme.invalid:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem"
fixture_env "${WORK}/bundled.env"
fixture_env "${WORK}/external.env" "COMPOSE_PROFILES=jira-sync" "POSTGRES_PASSWORD=" "DATABASE_URL=${THEIRS}"
fixture_env "${WORK}/worker.env" "COMPOSE_PROFILES=bundled-postgres,import-worker" "WORKER_ROLE=api" \
  "APP_HEAP_MB=1024" "WORKER_HEAP_MB=2048" "POSTGRES_SHARED_BUFFERS=1GB"

for t in bundled external worker; do
  render "${WORK}/${t}.env" > "${WORK}/${t}.json"
  check "${t}: docker compose config accepts it" "0" "$?"
  [ -s "${WORK}/err" ] && sed 's/^/      /' "${WORK}/err"
done

# ── which services run ───────────────────────────────────────────────────────
check "bundled: postgres, migrate, app, sync"      "app migrate postgres sync"   "$(q "${WORK}/bundled.json" 'sorted(s)')"
check "external: no database container at all"     "app migrate sync"            "$(q "${WORK}/external.json" 'sorted(s)')"
check "worker: plus the import worker"             "app migrate postgres worker" "$(q "${WORK}/worker.json" 'sorted(s)')"
check "the previous version's MongoDB and the import are never part of an ordinary run" "False False" \
  "$(q "${WORK}/bundled.json" '["mongo" in s, "mongo-import" in s]')"

# ── the database the application is given ────────────────────────────────────
check "bundled: the URL is built from POSTGRES_USER / POSTGRES_PASSWORD / POSTGRES_DB" \
  "postgres://tasksense:${PW}@postgres:5432/tasksense?sslmode=disable" \
  "$(q "${WORK}/bundled.json" 'env("app","DATABASE_URL")')"
check "external: your URL wins over the bundled address" "${THEIRS}" "$(q "${WORK}/external.json" 'env("app","DATABASE_URL")')"
check "external: migrate uses it too" "${THEIRS}" "$(q "${WORK}/external.json" 'env("migrate","DATABASE_URL")')"
check "external: and the sync worker" "${THEIRS}" "$(q "${WORK}/external.json" 'env("sync","DATABASE_URL")')"
check "external: the dependency on postgres is optional, not an error" "False" \
  "$(q "${WORK}/external.json" 's["app"]["depends_on"]["postgres"]["required"]')"

# ── migrate: one-shot, before everything ─────────────────────────────────────
check "migrate runs the migration tool" "tasksense-migrate up" "$(q "${WORK}/bundled.json" 's["migrate"]["command"]')"
check "and is not restarted" "no" "$(q "${WORK}/bundled.json" 's["migrate"]["restart"]')"
check "and has no healthcheck to fail" "True" "$(q "${WORK}/bundled.json" 's["migrate"]["healthcheck"]["disable"]')"
check "and waits for a healthy bundled PostgreSQL, if there is one" "service_healthy False" \
  "$(q "${WORK}/bundled.json" '[s["migrate"]["depends_on"]["postgres"]["condition"], s["migrate"]["depends_on"]["postgres"]["required"]]')"
check "the app starts only after migrate succeeded" "service_completed_successfully" \
  "$(q "${WORK}/bundled.json" 's["app"]["depends_on"]["migrate"]["condition"]')"
check "the sync worker too" "service_completed_successfully" \
  "$(q "${WORK}/bundled.json" 's["sync"]["depends_on"]["migrate"]["condition"]')"
check "the import worker too" "service_completed_successfully" \
  "$(q "${WORK}/worker.json" 's["worker"]["depends_on"]["migrate"]["condition"]')"

# ── app ──────────────────────────────────────────────────────────────────────
check "app: runs tasksense-worker" "tasksense-worker" "$(q "${WORK}/bundled.json" 's["app"]["command"]')"
check "app: never migrates on its own — migrate did it" "false" "$(q "${WORK}/bundled.json" 'env("app","MIGRATE_ON_START")')"
check "app: GOMEMLIMIT from APP_HEAP_MB" "1536MiB" "$(q "${WORK}/bundled.json" 'env("app","GOMEMLIMIT")')"
check "app: and follows a changed APP_HEAP_MB" "1024MiB" "$(q "${WORK}/worker.json" 'env("app","GOMEMLIMIT")')"
check "app: no NODE_OPTIONS any more" "None" "$(q "${WORK}/bundled.json" 'env("app","NODE_OPTIONS")')"
check "app: staging on the data volume" "/app/data/tmp" "$(q "${WORK}/bundled.json" 'env("app","TMPDIR")')"
check "migrate: the same TMPDIR" "/app/data/tmp" "$(q "${WORK}/bundled.json" 'env("migrate","TMPDIR")')"
check "app: every certificate in compose/certs is trusted" "/certs" "$(q "${WORK}/bundled.json" 'env("app","SSL_CERT_DIR")')"
check "app: WORKER_ROLE from .env" "all" "$(q "${WORK}/bundled.json" 'env("app","WORKER_ROLE")')"
check "app: WORKER_ROLE=api beside the worker" "api" "$(q "${WORK}/worker.json" 'env("app","WORKER_ROLE")')"
check "app: JIRA_SYNC_RUNNER from .env — external beside the sync worker" "external" "$(q "${WORK}/bundled.json" 'env("app","JIRA_SYNC_RUNNER")')"
check "app: CORS defaults to APP_URL" "https://tasksense.acme.invalid" "$(q "${WORK}/bundled.json" 'env("app","CORS_ALLOWED_ORIGINS")')"
check "app: on-premise contract forced" "onprem production" \
  "$(q "${WORK}/bundled.json" '[env("app","DEPLOYMENT_MODE"), env("app","APP_ENV")]')"
check "app: published on the loopback address only" "127.0.0.1 39317 3000" \
  "$(q "${WORK}/bundled.json" '[s["app"]["ports"][0]["host_ip"], s["app"]["ports"][0]["published"], s["app"]["ports"][0]["target"]]')"
check "app: 45 s to finish in-flight work on stop" "45s" "$(q "${WORK}/bundled.json" 's["app"]["stop_grace_period"]')"
check "app: read-only root, no capabilities, no privilege escalation" "True ALL no-new-privileges:true" \
  "$(q "${WORK}/bundled.json" '[s["app"]["read_only"], s["app"]["cap_drop"][0], s["app"]["security_opt"][0]]')"
check "app: a small /tmp, the only writable path besides the data volume" "True" \
  "$(q "${WORK}/bundled.json" 'any(str(t).startswith("/tmp") for t in (s["app"].get("tmpfs") or []))')"
check "app: memory limit applied" "2147483648" "$(q "${WORK}/bundled.json" 's["app"]["deploy"]["resources"]["limits"]["memory"]')"
check "app: logs rotate" "50m 5" "$(q "${WORK}/bundled.json" '[s["app"]["logging"]["options"]["max-size"], s["app"]["logging"]["options"]["max-file"]]')"
check "app: the CA directory is mounted read-only at /certs" "/certs True" \
  "$(q "${WORK}/bundled.json" '[[v["target"], v.get("read_only")] for v in s["app"]["volumes"] if v["target"]=="/certs"][0]')"
check "app: the data volume at /app/data is the previous version's volume, by name" "tasksense-app-data" \
  "$(q "${WORK}/bundled.json" '[c["volumes"][v["source"]]["name"] for v in s["app"]["volumes"] if v["target"]=="/app/data"][0]')"

# ── sync and import workers ──────────────────────────────────────────────────
check "sync: WORKER_ROLE is forced to sync" "sync" "$(q "${WORK}/bundled.json" 'env("sync","WORKER_ROLE")')"
check "sync: its own GOMEMLIMIT" "1536MiB" "$(q "${WORK}/bundled.json" 'env("sync","GOMEMLIMIT")')"
check "sync: publishes no port" "None" "$(q "${WORK}/bundled.json" 's["sync"].get("ports")')"
check "worker: runs tasksense-worker" "tasksense-worker" "$(q "${WORK}/worker.json" 's["worker"]["command"]')"
check "worker: WORKER_ROLE is forced to worker" "worker" "$(q "${WORK}/worker.json" 'env("worker","WORKER_ROLE")')"
check "worker: GOMEMLIMIT from WORKER_HEAP_MB" "2048MiB" "$(q "${WORK}/worker.json" 'env("worker","GOMEMLIMIT")')"
check "worker: publishes no port" "None" "$(q "${WORK}/worker.json" 's["worker"].get("ports")')"
check "worker: shares the data volume with the API" "tasksense-app-data" \
  "$(q "${WORK}/worker.json" '[c["volumes"][v["source"]]["name"] for v in s["worker"]["volumes"] if v["target"]=="/app/data"][0]')"
check "worker: 4 GB limit by default" "4294967296" "$(q "${WORK}/worker.json" 's["worker"]["deploy"]["resources"]["limits"]["memory"]')"
check "worker: 45 s to checkpoint on stop" "45s" "$(q "${WORK}/worker.json" 's["worker"]["stop_grace_period"]')"

# ── postgres ─────────────────────────────────────────────────────────────────
check "postgres: PostgreSQL 17 at a pinned tag" "postgres:17-alpine tasksense-postgres" \
  "$(q "${WORK}/bundled.json" '[s["postgres"]["image"], s["postgres"]["container_name"]]')"
check "postgres: publishes no port" "None" "$(q "${WORK}/bundled.json" 's["postgres"].get("ports")')"
check "postgres: its own named volume" "tasksense-postgres-data" \
  "$(q "${WORK}/bundled.json" '[c["volumes"][v["source"]]["name"] for v in s["postgres"]["volumes"]][0]')"
contains "postgres: shared_buffers from POSTGRES_SHARED_BUFFERS" "shared_buffers=1GB" "$(q "${WORK}/worker.json" 's["postgres"]["command"]')"
lacks "postgres: the password is on no command line" "${PW}" \
  "$(q "${WORK}/bundled.json" '[s["postgres"]["command"], s["postgres"]["healthcheck"]["test"]]')"
check "postgres: it travels in the environment instead" "${PW}" "$(q "${WORK}/bundled.json" 'env("postgres","POSTGRES_PASSWORD")')"
contains "postgres: scram-sha-256 for every connection" "--auth-host=scram-sha-256" "$(q "${WORK}/bundled.json" 'env("postgres","POSTGRES_INITDB_ARGS")')"

# ── a mirror moves every image ───────────────────────────────────────────────
fixture_env "${WORK}/mirror.env" "TASKSENSE_IMAGE=harbor.acme.invalid/tasksense/mks-tasksense" \
  "POSTGRES_IMAGE=harbor.acme.invalid/tasksense/postgres" "POSTGRES_VERSION=17.6-alpine"
render "${WORK}/mirror.env" > "${WORK}/mirror.json"
check "mirror: app, migrate and postgres all come from it" \
  "harbor.acme.invalid/tasksense/mks-tasksense:$(example_version) harbor.acme.invalid/tasksense/mks-tasksense:$(example_version) harbor.acme.invalid/tasksense/postgres:17.6-alpine" \
  "$(q "${WORK}/mirror.json" '[s["app"]["image"], s["migrate"]["image"], s["postgres"]["image"]]')"

# ── the upgrade from the previous version: its MongoDB, read for the import ──
fixture_env "${WORK}/v1.env" "MONGO_USER=tasksense" "MONGO_PASSWORD=0123456789abcdef"
render_v1 "${WORK}/v1.env" > "${WORK}/v1.json"
check "v1: compose accepts the upgrade profiles" "0" "$?"
check "v1: the previous version's MongoDB on its volume" "tasksense-mongo-data" \
  "$(q "${WORK}/v1.json" '[c["volumes"][v["source"]]["name"] for v in s["mongo"]["volumes"]][0]')"
check "v1: never restarted on its own" "no" "$(q "${WORK}/v1.json" 's["mongo"]["restart"]')"
check "v1: the import reads the previous version's bundled MongoDB by default" "mongodb://tasksense:0123456789abcdef@mongo:27017/?authSource=admin" \
  "$(q "${WORK}/v1.json" 'env("mongo-import","MONGODB_URI")')"
check "v1: and writes into the same PostgreSQL as the app" "$(q "${WORK}/bundled.json" 'env("app","DATABASE_URL")')" \
  "$(q "${WORK}/v1.json" 'env("mongo-import","DATABASE_URL")')"

# ── replicas: several API processes and a load balancer — no Redis ───────────
fixture_env "${WORK}/replicas.env" "COMPOSE_PROFILES=bundled-postgres,replicas" "WORKER_ROLE=api" "APP_REPLICAS=4"
fixture_env "${WORK}/replicas-default.env" "COMPOSE_PROFILES=bundled-postgres,jira-sync,replicas" "WORKER_ROLE=api"
RPW="0123456789abcdef0123456789abcdef0123456789abcdef"
fixture_env "${WORK}/replicas-redis.env" "COMPOSE_PROFILES=bundled-postgres,import-worker,replicas,bundled-redis" "WORKER_ROLE=api" \
  "BUNDLED_REDIS_PASSWORD=${RPW}"
THEIR_REDIS="rediss://tasksense:pw@redis.acme.invalid:6380/0"
fixture_env "${WORK}/replicas-own-redis.env" "COMPOSE_PROFILES=bundled-postgres,replicas" "WORKER_ROLE=api" \
  "REDIS_URL=${THEIR_REDIS}" "TRUST_PROXY=3" "DB_MAX_CONNS=10"
for t in replicas replicas-default replicas-redis replicas-own-redis; do
  render_replicas "${WORK}/${t}.env" > "${WORK}/${t}.json"
  check "${t}: docker compose config accepts it" "0" "$?"
  [ -s "${WORK}/err" ] && sed 's/^/      /' "${WORK}/err"
done

check "replicas: plus the load balancer — no Redis, no import worker needed" "app lb migrate postgres" "$(q "${WORK}/replicas.json" 'sorted(s)')"
check "replicas: APP_REPLICAS copies of the app" "4" "$(q "${WORK}/replicas.json" 's["app"]["deploy"]["replicas"]')"
check "replicas: three without APP_REPLICAS" "3" "$(q "${WORK}/replicas-default.json" 's["app"]["deploy"]["replicas"]')"
check "replicas: the copies have no fixed name (Compose names them)" "None" "$(q "${WORK}/replicas.json" 's["app"].get("container_name")')"
check "replicas: and no host port — the load balancer holds it" "None" "$(q "${WORK}/replicas.json" 's["app"].get("ports")')"
check "replicas: the API never lands imports itself" "api" "$(q "${WORK}/replicas.json" 'env("app","WORKER_ROLE")')"
check "replicas: two proxy hops (the host's and lb)" "2" "$(q "${WORK}/replicas.json" 'env("app","TRUST_PROXY")')"
check "replicas: a pool per copy" "20" "$(q "${WORK}/replicas.json" 'env("app","DB_MAX_CONNS")')"
check "replicas: no Redis address at all" "" "$(q "${WORK}/replicas.json" 'env("app","REDIS_URL")')"
check "replicas: the copies wait for no Redis" "False" "$(q "${WORK}/replicas.json" 's["app"]["depends_on"]["redis"]["required"]')"
check "replicas: and still for migrate" "service_completed_successfully" "$(q "${WORK}/replicas.json" 's["app"]["depends_on"]["migrate"]["condition"]')"
check "replicas: the sync worker runs beside them" "sync" "$(q "${WORK}/replicas-default.json" 'env("sync","WORKER_ROLE")')"
check "lb: published where the app was, loopback only" "127.0.0.1 39317 8080" \
  "$(q "${WORK}/replicas.json" '[s["lb"]["ports"][0]["host_ip"], s["lb"]["ports"][0]["published"], s["lb"]["ports"][0]["target"]]')"
check "lb: Caddy at a pinned tag" "caddy:2.10-alpine tasksense-lb" "$(q "${WORK}/replicas.json" '[s["lb"]["image"], s["lb"]["container_name"]]')"
check "lb: its configuration, read-only" "/etc/caddy/Caddyfile True" \
  "$(q "${WORK}/replicas.json" '[[v["target"], v.get("read_only")] for v in s["lb"]["volumes"]][0]')"
check "lb: read-only root, every capability dropped but the one its binary carries" "True ALL NET_BIND_SERVICE" \
  "$(q "${WORK}/replicas.json" '[s["lb"]["read_only"], s["lb"]["cap_drop"][0], s["lb"]["cap_add"][0]]')"

# Kept from the previous version, unused: the bundled Redis still renders as it did.
check "bundled-redis (kept, unused): still a pinned image, no port, no volume" "redis:7-alpine None None" \
  "$(q "${WORK}/replicas-redis.json" '[s["redis"]["image"], s["redis"].get("ports"), s["redis"].get("volumes")]')"
lacks "bundled-redis: the password is on no command line" "${RPW}" \
  "$(q "${WORK}/replicas-redis.json" '[s["redis"]["command"], s["redis"]["entrypoint"], s["redis"]["healthcheck"]["test"]]')"
check "own Redis (kept, unused): your URL is passed through" "${THEIR_REDIS}" "$(q "${WORK}/replicas-own-redis.json" 'env("app","REDIS_URL")')"
check "own Redis: and your hop count and pool size" "3 10" \
  "$(q "${WORK}/replicas-own-redis.json" '[env("app","TRUST_PROXY"), env("app","DB_MAX_CONNS")]')"
check "without the override nothing of this exists" "None None" \
  "$(q "${WORK}/worker.json" '[s.get("lb"), env("app","REDIS_URL")]')"

# ── refusals ─────────────────────────────────────────────────────────────────
fixture_env "${WORK}/noversion.env" "TASKSENSE_VERSION="
render "${WORK}/noversion.env" >/dev/null; rc=$?
check "an unset TASKSENSE_VERSION is refused" "1" "$([ "${rc}" -ne 0 ] && echo 1 || echo 0)"
contains "naming the setting" "set TASKSENSE_VERSION in .env" "$(cat "${WORK}/err")"

ENV_PRESENT_AFTER=0; [ -f "${ROOT}/compose/.env" ] && ENV_PRESENT_AFTER=1
check "compose/.env was never created" "${ENV_PRESENT_BEFORE}" "${ENV_PRESENT_AFTER}"

finish
