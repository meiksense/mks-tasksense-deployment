#!/usr/bin/env bash
#
# A stored registry credential is not a working one.
#
#   tests/registry-login.sh
#
# `docker login registry.meiksense.com` succeeds for any valid robot account.
# Whether that account can read *this* project is a different question, and the
# registry does not answer it until the pull. So a robot issued for something
# else gets "Login Succeeded", is written to config.json, and every later run of
# the installer would report the operator as already signed in while nothing
# they do works.
#
# The registry checks the username too (robot$<customer>, one per customer), so
# it is asked for with no default, and its `$` must reach `login` unexpanded.
#
# These run against a stubbed docker, because what is under test is the
# conclusion the installer draws from the runtime's answers, not the runtime.
# They run through a pty, because prompt_registry_login refuses a pipe on
# purpose — the last case checks that too.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=helpers/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/helpers/common.sh"

command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"
docker_usable || skip "no container daemon (needs bash:5)"

printf '\nregistry login\n\n'

PASS=0
FAIL=0
check() {
  if printf '%s' "$3" | grep -qF "$2"; then
    printf '  \033[32m✓\033[0m %s\n' "$1"; PASS=$((PASS + 1))
  else
    printf '  \033[31m✗\033[0m %s\n      wanted to see: %s\n%s\n' "$1" "$2" "$(printf '%s' "$3" | sed 's/^/        /')"
    FAIL=$((FAIL + 1))
  fi
}
refute() {
  if printf '%s' "$3" | grep -qF "$2"; then
    printf '  \033[31m✗\033[0m %s\n      should not have said: %s\n' "$1" "$2"; FAIL=$((FAIL + 1))
  else
    printf '  \033[32m✓\033[0m %s\n' "$1"; PASS=$((PASS + 1))
  fi
}

# run_case <has-stored-credential: yes|no> <line typed>…
run_case() {
  python3 "${ROOT}/tests/helpers/pty-run.py" "${ROOT}" "$@"
}
# Single quotes: the `$` is part of the name.
# shellcheck disable=SC2016  # the literal $ is the point of the test
ROBOT='robot$example-corp'

# ── 1. a credential is already stored ────────────────────────────────────────

out="$(run_case yes n "${ROBOT}" some-token)"

refute "does not claim the stored credential works" "already signed in" "${out}"
check  "says only that something is stored" "already stored on this host" "${out}"
check  "names where it would actually be proven" "only shows at the pull" "${out}"
check  "offers a way to replace it" "Sign in again with a different token?" "${out}"
refute "declining does not then ask for a token anyway" "Registry access" "${out}"
refute "and leaves the stored credential alone" "logout registry.meiksense.com" "${out}"

# ── 2. replacing it ──────────────────────────────────────────────────────────

out="$(run_case yes y "${ROBOT}" some-token)"

check "accepting drops the old credential before asking for another" "logout registry.meiksense.com" "${out}"
check "and then asks for a new one" "Registry access" "${out}"
check "with somewhere to get one" "info@meiksense.com" "${out}"
check "the username is asked for, with no default" "Username (robot\$<customer>):" "${out}"
refute "and none is assumed" "Username [" "${out}"
check "a username with a \$ reaches login intact" "login registry.meiksense.com -u robot\$example-corp --password-stdin" "${out}"

# ── 3. nothing stored ────────────────────────────────────────────────────────

out="$(run_case no "${ROBOT}" some-token)"

check  "asks straight away when there is nothing stored" "Registry access" "${out}"
refute "and does not offer to replace what is not there" "Sign in again" "${out}"
check  "and signs in" "signed in to registry.meiksense.com" "${out}"

# ── 4. the username ──────────────────────────────────────────────────────────

out="$(run_case no "")"
check "an empty username is refused, not sent" "no username given" "${out}"
refute "and nothing signs in with it" "login registry.meiksense.com" "${out}"

# shellcheck disable=SC2016  # a literal $ in the preset username
out="$(REGISTRY_ACCOUNT='robot$preset-corp' run_case no "" some-token)"
check "REGISTRY_ACCOUNT set beforehand is offered as the default" "Username [robot\$preset-corp]" "${out}"
check "and Enter takes it, \$ and all" "login registry.meiksense.com -u robot\$preset-corp --password-stdin" "${out}"

out="$(FAKE_LOGIN_RC=1 run_case no "${ROBOT}" some-token)"
check "a refused sign-in names both fields, since either may be wrong" "rejected that username or token" "${out}"

# ── 5. no terminal ───────────────────────────────────────────────────────────

# Refusing a pipe is deliberate: the alternative is waiting forever for a token
# nobody can see it asking for, which reads as a hang rather than as a mistake.

out="$(docker run --rm -i -v "${ROOT}:/w:ro" -w /w bash:5 bash -s </dev/null 2>&1 <<'INNER'
set -uo pipefail
export HOME=/tmp/home
mkdir -p "${HOME}/.docker" /tmp/bin
printf '{"auths":{}}' > "${HOME}/.docker/config.json"
{
  echo '#!/usr/bin/env bash'
  echo 'case "$1" in compose) [ "$2" = version ] && exit 0 ;; esac'
  echo 'exit 0'
} > /tmp/bin/docker
chmod +x /tmp/bin/docker
export PATH=/tmp/bin:$PATH
. scripts/lib.sh
detect_runtime
ensure_registry_login
INNER
)"

check "refuses a pipe instead of hanging on an invisible prompt" "there is no terminal to ask on" "${out}"
check "and shows the command to run beforehand" "docker login registry.meiksense.com -u 'robot\$<customer>' --password-stdin" "${out}"

printf '\n  %s passed, %s failed\n\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
