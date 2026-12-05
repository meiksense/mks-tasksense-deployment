#!/usr/bin/env bash
#
# The installation wizard: from a freshly cloned directory to a working system.
#
#   ./tasksense            (this, via the entry point)
#   scripts/wizard/install.sh
#
# Nine steps. The order is not arbitrary — the image has to be on the host
# before the live checks can run, and the live checks have to pass before
# anything is written, so that a wrong bind DN costs one question rather than an
# install, a failed sign-in, and a support call.
#
# What it does NOT do is install differently from the documented path. Step 9
# calls scripts/install.sh with the .env this produced. There is one installer;
# this is a way of arriving at it with the answers already right.

# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib.sh"
# shellcheck source=../ui.sh
. "${SCRIPT_DIR}/ui.sh"
# shellcheck source=probe.sh
. "${SCRIPT_DIR}/wizard/probe.sh"

WIZARD_DIR="${SCRIPT_DIR}/wizard"
OFFLINE=0

# The candidate configuration, until it is proven and promoted to compose/.env.
#
# Kept beside the file it becomes, not in /tmp, and deliberately not deleted when
# the run ends early. It used to be a mktemp removed by the EXIT trap, so any
# stop at all — including declining to delete a volume, or a mistyped
# confirmation — threw away every answer given so far. Somebody lost fifteen
# minutes of typing to a lower-case "delete", and the wizard's own text had told
# them nothing was written, which was true and not what they had lost.
#
# It holds the storage secret and the database password, so it is created 600
# before anything goes into it, and .gitignore covers it.
CANDIDATE="${COMPOSE_DIR}/.env.draft"

cleanup() {
  ui_restore
  # A draft that was never finished is worth more than the tidiness of removing
  # it: the next run offers to carry on from it.
  if [ -s "${CANDIDATE}" ] && [ "${INSTALL_COMPLETED:-0}" = "0" ]; then
    printf '\n  %sYour answers are saved.%s Run ./tasksense again to carry on from here.\n' \
      "$C_BOLD" "$C_OFF"
    printf '  %s%s%s\n\n' "$C_DIM" "${CANDIDATE}" "$C_OFF"
  fi
}
trap cleanup EXIT INT TERM

# A configuration of the previous version (Node.js + MongoDB) is upgraded with
# its data, not answered again from scratch: a fresh installation beside it
# would be an empty database.
if env_is_v1; then
  die "${ENV_FILE} is a TaskSense $(env_value TASKSENSE_VERSION) configuration of the previous version (Node.js + MongoDB) — the wizard does not reconfigure it" \
      "Upgrade it, with its data:  ./scripts/upgrade.sh $(release_version) --from-v1" \
      "Read docs/08-UPGRADE.md first."
fi

ui_require_tty

# ── Editing the file directly ────────────────────────────────────────────────

# Which editor, and a straight answer when there is none.
#
# $EDITOR is unset more often than not on a freshly provisioned server, and a
# wizard that responds by opening nothing — or by opening `ed` — has stopped
# being useful at the one moment it promised to help.
pick_editor() {
  local candidate
  for candidate in "${EDITOR:-}" "${VISUAL:-}" nano vim vi; do
    [ -n "${candidate}" ] || continue
    command -v "${candidate%% *}" >/dev/null 2>&1 && { printf '%s' "${candidate}"; return 0; }
  done
  return 1
}

# Start from .env.example, hand it to an editor, then check what came back.
#
# The example is the starting point rather than an empty file because it carries
# the explanation of every setting inline — the same text the questions read
# out. Somebody who wants to paste a prepared .env can select all and replace it;
# somebody who wants the comments has them.
edit_candidate() {
  local editor
  if ! editor="$(pick_editor)"; then
    die "no editor found"         "Set EDITOR, or install nano or vim."         "You can also write the file yourself and run ./scripts/install.sh:"         "  cp ${COMPOSE_DIR}/.env.example ${ENV_FILE}"
  fi

  [ -s "${CANDIDATE}" ] || {
    cp "${COMPOSE_DIR}/.env.example" "${CANDIDATE}"
    chmod 600 "${CANDIDATE}"
  }

  cat <<EOF

  Opening ${C_BOLD}${editor}${C_OFF}.

  The file is ${C_BOLD}.env.example${C_OFF} with its explanations intact. Either replace
  every <CHANGE_ME_…> value, or select everything and paste a configuration
  you already have.

  ${C_DIM}Four values have no default: APP_URL, FIRST_ADMIN_EMAIL, STORAGE_SECRET and
  POSTGRES_PASSWORD. With your own PostgreSQL, set DATABASE_URL instead of the
  last one, remove bundled-postgres from COMPOSE_PROFILES and leave
  POSTGRES_PASSWORD empty.${C_OFF}

  ${C_DIM}Generate the two secrets with:
    openssl rand -base64 32     # STORAGE_SECRET
    openssl rand -hex 24        # POSTGRES_PASSWORD — hex, it goes inside a URL${C_OFF}

EOF
  ui_yesno "Open it now?" y || { note "your draft is at ${CANDIDATE}"; exit 0; }

  while true; do
    "${editor}" "${CANDIDATE}" || warn "the editor exited with an error"
    chmod 600 "${CANDIDATE}"

    # The required values for the database the file describes, and any active
    # line still holding the example's <CHANGE_ME_…> marker — the same checks
    # preflight makes, so the editor route cannot hand it a file it refuses.
    local unfinished placeholder
    unfinished="$(unfinished_keys "${CANDIDATE}" | tr '\n' ' ')"
    placeholder="$(placeholder_keys "${CANDIDATE}" | tr '\n' ' ')"

    if [ -z "${unfinished}" ] && [ -z "${placeholder}" ]; then
      ok "the required values are set"
      return 0
    fi

    printf '\n'
    [ -n "${unfinished}" ] && warn "still empty or a placeholder: ${unfinished}"
    [ -n "${placeholder}" ] && warn "still the example's <CHANGE_ME_…> marker: ${placeholder}"
    ui_text "The application refuses to start without these, and it reports them all at once — which is a worse place to read them than here."
    printf '\n'
    ui_menu "Now?"       "Back to the editor|fix them"       "Carry on anyway|I know what I am doing"       "Stop|the draft is kept"
    case "${UI_CHOICE}" in
      1) ;;
      2) return 0 ;;
      3) exit 0 ;;
    esac
  done
}

# ── 1. Welcome ───────────────────────────────────────────────────────────────

ui_clear
ui_banner "guided installation"
cat <<EOF

  Nine steps, about fifteen minutes:

    ${C_DIM}1${C_OFF}  check this host meets the requirements
    ${C_DIM}2${C_OFF}  choose a platform — Compose, Kubernetes or OpenShift
    ${C_DIM}3${C_OFF}  get the image: our registry, your registry, or an archive
    ${C_DIM}4${C_OFF}  answer about ten questions, each one explained
    ${C_DIM}5${C_OFF}  have the application check the answers — and reach your own database
    ${C_DIM}6${C_OFF}  review, then install

  Nothing is written to this machine until step 6 — apart from a CA
  certificate, if you point at one, copied into compose/certs/ — and nothing
  is sent anywhere at any point.

EOF
ui_yesno "Ready?" y || { note "nothing was changed"; exit 0; }

# ── How to answer ────────────────────────────────────────────────────────────

# An unfinished draft from an earlier run.
if [ -s "${CANDIDATE}" ]; then
  printf '\n'
  ui_text "There are answers here from a run that did not finish."
  ui_menu "Carry on from them?" \
    "Resume|keep what was entered, review it, and continue" \
    "Start again|discard them and answer from the beginning" \
    "Stop|leave everything as it is"
  case "${UI_CHOICE}" in
    1) RESUME=1 ;;
    2) rm -f "${CANDIDATE}" ;;
    3) exit 0 ;;
  esac
fi

# Two ways to fill in a configuration, and the questions are not right for
# everybody.
#
# Somebody installing their fourth environment already knows what goes in the
# file, has the values in a ticket, and wants to paste them. Making them answer
# ten questions to arrive at a file they could have written in thirty seconds is
# not guidance, it is a toll. Both routes end at the same compose/.env and the
# same scripts/install.sh — see the note at the top of configure.sh.
if [ "${RESUME:-0}" = "0" ]; then
  ui_menu "How would you like to configure it?" \
    "Answer questions|one setting at a time, each one explained" \
    "Edit the file|open .env in an editor — paste a prepared one, or fill in the example"
  [ "${UI_CHOICE}" = "2" ] && CONFIGURE_BY_EDITOR=1
fi

# ── 2. Preflight ─────────────────────────────────────────────────────────────

ui_step 1 9 "Requirements"
ui_text "Checking this host before anything else, so a missing dependency surfaces now rather than halfway through."
printf '\n'

# The host only: there is no configuration yet. The configuration gets the full
# check at the review step, before it is written.
if ! "${SCRIPT_DIR}/preflight.sh" --host-only; then
  printf '\n'
  ui_text "Some checks failed. They are worth fixing first — an install on a host that fails preflight usually fails later, somewhere less obvious."
  ui_yesno "Continue anyway?" n || exit 1
fi

# ── 3. Platform ──────────────────────────────────────────────────────────────

ui_step 2 9 "Platform"
ui_menu "Where will TaskSense run?" \
  "Docker Compose|one VM — the usual answer, and the easiest to back up" \
  "Kubernetes|an existing cluster, via the Helm chart" \
  "OpenShift|the same chart with the OpenShift overlay"

case "${UI_CHOICE}" in
  2) exec "${WIZARD_DIR}/platform-helm.sh" ;;
  3) exec "${WIZARD_DIR}/platform-helm.sh" --openshift ;;
esac

detect_runtime
ok "using ${RUNTIME}"

# ── 4. Image source ──────────────────────────────────────────────────────────

ui_step 3 9 "The image"
ui_text "TaskSense ships as one container image. There are three ways to get it onto this host, and which one is right depends on what this network allows."

ui_menu "How should the image get here?" \
  "Pull from ${REGISTRY_HOST}|needs a registry username and token from us, and a route out" \
  "An offline archive|for a host with no route to the internet at all" \
  "Your own registry|you have already mirrored it into Harbor, Nexus, Quay"

case "${UI_CHOICE}" in
  1)
    # The token step, at the moment it is needed and not before. This is the
    # first thing that can stop an installation dead, and the error it produces
    # without help — "denied: denied" — is correct for the wrong audience:
    # somebody who was emailed a robot account and token has no reason to know
    # that `docker login` is the missing step.
    ensure_registry_login
    ;;
  2)
    OFFLINE=1
    ui_text "The release archive contains the images, this repository, and the checksums. Unpack it here, so that ./images/ sits beside compose/."
    ui_hint "Verify it first if you have not: ./scripts/verify-signature.sh tasksense-onprem-<version>.tar.gz"
    printf '\n'
    if [ ! -d "${ROOT_DIR}/images" ]; then
      die "no ./images directory here" \
          "Unpack the release archive into ${ROOT_DIR} and run this again." \
          "See docs/13-REGISTRY-ACCESS.md."
    fi
    ok "found $(find "${ROOT_DIR}/images" -name '*.tar' | wc -l | tr -d ' ') image archive(s)"
    ;;
  3)
    ui_text "Point the configuration at your mirror — every image comes from it: TaskSense, PostgreSQL, and the load balancer of the replicas profile. If you have not copied them across yet, the script that does it runs from a machine that can reach both (or from the offline bundle, inside):"
    ui_hint "./scripts/load-images.sh --registry harbor.corp.internal/tasksense"
    printf '\n'
    ui_ask "Your registry path" "harbor.corp.internal/tasksense" \
      "Registry and project, without an image name or tag: <path>/$(basename "${DEFAULT_IMAGE}"), <path>/postgres and <path>/caddy are used. The version is set separately in the next step."
    MIRROR_PREFIX="${UI_VALUE%/}"
    # Somebody pasting the full image path means the same thing.
    MIRROR_PREFIX="${MIRROR_PREFIX%/"$(basename "${DEFAULT_IMAGE}")"}"
    ;;
esac

# ── 5. Configure ─────────────────────────────────────────────────────────────
# Before the pull, because the version to pull is one of the answers.

ui_step 4 9 "Configuration"
ui_text "About ten questions. Each says what the setting does and what goes wrong if it is wrong. Nothing is written yet — this all goes into a temporary file that is tested first."
printf '\n'

if [ "${CONFIGURE_BY_EDITOR:-0}" = "1" ]; then
  edit_candidate
elif [ "${RESUME:-0}" = "1" ]; then
  # Resuming: show what is there and let them change anything before going on.
  "${WIZARD_DIR}/configure.sh" --edit-candidate "${CANDIDATE}" || true
else
  "${WIZARD_DIR}/configure.sh" --collect "${CANDIDATE}" \
    || { note "your answers are kept — re-run and choose Resume"; exit 1; }
fi

if [ -n "${MIRROR_PREFIX:-}" ]; then
  # All of them, or the database image would still be fetched from Docker Hub
  # — which a host that needs a mirror cannot reach. Set in place, after the
  # questions, so the render keeps them where the example documents them.
  env_set "${CANDIDATE}" TASKSENSE_IMAGE "${MIRROR_PREFIX}/$(basename "${DEFAULT_IMAGE}")"
  env_set "${CANDIDATE}" POSTGRES_IMAGE "${MIRROR_PREFIX}/postgres"
  env_set "${CANDIDATE}" CADDY_IMAGE "${MIRROR_PREFIX}/caddy"
  ok "images from your registry: ${MIRROR_PREFIX}/$(basename "${DEFAULT_IMAGE}"), ${MIRROR_PREFIX}/postgres, ${MIRROR_PREFIX}/caddy"
fi

# ── 6. Pull ──────────────────────────────────────────────────────────────────

ui_step 5 9 "Getting the image"

VERSION="$(sed -n 's/^TASKSENSE_VERSION=//p' "${CANDIDATE}" | tail -n1)"
IMAGE="$(sed -n 's/^TASKSENSE_IMAGE=//p' "${CANDIDATE}" | tail -n1)"
IMAGE="${IMAGE:-${DEFAULT_IMAGE}}:${VERSION}"

if [ "${OFFLINE}" = "1" ]; then
  if ! ui_spinner "loading images from ./images" -- "${SCRIPT_DIR}/load-images.sh" --offline; then
    ui_show_log 15
    die "could not load the images" "See docs/13-REGISTRY-ACCESS.md."
  fi
else
  # The pull is where a wrong robot account finally shows itself — `docker
  # login` accepts a valid one that has no access to this project — so a
  # refusal here is offered a second try rather than ending the installation. Bounded, because an expired token
  # will not become valid by being typed again.
  PULL_ATTEMPT=1
  while ! ui_spinner "pulling ${IMAGE}" -- "${RUNTIME}" pull "${IMAGE}"; do
    ui_show_log 15
    if [ "$(registry_host)" != "${REGISTRY_HOST}" ] || [ "${PULL_ATTEMPT}" -ge 3 ]; then
      die "could not pull ${IMAGE}" \
          "If the tag does not exist, check the releases page for the right version." \
          "If access was denied, the robot account may lack access or its token may have expired — ask at ${SUPPORT_EMAIL}." \
          "If there is no route to ${REGISTRY_HOST}, install from an archive instead." \
          "See docs/13-REGISTRY-ACCESS.md."
    fi
    printf '\n'
    ui_text "Signing in succeeded, so the credential is stored — but it cannot read this image. A robot account issued for something else looks exactly like this: the sign-in works and the pull does not."
    ui_yesno "Try a different username and token?" y || die "stopped at the image" \
      "Nothing was written. Ask for a robot account at ${SUPPORT_EMAIL} and run ./tasksense again."
    "${RUNTIME}" logout "${REGISTRY_HOST}" >/dev/null 2>&1 || true
    prompt_registry_login "${REGISTRY_HOST}"
    PULL_ATTEMPT=$((PULL_ATTEMPT + 1))
  done
fi

# ── 7. Live checks ───────────────────────────────────────────────────────────

ui_step 6 9 "Testing the answers"
ui_text "Now that the image is here, the application's own code checks what you entered — the same configuration parser, and for your own PostgreSQL the same driver and TLS settings it will use once installed. A wrong database URL is worth finding here, not after going live. (LDAP, mail and OIDC are tested in the app itself, under Admin, once it runs.)"
printf '\n'

# Which section owns which check, so a failure sends you back to the right one.
section_for() {
  case "$1" in
    oidc) printf 'signin' ;;
    smtp) printf 'mail' ;;
    database) printf 'secrets' ;;
    *) printf 'identity' ;;
  esac
}

while ! probe_run "${CANDIDATE}"; do
  printf '\n'
  if [ "${PROBE_FAILED[0]}" = "configuration" ]; then
    warn "the configuration is not valid — the message above names the setting"
  else
    warn "${#PROBE_FAILED[@]} check(s) failed: ${PROBE_FAILED[*]}"
  fi
  ui_text "The reason is printed above each one. Installing on top of this would produce a system that starts but that nobody can sign in to."
  printf '\n'

  ui_menu "What now?" \
    "Fix it|go back to the settings that failed" \
    "Test again|you changed something outside TaskSense — a firewall, a certificate" \
    "Install anyway|you know why it fails and it is not a problem" \
    "Stop|nothing has been written"

  case "${UI_CHOICE}" in
    1)
      # A rejected configuration names its own variable and belongs to no single
      # section, so it opens the whole menu rather than guessing.
      if [ "${PROBE_FAILED[0]}" = "configuration" ]; then
        "${WIZARD_DIR}/configure.sh" --edit-candidate "${CANDIDATE}" || true
      else
        for check in "${PROBE_FAILED[@]}"; do
          "${WIZARD_DIR}/configure.sh" --section "$(section_for "${check}")" "${CANDIDATE}"
        done
      fi
      ;;
    2) ;;
    3) warn "continuing with failing checks"; break ;;
    4) note "nothing was written"; exit 0 ;;
  esac
done

# ── 8. Review ────────────────────────────────────────────────────────────────

ui_step 7 9 "Review"

ADMIN="$(env_value FIRST_ADMIN_EMAIL "${CANDIDATE}")"
URL="$(env_value APP_URL "${CANDIDATE}")"
BIND="$(env_value BIND_ADDRESS "${CANDIDATE}")"
PORT="$(env_value HTTP_PORT "${CANDIDATE}")"
PROFILES="$(env_value COMPOSE_PROFILES "${CANDIDATE}")"

cat <<EOF

  About to write ${C_BOLD}${ENV_FILE}${C_OFF} and start TaskSense.

    Version        ${VERSION}
    Image          ${IMAGE}
    Address        ${URL}
    Listening on   ${BIND}:${PORT}
    Administrator  ${ADMIN}
    Profiles       ${PROFILES:-(none — your own PostgreSQL)}

  ${C_DIM}The file holds your database password and storage key. It is written
  with mode 600 — readable only by you.${C_OFF}

EOF

if [ -f "${ENV_FILE}" ]; then
  warn "${ENV_FILE} already exists and will be replaced"
  note "a copy is kept as .env.bak"
fi

# The previous version's database on this host, and a fresh installation about
# to start beside it: the data volume is shared, but nothing of the previous
# version's database comes across this way — and its containers have the same
# names, so a running previous version is replaced. That
# is the upgrade's job, and somebody who meant the upgrade should hear it now,
# before anything below offers to remove anything, rather than after a day of
# work in an empty installation.
if "${RUNTIME}" volume inspect "${MONGO_VOLUME}" >/dev/null 2>&1; then
  printf '\n'
  warn "a database of the previous version of TaskSense (${MONGO_VOLUME}, MongoDB) is on this host"
  ui_text "This installs an EMPTY TaskSense $(release_version), and replaces the previous version's containers if it is running here. To bring its data along, upgrade instead: ./scripts/upgrade.sh $(release_version) --from-v1 with its configuration, or ./scripts/import-v1.sh into this one afterwards (docs/08-UPGRADE.md). Its database is not touched either way."
  ui_yesno "Install an empty TaskSense anyway?" n || { note "your answers are kept — re-run and choose Resume"; exit 0; }
fi

# Before anything is written, because the failure it prevents is a fifteen-minute
# detour through a stack trace that names neither the volume nor the password.
# Asked of the candidate: whether a bundled database is part of what is about
# to be installed is one of its answers.
if ENV_FILE="${CANDIDATE}" postgres_volume_exists; then
  printf '\n'
  warn "${POSTGRES_VOLUME} already exists on this host"
  ui_text "PostgreSQL sets its role and password only when it first initialises its data directory. That volume kept the credentials it was made with, so the password just generated will be refused — the application will start, fail to authenticate, and say so without mentioning the volume."
  printf '\n'
  ui_menu "Which is it?" \
    "Left over from an install that did not finish|remove the volume and start clean" \
    "A database I need|I will put its original password back myself" \
    "Not sure|stop here and let me look"

  # Declining is an answer, not a reason to end the run — see the note on
  # CANDIDATE. Anything that stops here leaves the draft behind and says so.
  case "${UI_CHOICE}" in
    1)
      printf '\n'
      # The data volume is also the previous version's: on a host where it ran,
      # its attachments are in it, and its MongoDB volume says so.
      KEEP_FILES=0
      "${RUNTIME}" volume inspect "${MONGO_VOLUME}" >/dev/null 2>&1 && KEEP_FILES=1
      if [ "${KEEP_FILES}" = "1" ]; then
        ui_text "This deletes the PostgreSQL database in ${POSTGRES_VOLUME}. It cannot be undone, and no backup is taken by this step. The uploaded files (${APP_VOLUME}) are kept: the previous version ran on this host (${MONGO_VOLUME} is here), and they are its attachments too."
      else
        ui_text "This deletes the database and the uploaded files in those volumes (${POSTGRES_VOLUME}, ${APP_VOLUME}). It cannot be undone, and no backup is taken by this step."
      fi
      printf '\n  Type %sDELETE%s to confirm: ' "$C_BOLD" "$C_OFF"
      IFS= read -r typed
      if [ "${typed}" = "DELETE" ]; then
        # Not `compose down -v`: a swallowed failure there reports "removed"
        # over a volume that survives to break the install. compose is pointed
        # at the candidate (compose/.env may not exist yet), and the containers
        # holding the volumes are then removed by their fixed names regardless —
        # a service whose profile is off is not in the project `down` sees.
        # Never the previous version's MongoDB, its container or its volume.
        ENV_FILE="${CANDIDATE}" compose down >/dev/null 2>&1 || true
        "${RUNTIME}" rm -f "${APP_CONTAINER}" "${WORKER_CONTAINER}" "${SYNC_CONTAINER}" "${MIGRATE_CONTAINER}" \
          "${POSTGRES_CONTAINER}" "${LB_CONTAINER}" "${REDIS_CONTAINER}" >/dev/null 2>&1 || true
        [ "${KEEP_FILES}" = "1" ] || "${RUNTIME}" volume rm "${APP_VOLUME}" >/dev/null 2>&1 || true
        if "${RUNTIME}" volume rm "${POSTGRES_VOLUME}" >/dev/null 2>&1; then
          ok "removed"
        else
          die "could not remove ${POSTGRES_VOLUME}" \
              "Is a container still using it?  ${RUNTIME} ps -a" \
              "Remove it yourself, then re-run:  ${RUNTIME} volume rm ${POSTGRES_VOLUME}"
        fi
      else
        warn "not confirmed — the volume is untouched"
        ui_text "Nothing was deleted and nothing was lost. Installing over it would fail to authenticate, so this stops here rather than starting something that cannot work."
        exit 0
      fi
      ;;
    2)
      ui_text "Then set POSTGRES_PASSWORD (and POSTGRES_USER, if it was not tasksense) to that database's original values. The wizard cannot know them; they are in the .env from the install that created the volume, or in your password manager."
      note "your answers are kept — re-run and choose Resume once you have it"
      exit 0
      ;;
    3)
      note "look with:"
      note "  ${RUNTIME} volume inspect ${POSTGRES_VOLUME}"
      note "  ${RUNTIME} run --rm -v ${POSTGRES_VOLUME}:/data $(ENV_FILE="${CANDIDATE}" postgres_image) ls -la /data"
      note "docs/10-TROUBLESHOOTING.md covers what to do with either answer."
      exit 0
      ;;
  esac
fi

# The configuration checks preflight makes on compose/.env — placeholders,
# profiles against the database settings, the CA files, the worker's role —
# made on the candidate now, while fixing one is still a menu choice.
printf '\n'
while ! TASKSENSE_ENV_FILE="${CANDIDATE}" "${SCRIPT_DIR}/preflight.sh" --offline; do
  ui_menu "The configuration has problems (marked ${MARK_BAD} above)" \
    "Fix it|change the settings, then check again" \
    "Install anyway|you know why and it is not a problem" \
    "Stop|your answers are kept"
  case "${UI_CHOICE}" in
    1) "${WIZARD_DIR}/configure.sh" --edit-candidate "${CANDIDATE}" || true ;;
    2) warn "installing with failing checks"; break ;;
    3) note "your answers are kept — re-run and choose Resume"; exit 0 ;;
  esac
done

ui_yesno "Install now?" y || { note "nothing was written"; exit 0; }

[ -f "${ENV_FILE}" ] && cp "${ENV_FILE}" "${ENV_FILE}.bak"
cp "${CANDIDATE}" "${ENV_FILE}"
chmod 600 "${ENV_FILE}"
ok "wrote ${ENV_FILE}"

# The draft has become the configuration; keeping a second copy of the storage
# secret and the database password lying beside it serves nobody.
rm -f "${CANDIDATE}"
INSTALL_COMPLETED=1

# ── 9. Install ───────────────────────────────────────────────────────────────

ui_step 8 9 "Installing"
printf '\n'

INSTALL_ARGS=(--skip-preflight)   # already done, as step 1
[ "${OFFLINE}" = "1" ] && INSTALL_ARGS+=(--offline)

if ! "${SCRIPT_DIR}/install.sh" "${INSTALL_ARGS[@]}"; then
  printf '\n'
  die "the installation did not complete" \
      "The output above says why. Your configuration is saved at ${ENV_FILE}," \
      "so fixing the cause and running ./scripts/install.sh again picks up where this stopped." \
      "See docs/10-TROUBLESHOOTING.md."
fi

# ── done ─────────────────────────────────────────────────────────────────────

ui_step 9 9 "Done"
cat <<EOF

  TaskSense ${VERSION} is running.

  ${C_BOLD}Three things left, and the first one matters today:${C_OFF}

  ${C_BOLD}1. Put TLS in front of it.${C_OFF}
     It listens on ${BIND}:${PORT} with no encryption of its own — that is the
     reverse proxy's job, and until one is there, ${URL} does not resolve to
     anything. Ready-made configuration: examples/nginx.conf, examples/Caddyfile

  ${C_BOLD}2. Sign in as ${ADMIN}.${C_OFF}
     No password was set for that account. Use your identity provider, or
     register with that address to choose one.

  ${C_BOLD}3. Schedule a backup, and restore it once.${C_OFF}
     ./tasksense → Backup, or ./scripts/backup.sh from cron.
     A backup nobody has restored is a hypothesis. docs/07-BACKUP-DR.md

  ${C_DIM}Everything after this — status, upgrades, backups, diagnostics —
  lives behind ./tasksense${C_OFF}

EOF
case ",${PROFILES}," in
  *,import-worker,*)
    note "the import worker is running beside the API — imports run in their own process"
    ;;
esac
