#!/usr/bin/env bash
#
# Bundles what support needs to diagnose a problem, with secrets removed.
#
#   ./scripts/collect-diagnostics.sh
#
# Collects: versions, container status, resource usage, recent logs of every
# service (app — every copy —, sync, worker, migrate, postgres, lb, redis, and
# the previous version's MongoDB and import when an upgrade from it left them
# behind), the
# schema version (`tasksense-migrate version`), the bundled PostgreSQL's
# version and size, the preflight report, and your configuration with every
# secret replaced by <redacted>.
# Review the archive before sending it — it is a plain tarball you can open.
#
# It does NOT include your database, uploaded files, or any task content. The
# application image has no shell (it is distroless), so nothing is collected
# from inside it: what it has to say is in its logs.

# shellcheck source=lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

detect_runtime

STAMP="$(date -u +%Y%m%d-%H%M%SZ)"
STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT
OUT="${ROOT_DIR}/tasksense-diagnostics-${STAMP}.tar.gz"

step "Collecting"

# A configuration of the previous version is reported, not refused: a stuck upgrade is
# exactly when this runs.
DB_DESC="$(if env_is_v1; then echo "the previous version's configuration (MongoDB) — not converted yet"
  elif bundled_postgres_enabled; then echo "bundled PostgreSQL ($(postgres_image))"
  else uri_redacted "$(env_value DATABASE_URL)"; fi)"

{
  echo "collected: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "host:      $(hostname)"
  echo "kernel:    $(uname -a)"
  echo "runtime:   $("${RUNTIME}" --version 2>&1 | head -n1)"
  echo "compose:   $("${COMPOSE[@]}" version 2>&1 | head -n1)"
  echo "version:   $(env_value TASKSENSE_VERSION 2>/dev/null) ($(app_image 2>/dev/null))"
  echo "profiles:  $(env_profiles 2>/dev/null)"
  echo "database:  ${DB_DESC}"
  echo "roles:     WORKER_ROLE=$(env_value WORKER_ROLE) JIRA_SYNC_RUNNER=$(env_value JIRA_SYNC_RUNNER)"
  echo "redis:     $(if external_redis; then echo "configured (not used by TaskSense)"; elif replicas_enabled && bundled_redis_enabled; then echo "bundled (not used by TaskSense)"; else echo none; fi)"
  echo "upgrade:   $(recorded_previous_version 2>/dev/null | head -n1)$( [ -f "${STATE_FILE}" ] && grep -q '^from-v1=' "${STATE_FILE}" && echo " (from the previous version)")"
  echo
  echo "== running version =="
  running_version || echo "(unreachable)"
  echo
  echo "== health =="
  curl -fsS --max-time 5 "$(health_url)" 2>&1 || echo "(unreachable)"
  echo
  echo "== disk =="
  df -h 2>/dev/null || true
  echo
  echo "== memory =="
  free -h 2>/dev/null || vm_stat 2>/dev/null || true
  echo
  echo "== volumes =="
  for v in "${APP_VOLUME}" "${POSTGRES_VOLUME}" "${MONGO_VOLUME}"; do
    if "${RUNTIME}" volume inspect "${v}" >/dev/null 2>&1; then echo "${v}: present"; else echo "${v}: absent"; fi
  done
} > "${STAGE}/system.txt" 2>&1
ok "system information"

compose ps -a > "${STAGE}/containers.txt" 2>&1 || true
"${RUNTIME}" stats --no-stream >> "${STAGE}/containers.txt" 2>&1 || true
ok "container status"

# Logs by container where the name is fixed: a service whose profile was
# switched off since is no longer in the project, and its log is often the
# interesting one. With the replicas profile `logs app` interleaves every copy,
# each line prefixed with the container it came from (tasksense-app-1, -2 …).
compose logs --tail 2000 app > "${STAGE}/app.log" 2>&1 || true
for name in "${MIGRATE_CONTAINER}" "${SYNC_CONTAINER}" "${WORKER_CONTAINER}" "${POSTGRES_CONTAINER}" \
            "${LB_CONTAINER}" "${REDIS_CONTAINER}" "${MONGO_CONTAINER}" tasksense-mongo-import; do
  container_exists "${name}" || continue
  "${RUNTIME}" logs --tail 2000 "${name}" > "${STAGE}/${name#tasksense-}.log" 2>&1 || true
done
ok "logs (last 2000 lines per container)"

# The schema version — the first question on any upgrade ticket — asked with
# the configured version's image. `version` changes nothing, and the URL with
# its password never reaches the output.
if [ -f "${ENV_FILE}" ] && ! env_is_v1; then
  compose run --rm -T migrate tasksense-migrate version > "${STAGE}/migrations.txt" 2>&1 || true
  NO_COLOR=1 "${SCRIPT_DIR}/preflight.sh" --offline > "${STAGE}/preflight.txt" 2>&1 || true
  ok "schema version and preflight report"
fi

# The bundled database's own view: version, size, connections. Inside its
# container, which has psql; the password comes from the container's own
# environment, never a command line.
if [ -f "${ENV_FILE}" ] && bundled_postgres_enabled && container_running "${POSTGRES_CONTAINER}"; then
  # shellcheck disable=SC2016  # expanded inside the container
  "${RUNTIME}" exec "${POSTGRES_CONTAINER}" sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -X -A -c "select version();" -c "select pg_size_pretty(pg_database_size(current_database())) as database_size;" -c "select state, count(*) from pg_stat_activity where datname = current_database() group by state;" -c "select setting as max_connections from pg_settings where name = '"'"'max_connections'"'"';"' \
    > "${STAGE}/postgres.txt" 2>&1 || true
  ok "PostgreSQL version and size"
fi

# Redact anything that looks like a credential. Allowlist by key name rather
# than pattern-matching values: a password can look like anything, but the key
# it sits under is predictable. Named on top of the pattern, the ones whose
# names would not match it (DATABASE_URL, MONGODB_URI, REDIS_URL…).
if [ -f "${ENV_FILE}" ]; then
  # Second expression: the connection strings, whole — they carry user names
  # and hosts as well as passwords. Third: credentials embedded in any other
  # URL, which no key name matches.
  sed -E -e 's/^([A-Z_]*(PASSWORD|SECRET|TOKEN|KEY|PASS)[A-Z_]*)=.*/\1=<redacted>/' \
         -e 's/^(DATABASE_URL|MONGODB_URI|REDIS_[A-Z_]*|LICENSE_KEY)=.+/\1=<redacted>/' \
         -e 's#(://)[^@/[:space:]]+@#\1<redacted>@#g' \
      "${ENV_FILE}" > "${STAGE}/env.redacted"
  ok "configuration (secrets redacted)"

  if grep -qE '=<redacted>' "${STAGE}/env.redacted"; then
    note "$(grep -cE '=<redacted>' "${STAGE}/env.redacted") value(s) redacted"
  fi
fi

tar czf "${OUT}" -C "${STAGE}" .
chmod 600 "${OUT}"

step "Done"
ok "${OUT}"
cat <<EOF

  Please review it before sending — logs can contain user names, email
  addresses and task titles:

    tar tzf ${OUT}
    tar xzOf ${OUT} ./env.redacted

  Send to your support contact with a description of what you expected and
  what happened instead.
EOF
