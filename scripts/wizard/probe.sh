#!/usr/bin/env bash
#
# Live checks, run before anything is installed.
#
#   scripts/wizard/probe.sh <candidate.env>
#
# Also sourceable, which is how the wizard uses it: probe_run leaves the names
# of the checks that failed in PROBE_FAILED, so the installer can offer to go
# back to exactly that section rather than making somebody repeat all nine.
#
# ── Why this runs inside the image ───────────────────────────────────────────
#
# The checks are the application's own code: `tasksense-migrate version`
# loads the configuration with the same parser the server uses — which refuses
# a bad value and names it — and then connects to the database with the same
# driver, the same TLS settings and the same /certs the server will. A checker
# written here in bash, with psql or openssl s_client, would be testing
# something adjacent to what the application does: its own idea of TLS
# verification, its own idea of how a URL is decoded. It could pass while the
# real thing fails, and a green check that lies is worse than no check — it
# moves the investigation to where the fault is not.
#
# `version` reads the schema bookkeeping and changes nothing: an empty
# database answers "schema version 0".
#
# What the image cannot check from here — the mail relay, the OIDC issuer,
# LDAP — is tested in the application itself (Admin), once it runs.
#
# The cost is that this step needs the image pulled first, which is why it comes
# after the pull rather than straight after the questions.

# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib.sh"
# shellcheck source=../ui.sh
. "${SCRIPT_DIR}/ui.sh"

PROBE_FAILED=()

probe_image() {
  local image version
  image="$(sed -n 's/^TASKSENSE_IMAGE=//p' "$1" | tail -n1)"
  version="$(sed -n 's/^TASKSENSE_VERSION=//p' "$1" | tail -n1)"
  printf '%s:%s' "${image:-${DEFAULT_IMAGE}}" "${version:-latest}"
}

# The candidate .env holds site settings. The stack settings — the ones compose
# supplies rather than the operator — have to be added or the configuration
# parser rejects the file before any check can run.
probe_env_file() {
  local candidate="$1" out="$2" url
  url="$(sed -n 's/^DATABASE_URL=//p' "${candidate}" | tail -n1)"

  : > "${out}"
  chmod 600 "${out}"
  grep -v -e '^DATABASE_URL=' -e '^DEPLOYMENT_MODE=' -e '^APP_ENV=' -e '^PORT=' "${candidate}" >> "${out}"
  {
    printf 'DEPLOYMENT_MODE=onprem\n'
    printf 'APP_ENV=production\n'
    printf 'PORT=3000\n'
    printf 'SSL_CERT_DIR=/certs\n'
    printf 'MIGRATE_ON_START=false\n'
    # What compose would supply too: CORS defaults to APP_URL there.
    grep -q '^CORS_ALLOWED_ORIGINS=.' "${candidate}" \
      || printf 'CORS_ALLOWED_ORIGINS=%s\n' "$(sed -n 's/^APP_URL=//p' "${candidate}" | tail -n1)"
    if [ -n "${url}" ]; then
      printf 'DATABASE_URL=%s\n' "${url}"
    else
      # The bundled database does not exist yet — the installer creates it.
      # The address compose would give the application, so the configuration
      # parses; the connection is not attempted (see probe_run).
      printf 'DATABASE_URL=postgres://placeholder:placeholder@postgres:5432/tasksense?sslmode=disable\n'
    fi
  } >> "${out}"
}

# An image without tasksense-migrate is not one of TaskSense 1.1.0 or later
# (the previous version's image has none). Installing it is not
# this wizard's business, but saying why the checks did not run is.
probe_supported() {
  "${RUNTIME}" image inspect "$1" >/dev/null 2>&1 || return 1
  "${RUNTIME}" run --rm --network none --entrypoint tasksense-migrate "$1" --help >/dev/null 2>&1
  # Usage errors exit 1; a missing binary is the runtime's 126/127.
  case "$?" in 126|127) return 1 ;; esac
  return 0
}

# One run of `tasksense-migrate version` against the candidate. Its output
# goes to PROBE_OUT; the exit code is the migrate tool's.
PROBE_OUT=""
probe_migrate() {
  local image="$1" envfile="$2" rc=0
  local -a args=(run --rm --env-file "${envfile}")
  # As in the real deployment: compose/certs, read-only, at /certs — so an
  # sslrootcert=/certs/… in the URL resolves exactly as it will.
  [ -d "${COMPOSE_DIR}/certs" ] && args+=(-v "${COMPOSE_DIR}/certs:/certs:ro")
  case "$(sed -n 's/^DATABASE_URL=//p' "${envfile}" | tail -n1)" in
    *host.docker.internal*) args+=(--add-host host.docker.internal:host-gateway) ;;
  esac
  args+=(--entrypoint tasksense-migrate "${image}" version)
  PROBE_OUT="$("${RUNTIME}" "${args[@]}" 2>&1)" || rc=$?
  return "${rc}"
}

# probe_run <candidate.env>
# shellcheck disable=SC2034  # PROBE_FAILED is read by wizard/install.sh
probe_run() {
  local candidate="$1" image envfile rc
  PROBE_FAILED=()

  detect_runtime
  image="$(probe_image "${candidate}")"
  envfile="$(mktemp)"
  # The candidate holds the storage secret and the database password, so the
  # copy the container reads is no more readable than the original.
  probe_env_file "${candidate}" "${envfile}"

  if ! probe_supported "${image}"; then
    warn "${image} has no tasksense-migrate — it is not an image of TaskSense 1.1.0 or later, so nothing could be checked"
    note "the installation will go ahead; a wrong database setting will show at the first start instead"
    rm -f "${envfile}"
    return 0
  fi

  rc=0; probe_migrate "${image}" "${envfile}" || rc=$?
  rm -f "${envfile}"

  # Every problem the parser found, at once, naming each setting. Nothing was
  # connected to: the configuration was refused first.
  case "${PROBE_OUT}" in
    *"invalid configuration"*)
      printf '%s\n' "${PROBE_OUT}" | sed '/^$/d;s/^migrate: //;s/^/  /'
      warn "the configuration itself was rejected — no connection was attempted"
      PROBE_FAILED=(configuration)
      return 1 ;;
  esac
  ok "the configuration is one the application accepts"

  if ! grep -q '^DATABASE_URL=.' "${candidate}"; then
    note "the bundled PostgreSQL is created by the install — nothing to connect to yet"
    return 0
  fi

  # Your own PostgreSQL: reached, authenticated, TLS verified, schema read.
  if [ "${rc}" = "0" ]; then
    ok "your PostgreSQL answers: $(printf '%s' "${PROBE_OUT}" | sed -n 's/^\(schema version [0-9]*\).*/\1/p' | head -n1) — $(uri_redacted "$(sed -n 's/^DATABASE_URL=//p' "${candidate}" | tail -n1)")"
    case "${PROBE_OUT}" in
      *"dirty=true"*) warn "its schema is marked dirty: a migration stopped half-way — docs/10-TROUBLESHOOTING.md" ;;
    esac
    return 0
  fi
  printf '%s\n' "${PROBE_OUT}" | sed '/^$/d;s/^migrate: //;s/^/  /'
  case "${PROBE_OUT}" in
    *"password authentication failed"*) note "the server refused the role or password in DATABASE_URL (percent-encode / : @ ? # [ ] % in it)" ;;
    *"certificate"*|*"x509"*|*"tls"*|*"TLS"*) note "TLS: the CA named by sslrootcert= must be in compose/certs, and the host name in the URL must be on the server's certificate" ;;
    *"does not exist"*) note "the database (or role) named in DATABASE_URL does not exist on that server — your DBA creates it" ;;
    *"no such host"*|*"connection refused"*|*"timeout"*) note "not reachable from a container on this host — firewall, DNS, or the server's listen_addresses / pg_hba.conf" ;;
  esac
  PROBE_FAILED=(database)
  return 1
}

# Executed rather than sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  [ -n "${1:-}" ] || die "usage: probe.sh <candidate.env>"
  probe_run "$1"
fi
