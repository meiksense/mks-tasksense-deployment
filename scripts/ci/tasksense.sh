#!/usr/bin/env bash
# TaskSense notifier for the Chart workflow (chart.yml, job `tasksense`).
# Optional: the workflow runs it only when the repository variable
# TASKSENSE_URL is set — unset it (or delete the job) to switch it off.
#
#   scripts/ci/tasksense.sh move-release-task
#     moves the release's task — TASK_KEY when the published release names it
#     (the application's release pipeline puts <!-- tasksense-task: KEY --> in
#     the notes), else the newest labelled release-<version> — and moves it to the status named
#     TASKSENSE_DONE_STATUS, through the workflow's own transition to it
#
# Environment:
#   TASKSENSE_URL           https://tasksense.example.com          (variable)
#   TASKSENSE_TOKEN         API token allowed to edit that task     (secret)
#   TASKSENSE_DONE_STATUS   the status (board column) to move it to, by name, e.g. Done
#                           (variable; its id works too)
#   VERSION                 the released version, e.g. 1.1.1
#   TASK_KEY                the task's key, e.g. MEI-2234 (optional)
set -euo pipefail

fail() { echo "::error::tasksense: $*" >&2; exit 1; }
: "${TASKSENSE_URL:?}" "${TASKSENSE_TOKEN:?TASKSENSE_TOKEN secret is not set}" "${VERSION:?}"
api="${TASKSENSE_URL%/}/api/v1"
jira="${TASKSENSE_URL%/}/rest/api/2"

call() { # method path [json-body]
  local out code url
  out="$(mktemp)"
  case "$2" in http*) url="$2" ;; *) url="${api}$2" ;; esac
  code="$(curl -sS -o "${out}" -w '%{http_code}' -X "$1" "${url}" \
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
    if [ -n "${TASK_KEY:-}" ]; then
      [[ "${TASK_KEY}" =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] || fail "TASK_KEY \"${TASK_KEY}\" is not a task key like MEI-2234"
      key="${TASK_KEY}"
    else
      # The newest task with the label is this release's: a version released,
      # withdrawn and released again leaves an older one behind.
      tql="labels = \"release-${VERSION}\" ORDER BY created DESC"
      found="$(call GET "/tasks?tql=$(jq -rn --arg v "${tql}" '$v | @uri')&limit=5")"
      id="$(jq -r '(.items // .) | first | .id // empty' <<< "${found}")"
      key="$(jq -r '(.items // .) | first | .key // empty' <<< "${found}")"
      if [ -z "${id}" ]; then
        echo "::warning::tasksense: no task labelled release-${VERSION} — nothing to move"
        exit 0
      fi
      others="$(jq -r '(.items // .) | .[1:] | map(.key) | join(", ")' <<< "${found}")"
      if [ -n "${others}" ]; then
        echo "::warning::tasksense: more tasks are labelled release-${VERSION} (${others}); moving the newest, ${key}" >&2
      fi
    fi
    # The Jira-compatible transitions name their target status, so the
    # variable can be the column's name, and the workflow's rules apply.
    want="${TASKSENSE_DONE_STATUS}"
    transitions="$(call GET "${jira}/issue/${key}/transitions")"
    tr="$(jq -r --arg w "${want}" '
      [.transitions[] | select((.to.name // "" | ascii_downcase) == ($w | ascii_downcase)
                               or (.name // "" | ascii_downcase) == ($w | ascii_downcase)
                               or .to.id == $w)] | first | .id // empty' <<< "${transitions}")"
    if [ -z "${tr}" ]; then
      fail "${key} has no transition to \"${want}\" from its status; it can go to: $(jq -r '[.transitions[].to.name] | join(", ")' <<< "${transitions}")"
    fi
    call POST "${jira}/issue/${key}/transitions" "$(jq -n --arg id "${tr}" '{transition: {id: $id}}')" > /dev/null
    echo "${key}"
    ;;
  *)
    fail "usage: tasksense.sh move-release-task"
    ;;
esac
