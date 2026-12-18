#!/usr/bin/env bash
#
# Does .env.example actually work?
#
#   tests/env-example.sh
#
# A value in the example the application does not accept — a log level it has
# no name for, say — means the file we tell operators to copy produces a
# system that will not start, and the wizard, which renders from that file,
# produces the same. Something has to compare the two.
#
# Only the image can tell: the only authority on which values are valid is the
# application's configuration parser, and that is in the image. So this asks
# the image — the version compose/.env.example pins — through
# `tasksense-migrate version`, which loads the whole configuration exactly as
# the server does and refuses an invalid one, naming every problem, before it
# connects to anything. Run with no network, a configuration it accepts fails
# only at the connection, which is a different message.
#
# It needs that image, and skips loudly rather than quietly when it is not here
# and there is no REGISTRY_USERNAME + REGISTRY_TOKEN to pull it with — a
# credential-gated test that silently passes is worse than no test.

set -uo pipefail

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

docker_usable || skip "no container daemon"

printf '\n.env.example against the application it configures\n\n'

IMAGE="$(app_test_image)" || skip "$(app_test_image_name) is not on this host and REGISTRY_USERNAME / REGISTRY_TOKEN are not set.
  Set both (a pull-only robot account), or point at another build:  TASKSENSE_TEST_IMAGE=... tests/env-example.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

verdict() {  # verdict <name> <rc> <output>
  if [ "$2" = "0" ]; then printf '  \033[32m✓\033[0m %s\n' "$1"; PASS=$((PASS + 1))
  else printf '  \033[31m✗\033[0m %s\n%s\n' "$1" "$(printf '%s' "$3" | sed 's/^/      /')"; FAIL=$((FAIL + 1)); fi
}

# What compose supplies on top of the file (docker-compose.yml's stack
# settings, and the DATABASE_URL it builds for the bundled database).
stack_settings() {
  printf 'DEPLOYMENT_MODE=onprem\nAPP_ENV=production\nPORT=3000\n'
  printf 'DATABASE_URL=postgres://tasksense:placeholder@postgres:5432/tasksense?sslmode=disable\n'
  printf 'TMPDIR=/app/data/tmp\nSTORAGE_LOCAL_ROOT=/app/data/uploads\nBACKUP_DIR=/app/data/backups\n'
  printf 'SSL_CERT_DIR=/certs\nMIGRATE_ON_START=false\nGOMEMLIMIT=1536MiB\n'
}
STACK_KEYS='^(DEPLOYMENT_MODE|APP_ENV|PORT|DATABASE_URL|TMPDIR|STORAGE_LOCAL_ROOT|BACKUP_DIR|SSL_CERT_DIR|MIGRATE_ON_START|GOMEMLIMIT)='

# Would the application start on this file? 0 when the parser accepts it.
accepts() {  # accepts <env-file> → sets OUT
  OUT="$(docker run --rm --network none --env-file "$1" --entrypoint tasksense-migrate "${IMAGE}" version 2>&1)"
  case "${OUT}" in *"invalid configuration"*) return 1 ;; esac
  return 0
}

# The example with its <CHANGE_ME_…> values filled in, plus what compose
# supplies. Everything else exactly as shipped — the point is to catch a
# default that cannot be used, not to test our own filling-in.
fixture_env "${WORK}/example.env"
grep -Ev "${STACK_KEYS}" "${WORK}/example.env" > "${WORK}/answers.env"
cp "${WORK}/answers.env" "${WORK}/example.env"
stack_settings >> "${WORK}/example.env"

rc=0; accepts "${WORK}/example.env" || rc=1
verdict "every value in .env.example is one the application accepts" "${rc}" "${OUT}"

# And the file the wizard writes, which is rendered from the example and so
# inherits anything wrong with it. The renderer needs bash 4; on a Mac's bash
# 3.2 it runs in bash:5 instead.
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  TASKSENSE_ENV_FILE="${WORK}/answers.env" "${ROOT}/scripts/wizard/configure.sh" \
    --render-only "${WORK}/rendered.env" >/dev/null 2>&1
else
  docker run --rm --user "$(id -u):$(id -g)" -v "${ROOT}:/w:ro" -v "${WORK}:/out" -w /w \
    -e TASKSENSE_ENV_FILE=/out/answers.env bash:5 ./scripts/wizard/configure.sh --render-only /out/rendered.env >/dev/null 2>&1
fi
check "the renderer wrote the file (not just the stack settings below)" "1" \
  "$(grep -c '^STORAGE_SECRET=.' "${WORK}/rendered.env" 2>/dev/null || true)"
stack_settings >> "${WORK}/rendered.env"

rc=0; accepts "${WORK}/rendered.env" || rc=1
verdict "and so is everything in the file the wizard renders from it" "${rc}" "${OUT}"

# And that the check can fail: a value the parser refuses is reported as such.
cp "${WORK}/example.env" "${WORK}/broken.env"
printf 'LOG_LEVEL=loud\n' >> "${WORK}/broken.env"
rc=0; accepts "${WORK}/broken.env" && rc=1
verdict "a value the application refuses is caught (the check itself works)" "${rc}" "${OUT}"

finish
