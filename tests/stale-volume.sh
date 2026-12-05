#!/usr/bin/env bash
#
# Reinstalling over an old database volume.
#
#   tests/stale-volume.sh
#
# PostgreSQL applies POSTGRES_USER and POSTGRES_PASSWORD exactly once, when it
# first initialises its data directory. Every later start ignores them. So the
# second attempt at an install — with a new password, against the first
# attempt's volume — fails with:
#
#   FATAL: password authentication failed for user "tasksense"
#
# which is true and useless. The password in .env really is the password, and it
# really is refused. Nothing in that sentence mentions a volume, and the volume
# is the whole story.
#
# The first case here is the behaviour, checked against a real postgres:17. The
# rest check that we say so.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

docker_usable || skip "no container daemon (needs postgres:17-alpine and bash:5)"

printf '\nreinstalling over an old database volume\n\n'

PASS=0
FAIL=0
check() {
  if [ "$2" = "$3" ]; then printf '  \033[32m✓\033[0m %s\n' "$1"; PASS=$((PASS + 1))
  else printf '  \033[31m✗\033[0m %s\n      expected: %s\n      actual:   %s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1)); fi
}

VOL=tasksense-test-stale-vol
cleanup() { docker rm -f ts-stale >/dev/null 2>&1; docker volume rm -f "${VOL}" >/dev/null 2>&1; }
trap cleanup EXIT
cleanup

# ── 1. the behaviour itself ──────────────────────────────────────────────────
# Asserted rather than assumed. If a future postgres image starts honouring a
# changed password, the warning below becomes wrong and should be removed —
# this is what would tell us.

start_pg() {  # start_pg <password> — as docker-compose.yml runs it: scram for every connection
  docker run -d --name ts-stale -v "${VOL}:/var/lib/postgresql/data" \
    -e POSTGRES_USER=tasksense -e POSTGRES_PASSWORD="$1" -e POSTGRES_DB=tasksense \
    -e POSTGRES_INITDB_ARGS="--auth-host=scram-sha-256 --auth-local=scram-sha-256" \
    postgres:17-alpine >/dev/null 2>&1
  for _ in $(seq 1 40); do
    docker exec ts-stale pg_isready -h 127.0.0.1 -U tasksense -d tasksense >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
signs_in() {  # signs_in <password> — over TCP, as the application connects
  docker exec -e PGPASSWORD="$1" ts-stale psql -h 127.0.0.1 -U tasksense -d tasksense -tAc 'select 1' >/dev/null 2>&1
}

docker volume create "${VOL}" >/dev/null
start_pg first-password
docker rm -f ts-stale >/dev/null 2>&1

# Same volume, new password — exactly what a second install attempt does.
start_pg second-password

check "the new password is refused by the existing volume" "refused" \
  "$(signs_in second-password && echo accepted || echo refused)"
check "and the one it was created with still works" "accepted" \
  "$(signs_in first-password && echo accepted || echo refused)"

cleanup

# ── 2. that we notice ────────────────────────────────────────────────────────

out="$(docker run --rm -v "${ROOT}:/w:ro" -w /w -e POSTGRES_VOLUME="${VOL}" bash:5 bash -c '
  {
    echo "#!/usr/bin/env bash"
    echo "case \"\$1 \$2\" in"
    echo "  \"compose version\") exit 0 ;;"
    echo "  \"volume inspect\") exit 0 ;;"   # pretend the volume is there
    echo "esac"
    echo "exit 0"
  } > /tmp/docker && chmod +x /tmp/docker && export PATH=/tmp:$PATH
  . scripts/lib.sh
  detect_runtime
  if postgres_volume_exists; then echo "FOUND"; fi
  explain_stale_postgres_volume
' 2>&1)"

check "the volume is detected" "1" "$(printf '%s' "${out}" | grep -c '^FOUND$')"
# Matched against the text with its line breaks removed: the message is wrapped
# for a terminal, and a phrase that reads as one sentence is not one line.
FLAT="$(printf '%s' "${out}" | tr '\n' ' ' | tr -s ' ')"
check "the explanation names the cause, not the symptom" "1" \
  "$(printf '%s' "${FLAT}" | grep -c 'only when it first initialises its data directory')"
check "and gives the command that removes it" "1" \
  "$(printf '%s' "${out}" | grep -c "volume rm ${VOL}")"
check "and says the previous version's database is not touched by it" "1" \
  "$(printf '%s' "${FLAT}" | grep -c 'tasksense-mongo-data among them, are not touched')"
check "and covers the case where the data is wanted" "1" \
  "$(printf '%s' "${out}" | grep -c 'original password back')"

# Absent volume, no noise: most installs are on a clean host and must not be
# told about a problem they do not have.
out="$(docker run --rm -v "${ROOT}:/w:ro" -w /w -e POSTGRES_VOLUME=definitely-not-here bash:5 bash -c '
  {
    echo "#!/usr/bin/env bash"
    echo "case \"\$1 \$2\" in"
    echo "  \"compose version\") exit 0 ;;"
    echo "  \"volume inspect\") exit 1 ;;"
    echo "esac"
    echo "exit 0"
  } > /tmp/docker && chmod +x /tmp/docker && export PATH=/tmp:$PATH
  . scripts/lib.sh
  detect_runtime
  if postgres_volume_exists; then echo "FOUND"; else echo "ABSENT"; fi
' 2>&1)"
check "and says nothing when there is no volume" "1" "$(printf '%s' "${out}" | grep -c '^ABSENT$')"

# Your own PostgreSQL: there is no volume of ours, and the credentials of
# somebody else's server are not ours to explain.
out="$(docker run --rm -v "${ROOT}:/w:ro" -w /w -e POSTGRES_VOLUME="${VOL}" bash:5 bash -c '
  {
    echo "#!/usr/bin/env bash"
    echo "case \"\$1 \$2\" in"
    echo "  \"compose version\") exit 0 ;;"
    echo "  \"volume inspect\") exit 0 ;;"
    echo "esac"
    echo "exit 0"
  } > /tmp/docker && chmod +x /tmp/docker && export PATH=/tmp:$PATH
  printf "COMPOSE_PROFILES=jira-sync\nDATABASE_URL=postgres://u:p@pg.acme.invalid/tasksense\n" > /tmp/own.env
  export TASKSENSE_ENV_FILE=/tmp/own.env
  . scripts/lib.sh
  detect_runtime
  if postgres_volume_exists; then echo "FOUND"; else echo "ABSENT"; fi
' 2>&1)"
check "nor with your own PostgreSQL" "1" "$(printf '%s' "${out}" | grep -c '^ABSENT$')"

printf '\n  %s passed, %s failed\n\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
