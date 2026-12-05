#!/usr/bin/env bash
#
# A stand-in for the docker CLI, installed as `docker` by tests/helpers/common.sh.
#
# Every call is appended to $FAKE_LOG as its argv — the thing `ps` would show
# — so a test can assert both the order of operations and that no secret was
# ever passed as an argument. When the caller handed a credential over in the
# environment (TS_DATABASE_URL, TS_MONGO_URI, PGPASSWORD — named on the command
# line, valued only in the environment), that is recorded separately in
# $FAKE_LOG.env, so a test can tell "passed safely" from "not passed at all".
#
# Behaviour is steered by environment variables:
#   FAKE_COMPOSE_VERSION   what `compose version --short` reports (2.29.7)
#   FAKE_RUNNING           space-separated container names that are running —
#                          until a `stop` names them; `compose up` starts them again
#   FAKE_EXISTING          names of containers that exist but are not running
#   FAKE_APP_REPLICAS      space-separated ids of running copies of the app
#                          service (the replicas profile), which have no fixed
#                          name: what `compose ps -q … app` prints — until a
#                          `compose stop … app`; `compose up` starts them again
#   FAKE_DUMP_FAIL=1       pg_dump (and mongodump) fail
#   FAKE_SCHEMA_VERSION    the schema version the database starts at (12)
#   FAKE_PENDING           migrations `tasksense-migrate up` applies (0)
#   FAKE_BAD_VERSION       TASKSENSE_VERSION whose `migrate` / `up` fail
#   FAKE_BAD_STAGE         migrate | up — where that version fails (up); a
#                          failed migrate leaves the schema dirty, one version on
#   FAKE_PREBUILD          ok | fail | unsupported — what `tasksense-migrate
#                          prebuild` does (ok); every run is also logged as
#                          "prebuild with <the TASKSENSE_VERSION Compose would use>"
#   FAKE_IMAGE_RC          exit code of `image inspect` (0: present)
#   FAKE_VOLUMES           the volumes that exist, space-separated; unset, every
#                          `volume inspect` answers FAKE_VOLUME_RC (0: present)
#   FAKE_PG_AUTH_RC        exit code of psql in the bundled PostgreSQL (0)
#   FAKE_IMPORT_RC         "preflight:2 reconcile:2" — exit codes of the import's
#                          steps (all 0)
#   FAKE_REAL_DOCKER       the real CLI; `compose config` is passed to it

set -u
printf '%s\n' "$*" >> "${FAKE_LOG:?FAKE_LOG is not set}"
for var in TS_DATABASE_URL TS_MONGO_URI PGPASSWORD; do
  [ -n "${!var:-}" ] && printf '%s=%s\n' "${var}" "${!var}" >> "${FAKE_LOG}.env"
done

STOPPED="${FAKE_LOG}.stopped"
SCHEMA="${FAKE_LOG}.schema"

fake_dump() {  # fake_dump <bytes>
  if [ "${FAKE_DUMP_FAIL:-0}" = "1" ]; then echo "pg_dump: error: connection to server failed: FATAL: password authentication failed" >&2; exit 1; fi
  head -c "$1" /dev/urandom
}

# The schema the fake database is at: "<version> <dirty>".
schema_get() { if [ -f "${SCHEMA}" ]; then cat "${SCHEMA}"; else printf '%s false\n' "${FAKE_SCHEMA_VERSION:-12}"; fi; }
schema_set() { printf '%s %s\n' "$1" "$2" > "${SCHEMA}"; }

# The TASKSENSE_VERSION of the file compose was pointed at.
version_in() { sed -n 's/^TASKSENSE_VERSION=//p' "$1" 2>/dev/null | tail -n1; }

import_rc() {  # import_rc <step>
  local pair
  for pair in ${FAKE_IMPORT_RC:-}; do
    [ "${pair%%:*}" = "$1" ] && { printf '%s' "${pair#*:}"; return; }
  done
  printf '0'
}

compose_cmd() {
  local envf="" sub="" a v d
  local -a orig=("$@")
  while [ $# -gt 0 ]; do
    case "$1" in
      --env-file) envf="$2"; shift 2 ;;
      -f|-p|--project-directory|--profile) shift 2 ;;
      -*) shift ;;
      *) sub="$1"; shift; break ;;
    esac
  done
  local bad=0
  if [ -n "${FAKE_BAD_VERSION:-}" ] && [ -n "${envf}" ] && [ "$(version_in "${envf}")" = "${FAKE_BAD_VERSION}" ]; then bad=1; fi
  case "${sub}" in
    version)
      case " $* " in *" --short "*) printf '%s\n' "${FAKE_COMPOSE_VERSION:-2.29.7}" ;;
        *) printf 'Docker Compose version v%s\n' "${FAKE_COMPOSE_VERSION:-2.29.7}" ;; esac ;;
    config)
      if [ -n "${FAKE_REAL_DOCKER:-}" ]; then exec "${FAKE_REAL_DOCKER}" compose "${orig[@]}"; fi
      case " $* " in *" --services "*) printf 'migrate\napp\n' ;; esac ;;
    run)
      case " $* " in
        *" tasksense-migrate version"*)
          read -r v d <<< "$(schema_get)"
          printf 'schema version %s (dirty=%s)\n' "${v}" "${d}"
          return 0 ;;
        *" tasksense-migrate prebuild"*)
          # Compose's interpolation: the shell's TASKSENSE_VERSION outranks the env file.
          printf 'prebuild with %s\n' "${TASKSENSE_VERSION:-$(version_in "${envf}")}" >> "${FAKE_LOG}"
          case "${FAKE_PREBUILD:-ok}" in
            unsupported) echo 'migrate: unknown command "prebuild"' >&2; return 1 ;;
            fail) echo 'migrate: prebuild: 000058_search_words: index task_comments_text_words: ERROR: could not extend file: No space left on device (SQLSTATE 53100)' >&2; return 1 ;;
          esac
          read -r v d <<< "$(schema_get)"
          printf 'prebuild: schema version %s — pre-building for 000058_search_words\n' "${v}"
          printf 'prebuild: done in 2s — 4 built, 0 already there, 0 dropped and rebuilt, 0 left to up\n'
          return 0 ;;
        *" mongo-import "*)
          for a in preflight load reconcile; do
            case " $* " in *" mongo-import ${a} "*) return "$(import_rc "${a}")" ;; esac
          done
          return 0 ;;
      esac
      # `run --rm -T migrate`: tasksense-migrate up.
      read -r v d <<< "$(schema_get)"
      if [ "${bad}" = "1" ] && [ "${FAKE_BAD_STAGE:-up}" = "migrate" ]; then
        schema_set "$((v + 1))" true
        echo "migrate: migration 13 failed: ERROR: syntax error" >&2
        return 1
      fi
      schema_set "$((v + ${FAKE_PENDING:-0}))" false
      return 0 ;;
    up)
      [ "${bad}" = "1" ] && [ "${FAKE_BAD_STAGE:-up}" = "up" ] && { echo 'service "app" exited (1)' >&2; return 1; }
      : > "${STOPPED}"
      rm -f "${STOPPED}.app"
      return 0 ;;
    ps)
      if [ -n "${FAKE_APP_REPLICAS:-}" ] && [ ! -f "${STOPPED}.app" ]; then
        # shellcheck disable=SC2086  # one id per word, on purpose
        case " $* " in *" app "*) printf '%s\n' ${FAKE_APP_REPLICAS} ;; esac
      fi
      return 0 ;;
    stop)
      case " $* " in *" app "*) : > "${STOPPED}.app" ;; esac
      return 0 ;;
    exec)
      case "$*" in
        *pg_restore*|*mongorestore*) cat > /dev/null ;;
        *pg_dump*) fake_dump 16384 ;;
        *mongodump*) fake_dump 4096 ;;
      esac
      return 0 ;;
    *) return 0 ;;
  esac
}

case "${1:-}" in
  --version) echo "Docker version 27.3.1, build fake" ;;
  info)
    case "$*" in
      *Architecture*) echo x86_64 ;;
      *DockerRootDir*) echo / ;;
      *GraphRoot*) echo / ;;
    esac ;;
  compose) shift; compose_cmd "$@"; exit $? ;;
  volume)
    if [ "${2:-}" = "inspect" ]; then
      if [ -n "${FAKE_VOLUMES+set}" ]; then
        case " ${FAKE_VOLUMES} " in *" ${3:-} "*) exit 0 ;; *) exit 1 ;; esac
      fi
      exit "${FAKE_VOLUME_RC:-0}"
    fi ;;
  image) [ "${2:-}" = "inspect" ] && exit "${FAKE_IMAGE_RC:-0}" ;;
  container)
    name="${!#}"
    case " ${FAKE_RUNNING:-} " in *" ${name} "*) state=true ;; *) state=false ;; esac
    grep -qx "${name}" "${STOPPED}" 2>/dev/null && state=false
    case "$*" in
      *State.Running*) echo "${state}" ;;
      *com.docker.compose.project*)
        # FAKE_FOREIGN: "name=project" pairs ("name=" for a plain docker run)
        # — containers this stack did not make. A running one is the stack's.
        for pair in ${FAKE_FOREIGN:-}; do
          [ "${pair%%=*}" = "${name}" ] && { echo "${pair#*=}"; exit 0; }
        done
        [ "${state}" = "true" ] && { echo tasksense; exit 0; }
        exit 1 ;;
      *)
        # A plain inspect: does it exist at all?
        [ "${state}" = "true" ] && exit 0
        case " ${FAKE_RUNNING:-} ${FAKE_EXISTING:-} " in *" ${name} "*) exit 0 ;; esac
        exit 1 ;;
    esac ;;
  load)
    archive="${3:-}"
    case "$(basename "${archive}")" in
      *mongo*) echo "Loaded image: mongo:7" ;;
      *postgres*) echo "Loaded image: postgres:17-alpine" ;;
      *caddy*) echo "Loaded image: caddy:2.10-alpine" ;;
      *redis*) echo "Loaded image: redis:7-alpine" ;;
      *) echo "Loaded image: registry.meiksense.com/tasksense/mks-tasksense:${FAKE_LOADED_VERSION:-1.1.0}" ;;
    esac ;;
  exec)
    case "$*" in
      *psql*" select 1"*|*"psql -h 127.0.0.1"*"-tAc"*) exit "${FAKE_PG_AUTH_RC:-0}" ;;
      *psql*) echo "PostgreSQL 17.6 (fake)" ;;
    esac ;;
  run)
    case "$*" in
      *pg_restore*|*mongorestore*) cat > /dev/null ;;
      *pg_dump*) fake_dump 16384 ;;
      *mongodump*) fake_dump 4096 ;;
      *"--entrypoint tar"*) head -c 2048 /dev/urandom ;;
      *"tar xz"*) cat > /dev/null ;;
    esac ;;
  stop)
    shift
    for a in "$@"; do case "${a}" in -t|[0-9]*) ;; *) printf '%s\n' "${a}" >> "${STOPPED}" ;; esac; done ;;
  *) : ;;   # pull, tag, push, login, logout, rm, logs, stats: succeed quietly
esac
exit 0
