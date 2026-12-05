#!/usr/bin/env bash
#
# Checks this host and compose/.env before anything starts, so a problem
# surfaces now rather than halfway through a maintenance window — as a
# container that exits, an unhealthy service, or a log line nobody reads.
#
#   ./scripts/preflight.sh
#   ./scripts/preflight.sh --offline              skip the registry reachability check
#   ./scripts/preflight.sh --target-version 1.2.0 check against a version about to be installed
#   ./scripts/preflight.sh --host-only            the host alone, before any configuration exists
#
# Exit 0: nothing blocks an install. Exit 1: at least one ✗ line must be fixed.
# Warnings (!) are worth reading and never fail the run.
#
# It starts, stops, pulls and changes nothing. A configuration of the previous
# version (Node.js + MongoDB) is refused with the way forward:
# ./scripts/upgrade.sh <version> --from-v1, which converts it and runs this
# against the converted file.

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# A check that fails must not end the run: the point is to list every problem.
set +e

OFFLINE=0
HOST_ONLY=0
TARGET_VERSION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --offline)        OFFLINE=1; shift ;;
    --target-version) TARGET_VERSION="${2:-}"; shift 2 ;;
    --host-only)      HOST_ONLY=1; shift ;;
    -h|--help)        sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                die "unknown option: $1" "Run with --help." ;;
  esac
done

# MIN_APP_VERSION (lib.sh): the first release on PostgreSQL. The previous
# version runs from its own deployment files (tasksense-deployment).
# The PostgreSQL major the schema is built and tested on.
PG_MAJOR=17
FAILURES=0
WARNINGS=0
fail()   { printf '  %s%s%s %s\n' "$C_RED" "$MARK_BAD" "$C_OFF" "$*"; FAILURES=$((FAILURES + 1)); }
advise() { printf '  %s!%s %s\n' "$C_YELLOW" "$C_OFF" "$*"; WARNINGS=$((WARNINGS + 1)); }
detail() { printf '      %s\n' "$*"; }

summary() {
  printf '\n'
  if [ "${FAILURES}" -gt 0 ]; then
    printf '%s%s %s problem(s) must be fixed first.%s' "$C_RED" "$MARK_BAD" "${FAILURES}" "$C_OFF"
    [ "${WARNINGS}" -gt 0 ] && printf ' %s(%s warning(s))%s' "$C_YELLOW" "${WARNINGS}" "$C_OFF"
    printf '\n\n  Fix the %s lines above and run ./scripts/preflight.sh again.\n\n' "${MARK_BAD}"
    exit 1
  fi
  printf '%s%s preflight passed.%s' "$C_GREEN" "$MARK_OK" "$C_OFF"
  [ "${WARNINGS}" -gt 0 ] && printf ' %s%s warning(s) — review them above.%s' "$C_YELLOW" "${WARNINGS}" "$C_OFF"
  printf '\n\n'
  exit 0
}

is_uint()   { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
# What the application reads as a duration: a Go duration (30s, 5m, 1h30m) or
# a bare number of milliseconds, as the previous version's *_MS variables were.
is_duration() { printf '%s' "$1" | grep -Eq '^([0-9]+|([0-9]+(\.[0-9]+)?(ns|us|ms|s|m|h))+)$'; }

# ══ 1. Container runtime ═════════════════════════════════════════════════════
step "Container runtime"

if ! ( detect_runtime ) >/dev/null 2>&1; then
  fail "no usable container runtime with compose support"
  detail "Install Docker Engine 24+ with the compose plugin ${COMPOSE_MIN_VERSION}+ (or Podman 4+ with docker-compose as its provider)."
  summary
fi
detect_runtime
ok "${RUNTIME} $("${RUNTIME}" --version 2>/dev/null | head -n1)"
RUNTIME_OK=1
if ! "${RUNTIME}" info >/dev/null 2>&1; then
  RUNTIME_OK=0
  fail "${RUNTIME} is installed but not usable by $(whoami) — is the service running, and are you in the right group?"
fi

CVER="$(compose_version)"
if [ -z "${CVER}" ]; then
  advise "could not read the compose version — ${COMPOSE_MIN_VERSION} or newer is required"
elif version_ge "${CVER}" "${COMPOSE_MIN_VERSION}"; then
  ok "${COMPOSE[*]} ${CVER}"
else
  fail "${COMPOSE[*]} ${CVER} is too old — ${COMPOSE_MIN_VERSION} or newer is required (for depends_on.required)"
  detail "Upgrade the docker-compose-plugin package; with Podman, install docker-compose as its compose provider."
fi

# ══ 2. Host resources ════════════════════════════════════════════════════════
step "Host resources"

if command -v nproc >/dev/null 2>&1; then CPUS="$(nproc)"; else CPUS="$(sysctl -n hw.ncpu 2>/dev/null || echo 0)"; fi
if [ "${CPUS}" -ge 2 ] 2>/dev/null; then ok "${CPUS} CPU cores"; else fail "${CPUS} CPU cores — 2 is the minimum"; fi

MEM_MB=0
if [ -r /proc/meminfo ]; then
  MEM_MB=$(($(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024))
elif command -v sysctl >/dev/null 2>&1; then
  MEM_MB=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1024 / 1024 ))
fi
if [ "${MEM_MB}" -ge 3500 ]; then ok "$((MEM_MB / 1024)) GB memory"
elif [ "${MEM_MB}" -eq 0 ]; then advise "could not determine memory"
else fail "$((MEM_MB / 1024)) GB memory — 4 GB is the minimum"; fi

free_gb() { df -Pk "$1" 2>/dev/null | awk 'NR==2 {print int($4/1024/1024)}'; }

# -Pk, not -Pg: GNU and busybox df have no -g.
DISK_GB="$(free_gb /)"; DISK_GB="${DISK_GB:-0}"
if [ "${DISK_GB}" -ge 20 ]; then ok "${DISK_GB} GB free on /"
else fail "${DISK_GB} GB free on / — 20 GB is the minimum, and the database grows"; fi

check_registry() {
  local reg
  reg="$(registry_host)"
  if [ "${OFFLINE}" = "1" ]; then
    note "offline — registry reachability not checked"
  elif curl -sS -o /dev/null --max-time 8 "https://${reg}/v2/" 2>/dev/null; then
    ok "${reg} reachable"
  else
    advise "${reg} is not reachable — install from the offline bundle (--offline), or mirror the images (scripts/load-images.sh)"
  fi
}

if [ "${HOST_ONLY}" = "1" ]; then
  step "Network"
  check_registry
  note "host checks only — the configuration is checked once it exists"
  summary
fi

# ══ 3. Configuration file ════════════════════════════════════════════════════
step "Configuration — ${ENV_FILE}"

if [ ! -f "${ENV_FILE}" ]; then
  fail "no configuration at ${ENV_FILE}"
  detail "cp ${EXAMPLE_FILE} ${ENV_FILE} && chmod 600 ${ENV_FILE}"
  detail "then replace every <CHANGE_ME_…> value and run this again."
  summary
fi
ok "found"

# Before anything reads it: a file of the previous version describes a MongoDB
# installation, and read as this version's it would start an empty database
# beside the old one. This stops here, with the command that upgrades it.
migrate_legacy_env

# Edited on Windows and copied over: every value then ends in an invisible \r,
# and "tasksense\r" is not the password.
if grep -q $'\r' "${ENV_FILE}"; then
  fail "the file has Windows (CRLF) line endings — every value would carry a hidden carriage return"
  detail "Convert it:  sed -i 's/\\r\$//' ${ENV_FILE}"
fi

# Only active lines: a commented-out optional may keep its example text.
PLACEHOLDERS="$(placeholder_keys)"
if [ -n "${PLACEHOLDERS}" ]; then
  fail "these still hold a <CHANGE_ME_…> placeholder: $(printf '%s' "${PLACEHOLDERS}" | tr '\n' ' ')"
  detail "Each is explained in the file. Generate secrets with the command shown beside them."
else
  ok "no <CHANGE_ME_…> placeholders left"
fi

# A key defined twice silently uses the LAST definition — an easy way to end up
# on the wrong database after uncommenting an example below an existing line.
DUPES="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "${ENV_FILE}" | tr -d '=' | sort | uniq -d)"
if [ -n "${DUPES}" ]; then
  for d in ${DUPES}; do
    fail "${d} is defined more than once (lines $(grep -n "^${d}=" "${ENV_FILE}" | cut -d: -f1 | tr '\n' ' ')) — only the last one takes effect"
  done
else
  ok "no setting is defined twice"
fi

PERMS="$(stat -c '%a' "${ENV_FILE}" 2>/dev/null || stat -f '%Lp' "${ENV_FILE}" 2>/dev/null || echo '?')"
case "${PERMS}" in
  600|400) ok "mode ${PERMS}" ;;
  \?)      advise "could not read the file's permissions" ;;
  *)       advise "mode ${PERMS} — it holds the storage key and database credentials:  chmod 600 ${ENV_FILE}" ;;
esac

VERSION="$(env_value TASKSENSE_VERSION)"
CHECK_VERSION="${TARGET_VERSION:-${VERSION}}"
if [ -z "${VERSION}" ]; then
  fail "TASKSENSE_VERSION is not set — pin the release you were given, e.g. ${MIN_APP_VERSION}"
elif [ "${VERSION}" = "latest" ]; then
  fail "TASKSENSE_VERSION=latest — pin an exact release, or a restart can silently change version"
elif ! semver_valid "${CHECK_VERSION}"; then
  fail "TASKSENSE_VERSION=${CHECK_VERSION} is not a release number (expected e.g. ${MIN_APP_VERSION})"
elif ! version_ge "${CHECK_VERSION%%-*}" "${MIN_APP_VERSION}"; then
  fail "TaskSense ${CHECK_VERSION} is older than these deployment files support (${MIN_APP_VERSION}+, PostgreSQL)"
  detail "The previous version (Node.js + MongoDB) runs from its own deployment files (tasksense-deployment); docs/08-UPGRADE.md has the way from it to ${MIN_APP_VERSION}."
else
  ok "TaskSense ${CHECK_VERSION}${TARGET_VERSION:+ (target; ${VERSION} configured now)}"
fi

APP_URL="$(env_value APP_URL)"
case "${APP_URL}" in
  https://*) ok "APP_URL ${APP_URL}" ;;
  http://*)  advise "APP_URL uses plain http — sign-in cookies and passwords would cross the network unencrypted" ;;
  *)         fail "APP_URL must start with https:// (found: '${APP_URL:-empty}')" ;;
esac
case "${APP_URL}" in */) advise "APP_URL ends in / — redirect URIs are built from it; drop the trailing slash" ;; esac

[ -n "$(env_value FIRST_ADMIN_EMAIL)" ] || advise "FIRST_ADMIN_EMAIL is empty — a fresh install then has no administrator"

SECRET="$(env_value STORAGE_SECRET)"
if [ -z "${SECRET}" ]; then fail "STORAGE_SECRET is empty — generate one with: openssl rand -base64 32"
elif [ "${#SECRET}" -lt 32 ]; then fail "STORAGE_SECRET is ${#SECRET} characters — 32 is the minimum"
else ok "STORAGE_SECRET set (${#SECRET} characters)"; fi

# The application validates these at boot and refuses to start on a bad one,
# listing every problem; a list here is cheaper than a container that exits.
# The application reads an empty value as unset — the default applies — so only a value
# that is there can be wrong.
check_enum() {  # check_enum KEY allowed…
  local key="$1" value lower; shift
  value="$(env_value "${key}")"
  [ -n "${value}" ] || return 0
  lower="$(printf '%s' "${value}" | tr '[:upper:]' '[:lower:]')"
  local a; for a in "$@"; do [ "${lower}" = "${a}" ] && return 0; done
  fail "${key}=${value} is not accepted — one of: $*"
}
# The previous version's level names are still accepted (log = info, verbose = debug, fatal = error).
check_enum LOG_LEVEL debug info warn error verbose log warning fatal
check_enum LOG_FORMAT json text
check_enum AGENT_DISPATCHER on off
check_enum WORKER_ROLE all api
check_enum JIRA_SYNC_RUNNER inline external

# Whole numbers the application refuses at zero or below.
for key in SMTP_PORT STORAGE_MAX_FILE_MB STORAGE_MAX_VIDEO_FILE_MB STATE_TASK_LIMIT \
           STATE_NOTIFICATION_LIMIT TASKS_MAX_UNPAGED EXPORT_JSON_MAX_ROWS REPORTS_MAX_TASKS \
           HTTP_PORT APP_HEAP_MB WORKER_HEAP_MB SYNC_HEAP_MB APP_REPLICAS DB_MAX_CONNS \
           POSTGRES_MAX_CONNECTIONS; do
  value="$(env_value "${key}")"
  [ -n "${value}" ] || continue
  if ! is_uint "${value}" || [ "${value}" -eq 0 ]; then
    fail "${key}=${value} must be a positive whole number"
  fi
done
for key in AUTOMATION_PROCESSING_MINUTES_PER_12H SESSION_TTL_HOURS DB_MIN_CONNS STORAGE_UPLOAD_CEILING_MB TRUST_PROXY; do
  value="$(env_value "${key}")"
  [ -n "${value}" ] || continue
  is_uint "${value}" || fail "${key}=${value} must be a whole number"
done
DBMAX="$(env_value DB_MAX_CONNS)"; DBMAX="${DBMAX:-20}"
DBMIN="$(env_value DB_MIN_CONNS)"; DBMIN="${DBMIN:-2}"
if is_uint "${DBMAX}" && is_uint "${DBMIN}" && [ "${DBMIN}" -gt "${DBMAX}" ]; then
  fail "DB_MIN_CONNS=${DBMIN} is more than DB_MAX_CONNS=${DBMAX} — the application refuses it"
fi
TP="$(env_value TRUST_PROXY)"
if is_uint "${TP}" && [ "${TP}" -gt 5 ]; then fail "TRUST_PROXY=${TP} — the application accepts 0 to 5"; fi
for key in DB_STATEMENT_TIMEOUT DB_CONNECT_TIMEOUT DB_CONN_MAX_LIFETIME DB_CONN_MAX_IDLE_TIME \
           HTTP_REQUEST_TIMEOUT SHUTDOWN_TIMEOUT; do
  value="$(env_value "${key}")"
  [ -n "${value}" ] || continue
  is_duration "${value}" || fail "${key}=${value} is not a duration — e.g. 30s, 5m, or a number of milliseconds"
done
# SWAGGER_ENABLED, API_DOCS_ENABLED's name in the previous version, is read only while the
# new name is unset — and checked only then.
BOOL_KEYS="API_DOCS_ENABLED AUTH_DEMO_LOGIN MIGRATE_ON_START"
[ -n "$(env_value API_DOCS_ENABLED)" ] || BOOL_KEYS="${BOOL_KEYS} SWAGGER_ENABLED"
for key in ${BOOL_KEYS}; do
  value="$(env_value "${key}")"
  [ -n "${value}" ] || continue
  case "${value}" in
    true|false|TRUE|FALSE|True|False|1|0|t|f|T|F) ;;
    *) fail "${key}=${value} must be true or false" ;;
  esac
done

# Optional URLs: validated as URLs when they hold anything at all.
for key in OIDC_ISSUER OIDC_REDIRECT_URI; do
  value="$(env_value "${key}")"
  case "${value}" in
    ""|https://?*|http://?*) ;;
    *) fail "${key}=${value} must be a full URL (https://…)" ;;
  esac
done

# MIGRATE_ON_START=true would have every process migrate at boot, racing the
# migrate step that already does it.
case "$(env_value MIGRATE_ON_START)" in
  true|TRUE|True|1|t|T) note "MIGRATE_ON_START in .env is overridden — the stack runs migrations in its own migrate step" ;;
esac

# Settings of the previous version this one does not read. Harmless, but an
# operator tuning one of them should know nothing listens. (MONGO_* /
# MONGODB_URI / MONGODB_DB are not here: the import from the previous version
# reads them — see the Database section.)
LEFTOVER=""
for key in NODE_ENV NODE_OPTIONS NODE_EXTRA_CA_CERTS MIGRATE_ON_BOOT MONGODB_COMPRESSORS MONGODB_TIMEOUT_MS \
           MONGODB_OP_TIMEOUT_MS MONGODB_MIN_POOL_SIZE MONGODB_MAX_POOL_SIZE RATE_LIMIT_STORE \
           STATE_BUILD_CONCURRENCY STATE_BUILD_MAX_WAIT_MS STATE_COMMENT_LIMIT STATE_DOC_BODY_BUDGET \
           SETTINGS_CACHE_TTL_MS WEB_ASSETS_SHARED_DIR AGENT_WORKSPACE_ROOT REPLICATION_MIN_FREE_MB \
           AUTOMATION_WORKSPACE_CONCURRENCY JIRA_BACKUP_MAX_GB JIRA_BACKUP_RETENTION_DAYS; do
  env_has_key "${key}" && LEFTOVER="${LEFTOVER}${key} "
done
LEFTOVER="${LEFTOVER}$(grep -oE '^LDAP_[A-Z_]*=' "${ENV_FILE}" | tr -d '=' | sort -u | tr '\n' ' ')"
if [ -n "${LEFTOVER}" ]; then
  note "not read by this version and safe to delete: ${LEFTOVER% }"
fi
case " ${LEFTOVER} " in
  *" NODE_EXTRA_CA_CERTS "*) note "your CA: every certificate in compose/certs is trusted (SSL_CERT_DIR=/certs) — no setting names it any more" ;;
esac
# A configuration carried over from the previous version names its CA files;
# the files themselves live in that deployment's compose/certs and are easily
# left behind — then TLS to your internal hosts fails, or the import cannot
# reach the previous version's MongoDB.
for v in "$(env_value NODE_EXTRA_CA_CERTS)" "$(env_value MONGODB_URI | sed -n 's/.*[?&]tlsCAFile=\([^&]*\).*/\1/p')"; do
  case "${v}" in
    /certs/?*)
      [ -f "${COMPOSE_DIR}/certs/${v#/certs/}" ] \
        || advise "${v} is named (the previous version's settings) but compose/certs/${v#/certs/} is not here — copy it from the previous version's compose/certs" ;;
  esac
done

# ══ 4. Security posture ══════════════════════════════════════════════════════
step "Security"

EXECUTOR="$(env_value AGENT_EXECUTOR)"
case "${EXECUTOR:-off}" in
  off) ok "AGENT_EXECUTOR=off" ;;
  on|auto)
    fail "AGENT_EXECUTOR=${EXECUTOR} — no execution sandbox ships on-premise; set AGENT_EXECUTOR=off"
    detail "Off is the only supported value." ;;
  unsafe-host)
    fail "AGENT_EXECUTOR=unsafe-host would run model-authored commands on this server with no sandbox — set AGENT_EXECUTOR=off" ;;
  *)
    fail "AGENT_EXECUTOR=${EXECUTOR} is not a value the application accepts — set AGENT_EXECUTOR=off" ;;
esac

# What DEPLOYMENT_MODE=onprem refuses at boot.
case "$(env_value AUTH_DEMO_LOGIN)" in
  true|TRUE|True|1|t|T) fail "AUTH_DEMO_LOGIN is on — passwordless demo sign-in is refused on-premise; remove the line" ;;
esac
[ -n "$(env_value RESEND_API_KEY)" ] && fail "RESEND_API_KEY is set — it posts mail to a cloud API, which is refused on-premise; use SMTP_* against your own relay"
[ -n "$(env_value GOOGLE_CLIENT_ID)" ] && fail "GOOGLE_CLIENT_ID is set — Google sign-in is refused on-premise; use OIDC or LDAP"
{ [ -n "$(env_value STRIPE_SECRET_KEY)" ] || [ -n "$(env_value STRIPE_PRICE_PRO)" ]; } \
  && fail "STRIPE_* is set — billing is refused on-premise; the licence key (LICENSE_KEY) is verified offline"

TTL="$(env_value SESSION_TTL_HOURS)"
if [ -z "${TTL}" ]; then
  advise "SESSION_TTL_HOURS is unset — sign-ins last 720 h (30 days). Recommended: SESSION_TTL_HOURS=12"
elif [ "${TTL}" = "0" ]; then
  advise "SESSION_TTL_HOURS=0 — sessions never expire. Recommended: SESSION_TTL_HOURS=12"
elif is_uint "${TTL}" && [ "${TTL}" -gt 24 ]; then
  advise "SESSION_TTL_HOURS=${TTL} — a sign-in lasts $((TTL / 24)) day(s). Recommended: 12"
else
  ok "SESSION_TTL_HOURS=${TTL}"
fi

# The API reference at /api-docs (endpoint list, openapi.json, guides). Its
# switch was SWAGGER_ENABLED in the previous version; the application still reads that name
# while API_DOCS_ENABLED is unset.
API_DOCS_KEY=API_DOCS_ENABLED
API_DOCS="$(env_value API_DOCS_ENABLED)"
if [ -z "${API_DOCS}" ] && [ -n "$(env_value SWAGGER_ENABLED)" ]; then
  API_DOCS_KEY=SWAGGER_ENABLED
  API_DOCS="$(env_value SWAGGER_ENABLED)"
fi
case "${API_DOCS}" in
  false|FALSE|False|0|f|F) ok "${API_DOCS_KEY}=${API_DOCS} — the API reference (/api-docs) is not served" ;;
  *) advise "the API reference is ON at /api-docs and publishes the whole API surface — API_DOCS_ENABLED=false unless you are integrating" ;;
esac
if env_has_key SWAGGER_ENABLED; then
  if [ -n "$(env_value API_DOCS_ENABLED)" ]; then
    advise "SWAGGER_ENABLED is the old name of API_DOCS_ENABLED and is ignored while API_DOCS_ENABLED is set — delete the line"
  else
    advise "SWAGGER_ENABLED is the old name of API_DOCS_ENABLED, still read while API_DOCS_ENABLED is unset — rename the line to API_DOCS_ENABLED"
  fi
fi

case "$(env_value METRICS_ENABLED)" in
  true|1)
    if [ -z "$(env_value METRICS_TOKEN)" ]; then
      advise "METRICS_ENABLED is on but METRICS_TOKEN is empty — metrics stay off. Generate: openssl rand -hex 32"
    else
      ok "metrics on, behind a bearer token"
    fi ;;
esac

[ -n "$(env_value OWNER_EMAILS)" ] && advise "OWNER_EMAILS grants admin outside the app's audited role management — keep it empty"

BIND="$(env_value BIND_ADDRESS)"; BIND="${BIND:-127.0.0.1}"
case "${BIND}" in
  127.*|localhost|::1) ok "published on ${BIND} only — the reverse proxy on this host is the way in" ;;
  *) advise "BIND_ADDRESS=${BIND} — the plain-HTTP port is reachable beyond this host; firewall it to the proxy" ;;
esac

# ══ 5. Database ══════════════════════════════════════════════════════════════
step "Database (PostgreSQL ${PG_MAJOR})"

PROFILES="$(env_profiles)"
for p in $(printf '%s' "${PROFILES}" | tr ',' ' '); do
  case "${p}" in
    bundled-postgres|import-worker|jira-sync|replicas|bundled-redis) ;;
    bundled-mongo)
      fail "COMPOSE_PROFILES names bundled-mongo, the previous version's database — this version's is bundled-postgres"
      detail "Coming from the previous version with data: ./scripts/upgrade.sh $(release_version) --from-v1 converts the configuration (docs/08-UPGRADE.md)." ;;
    v1-mongo|v1-import)
      fail "COMPOSE_PROFILES names ${p} — the upgrade from the previous version starts it for the import itself; never list it here" ;;
    *) fail "COMPOSE_PROFILES names '${p}', which is not a profile — use bundled-postgres, jira-sync, import-worker, replicas and bundled-redis" ;;
  esac
done

DATABASE_URL="$(env_value DATABASE_URL)"
BUNDLED=0; profile_enabled bundled-postgres && BUNDLED=1
PG_IMAGE="$(postgres_image)"

# The image tag's major version: 17-alpine, 17.6, 17.6-bookworm all say 17.
PG_TAG="${PG_IMAGE##*:}"
PG_TAG_MAJOR="$(printf '%s' "${PG_TAG}" | sed -n 's/^\([0-9][0-9]*\).*/\1/p')"

if [ "${BUNDLED}" = "1" ] && [ -n "${DATABASE_URL}" ]; then
  fail "DATABASE_URL is set AND bundled-postgres is in COMPOSE_PROFILES — the bundled database would run unused"
  detail "Your own PostgreSQL: remove bundled-postgres from COMPOSE_PROFILES. The bundled one: comment out DATABASE_URL."
elif [ "${BUNDLED}" = "0" ] && [ -z "${DATABASE_URL}" ]; then
  fail "no database: bundled-postgres is not in COMPOSE_PROFILES and DATABASE_URL is not set"
  detail "Add bundled-postgres to COMPOSE_PROFILES, or set DATABASE_URL to your own PostgreSQL ${PG_MAJOR} — docs/16-EXTERNAL-DATABASES.md."
elif [ "${BUNDLED}" = "1" ]; then
  PUSER="$(pg_user)"; PDB="$(pg_db_name)"; PPASS="$(env_value POSTGRES_PASSWORD)"
  ok "bundled PostgreSQL (${PG_IMAGE}), database ${PDB}, role ${PUSER}"

  # A tag that is not PostgreSQL 17 either cannot open a volume another major
  # initialised, or is a schema nobody tested — and `latest` moves on its own.
  if [ -z "${PG_TAG_MAJOR}" ]; then
    fail "the PostgreSQL image tag is '${PG_TAG}' — pin major ${PG_MAJOR} (POSTGRES_VERSION=${POSTGRES_DEFAULT_TAG}, or a full 17.x tag)"
    detail "A data directory opens only under the major version that created it; a moving tag eventually changes it."
  elif [ "${PG_TAG_MAJOR}" != "${PG_MAJOR}" ]; then
    fail "POSTGRES_VERSION=${PG_TAG} is PostgreSQL ${PG_TAG_MAJOR} — TaskSense is built and tested on ${PG_MAJOR}"
  fi

  for key in POSTGRES_USER POSTGRES_DB; do
    value="$(env_value "${key}")"
    case "${value}" in
      *[!A-Za-z0-9_-]*) fail "${key}=${value} — use letters, digits, _ and - only: it goes into the connection string" ;;
    esac
  done

  # docker-compose.yml places the password inside the DATABASE_URL it builds
  # for the application. A character a URL reads as structure ends the
  # password there, and the application cannot even parse the address.
  case "${PPASS}" in
    "") fail "POSTGRES_PASSWORD is empty — the bundled database needs one. Generate:  openssl rand -hex 24" ;;
    *"<CHANGE_ME"*) fail "POSTGRES_PASSWORD is still the example's placeholder — generate one:  openssl rand -hex 24" ;;
    *[!A-Za-z0-9._~-]*)
      fail "POSTGRES_PASSWORD contains characters a connection string would have to encode — it is placed inside DATABASE_URL"
      detail "Use a hex password:  openssl rand -hex 24" ;;
    *) [ "${#PPASS}" -ge 16 ] || advise "POSTGRES_PASSWORD is ${#PPASS} characters — generate a longer one:  openssl rand -hex 24" ;;
  esac

  # PostgreSQL applies POSTGRES_USER / POSTGRES_PASSWORD only when it first
  # initialises its volume; a changed password in .env is then simply refused.
  if [ "${RUNTIME_OK}" = "1" ] && "${RUNTIME}" volume inspect "${POSTGRES_VOLUME}" >/dev/null 2>&1; then
    if container_running "${POSTGRES_CONTAINER}" && [ -n "${PPASS}" ]; then
      # The password travels in the environment (PGPASSWORD, named but not
      # valued here): anything on a command line is visible in `ps`.
      if PGPASSWORD="${PPASS}" "${RUNTIME}" exec -e PGPASSWORD "${POSTGRES_CONTAINER}" \
           psql -h 127.0.0.1 -U "${PUSER}" -d "${PDB}" -tAc 'select 1' >/dev/null 2>&1; then
        ok "the running bundled PostgreSQL accepts POSTGRES_USER / POSTGRES_PASSWORD"
      else
        fail "the existing bundled PostgreSQL does NOT accept POSTGRES_USER / POSTGRES_PASSWORD from .env"
        detail "They apply only when ${POSTGRES_VOLUME} is first created. Put the original values back —"
        detail "docs/10-TROUBLESHOOTING.md, \"password authentication failed\", has the reset procedure."
      fi
    else
      note "${POSTGRES_VOLUME} exists — it keeps the role and password it was created with; changing POSTGRES_PASSWORD now has no effect on it"
    fi
  fi
else
  case "${DATABASE_URL}" in
    postgres://*|postgresql://*) ok "your own PostgreSQL: $(uri_redacted "${DATABASE_URL}"), database $(pg_db_name)" ;;
    # Not echoed back: whatever it holds may include the password.
    *) fail "DATABASE_URL must start with postgres:// or postgresql://" ;;
  esac

  # An @ in the password must be %40: an unencoded one moves where the host
  # starts, and the application then dials a host made of half a password.
  DBU_REST="${DATABASE_URL#*://}"; DBU_REST="${DBU_REST%%\?*}"
  DBU_ATS="$(printf '%s' "${DBU_REST}" | tr -cd '@' | wc -c | tr -d ' ')"
  if [ "${DBU_ATS}" -gt 1 ]; then
    fail "DATABASE_URL has more than one @ before the host — percent-encode the password (@ is %40, / is %2F, : is %3A)"
  fi

  PH="$(uri_host "${DATABASE_URL}")"; PP="$(uri_port "${DATABASE_URL}" 5432)"
  if [ -z "${PH}" ]; then
    fail "DATABASE_URL names no host — the containers reach PostgreSQL over TCP: postgres://user:pass@host:5432/db"
  elif [ "${PH}" = "localhost" ] || [ "${PH#127.}" != "${PH}" ] || [ "${PH}" = "::1" ]; then
    fail "DATABASE_URL points at ${PH} — inside a container that is the container itself; use this host's address"
  elif [ "${PH}" = "host.docker.internal" ]; then
    advise "host.docker.internal resolves only on Docker Desktop — on a Linux server use this host's address"
  elif tcp_reachable "${PH}" "${PP}" 5; then
    ok "${PH}:${PP} accepts TCP connections from this host"
  else
    advise "cannot open a TCP connection to ${PH}:${PP} from this host — firewall, DNS, or the server's listen_addresses"
    detail "If only the container network is allowed through, this is expected."
  fi
  [ "${PP}" = "6432" ] && note "port 6432 is PgBouncer's — it must pool in SESSION mode; transaction pooling is not supported (docs/16-EXTERNAL-DATABASES.md)"

  DBU_QUERY=""
  case "${DATABASE_URL}" in *\?*) DBU_QUERY="&${DATABASE_URL#*\?}&" ;; esac
  SSLMODE="$(printf '%s' "${DBU_QUERY}" | sed -n 's/.*&sslmode=\([^&]*\)&.*/\1/p')"
  case "${SSLMODE}" in
    verify-full) ok "sslmode=verify-full — encrypted, and the server's name is checked against its certificate" ;;
    verify-ca)   note "sslmode=verify-ca — encrypted and signed by your CA; verify-full also checks the server's name" ;;
    require)     advise "sslmode=require encrypts but trusts any certificate — sslmode=verify-full&sslrootcert=/certs/<your CA>.pem" ;;
    *)           advise "DATABASE_URL does not require TLS (sslmode=${SSLMODE:-unset}) — across a network use sslmode=verify-full&sslrootcert=/certs/<your CA>.pem" ;;
  esac
  # The certificate files a URL names are paths INSIDE the container, where
  # compose/certs is mounted at /certs.
  for param in sslrootcert sslcert sslkey; do
    CF="$(printf '%s' "${DBU_QUERY}" | sed -n "s/.*&${param}=\([^&]*\)&.*/\1/p")"
    [ -n "${CF}" ] || continue
    case "${CF}" in
      system) [ "${param}" = "sslrootcert" ] && note "sslrootcert=system — the system's public roots, not an internal CA" ;;
      /certs/*)
        if [ -f "${COMPOSE_DIR}/certs/${CF#/certs/}" ]; then
          ok "${param} ${CF} is in compose/certs/"
        else
          fail "DATABASE_URL names ${param}=${CF}, but compose/certs/${CF#/certs/} does not exist"
          detail "Copy the file there — the containers see compose/certs as /certs."
        fi ;;
      *) fail "${param}=${CF} is not under /certs — the containers only see compose/certs, mounted at /certs" ;;
    esac
  done

  [ -n "$(env_value POSTGRES_PASSWORD)" ] && note "POSTGRES_PASSWORD is unused with your own PostgreSQL — leave it empty"
  if [ "${RUNTIME_OK}" = "1" ] && ! "${RUNTIME}" image inspect "${PG_IMAGE}" >/dev/null 2>&1; then
    note "backups of your PostgreSQL run pg_dump from ${PG_IMAGE} — install.sh fetches it"
  fi
  if [ -n "${PG_TAG_MAJOR}" ] && [ "${PG_TAG_MAJOR}" -lt "${PG_MAJOR}" ] 2>/dev/null; then
    fail "POSTGRES_VERSION=${PG_TAG} — backup.sh runs pg_dump from it, and an older pg_dump refuses a PostgreSQL ${PG_MAJOR} server"
  fi
fi

# The previous version's side of an upgrade: read by the import only, never by
# the application itself.
V1_URI="$(env_value MONGODB_URI)"
if [ -n "${V1_URI}" ] || [ -n "$(env_value MONGO_PASSWORD)" ]; then
  note "MONGO_* / MONGODB_* are read only by the import from the previous version (upgrade.sh --from-v1, import-v1.sh) — delete them once the upgrade is signed off"
  case "${V1_URI}" in
    ""|mongodb://*|mongodb+srv://*) ;;
    *) fail "MONGODB_URI (the previous version's database the import reads) must start with mongodb:// or mongodb+srv://" ;;
  esac
fi

# ══ 5b. API processes ════════════════════════════════════════════════════════
# One by default. Several with the replicas profile: TaskSense keeps sessions,
# sign-in tickets, rate-limit counters, live-update fan-out and the background
# queue in PostgreSQL, so the copies need nothing else — no Redis.
step "API processes"

REPLICAS_N=1
APP_REPLICAS_SET="$(env_value APP_REPLICAS)"
if profile_enabled replicas; then
  REPLICAS_N="${APP_REPLICAS_SET:-3}"
  if is_uint "${REPLICAS_N}" && [ "${REPLICAS_N}" -gt 20 ]; then
    fail "APP_REPLICAS=${REPLICAS_N} — at most 20 API processes are supported"
  fi
  if ! is_uint "${REPLICAS_N}" || [ "${REPLICAS_N}" -lt 1 ]; then REPLICAS_N=1; fi   # reported above

  # docker-compose.replicas.yml resets the app's name and port with `!reset`.
  if "${COMPOSE[@]}" version 2>&1 | grep -qi 'podman-compose'; then
    fail "the replicas profile needs Docker Compose ${COMPOSE_REPLICAS_MIN_VERSION}+ — podman-compose does not implement the !reset tag its override uses"
    detail "With Podman, install docker-compose ${COMPOSE_REPLICAS_MIN_VERSION}+ as its compose provider."
  elif [ -n "${CVER}" ] && ! version_ge "${CVER}" "${COMPOSE_REPLICAS_MIN_VERSION}"; then
    fail "${COMPOSE[*]} ${CVER} is too old for the replicas profile — ${COMPOSE_REPLICAS_MIN_VERSION} or newer is required (for the !reset tag)"
    detail "Upgrade the docker-compose-plugin package."
  fi

  if [ -n "${TP}" ] && is_uint "${TP}" && [ "${TP}" -lt 2 ]; then
    fail "TRUST_PROXY=${TP} with the replicas profile — the load balancer is a hop as well: 2 (your proxy and tasksense-lb), one more per load balancer in front of your proxy"
    detail "Too low, and every anonymous client shares one rate-limit bucket. Comment it out for 2."
  fi
  LB_PORT="$(env_value HTTP_PORT)"
  ok "${REPLICAS_N} API process(es) behind ${LB_CONTAINER} on ${BIND}:${LB_PORT:-3000}, TRUST_PROXY=${TP:-2}, sharing PostgreSQL"
  profile_enabled import-worker || note "no import worker: the copies run WORKER_ROLE=api, which never imports — add import-worker for imports"
else
  ok "one API process"
  if is_uint "${APP_REPLICAS_SET}" && [ "${APP_REPLICAS_SET}" -gt 1 ]; then
    fail "APP_REPLICAS=${APP_REPLICAS_SET} but the replicas profile is off — one API process would run"
    detail "Add replicas to COMPOSE_PROFILES (and WORKER_ROLE=api), or comment APP_REPLICAS out."
  fi
fi

# Redis: kept from the previous version for a possible later use, not used by
# TaskSense.
# Only what would stop the stack from starting is refused: the application
# still refuses a REDIS_URL that is not a redis:// URL, and the bundled Redis
# is built from BUNDLED_REDIS_PASSWORD.
RURL="$(env_value REDIS_URL)"
case "${RURL}" in
  ""|redis://*|rediss://*) ;;
  *) fail "REDIS_URL must start with redis:// or rediss:// — the application refuses anything else at boot (it does not use Redis otherwise)" ;;
esac
if bundled_redis_enabled; then
  if ! profile_enabled replicas; then
    advise "bundled-redis is in COMPOSE_PROFILES without replicas — it is part of the replicas topology only, and TaskSense does not use it"
  else
    RPASS="$(env_value BUNDLED_REDIS_PASSWORD)"
    case "${RPASS}" in
      "") fail "BUNDLED_REDIS_PASSWORD is empty — the bundled Redis does not start without one. Generate: openssl rand -hex 24 (or remove bundled-redis: TaskSense does not use it)" ;;
      *[!A-Za-z0-9._~-]*)
        fail "BUNDLED_REDIS_PASSWORD contains characters a connection string would have to encode — it is placed inside REDIS_URL"
        detail "Use a hex password:  openssl rand -hex 24" ;;
      *) note "bundled Redis ($(redis_image)) is on — optional, TaskSense does not use it" ;;
    esac
  fi
elif external_redis; then
  note "a Redis is configured (REDIS_URL / REDIS_SENTINELS / REDIS_CLUSTER_NODES) — kept from the previous version; TaskSense does not use it"
fi

# ══ 6. Workers ═══════════════════════════════════════════════════════════════
step "Workers"

ROLE="$(env_value WORKER_ROLE | tr '[:upper:]' '[:lower:]')"; ROLE="${ROLE:-all}"
if profile_enabled import-worker || profile_enabled replicas; then
  WHY="import-worker"; profile_enabled import-worker || WHY="replicas"
  profile_enabled import-worker && profile_enabled replicas && WHY="import-worker and replicas"
  if [ "${ROLE}" = "api" ]; then
    ok "${WHY} on, and the API runs with WORKER_ROLE=api"
  else
    fail "the ${WHY} profile is on but WORKER_ROLE=${ROLE} — set WORKER_ROLE=api"
    detail "With import-worker, an API in 'all' mode would run the same imports the worker runs; with replicas, every copy would."
  fi
  profile_enabled import-worker && ok "import worker: imports run in their own process"
else
  case "${ROLE}" in
    all) ok "no import worker — the API runs every workload itself (WORKER_ROLE=all)" ;;
    api)
      fail "WORKER_ROLE=api but neither import-worker nor replicas is in COMPOSE_PROFILES — nothing would run imports"
      detail "Add import-worker to COMPOSE_PROFILES, or set WORKER_ROLE=all." ;;
  esac
fi

RUNNER="$(env_value JIRA_SYNC_RUNNER | tr '[:upper:]' '[:lower:]')"; RUNNER="${RUNNER:-inline}"
if profile_enabled jira-sync; then
  if [ "${RUNNER}" = "external" ]; then
    ok "jira-sync on, and the API runs with JIRA_SYNC_RUNNER=external"
  else
    fail "the jira-sync profile is on but JIRA_SYNC_RUNNER=${RUNNER} — set JIRA_SYNC_RUNNER=external"
    detail "With both processes running the Jira sync, the API would do the work the sync worker exists to take off it."
  fi
else
  case "${RUNNER}" in
    inline) ok "Jira sync: in the API process (JIRA_SYNC_RUNNER=inline)" ;;
    external)
      fail "JIRA_SYNC_RUNNER=external but the jira-sync profile is off — nothing would run the Jira sync"
      detail "Add jira-sync to COMPOSE_PROFILES, or set JIRA_SYNC_RUNNER=inline." ;;
  esac
fi

# ── Disk and memory ──────────────────────────────────────────────────────────
DATA_ROOT=""
if [ "${RUNTIME_OK}" = "1" ]; then
  DATA_ROOT="$("${RUNTIME}" info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  [ -n "${DATA_ROOT}" ] || DATA_ROOT="$("${RUNTIME}" info --format '{{.Store.GraphRoot}}' 2>/dev/null || true)"
fi
ROOT_FREE=""
[ -n "${DATA_ROOT}" ] && ROOT_FREE="$(free_gb "${DATA_ROOT}")"
if [ -z "${ROOT_FREE}" ]; then
  DATA_ROOT="/"; ROOT_FREE="${DISK_GB}"
fi
VOLUMES_WHAT="uploads"; [ "${BUNDLED}" = "1" ] && VOLUMES_WHAT="PostgreSQL and uploads"
if [ "${ROOT_FREE}" -ge 20 ] 2>/dev/null; then
  ok "${ROOT_FREE} GB free under ${DATA_ROOT}, where the volumes live (${VOLUMES_WHAT})"
else
  advise "${ROOT_FREE} GB free under ${DATA_ROOT}, where the volumes live (${VOLUMES_WHAT}) — 20 GB is the minimum (docs/11-SIZING.md)"
fi

# Limits against the host, and heaps against their limits.
APP_MEM="$(size_to_mb "$(env_value APP_MEMORY_LIMIT)")"; APP_MEM="${APP_MEM:-2048}"
WORKER_MEM="$(size_to_mb "$(env_value WORKER_MEMORY_LIMIT)")"; WORKER_MEM="${WORKER_MEM:-4096}"
SYNC_MEM="$(size_to_mb "$(env_value SYNC_MEMORY_LIMIT)")"; SYNC_MEM="${SYNC_MEM:-2048}"
PG_MEM="$(size_to_mb "$(env_value POSTGRES_MEMORY_LIMIT)")"; PG_MEM="${PG_MEM:-2048}"
TOTAL_MB=$((APP_MEM * REPLICAS_N))
[ "${BUNDLED}" = "1" ] && TOTAL_MB=$((TOTAL_MB + PG_MEM))
profile_enabled import-worker && TOTAL_MB=$((TOTAL_MB + WORKER_MEM))
profile_enabled jira-sync && TOTAL_MB=$((TOTAL_MB + SYNC_MEM))
if profile_enabled replicas; then
  M="$(size_to_mb "$(env_value LB_MEMORY_LIMIT)")"; TOTAL_MB=$((TOTAL_MB + ${M:-512}))
  bundled_redis_enabled && { M="$(size_to_mb "$(env_value REDIS_MEMORY_LIMIT)")"; TOTAL_MB=$((TOTAL_MB + ${M:-512})); }
fi
if [ "${MEM_MB}" -gt 0 ] && [ "${TOTAL_MB}" -gt "${MEM_MB}" ]; then
  advise "the containers' memory limits add up to $((TOTAL_MB / 1024)) GB, more than this host's $((MEM_MB / 1024)) GB"
fi

# *_HEAP_MB is GOMEMLIMIT: the Go runtime's soft limit, where its garbage
# collector starts working harder. At or above the container's limit the
# kernel kills the process before the collector ever reacts.
heap_check() {  # heap_check HEAP_KEY default LIMIT_MB LIMIT_KEY label
  local heap; heap="$(env_value "$1")"; heap="${heap:-$2}"
  is_uint "${heap}" || return 0
  if [ "${heap}" -ge "$3" ]; then
    fail "$1=${heap} is not below ${4} ($3 MB) — it sets GOMEMLIMIT for the ${5}, which must stay under the container's limit (about 80% of it)"
  elif [ "${heap}" -gt $(( $3 * 90 / 100 )) ]; then
    advise "$1=${heap} is over 90% of the ${5}'s $3 MB limit — keep GOMEMLIMIT near 80%, or it is OOM-killed under load"
  fi
}
heap_check APP_HEAP_MB 1536 "${APP_MEM}" APP_MEMORY_LIMIT "API (and the migrate step)"
profile_enabled import-worker && heap_check WORKER_HEAP_MB 3072 "${WORKER_MEM}" WORKER_MEMORY_LIMIT "import worker"
profile_enabled jira-sync && heap_check SYNC_HEAP_MB 1536 "${SYNC_MEM}" SYNC_MEMORY_LIMIT "sync worker"
if [ "${BUNDLED}" = "1" ]; then
  SB="$(size_to_mb "$(env_value POSTGRES_SHARED_BUFFERS)")"
  if [ -n "${SB}" ] && [ "${SB}" -gt $(( PG_MEM * 40 / 100 )) ]; then
    advise "POSTGRES_SHARED_BUFFERS is more than 40% of POSTGRES_MEMORY_LIMIT — keep it near a quarter, or PostgreSQL is OOM-killed under load"
  fi
fi

# Every process keeps a pool of DB_MAX_CONNS and connections of its own beside
# it: an API process up to 7 (live updates: a pool of 3 and its LISTEN
# connection; the background queue's and the AI agent events' LISTEN
# connections; the scheduler's lock), the sync and import workers 1 (the
# scheduler's lock). The one-shot migrate holds 2 while it runs. All of it
# under the server's max_connections.
WORKERS=0
profile_enabled import-worker && WORKERS=$((WORKERS + 1))
profile_enabled jira-sync && WORKERS=$((WORKERS + 1))
if is_uint "${DBMAX}"; then
  BUDGET=$((REPLICAS_N * (DBMAX + 7) + WORKERS * (DBMAX + 1) + 2))
  HOW="${REPLICAS_N} API process(es) x (DB_MAX_CONNS ${DBMAX} + 7)"
  [ "${WORKERS}" -gt 0 ] && HOW="${HOW} + ${WORKERS} worker(s) x (DB_MAX_CONNS ${DBMAX} + 1)"
  HOW="${HOW} + 2 for the migrate step"
  if [ "${BUNDLED}" = "1" ]; then
    PGMAXC="$(env_value POSTGRES_MAX_CONNECTIONS)"; PGMAXC="${PGMAXC:-200}"
    if is_uint "${PGMAXC}" && [ "${BUDGET}" -gt "${PGMAXC}" ]; then
      advise "${HOW} = ${BUDGET} connections, more than POSTGRES_MAX_CONNECTIONS=${PGMAXC}"
    else
      ok "connection budget ${BUDGET} of max_connections ${PGMAXC}: ${HOW}"
    fi
  else
    note "your PostgreSQL's max_connections must allow ${BUDGET}: ${HOW}"
  fi
fi

# ══ 7. Images ════════════════════════════════════════════════════════════════
step "Images"

IMAGE_SET="$(env_value TASKSENSE_IMAGE)"
APP_IMG="$(app_image "${CHECK_VERSION}")"
if is_v1_image "${IMAGE_SET}"; then
  fail "TASKSENSE_IMAGE=${IMAGE_SET} is the previous version's image — this version's is ${DEFAULT_IMAGE}"
  detail "Remove the line (the default is right), or point it at your mirror's copy of ${DEFAULT_IMAGE}."
else
  ok "application: ${APP_IMG}"
  case "${IMAGE_SET}" in
    */tasksense) advise "TASKSENSE_IMAGE=${IMAGE_SET} ends in /tasksense, the previous version's name — make sure that path holds $(basename "${DEFAULT_IMAGE}")" ;;
  esac
fi
ok "database$([ "${BUNDLED}" = "1" ] || printf ' tools (pg_dump)'): ${PG_IMAGE}"
profile_enabled replicas && ok "load balancer: $(caddy_image)"

# A mirror for one image and Docker Hub for the rest: a host that needs the
# mirror usually cannot reach Docker Hub either.
case "$(registry_host)" in
  "${REGISTRY_HOST}"|docker.io) ;;
  *)
    [ -n "$(env_value POSTGRES_IMAGE)" ] || advise "TASKSENSE_IMAGE comes from your registry, but POSTGRES_IMAGE is unset — ${PG_IMAGE} is still fetched from Docker Hub"
    if profile_enabled replicas && [ -z "$(env_value CADDY_IMAGE)" ]; then
      advise "TASKSENSE_IMAGE comes from your registry, but CADDY_IMAGE is unset — the load balancer is still fetched from Docker Hub"
    fi ;;
esac

# ══ 8. Certificates ══════════════════════════════════════════════════════════
step "Certificates"

if [ ! -d "${COMPOSE_DIR}/certs" ]; then
  advise "compose/certs/ is missing — recreate it (it is mounted at /certs)"
else
  CERT_FILES=0
  for f in "${COMPOSE_DIR}"/certs/*.pem "${COMPOSE_DIR}"/certs/*.crt; do
    [ -f "${f}" ] || continue
    if grep -q 'BEGIN CERTIFICATE' "${f}"; then
      CERT_FILES=$((CERT_FILES + 1))
    elif ! grep -q 'PRIVATE KEY' "${f}"; then
      fail "compose/certs/$(basename "${f}") is not a PEM certificate (no BEGIN CERTIFICATE line)"
    fi
  done
  if [ "${CERT_FILES}" -gt 0 ]; then
    ok "${CERT_FILES} certificate file(s) in compose/certs — trusted by every container in addition to the system roots (SSL_CERT_DIR=/certs)"
  else
    note "compose/certs holds no certificate — outbound TLS trusts public CAs only"
  fi
fi

# ══ 9. Network ═══════════════════════════════════════════════════════════════
step "Network"

PORT="$(env_value HTTP_PORT)"; PORT="${PORT:-3000}"
PROBE_ADDR="${BIND}"; case "${PROBE_ADDR}" in 0.0.0.0|localhost|::) PROBE_ADDR=127.0.0.1 ;; esac
if is_uint "${PORT}" && tcp_reachable "${PROBE_ADDR}" "${PORT}" 2; then
  # The app in the default topology, the load balancer with replicas — either
  # is the stack itself, whichever topology this configuration is moving to.
  if [ "${RUNTIME_OK}" = "1" ] && { container_running "${APP_CONTAINER}" || container_running "${LB_CONTAINER}"; }; then
    ok "port ${PORT} is held by TaskSense itself — a restart or upgrade replaces it"
  else
    fail "port ${PORT} on ${PROBE_ADDR} is already in use — change HTTP_PORT or stop what is holding it"
  fi
else
  ok "port ${PORT} is free"
fi

# The stack's containers have fixed names. One left over from an earlier
# attempt or another product — a different Compose project, or a plain
# `docker run` — makes `up` fail halfway with "Conflict. The container name …
# is already in use", after the images were pulled and the volumes created.
# The previous version's containers are the same Compose project, so they are
# no clash.
if [ "${RUNTIME_OK}" = "1" ]; then
  CLASHES=0
  for name in "${POSTGRES_CONTAINER}" "${MIGRATE_CONTAINER}" "${APP_CONTAINER}" "${WORKER_CONTAINER}" "${SYNC_CONTAINER}" \
              "${LB_CONTAINER}" "${REDIS_CONTAINER}" "${MONGO_CONTAINER}"; do
    owner="$(container_project "${name}")" || continue
    [ "${owner}" = "${COMPOSE_PROJECT}" ] && continue
    CLASHES=$((CLASHES + 1))
    if [ "${owner}" = "-" ]; then from="not made by Compose"; else from="Compose project \"${owner}\""; fi
    fail "a container named ${name} already exists (${from}) — the stack cannot create its own. Keep it under another name: ${RUNTIME} rename ${name} ${name}-old"
  done
  [ "${CLASHES}" = "0" ] && ok "no other container holds the stack's names"
fi

check_registry

# ══ 10. Compose file ═════════════════════════════════════════════════════════
step "Compose file"

CFG_NAME="docker-compose.yml"
replicas_enabled && CFG_NAME="docker-compose.yml with docker-compose.replicas.yml"
if CFG_ERR="$(compose config -q 2>&1)"; then
  ok "${CFG_NAME} is valid with this configuration ($(compose config --services 2>/dev/null | tr '\n' ' '))"
else
  fail "compose cannot read the stack with this configuration:"
  printf '%s\n' "${CFG_ERR}" | sed 's/^/      /'
fi

summary
