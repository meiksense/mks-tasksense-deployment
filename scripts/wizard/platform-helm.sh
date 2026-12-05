#!/usr/bin/env bash
#
# The Kubernetes and OpenShift path: ask the questions, write a values file.
#
#   scripts/wizard/platform-helm.sh
#   scripts/wizard/platform-helm.sh --openshift
#
# It stops at the values file and shows you the exact commands, rather than
# running `helm install` itself.
#
# That is deliberate. A cluster is usually somebody else's to change: the
# namespace exists because a platform team made it, the pull secret came from a
# process, and the install may need to go through a pipeline rather than a
# terminal. A wizard that reached in and applied resources would be wrong about
# who is in charge. It offers to run it too, for the case where you are.
#
# Only what differs from the chart defaults goes into the file, so what you
# review is what is different about your cluster rather than a copy of
# values.yaml. The chart's defaults are already the recommended ones (12h
# sessions, no public API reference, no task execution); the questions below
# are the ones with no right default. The keys are this chart's
# (helm/tasksense/values.yaml): databaseUrl, not the previous version's
# mongodbUri.
#
# Upgrading a release of the previous version is not this: it keeps the release and its values,
# with upgrade.fromV1 — docs/08-UPGRADE.md.

# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib.sh"
# shellcheck source=../ui.sh
. "${SCRIPT_DIR}/ui.sh"

OPENSHIFT=0
[ "${1:-}" = "--openshift" ] && OPENSHIFT=1

CHART_DIR="${ROOT_DIR}/helm/tasksense"
OCI_CHART="oci://${REGISTRY_HOST}/tasksense/charts/tasksense"
CHART_VERSION="$(awk '$1 == "version:" { gsub(/"/, "", $2); print $2; exit }' "${CHART_DIR}/Chart.yaml")"
OUT="${ROOT_DIR}/my-values.yaml"
STEPS=7

ui_require_tty

# A YAML single-quoted scalar: nothing typed here can break the file.
yq_str() {
  local q="'"
  printf "'%s'" "${1//${q}/${q}${q}}"
}

# pick <flag> <if 1> <otherwise>
pick() {
  if [ "$1" = "1" ]; then printf '%s' "$2"; else printf '%s' "$3"; fi
}

valid_database_url() {
  case "$1" in
    postgres://*|postgresql://*) ;;
    *) printf 'must start with postgres:// (or postgresql://)'; return 1 ;;
  esac
  case "$(uri_host "$1")" in
    "") printf 'names no host — postgres://user:password@host:5432/database'; return 1 ;;
    localhost|127.*|::1) printf 'that is the pod itself — use the database Service or server name'; return 1 ;;
  esac
  return 0
}

valid_replicas() {
  case "$1" in
    ''|*[!0-9]*) printf 'a whole number, 2 to 20'; return 1 ;;
  esac
  [ "$1" -ge 2 ] && [ "$1" -le 20 ] && return 0
  printf 'between 2 and 20'
  return 1
}

valid_hours() {
  case "$1" in
    ''|*[!0-9]*) printf 'a whole number of hours (0 = never expires)'; return 1 ;;
    *) return 0 ;;
  esac
}

valid_name() {
  case "$1" in
    *[!a-z0-9.-]*|-*|*-) printf 'lowercase letters, digits, - and . only'; return 1 ;;
    *) return 0 ;;
  esac
}

valid_pem_file() {
  [ -f "$1" ] || { printf 'no such file: %s' "$1"; return 1; }
  grep -q -- '-----BEGIN CERTIFICATE-----' "$1" || { printf '%s holds no PEM certificate (-----BEGIN CERTIFICATE-----)' "$1"; return 1; }
  return 0
}

if [ "${OPENSHIFT}" = "1" ]; then
  ui_banner "OpenShift"
  ui_text "The same chart as Kubernetes, with values-openshift.yaml layered under your file: the restricted-v2 SCC assigns the uid (the chart pins none on OpenShift), and a Route replaces the Ingress."
else
  ui_banner "Kubernetes"
  ui_text "The Helm chart. Read docs/02-INSTALL-KUBERNETES.md alongside this — it covers what the chart does not ask about: storage classes, network policy, backups and restore."
fi
ui_hint "TaskSense keeps all of its state in PostgreSQL, so the API runs as one pod or several (up to 20) with no Redis — several need ReadWriteMany storage for the files. Availability comes from those pods and from your PostgreSQL's own high availability."

# ── 1. required ──────────────────────────────────────────────────────────────

ui_step 1 "${STEPS}" "Required"
ui_text "The chart refuses to render without these. There are no defaults that would be right."

ui_ask "Namespace" "tasksense" \
  "Where the release goes. Usually created by your platform team; the pull secret and any Secret you supply live in it too." valid_name
NAMESPACE="${UI_VALUE}"

printf '\n'
ui_ask "appUrl" "https://tasksense.corp.internal" \
  "The URL users type. Sign-in redirects and CORS are built from it, and its host becomes the Ingress / Route host — so changing it later means reconfiguring your identity provider too." ui_valid_url
APP_URL="${UI_VALUE%/}"
HOST="${APP_URL#https://}"; HOST="${HOST#http://}"; HOST="${HOST%%/*}"; HOST="${HOST%%:*}"

printf '\n'
ui_text "PostgreSQL 17 is not bundled in the chart: in a cluster the database is your platform team's (an operator, a managed service), with its own backups and failover. One empty database, owned by the role in the URL; the migrations create the citext, pg_trgm and fuzzystrmatch extensions (or your DBA does first). Directly, or through PgBouncer in SESSION mode — transaction pooling is not supported."
ui_ask "databaseUrl" "postgres://tasksense:PASSWORD@pg.db.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem" \
  "TLS goes in the URL; a private CA is referenced as /certs/<file> (step 4 mounts it). Percent-encode / : @ ? # [ ] % in the password — a hex one needs none." valid_database_url
DATABASE_URL="${UI_VALUE}"

printf '\n'
while true; do
  ui_secret "storageSecret" \
    "Encrypts stored provider credentials at rest (STORAGE_SECRET). Not recoverable — back it up with the database, or a restore returns credentials nobody can decrypt." 32
  problem="$(ui_valid_secret "${UI_VALUE}")" && break
  warn "${problem}"
done
STORAGE_SECRET="${UI_VALUE}"

printf '\n'
ui_ask "firstAdminEmail" "" \
  "Becomes the administrator of the new, empty workspace. No password is set: sign in through your IdP or directory, or register with this address." ui_valid_email
ADMIN_EMAIL="${UI_VALUE}"

# ── 2. secrets ───────────────────────────────────────────────────────────────

ui_step 2 "${STEPS}" "Where secrets live"
ui_text "A values file with a database URI and an encryption key in it is a file that ends up in Git. With Vault, sealed-secrets or an external-secrets operator, the chart reads them from a Secret you manage instead."

USE_EXISTING=""
SECRETS_FILE=""
if ui_yesno "Supply them from a Secret you manage (recommended)?" y; then
  ui_ask "existingSecret" "tasksense-secrets" \
    "Keys, by exact name: DATABASE_URL and STORAGE_SECRET (required); METRICS_TOKEN (with metrics); LICENSE_KEY, OIDC_CLIENT_SECRET, SMTP_PASS (optional). Nothing secret then goes into the values file." valid_name
  USE_EXISTING="${UI_VALUE}"
  # Outside the repository and mode 600: it holds the values the Secret is made
  # from, and nothing should commit it by accident.
  SECRETS_FILE="$(umask 077 && mktemp "${TMPDIR:-/tmp}/tasksense-secrets.XXXXXX")"
  {
    printf 'DATABASE_URL=%s\n' "${DATABASE_URL}"
    printf 'STORAGE_SECRET=%s\n' "${STORAGE_SECRET}"
  } > "${SECRETS_FILE}"
  chmod 600 "${SECRETS_FILE}"
fi

# ── 3. sign-in and surface ───────────────────────────────────────────────────

ui_step 3 "${STEPS}" "Sessions and the API reference"

ui_ask "Session lifetime (hours)" "12" \
  "How long a sign-in lasts (SESSION_TTL_HOURS). A working day is the usual answer; 0 means sessions never expire. A workspace policy (Admin → Security) can still shorten it." valid_hours
SESSION_TTL="${UI_VALUE}"
[ "${SESSION_TTL}" = "0" ] && warn "sessions will never expire — a stolen session stays valid forever"

API_DOCS=false
if ui_yesno "Serve the API reference (/api-docs: the endpoint list, openapi.json and the guides)?" n; then
  API_DOCS=true
fi

# ── 4. internal CA ───────────────────────────────────────────────────────────

ui_step 4 "${STEPS}" "Your certificate authority"
ui_text "If PostgreSQL, the mail relay, the identity provider or an internal model gateway present certificates your organisation issued, the application must trust that CA. The PEM is mounted at /certs/corp-ca.pem in every TaskSense pod and Job, and every certificate there is trusted in addition to the system roots (SSL_CERT_DIR=/certs). (The directory/LDAP CA is pasted in the application instead: Admin → Authentication.)"

CA_FILE=""
printf '\n  %sPath to the CA bundle (PEM) on this machine — empty for none%s\n  > ' "${C_BOLD}" "${C_OFF}"
IFS= read -r CA_FILE
CA_FILE="${CA_FILE#"${CA_FILE%%[![:space:]]*}"}"; CA_FILE="${CA_FILE%"${CA_FILE##*[![:space:]]}"}"
if [ -n "${CA_FILE}" ]; then
  while ! problem="$(valid_pem_file "${CA_FILE}")"; do
    warn "${problem}"
    printf '  > '
    IFS= read -r CA_FILE
    [ -n "${CA_FILE}" ] || break
  done
fi
case "${DATABASE_URL}" in
  *sslrootcert=/certs/corp-ca.pem*) [ -n "${CA_FILE}" ] || warn "databaseUrl names sslrootcert=/certs/corp-ca.pem but no CA file was given — the pods would not find it" ;;
  *sslrootcert=/certs/*) warn "databaseUrl names a file under /certs other than corp-ca.pem — this wizard mounts only corp-ca.pem; add the file with certs.files or certs.existingConfigMap" ;;
esac

# ── 5. API pods ──────────────────────────────────────────────────────────────

ui_step 5 "${STEPS}" "API pods"
ui_text "One API pod serves up to about a thousand users. Several share the work through PostgreSQL — sessions, rate limits, live updates and the background queue are all there, so no Redis is needed — but every pod must see the same files: the data volume then has to be ReadWriteMany (NFS, CephFS / ODF, Azure Files, EFS …). docs/15-SCALING-AND-HA.md"

REPLICAS=1
RWX=0
STORAGE_CLASS=""
if ui_yesno "Run more than one API pod?" n; then
  ui_ask "replicaCount" "2" "API pods, 2 to 20. A rolling upgrade then has no outage." valid_replicas
  REPLICAS="${UI_VALUE}"
  RWX=1
  ui_ask "ReadWriteMany storage class" "$(pick "${OPENSHIFT}" ocs-storagecluster-cephfs nfs-client)" \
    "'kubectl get storageclass' lists them. Without RWX storage answer no above: one pod needs none."
  STORAGE_CLASS="${UI_VALUE}"
fi

# ── 6. traffic ───────────────────────────────────────────────────────────────

ui_step 6 "${STEPS}" "Getting traffic to it"

INGRESS=0
ROUTE=0
INGRESS_CLASS=""
TLS_SECRET=""
if [ "${OPENSHIFT}" = "1" ]; then
  ui_text "A Route for ${HOST}, edge TLS with the router's certificate (set route.tls for your own), 24h timeout for the live-update stream and long uploads."
  if ui_yesno "Create the Route?" y; then ROUTE=1; fi
else
  if ui_yesno "Create an Ingress for ${HOST}?" y; then
    INGRESS=1
    ui_ask "ingress.className" "nginx" \
      "The IngressClass your cluster uses ('kubectl get ingressclass'). The chart sets the ingress-nginx and F5 NGINX annotations itself: live-update streams unbuffered for 24h, uploads up to 21g on their own paths."
    INGRESS_CLASS="${UI_VALUE}"
    printf '\n'
    ui_ask "TLS secret name" "tasksense-tls" \
      "A kubernetes.io/tls Secret in ${NAMESPACE} for ${HOST}. Leave the default if cert-manager will create it."
    TLS_SECRET="${UI_VALUE}"
  fi
fi

# ── 7. storage, backups and images ───────────────────────────────────────────

ui_step 7 "${STEPS}" "Storage, backups and images"
ui_text "The data volume holds attachments, the nightly in-application archives and the upload staging area. Size it for your attachments plus the largest upload you accept."

ui_ask "persistence.size" "50Gi" "The database itself is elsewhere."
PV_SIZE="${UI_VALUE}"
if [ "${RWX}" = "0" ]; then
  printf '\n'
  printf '  %spersistence.storageClass%s\n' "${C_BOLD}" "${C_OFF}"
  ui_hint "Leave empty for the cluster default. 'kubectl get storageclass' lists them."
  printf '  > '
  IFS= read -r STORAGE_CLASS
fi

BACKUP=0
printf '\n'
if ui_yesno "Nightly database dump (pg_dump) onto its own volume, plus a dump before every upgrade?" y; then
  BACKUP=1
fi
ui_hint "Migrations are forward-only: the pre-upgrade dump is what a rollback restores. Attachments on the data volume need your volume snapshots either way."

MIRROR=""
# The chart's default imagePullSecrets name (values.yaml).
DEFAULT_PULL_SECRET="meiksense-registry"
PULL_SECRET="${DEFAULT_PULL_SECRET}"
PULL_SERVER="${REGISTRY_HOST}"
printf '\n'
ui_menu "Where do the cluster's nodes pull images from?" \
  "${REGISTRY_HOST}|directly or through a proxy, with your robot account and token" \
  "Internal registry|Harbor / Nexus / Quay mirror, or the offline bundle"
if [ "${UI_CHOICE}" = "2" ]; then
  ui_ask "Registry (host[/project])" "harbor.corp.internal" \
    "Becomes global.imageRegistry: ${DEFAULT_IMAGE} is pulled as <registry>/${DEFAULT_IMAGE#*/}, postgres as <registry>/library/postgres — the layout scripts/helm-airgap-load.sh pushes."
  MIRROR="${UI_VALUE%/}"
  PULL_SERVER="${MIRROR%%/*}"
  ui_ask "Pull secret name" "tasksense-pull" "A docker-registry Secret in ${NAMESPACE} for ${PULL_SERVER}." valid_name
  PULL_SECRET="${UI_VALUE}"
fi

CHART_REF="${OCI_CHART}"
printf '\n'
ui_menu "Install the chart from" \
  "${REGISTRY_HOST} (OCI)|${OCI_CHART} --version ${CHART_VERSION}" \
  "This directory|${CHART_DIR} — air-gapped, no access to ${REGISTRY_HOST}"
[ "${UI_CHOICE}" = "2" ] && CHART_REF="${CHART_DIR}"

# ── write it ─────────────────────────────────────────────────────────────────

{
  printf '# TaskSense — values for this cluster (chart %s).\n' "${CHART_VERSION}"
  printf '#\n'
  printf '# Written by ./tasksense. Only what differs from the chart defaults is\n'
  printf '# here; everything else is in helm/tasksense/values.yaml, which is worth\n'
  printf '# reading before an upgrade. Upgrade with -f this file, never --reuse-values.\n'
  printf '\n'
  printf 'appUrl: %s\n' "$(yq_str "${APP_URL}")"
  printf 'firstAdminEmail: %s\n' "$(yq_str "${ADMIN_EMAIL}")"
  if [ -n "${USE_EXISTING}" ]; then
    printf '\n# DATABASE_URL and STORAGE_SECRET come from this Secret.\n'
    printf 'existingSecret: %s\n' "$(yq_str "${USE_EXISTING}")"
  else
    printf 'databaseUrl: %s\n' "$(yq_str "${DATABASE_URL}")"
    printf 'storageSecret: %s\n' "$(yq_str "${STORAGE_SECRET}")"
  fi
  printf '\n'

  if [ -n "${MIRROR}" ]; then
    printf 'global:\n'
    printf '  imageRegistry: %s\n\n' "$(yq_str "${MIRROR}")"
  fi
  if [ "${PULL_SECRET}" != "${DEFAULT_PULL_SECRET}" ]; then
    printf 'imagePullSecrets:\n'
    printf '  - name: %s\n\n' "${PULL_SECRET}"
  fi

  printf 'config:\n'
  printf '  sessionTtlHours: %s\n' "${SESSION_TTL}"
  printf '  apiDocsEnabled: %s\n\n' "${API_DOCS}"

  if [ -n "${CA_FILE}" ]; then
    printf 'certs:\n'
    printf '  files:\n'
    printf '    corp-ca.pem: |\n'
    tr -d '\r' < "${CA_FILE}" | sed 's/^/      /'
    printf '  caBundle: corp-ca.pem\n\n'
  fi

  if [ "${REPLICAS}" != "1" ]; then
    printf 'replicaCount: %s\n\n' "${REPLICAS}"
  fi

  printf 'persistence:\n'
  printf '  size: %s\n' "$(yq_str "${PV_SIZE}")"
  [ -n "${STORAGE_CLASS}" ] && printf '  storageClass: %s\n' "$(yq_str "${STORAGE_CLASS}")"
  [ "${RWX}" = "1" ] && printf '  accessMode: ReadWriteMany\n'
  printf '\n'

  if [ "${BACKUP}" = "1" ]; then
    printf 'backup:\n'
    printf '  enabled: true\n\n'
  fi

  if [ "${INGRESS}" = "1" ]; then
    printf 'ingress:\n'
    printf '  enabled: true\n'
    printf '  className: %s\n' "$(yq_str "${INGRESS_CLASS}")"
    printf '  hosts:\n'
    printf '    - %s\n' "$(yq_str "${HOST}")"
    printf '  tls:\n'
    printf '    - secretName: %s\n' "$(yq_str "${TLS_SECRET}")"
    printf '      hosts: [%s]\n\n' "$(yq_str "${HOST}")"
  fi

  if [ "${OPENSHIFT}" = "1" ]; then
    printf 'route:\n'
    printf '  enabled: %s\n' "$(pick "${ROUTE}" true false)"
    [ "${ROUTE}" = "1" ] && printf '  host: %s\n' "$(yq_str "${HOST}")"
    printf '\n'
  fi
} > "${OUT}"
chmod 600 "${OUT}"

# ── what to do with it ───────────────────────────────────────────────────────

# The command as an array (run) and as text (shown). The OpenShift overlay goes
# BEFORE the values file: with -f, the later file wins, and yours must win.
HELM_CMD=(helm install tasksense "${CHART_REF}")
[ "${CHART_REF}" = "${OCI_CHART}" ] && HELM_CMD+=(--version "${CHART_VERSION}")
HELM_CMD+=(-n "${NAMESPACE}")
[ "${OPENSHIFT}" = "1" ] && HELM_CMD+=(-f "${CHART_DIR}/values-openshift.yaml")
HELM_CMD+=(-f "${OUT}" --wait --timeout 2h)
HELM_TEXT="${HELM_CMD[*]}"

KUBECTL="kubectl"
[ "${OPENSHIFT}" = "1" ] && KUBECTL="oc"
HAS_MIRROR=0; [ -n "${MIRROR}" ] && HAS_MIRROR=1
HAS_EXISTING=0; [ -n "${USE_EXISTING}" ] && HAS_EXISTING=1

cat <<EOF

  ${C_GREEN}✓${C_OFF} Written: ${C_BOLD}${OUT}${C_OFF}  ${C_DIM}(mode 600)${C_OFF}

  ${C_BOLD}1. Namespace and image pull secret${C_OFF}

    ${KUBECTL} create namespace ${NAMESPACE}        ${C_DIM}# skip if your platform team made it${C_OFF}
    ${KUBECTL} create secret docker-registry ${PULL_SECRET} -n ${NAMESPACE} \\
      --docker-server=${PULL_SERVER} \\
      --docker-username='$(pick "${HAS_MIRROR}" '<robot account>' "$(registry_user_hint)")' --docker-password='<token>'
EOF
if [ -z "${MIRROR}" ]; then
  cat <<EOF

    ${C_DIM}The robot account is pull-only and issued per customer; keep the
    single quotes, they stop the shell expanding the \$ in its name. None
    yet? Ask ${SUPPORT_EMAIL} — docs/13-REGISTRY-ACCESS.md${C_OFF}
EOF
else
  cat <<EOF

    ${C_DIM}Images not in ${MIRROR} yet? Build the offline bundle where ${REGISTRY_HOST} is
    reachable (scripts/helm-airgap-bundle.sh), then inside:
      ./helm-airgap-load.sh ${MIRROR}${C_OFF}
EOF
fi

if [ -n "${USE_EXISTING}" ]; then
  cat <<EOF

  ${C_BOLD}2. The Secret${C_OFF}  ${C_DIM}(DATABASE_URL and STORAGE_SECRET are in ${SECRETS_FILE}, mode 600)${C_OFF}

    ${KUBECTL} create secret generic ${USE_EXISTING} -n ${NAMESPACE} \\
      --from-env-file=${SECRETS_FILE}
    rm -f ${SECRETS_FILE}

    ${C_DIM}Add LICENSE_KEY, OIDC_CLIENT_SECRET, SMTP_PASS or METRICS_TOKEN lines to the
    file first if you use them. Or create it from Vault / your operator with the
    same key names. Keep STORAGE_SECRET with your database backups.${C_OFF}
EOF
fi

if [ "${CHART_REF}" = "${OCI_CHART}" ]; then
  cat <<EOF

  ${C_BOLD}$(pick "${HAS_EXISTING}" 3 2). Sign Helm in to the chart registry${C_OFF}

    echo '<token>' | helm registry login ${REGISTRY_HOST} -u '$(registry_user_hint)' --password-stdin
EOF
fi

cat <<EOF

  ${C_BOLD}Then install${C_OFF}

    ${HELM_TEXT}

EOF
if [ "${CHART_REF}" = "${OCI_CHART}" ]; then
  cat <<EOF
  ${C_DIM}Air-gapped instead: the same command with ${CHART_DIR} (or the .tgz from
  the offline bundle) in place of ${OCI_CHART}, and no --version.${C_OFF}
EOF
fi
cat <<EOF
  ${C_DIM}Expected: the NOTES ("TaskSense ${CHART_VERSION} — chart ${CHART_VERSION} …"), then check:
    ${KUBECTL} -n ${NAMESPACE} logs job/tasksense-migrate      # schema version <n> (dirty=false)
    helm test tasksense -n ${NAMESPACE}${C_OFF}

EOF

if [ -z "${USE_EXISTING}" ]; then
  warn "${OUT} contains the storage key and the database URL"
  ui_hint "Do not commit it. If it must live in Git, move DATABASE_URL and STORAGE_SECRET into a Secret and re-run choosing existingSecret."
  printf '\n'
fi

ui_menu "Now?" \
  "Review it first|print the file, then decide" \
  "Run helm install|if this cluster is yours to change" \
  "I will run it myself|the commands are above"

case "${UI_CHOICE}" in
  1)
    printf '\n'
    sed 's/^/  /' "${OUT}"
    printf '\n'
    ui_yesno "Run the install now?" n || exit 0
    ;;
  3) exit 0 ;;
esac

# Choice 2, or 1 confirmed.
command -v helm >/dev/null 2>&1 || die "helm is not on this machine" \
  "Install Helm 3.14+, or copy ${OUT} to a machine that has it."
if [ -n "${USE_EXISTING}" ] && ! "${KUBECTL}" -n "${NAMESPACE}" get secret "${USE_EXISTING}" >/dev/null 2>&1; then
  die "the Secret ${USE_EXISTING} does not exist in ${NAMESPACE} yet" "Create it first (step 2 above), then run: ${HELM_TEXT}"
fi
printf '\n'
"${HELM_CMD[@]}"
