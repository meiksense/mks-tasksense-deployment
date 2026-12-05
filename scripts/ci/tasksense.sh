#!/usr/bin/env bash
# TaskSense notifier for the Chart workflow (chart.yml, job `tasksense`).
# Optional: the workflow runs it only when the repository variable
# TASKSENSE_URL is set — unset it (or delete the job) to switch it off.
#
#   scripts/ci/tasksense.sh move-release-task
#     finds the release's task (label release-<version>, filed by the
#     application's release pipeline) and moves it to TASKSENSE_DONE_STATUS
#
# Environment:
#   TASKSENSE_URL           https://tasksense.example.com          (variable)
#   TASKSENSE_TOKEN         API token allowed to edit that task     (secret)
#   TASKSENSE_DONE_STATUS   the release board's column id to move it to (variable)
#   VERSION                 the released version, e.g. 1.1.1
set -euo pipefail

fail() { echo "::error::tasksense: $*" >&2; exit 1; }
: "${TASKSENSE_URL:?}" "${TASKSENSE_TOKEN:?TASKSENSE_TOKEN secret is not set}" "${VERSION:?}"
api="${TASKSENSE_URL%/}/api/v1"

call() { # method path [json-body]
  local out code
  out="$(mktemp)"
  code="$(curl -sS -o "${out}" -w '%{http_code}' -X "$1" "${api}$2" \
    -H "Authorization: Bearer ${TASKSENSE_TOKEN}" -H 'Content-Type: application/json' \
    ${3:+--data-binary "$3"})" || fail "$1 $2: no answer from ${TASKSENSE_URL}"
  if [ "${code}" -ge 300 ]; then
    fail "$1 $2 answered ${code}: $(head -c 400 "${out}")"
  fi
  cat "${out}"
  rm -f "${out}"
}

case "${1:-}" in
  move-release-task)
    : "${TASKSENSE_DONE_STATUS:?TASKSENSE_DONE_STATUS variable (the column to move the task to) is not set}"
    tql="labels = \"release-${VERSION}\""
    found="$(call GET "/tasks?tql=$(jq -rn --arg v "${tql}" '$v | @uri')&limit=5")"
    id="$(jq -r '(.items // .) | first | .id // empty' <<< "${found}")"
    key="$(jq -r '(.items // .) | first | .key // empty' <<< "${found}")"
    if [ -z "${id}" ]; then
      echo "::warning::tasksense: no task labelled release-${VERSION} — nothing to move"
      exit 0
    fi
    call PATCH "/tasks/${id}" "$(jq -n --arg st "${TASKSENSE_DONE_STATUS}" '{st: $st}')" > /dev/null
    echo "${key:-${id}}"
    ;;
  *)
    fail "usage: tasksense.sh move-release-task"
    ;;
esac
