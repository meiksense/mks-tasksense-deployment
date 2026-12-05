#!/usr/bin/env bash
#
# The database password ends up inside a URL. Generated passwords must survive it.
#
#   tests/database-url.sh
#
# compose/docker-compose.yml builds the connection string by substitution:
#
#   DATABASE_URL: postgres://${POSTGRES_USER}:${POSTGRES_PASSWORD}@postgres:5432/…
#
# The previous version learned what happens otherwise: its wizard generated the database
# password with `openssl rand -base64 24`, and base64 emits `+`, `/` and `=`. A
# URL reads `/` as structure, so the driver refused the whole string before
# opening a socket. Two in three generated passwords contained one, so most
# installations died at first boot, and the message named neither the setting
# nor the fact that we chose the value.
#
# Nothing caught it because the wizard cannot connect to a bundled database
# that does not exist yet. That is still true, and it is why this asks a
# different question — not "does it connect?" but "would the application even
# accept the address we built?".

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"
DRAWS="${DRAWS:-100}"

docker_usable || skip "no container daemon"

printf '\nPostgreSQL connection string\n\n'

# ── 1. what the generator produces ───────────────────────────────────────────
# Through ui_generate_secret itself, not a copy of it: the point is what the
# wizard generates, and a test that reimplemented the generator would pass
# while the wizard shipped something else.

# openssl is not in bash:5, and without it ui_generate_secret used to return an
# empty string — which every assertion below then passed, because an empty
# password makes a URL that parses. It refuses now, and the length check is
# here to catch the same shape of silence if it ever returns. The wizard's test
# image has openssl, so nothing is installed at run time.
wizard_test_image || skip "could not build ${WIZARD_TEST_IMAGE}"
PASSWORDS="$(docker run --rm -v "${ROOT}:/w:ro" -w /w -e DRAWS="${DRAWS}" "${WIZARD_TEST_IMAGE}" bash -c '
  . scripts/lib.sh
  . scripts/ui.sh
  # ui.sh restores the cursor on exit — an escape sequence that is not a password.
  trap - EXIT INT TERM
  for _ in $(seq 1 "${DRAWS}"); do ui_generate_secret uri 24; printf "\n"; done
')"

unsafe="$(printf '%s\n' "${PASSWORDS}" | grep -c '[]/:@?#[%+=]' || true)"
check "none of ${DRAWS} generated passwords contain a URL-reserved character" "0" "${unsafe}"

count="$(printf '%s\n' "${PASSWORDS}" | grep -c '^[0-9a-f]\{48\}$' || true)"
check "all ${DRAWS} are 48 hex characters, and none is empty" "${DRAWS}" "${count}"

# The old generator, for contrast — so this test documents what it is defending
# against rather than merely asserting the present behaviour.
OLD="$(for _ in $(seq 1 "${DRAWS}"); do openssl rand -base64 24 | tr -d '\n'; printf '\n'; done)"
old_unsafe="$(printf '%s\n' "${OLD}" | grep -c '[/+=]' || true)"
if [ "${old_unsafe}" -gt 0 ]; then
  printf '  \033[32m✓\033[0m for contrast: %s of %s base64 passwords contain a URL-reserved character\n' "${old_unsafe}" "${DRAWS}"
  PASS=$((PASS + 1))
else
  printf '  \033[31m✗\033[0m base64 produced nothing unsafe in %s draws — suspicious\n' "${DRAWS}"
  FAIL=$((FAIL + 1))
fi

# ── 2. the application's own verdict ─────────────────────────────────────────

if ! IMAGE="$(app_test_image)"; then
  printf '\n  \033[33mSKIPPED\033[0m the application check — %s is not here and REGISTRY_USERNAME / REGISTRY_TOKEN are not set.\n' "$(app_test_image_name)"
  printf '  Point at another build with TASKSENSE_TEST_IMAGE=… to run it.\n'
  finish
  exit $?
fi

# Ask the application — the configuration parser that validates DATABASE_URL
# before anything is connected to — with the URL exactly as compose builds it.
# No network: a URL it accepts then fails to connect, which is a different
# message from one it refuses to read.
verdict() {  # verdict <password> → "refused" or "accepted"
  local out
  out="$(docker run --rm --network none \
    -e DEPLOYMENT_MODE=onprem -e APP_ENV=production -e APP_URL=https://tasksense.acme.invalid \
    -e STORAGE_SECRET=0123456789abcdefghijABCDEFGHIJ0123456789 \
    -e DATABASE_URL="postgres://tasksense:$1@postgres:5432/tasksense?sslmode=disable" \
    --entrypoint tasksense-migrate "${IMAGE}" version 2>&1)"
  case "${out}" in
    *"invalid configuration"*) printf 'refused' ;;
    *) printf 'accepted' ;;
  esac
}

refused=0
for pw in $(printf '%s\n' "${PASSWORDS}" | head -10); do
  [ "$(verdict "${pw}")" = "accepted" ] || refused=$((refused + 1))
done
check "the application accepts every URL built from them" "0" "${refused}"

# And that it still refuses the shape that started this, so a green run here
# means the check works rather than that the check stopped looking.
check "and still refuses one with a base64 password in it" "refused" "$(verdict 'aB3+xY/9zQ==')"

finish
