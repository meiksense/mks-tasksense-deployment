# Installing on Kubernetes

For clusters you already run. If you do not have one, [Docker
Compose](01-INSTALL-COMPOSE.md) is easier to operate and easier to restore, and
for a few hundred users the capacity difference is theoretical. OpenShift uses
the same chart — read this page, then [03-INSTALL-OPENSHIFT](03-INSTALL-OPENSHIFT.md)
for what differs.

| Requirement | |
|---|---|
| Kubernetes | 1.25 or newer (OpenShift 4.12+) |
| Helm | 3.14 or newer (3.8 is the floor for OCI charts; 3.14 adds `--reset-then-reuse-values`) |
| PostgreSQL | **17**, **external** — from an operator, a managed service or your platform team. Connected directly or through PgBouncer in `session` mode only — [16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md) |
| Storage | A storage class for the data volume (ReadWriteOnce; **ReadWriteMany** for the import worker, and for more than one API pod unless attachments live in an object store) |
| Redis | **Not used by TaskSense.** The `redis.*` values are kept exactly as in the previous version (Node.js + MongoDB), for a possible later use; leave them empty |
| Ingress | An ingress controller (ingress-nginx or F5 NGINX get their annotations automatically) |
| Registry | A pull-only robot account from us (username + token), or your own mirror — [13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md) |
| TaskSense | 1.1.0 or newer (chart `tasksense` 1.1.0) |

> **Upgrading a release of the previous version (Node.js + MongoDB)?** It is
> not a fresh install: the data moves from MongoDB to PostgreSQL, and the chart
> refuses such a release unless you ask for that move explicitly. Follow
> [08-UPGRADE › In place on Kubernetes and OpenShift](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift)
> (or [side by side](08-UPGRADE.md#b-side-by-side)).
>
> **Not in TaskSense 1.1.0:** the service desk, ITSM and ITAM (customer portal,
> SLAs, queues, request types, assets). They are designed separately and come
> in a later release; an installation that uses them stays on the previous
> version until then ([08-UPGRADE](08-UPGRADE.md#what-is-not-in-tasksense-110)).

---

## What the chart installs

By default TaskSense is **one API pod and the Jira sync worker**, plus optional
import and automation workers. Every one of them is the same image running
`tasksense-worker` with a different `WORKER_ROLE`.

**Several API pods need no Redis.** `replicaCount` can be 2 to 20, with an
optional HorizontalPodAutoscaler and PodDisruptionBudget: the pods share
everything through PostgreSQL — background work through a transactional
outbox, scheduled jobs under a PostgreSQL advisory lock so each runs once per
period, live updates through `LISTEN`/`NOTIFY`, sessions, lockouts and
rate-limit counters as rows. What they do need is shared file storage: a
`ReadWriteMany` data volume, or attachments in an S3-compatible store
(Admin → Storage). Rolling updates need no Redis either.
[15-SCALING-AND-HA](15-SCALING-AND-HA.md) explains the layouts and the numbers.

| Object | What it is |
|---|---|
| Deployment `<release>` | The API (port 3000), `replicaCount` pods (1 by default), `WORKER_ROLE=all` (or `api` with the import worker) |
| Deployment `<release>-sync` *(on by default)* | The Jira sync worker, `WORKER_ROLE=sync` — the Jira two-way sync and the Jira and Confluence migrations as they are ported. The API then runs with `JIRA_SYNC_RUNNER=external`. `jiraSync.enabled: false` turns it off |
| Service `<release>-sync` *(with the sync worker)* | ClusterIP, port 3100: `/live`, `/ready` — probes only |
| Deployment `<release>-automation` *(off by default)* | The automation worker, `WORKER_ROLE=automation` — automation rules, their scheduled sweeps and chains. Every other pod then runs with `AUTOMATION_RUNNER=external`. `automationWorker.enabled: true` turns it on |
| Service `<release>-automation` *(with the automation worker)* | ClusterIP, port 3200: `/live`, `/ready` — probes only |
| Deployment and Service `<release>-assistant` *(off by default)* | The Tilo AI chat's pods, `WORKER_ROLE=assistant` — they serve `/api/v1/assistant` only (the Ingress or Route sends it there) and run no background work. `assistant.enabled: true` turns them on; off, the API serves the chat ([12-AI-MODELS](12-AI-MODELS.md#where-the-chat-runs)) |
| HorizontalPodAutoscaler `<release>` *(opt-in)* | `autoscaling.*`, `autoscaling/v2` |
| PodDisruptionBudget `<release>` *(opt-in)* | `maxUnavailable: 1` for the API pods |
| Deployment `<release>-worker` *(opt-in)* | The import worker, `WORKER_ROLE=worker` — imports only. The Jira site-backup import it is for is not yet available in 1.1.0; it follows in a later release |
| Job `<release>-migrate` (hook) | `tasksense-migrate up` — schema migrations, **before** the new pods start, on install and upgrade; first, in an init container, `tasksense-migrate prebuild` — a release's large indexes built `CONCURRENTLY` while the previous release serves ([08-UPGRADE](08-UPGRADE.md#large-indexes-built-before-the-outage)) |
| Job `<release>-pre-upgrade-backup` (hook, opt-in) | `pg_dump -Fc` before the migrations of every upgrade |
| CronJob `<release>-backup` *(opt-in)* | Nightly `pg_dump -Fc` |
| Hook Jobs of the upgrade from the previous version *(only with `upgrade.fromV1`)* | Configuration copies, the previous version's `mongodump`, the import — [08-UPGRADE](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift) |
| PVC `<release>-data` | Attachments, upload staging (`TMPDIR`), the application's own snapshots — mounted at `/app/data`. Kept on uninstall |
| PVC `<release>-backups` *(opt-in)* | The dumps. Kept on uninstall |
| ConfigMap `<release>-env` | Every non-secret setting, explicitly — `kubectl get cm` shows what runs |
| Secret `<release>-secrets` | Unless you supply `existingSecret` |
| Service, Ingress ×4 *(or a Route; two with the assistant pods)* | Main, event streams, the AI chat, large uploads — see [Networking](#networking) |
| ServiceAccount | No permissions, no token mounted |
| NetworkPolicy, ServiceMonitor *(opt-in)* | Default-deny egress; Prometheus Operator |
| Pod `<release>-test-ready` (`helm test`) | Ready + version check through the Service |

Every pod runs non-root with a read-only root filesystem, all capabilities
dropped, no privilege escalation, `RuntimeDefault` seccomp and no
ServiceAccount token — a namespace labelled for Pod Security Admission
`restricted` admits all of them. The image is distroless: no shell, no package
manager; its only writable paths are the data volume (`/app/data`) and a small
`/tmp`. On Kubernetes the image's uid 1001 (gid 0) is pinned (fsGroup 1001;
the backup Jobs use the `postgres` image's 999); on OpenShift nothing is
pinned and the `restricted-v2` SCC assigns the uid — the chart detects which
one it is talking to.

---

## Install

The steps assume namespace `tasksense` and release name `tasksense`. Replace
`1.1.0` with the version you are installing.

### Step 1 — Namespace and image pull secret

```bash
kubectl create namespace tasksense

kubectl create secret docker-registry meiksense-registry -n tasksense \
  --docker-server=registry.meiksense.com \
  --docker-username='robot$example-corp' \
  --docker-password="$TASKSENSE_REGISTRY_TOKEN"
```

Expected:

```
namespace/tasksense created
secret/meiksense-registry created
```

The username is your robot account, `robot$<customer>`, exactly as we sent it
— in **single quotes**, so the shell leaves the `$` alone. The account is
pull-only and issued per customer; none yet, ask **info@meiksense.com**
([13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md)). The chart expects the secret to
be named `meiksense-registry` by default (`imagePullSecrets`). From your own mirror, see [Air-gapped](#air-gapped-install).

To pull the chart itself from the OCI registry, sign Helm in once:

```bash
echo "$TASKSENSE_REGISTRY_TOKEN" | helm registry login registry.meiksense.com -u 'robot$example-corp' --password-stdin
```

Expected: `Login Succeeded`.

### Step 2 — The Secret

The values in a Helm release are readable by anyone who can read the release.
Create the secrets yourself — or from Vault, sealed-secrets, an external-secrets
operator — and give the chart the name:

```bash
umask 077
cat > tasksense-secrets.env <<'EOF'
DATABASE_URL=postgres://tasksense:PASSWORD@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
EOF
printf 'STORAGE_SECRET=%s\n' "$(openssl rand -base64 32)" >> tasksense-secrets.env

kubectl create secret generic tasksense-secrets -n tasksense --from-env-file=tasksense-secrets.env
```

Expected: `secret/tasksense-secrets created`. Then store `STORAGE_SECRET` with
your database backups and delete the file (`shred -u tasksense-secrets.env`).

| Key | | |
|---|---|---|
| `DATABASE_URL` | required | `postgres://user:password@host:5432/database?sslmode=verify-full&sslrootcert=/certs/<ca>.pem`. Percent-encode `/ : @ ? # [ ] %` in the password — a hex password (`openssl rand -hex 24`) needs none. The host is PostgreSQL itself, or PgBouncer in `session` mode — never transaction pooling ([16](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer)) |
| `STORAGE_SECRET` | required | ≥ 32 characters. Encrypts stored provider credentials. **Not recoverable** — back it up with the database. **Upgrading from the previous version: the same value as there** ([08](08-UPGRADE.md#storage_secret-carries-over)) |
| `METRICS_TOKEN` | with `metrics.enabled` | Bearer token for `/api/v1/metrics` (`openssl rand -hex 32`) |
| `LICENSE_KEY` | optional | Your licence, if you keep it in configuration. Otherwise paste it into Admin → Licence after the first sign-in, which wins over this key ([14-LICENSING](14-LICENSING.md)) |
| `OIDC_CLIENT_SECRET` | with OIDC | [05-IDENTITY](05-IDENTITY.md) |
| `SMTP_PASS` | with an authenticated relay | |

`APP_URL`, `CORS_ALLOWED_ORIGINS` and `FIRST_ADMIN_EMAIL` are not secrets: the
chart renders them from `appUrl` / `firstAdminEmail`.

For a quick trial you can instead put `databaseUrl` and `storageSecret` in the
values file and leave `existingSecret` empty — the chart then renders the Secret.

### Step 3 — The values file

Either let the wizard ask and write it:

```bash
./tasksense          # → Kubernetes
```

It writes `my-values.yaml` (mode 600, in `.gitignore`), prints the exact
`kubectl` and `helm` commands, and runs nothing unless you ask it to.

Or write it yourself. The minimal file:

```yaml
# my-values.yaml
appUrl: https://tasksense.corp.internal
firstAdminEmail: tasksense-admin@corp.internal
existingSecret: tasksense-secrets

ingress:
  enabled: true
  className: nginx
  tls:
    - secretName: tasksense-tls
      hosts: [tasksense.corp.internal]
```

`ingress.hosts` defaults to the host of `appUrl`. Everything else has a working
default chosen for production: 12-hour sessions, the API reference off, JSON logs, task
execution off. Add what applies to you:

```yaml
# Your internal CA — PostgreSQL TLS, SMTP, OIDC and an LLM gateway in one place.
# Mounted at /certs; the chart sets SSL_CERT_DIR=/certs, so every PEM there is
# trusted in addition to the system roots. DATABASE_URL names the same file in
# sslrootcert=/certs/corp-ca.pem.
certs:
  files:
    corp-ca.pem: |
      -----BEGIN CERTIFICATE-----
      ...
      -----END CERTIFICATE-----

# The database pool, per process (the application's defaults shown).
config:
  database:
    maxConns: 20                   # DB_MAX_CONNS
    minConns: 2                    # DB_MIN_CONNS

# Nightly dump + a dump before every upgrade, on their own volume.
backup:
  enabled: true
  timeZone: Europe/Berlin

# Bound outbound traffic to what TaskSense needs.
networkPolicy:
  enabled: true
  egressCIDRs: [10.20.0.0/16]      # PostgreSQL, directory, mail relay, IdP

# More than one API pod: ReadWriteMany storage (or attachments in an object store). No Redis.
replicaCount: 3
persistence:
  accessMode: ReadWriteMany
  storageClass: nfs-client
  size: 200Gi
podDisruptionBudget:
  enabled: true
```

An API pod opens up to `maxConns` + 7 connections, the sync worker up to
`maxConns` + 1: three API pods and the sync worker can hold up to 102, already
more than PostgreSQL's default `max_connections` of 100 — size it for the
processes you run, or lower
`maxConns` ([16 › The connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget)).
[15-SCALING-AND-HA](15-SCALING-AND-HA.md) covers autoscaling, spreading the
pods over nodes and rolling updates.

The full list is in [the values reference](#values-reference) below and, with
explanations, in `helm/tasksense/values.yaml`.

### Step 4 — Render it first

```bash
helm template tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version 1.1.0 \
  -n tasksense -f my-values.yaml > /tmp/tasksense-rendered.yaml && echo rendered
```

Expected: `rendered`. The chart refuses a configuration that would install
something broken, and names the value to change. Among them:

| You set | The render fails because |
|---|---|
| neither `databaseUrl` nor `existingSecret` | there is no database to connect to |
| `replicaCount: 21` | `replicaCount=21 is above the supported maximum of 20` |
| `autoscaling.maxReplicas: 21` | `autoscaling.maxReplicas=21 is above the supported maximum of 20` |
| `strategy.type: RollingUpdate` on `ReadWriteOncePod` | a rolling update needs a second pod on the volume, which `ReadWriteOncePod` forbids |
| `terminationGracePeriodSeconds` below `preStopSleepSeconds` + 20 | `terminationGracePeriodSeconds (…) must be at least preStopSleepSeconds + 20 …` |
| `worker.enabled` on ReadWriteOnce | `worker.enabled=true needs persistence.accessMode=ReadWriteMany …` |
| the sync worker (default) with `persistence.accessMode: ReadWriteOncePod` | `jiraSync.enabled=true (the default) cannot run with persistence.accessMode=ReadWriteOncePod …` — set `jiraSync.enabled: false` |
| the sync worker (default) with `persistence.enabled: false` | `jiraSync.enabled=true (the default) requires persistence.enabled=true …` — set `jiraSync.enabled: false` |
| a short `storageSecret` | `storageSecret must be at least 32 characters …` |
| `config.agentExecutor: on` | `… this chart always renders AGENT_EXECUTOR=off …` |
| metrics without a token | `metrics.token is required when metrics.enabled …` |
| against a live release of the previous version (its ConfigMap names MongoDB), without `upgrade.fromV1` (and the other `upgrade.*` guards) | the move from MongoDB must be asked for — [08-UPGRADE](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift) |

### Step 5 — Install

```bash
helm install tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version 1.1.0 \
  -n tasksense -f my-values.yaml --wait --timeout 2h
```

From a checkout of this repository (or the offline bundle) use the chart
directory instead: `helm install tasksense ./helm/tasksense -n tasksense -f my-values.yaml --wait --timeout 2h`.

`--timeout 2h`, not the default 5: the migration Job is a hook and Helm waits
for it; on an existing database a migration can take minutes.

Expected (abridged):

```
NAME: tasksense
NAMESPACE: tasksense
STATUS: deployed
REVISION: 1
TEST SUITE: None
NOTES:
TaskSense 1.1.0 — chart 1.1.0, release tasksense (revision 1) in tasksense.

  image        registry.meiksense.com/tasksense/mks-tasksense:1.1.0
  ...
```

### Step 6 — Verify

```bash
kubectl -n tasksense get pods
kubectl -n tasksense logs job/tasksense-migrate
helm test tasksense -n tasksense --logs
```

Expected:

```
NAME                              READY   STATUS      RESTARTS   AGE
tasksense-5d8c7b9f6d-x2kqp        1/1     Running     0          2m
tasksense-sync-6c9f8d7b5c-r4t8n   1/1     Running     0          2m
tasksense-migrate-7wq9z           0/1     Completed   0          3m
```

The migration log ends with the schema version the database is at, not dirty:
`schema version <n> (dirty=false)`. `helm test` prints `Phase: Succeeded`.
(`--logs` is the only way to read the test pod's output: the pod is deleted
once it succeeds.) From outside the cluster:

```bash
curl -s https://tasksense.corp.internal/api/v1/health/ready
curl -s https://tasksense.corp.internal/api/v1/version
```

Expected:

```
{"status":"ok","service":"tasksense-api","timestamp":"…","database":"up","schema":{"state":"ok","version":<n>}}
{"version":"1.1.0","commit":"…","builtAt":"…","service":"tasksense-api"}
```

`/version` reports what is actually running — the first thing to check after an
upgrade and the first line of any support conversation.

There is no shell in the image, so `kubectl exec … -- sh` fails. Run the tools
it ships by name:

```bash
kubectl -n tasksense exec deploy/tasksense -- tasksense-migrate version
```

Expected: `schema version <n> (dirty=false)`.

### Step 7 — First sign-in

`firstAdminEmail` is the administrator of the new, empty workspace and has **no
password**. Sign in through your identity provider (OIDC) or directory (Admin →
Authentication, configured in the application), or register with that address
to set one. No default credential ships with the product.

---

## Private CA

Everything TaskSense connects to with TLS — PostgreSQL, the mail relay, LDAPS,
the OIDC issuer, an internal model gateway — is verified against the system
roots plus every PEM file under `/certs`: the chart mounts your CA there and
sets `SSL_CERT_DIR=/certs`. Mount it once and every connection trusts it:

| Source | Value | Use for |
|---|---|---|
| Inline PEM | `certs.files.<name>.pem` | CA bundles (public) — simplest |
| Your ConfigMap | `certs.existingConfigMap` | CA bundles managed elsewhere |
| Your Secret | `certs.existingSecret` | client certificates and keys |

All of them appear read-only under `/certs` in the API, the workers, the
migration Job and the backup Jobs. PostgreSQL is the one connection that also
names the file itself: `sslmode=verify-full&sslrootcert=/certs/corp-ca.pem` in
`DATABASE_URL`. The directory (LDAP) CA is the exception: it is pasted in the
application, Admin → Authentication.

```bash
kubectl -n tasksense exec deploy/tasksense -- tasksense-healthcheck http://127.0.0.1:3000/api/v1/health/ready && echo ready
kubectl -n tasksense get pod -l app.kubernetes.io/name=tasksense -o jsonpath='{.items[0].spec.volumes[*].name}{"\n"}'
```

Expected: `ready` (the database answered over TLS), and a volume for the
certificates among the pod's volumes. There is no `ls` in the image to list
`/certs`; a TLS problem is named in the pod's log.

---

## The import worker

The import worker (`worker.enabled`) runs imports in a pod of its own
(`WORKER_ROLE=worker`, its own memory limit), so a long import cannot take the
user-facing API down. Its main workload, the Jira site-backup (`entities.xml`)
import, **is not yet available in 1.1.0; it follows in a later release** — on
1.1.0 leave it off.

When a release that needs it says so: the API stages uploads on the data
volume and the worker reads the same files, usually from another node, so
`worker.enabled` requires `persistence.accessMode: ReadWriteMany` — NFS,
CephFS / ODF, Azure Files, EFS, Longhorn RWX. Its health answers on port 3200
(`/live`, `/ready`).

**An installation already running on a ReadWriteOnce claim** cannot switch it
to ReadWriteMany in place. Scale the API to 0, create an RWX claim, copy the
data across with a one-off pod that mounts both (`cp -a`), then upgrade with
`persistence.accessMode: ReadWriteMany` and
`persistence.existingClaim: <the new claim>`. The old claim stays (it is kept
on uninstall too) until you delete it.

---

## The Jira sync worker

On by default (`jiraSync.enabled: true`). The Jira two-way sync and the Jira
and Confluence migrations over the API run in this pod (`<release>-sync`)
instead of the API, so reading a whole Jira site never shares memory with the
people using the product. These are **being ported**: the sync worker is in
place and runs them as they arrive — the release notes of your version say what
is there. Until an administrator connects Jira it only answers its
probes.

- **Storage.** It writes Jira attachments into the workspace's storage. With
  the local provider that is the data claim:
  - `ReadWriteMany`: it runs on any node;
  - `ReadWriteOnce`: the chart schedules it onto the API pod's node, which a
    ReadWriteOnce volume allows;
  - `ReadWriteOncePod` or `persistence.enabled: false`: the chart refuses —
    set `jiraSync.enabled: false`.

  With S3 / MinIO / WebDAV attachments the claim still holds upload staging,
  so the same rule applies.
- **Egress.** This pod calls Jira and Confluence. With `networkPolicy.enabled`
  its egress needs the Jira site on 443 —
  [18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md), row O15 — and the
  site in `config.egressAllowlist`.
- **Database.** One more process against PostgreSQL: count it in the
  connection budget.
- **Redis.** Not needed.
- **Resources.** `jiraSync.resources`; `jiraSync.heapMb` sets its `GOMEMLIMIT`.
  Fit it in the namespace's quota.

```bash
kubectl -n tasksense get pods -l app.kubernetes.io/component=sync
kubectl -n tasksense rollout status deploy/tasksense-sync
```

Expected: the pod `1/1 Running`, and `successfully rolled out`. More:
[15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-jira-sync-worker).

---

## Networking

### Ingress

The chart renders four Ingress objects for the same host(s), because four
kinds of traffic need different proxy settings and annotations apply per object:

| Object | Paths | Settings |
|---|---|---|
| `tasksense` | `/` | body `ingress.maxBody` (25m), timeouts `ingress.timeoutSeconds` (3600) |
| `tasksense-stream` | the live-update streams, `/api/v1/sync/stream` and `/api/v1/agents/events/stream` | buffering **off**, timeouts 24h — server-sent events; buffered, the interface looks frozen |
| `tasksense-assistant` | `/api/v1/assistant` — the Tilo AI chat; to the assistant pods with `assistant.enabled`, else the API | buffering **off** (answers stream), timeouts `ingress.assistantTimeoutSeconds` (900) |
| `tasksense-upload` | the upload routes in `ingress.uploadPaths` — attachments of tasks and documents, the Jira-compatible `/rest/api/{2,3}/issue/<id>/attachments`, imports | body `ingress.uploadMaxBody` (21g), request buffering **off**, timeouts 4h |

Request buffering is off on the upload paths because nginx would otherwise
spool a large body to its own disk before forwarding it — and every upload
dies with a 408 once that disk fills.

The annotations are set for **ingress-nginx** (`nginx.ingress.kubernetes.io/*`)
and **F5 NGINX** (`nginx.org/*`); other controllers ignore them — add theirs
through `ingress.annotations` (all objects), `ingress.streamAnnotations`,
`ingress.assistantAnnotations` or `ingress.uploadAnnotations`. The attachment paths carry ids, so they are regular
expressions (`ImplementationSpecific`); on a controller without regex paths,
replace `ingress.uploadPaths` with prefixes it understands. `cert-manager.io/*`
annotations are applied to the main object only, so one Certificate owns the
TLS secret all three share.

### NetworkPolicy

Off by default, worth turning on. It selects every pod of the release (API,
workers, Jobs), allows ingress from the ingress controller (and the
`ingressNamespaceSelectors` you list) and egress only to the cluster DNS and
`egressCIDRs`. The application makes outbound requests to URLs an administrator
configures — webhooks, a model endpoint — and this is the layer that bounds
them. Namespaces are detected (`ingress-nginx`, `monitoring`, `kube-system`
here; the router, user-workload monitoring and `openshift-dns` on OpenShift)
and can be set explicitly.

**PostgreSQL** on 5432 must be reachable: its address in `egressCIDRs`, or —
for an in-cluster PostgreSQL in another namespace, from an operator — a rule in
`networkPolicy.extraEgress`:

```yaml
networkPolicy:
  enabled: true
  extraEgress:
    - to:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: databases }
      ports:
        - { protocol: TCP, port: 5432 }
```

With PgBouncer in front, the rule names PgBouncer's address and port instead.
`networkPolicy.redis.*` is kept from the previous version and only renders with
Redis configured; TaskSense needs no Redis egress.

---

## Backups and restore

`backup.enabled: true` creates a backups volume (`backup.persistence`, kept on
uninstall) and:

- a **CronJob** (`backup.schedule`, `0 2 * * *`) that runs `pg_dump -Fc` (the
  `backup.image`, `postgres:17-alpine`) of the database `DATABASE_URL` names — a
  compressed custom-format dump that `pg_restore` reads;
- with `migrations.backupBeforeUpgrade` (default true), a **pre-upgrade Job**
  that dumps the database **before** the migrations run. A failed dump stops
  the upgrade before anything is migrated.

Dumps older than `backup.retentionDays` (30) are deleted. The database
password never appears on a command line.

The very first upgrade that turns backups on takes no pre-upgrade dump — the
volume is created by that revision; NOTES says so. Every later one does.

These are dumps of the **database only**. Attachments live on the data volume:
snapshot `tasksense-data` with your CSI snapshots or backup tooling (Velero,
Kasten, Commvault …). A PostgreSQL operator or managed service with its own
backups and point-in-time recovery can leave `backup.enabled` off. The full DR
picture is [07-BACKUP-DR](07-BACKUP-DR.md).

List the dumps:

```bash
kubectl -n tasksense run backups-ls --rm -it --restart=Never --image=postgres:17-alpine \
  --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":70,"fsGroup":70},"containers":[{"name":"ls","image":"postgres:17-alpine","command":["ls","-lh","/backups"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"b","mountPath":"/backups"}]}],"volumes":[{"name":"b","persistentVolumeClaim":{"claimName":"tasksense-backups"}}]}}'
```

(On OpenShift drop the `runAsUser` and `fsGroup` fields.) With a ReadWriteOnce
backups volume, run it when no backup Job is active.

### Restoring a dump

A restore **replaces** the database. Stop the application first, so nothing
writes during it:

```bash
kubectl -n tasksense scale deploy/tasksense --replicas=0
kubectl -n tasksense scale deploy/tasksense-sync --replicas=0
kubectl -n tasksense scale deploy/tasksense-worker --replicas=0       # if enabled
kubectl -n tasksense scale deploy/tasksense-automation --replicas=0   # if enabled
```

This stops every API pod, however many run. With `autoscaling.enabled` the
HorizontalPodAutoscaler leaves a Deployment at 0 alone; scale it back to
`autoscaling.minReplicas` afterwards and the HPA takes over again.

`pg_restore --clean` drops and recreates what the dump contains. Tables a later
migration added are not in the dump and would stay behind, and the next
upgrade's migration would then stop on them. So for a rollback across a
migration, restore into an **empty** database: your DBA (or the database's
owner account) drops and recreates it first, with the extensions
([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md#what-tasksense-needs-from-the-database)).

Then run a one-off Job (set `DUMP` to the file, and the Secret name to yours):

```yaml
# restore-job.yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: tasksense-restore
  namespace: tasksense
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      securityContext: { runAsNonRoot: true, runAsUser: 999, fsGroup: 999, seccompProfile: { type: RuntimeDefault } }  # OpenShift: drop runAsUser/fsGroup
      containers:
        - name: restore
          image: postgres:17-alpine        # your mirror's path with global.imageRegistry
          env:
            - { name: DUMP, value: <the dump file> }
            - name: DATABASE_URL
              valueFrom: { secretKeyRef: { name: tasksense-secrets, key: DATABASE_URL } }
          command:
            - /bin/bash
            - -c
            - |
              set -euo pipefail
              pg_restore --clean --if-exists --no-owner -d "$DATABASE_URL" "/backups/${DUMP}"
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          volumeMounts:
            - { name: backups, mountPath: /backups, readOnly: true }
            # - { name: certs, mountPath: /certs, readOnly: true }   # if DATABASE_URL names sslrootcert=/certs/…
      volumes:
        - { name: backups, persistentVolumeClaim: { claimName: tasksense-backups } }
        # - { name: certs, configMap: { name: tasksense-ca } }
```

```bash
kubectl apply -f restore-job.yaml
kubectl -n tasksense logs -f job/tasksense-restore
```

The connection string comes from the Secret into the Job's environment; it is
never typed on your command line or written into the Job. Expected: the Job
`Complete`, with no `error:` lines in its log (`pg_restore` prints nothing on
success). Then bring the application back at the version that matches the
dump — see [Rollback](#rollback) — and delete the Job.

---

## Upgrade

From one release of TaskSense 1.1.0 or later to the next. **From the previous
version (Node.js + MongoDB)** the procedure is different — the data moves from
MongoDB to PostgreSQL: [08-UPGRADE › In place on Kubernetes and OpenShift](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift).

1. Read the release notes. Versions may be skipped: migrations apply in order.
   Downgrades are not supported — see [Rollback](#rollback).
2. Make sure there is a fresh dump: `backup.enabled` takes one automatically
   before the migrations; otherwise take your own now (or a snapshot from your
   PostgreSQL operator). Migrations are **forward-only**.
3. Render the new version with your file, as in Step 4.
4. Upgrade — with your values file, **never `--reuse-values`** across chart
   versions (it drops every default the new chart adds):

   ```bash
   helm upgrade tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version 1.2.0 \
     -n tasksense -f my-values.yaml --wait --timeout 2h
   ```

   (Helm 3.14+: `--reset-then-reuse-values` is the safe form of reuse.)

Expected: `Release "tasksense" has been upgraded. Happy Helming!`, then the NOTES
with the new version, and:

```bash
kubectl -n tasksense logs job/tasksense-pre-upgrade-backup | tail -1   # the dump it wrote
kubectl -n tasksense logs job/tasksense-migrate | tail -1              # schema version <n> (dirty=false)
curl -s https://tasksense.corp.internal/api/v1/version                 # the new version
```

The order inside `helm upgrade` is fixed by hook weights: hook copies of the
configuration → pre-upgrade dump → migrations → the pods are replaced. The old
version keeps serving while the dump and the migrations run; for a dump of
exactly the last state, scale the API to 0 before upgrading.

How the pods are replaced follows `strategy.type`. Rolling updates need no
Redis: each new pod starts and becomes ready before an old one stops. On a
`ReadWriteOnce` volume the new pod is scheduled onto the node that holds the
volume, so that node needs room for one more API pod during the upgrade. A
release whose notes say it is **not** rolling-safe is upgraded with
`--set strategy.type=Recreate`: the old pods stop before the new one starts, a
short interruption; live views reconnect on their own.

## Rollback

`helm rollback` reverts the manifests, **not** the database — **application
only**. A migration that ran stays applied, and the older version would run
on a schema it does not know. So a rollback after a migrating upgrade is a
restore:

1. Stop the application (`kubectl scale … --replicas=0`, as above).
2. Restore the pre-upgrade dump taken by that upgrade into an empty database
   ([Restoring a dump](#restoring-a-dump)).
3. Roll the release back:

   ```bash
   helm history tasksense -n tasksense
   helm rollback tasksense <previous revision> -n tasksense --wait --timeout 2h
   ```

Expected: `Rollback was a success! Happy Helming!`; `/api/v1/version` reports
the older version and `helm test` passes. If the upgrade ran no migration
(the schema version in the migrate log did not change), step 2 is unnecessary.

Rolling a TaskSense 1.1.0 release back to the previous version (Node.js +
MongoDB) is a different procedure — the previous version comes back on its
untouched MongoDB:
[08-UPGRADE › Rolling back to the previous version](08-UPGRADE.md#rolling-back-to-the-previous-version).

---

## Air-gapped install

On a machine with internet access, from a checkout of this repository at the
release tag, signed in to `registry.meiksense.com`:

```bash
scripts/helm-airgap-bundle.sh --version 1.1.0
```

Expected: `==> …/dist/tasksense-helm-airgap-1.1.0.tar.gz` and its `.sha256`. The
bundle holds the chart package, `values-openshift.yaml`, the TaskSense image,
the `postgres` image the backup Jobs use, and — with `--with-v1-tools` —
`mongo` for the upgrade import from the previous version (linux/amd64; `--platform` to change), a manifest with image
digests and SHA-256 checksums. `--from-oci` bundles the published chart instead
of the checkout.

Inside the network, signed in to your registry (`docker login`, `podman login`
or `skopeo login` — any of the three works):

```bash
sha256sum -c tasksense-helm-airgap-1.1.0.tar.gz.sha256
mkdir tasksense-bundle && tar -xzf tasksense-helm-airgap-1.1.0.tar.gz -C tasksense-bundle
cd tasksense-bundle
./helm-airgap-load.sh harbor.corp.internal            # --push-chart to also push the chart
```

Expected: every checksum `OK`, then

```
  registry.meiksense.com/tasksense/mks-tasksense:1.1.0 -> harbor.corp.internal/tasksense/mks-tasksense:1.1.0
  postgres:17-alpine -> harbor.corp.internal/library/postgres:17-alpine
```

and the install command. That is the rule `global.imageRegistry` applies: the
registry host is replaced and the path kept; Docker Hub official images gain
`library/`. Install with:

```bash
kubectl create secret docker-registry tasksense-pull -n tasksense \
  --docker-server=harbor.corp.internal --docker-username='<robot account>' --docker-password='<token>'

helm install tasksense ./tasksense-1.1.0.tgz -n tasksense \
  --set global.imageRegistry=harbor.corp.internal \
  --set 'imagePullSecrets[0].name=tasksense-pull' \
  -f my-values.yaml --wait --timeout 2h
```

If your mirror already follows the Compose layout (`load-images.sh --registry
harbor.corp.internal/tasksense`), leave `global.imageRegistry` empty and name
the repositories instead: `image.repository` for the TaskSense image and
`backup.image.repository` for `postgres`, each with the path `load-images.sh`
printed.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `helm install` fails with `… is not supported` / `… is required` | A render guard | The message names the value — Step 4 table |
| `timed out waiting for the condition` on install/upgrade | `--timeout` shorter than the migration | Re-run with `--timeout 2h`; read `kubectl logs job/tasksense-migrate` |
| Migration Job `Error`, release `failed` | A migration failed | `kubectl logs job/tasksense-migrate`; fix the cause (often reachability, credentials, or the right to create an extension), upgrade again |
| `database: unreachable after … attempts` in a log | Address, DNS, firewall, PostgreSQL's `pg_hba.conf` | Check `DATABASE_URL`; with NetworkPolicy, 5432 in `egressCIDRs` or `extraEgress` |
| `password authentication failed for user …` | Wrong password, or an unencoded character in the URL | Percent-encode the password, or use a hex one |
| `x509: certificate signed by unknown authority` | Your CA is not under `/certs` | `certs.*`, and `sslrootcert=/certs/<file>` in `DATABASE_URL` |
| `permission denied to create extension "…"` in the migration log | The account may not `CREATE EXTENSION` | A DBA creates `citext`, `pg_trgm`, `fuzzystrmatch` first ([16](16-EXTERNAL-DATABASES.md#what-tasksense-needs-from-the-database)) |
| `/api/v1/health` answers 503; the log says the schema migration is dirty | A migration failed half-way | Read the migrate log, fix the cause, then `tasksense-migrate force <version>` — [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md) |
| Live updates stop, scheduled jobs misbehave, `prepared statement … already exists` | PgBouncer in `transaction` or `statement` mode | Connect directly or through PgBouncer in `session` mode ([16](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer)) |
| `sorry, too many clients already` | API pods × (`config.database.maxConns` + 7), plus the workers, above `max_connections` | Lower `maxConns` or raise `max_connections` ([16](16-EXTERNAL-DATABASES.md#the-connection-budget)) |
| Pod `CrashLoopBackOff` on a fresh database | The migration hook never ran — the manifests were applied without Helm hooks (`helm template \| kubectl apply`, a GitOps tool that drops hooks) | Install with `helm`, let your GitOps tool run the hook (Argo CD maps it to PreSync), or set `migrations.enabled=false` so the API migrates at start (`MIGRATE_ON_START=true`) |
| `ImagePullBackOff` | Pull secret missing / wrong server or username | `kubectl -n tasksense get secret meiksense-registry`; with a mirror, `imagePullSecrets` and `global.imageRegistry` |
| A large upload fails at once with 413 | The ingress rejects the body | Check `kubectl get ingress tasksense-upload -o yaml` exists and its controller honours the annotations; `ingress.uploadMaxBody` |
| Live updates arrive late or the UI says "reconnecting" | The stream is buffered or cut | `tasksense-stream` Ingress present? Another proxy (WAF, F5) in front also needs buffering off and a 24h timeout |
| Worker never starts: `Multi-Attach error` / pod `Pending` | Volume is not really ReadWriteMany | Use an RWX storage class |
| `kubectl drain` hangs on the TaskSense pod | One pod: a PodDisruptionBudget someone added outside the chart. Several: the chart's budget is exhausted — another API pod is not ready yet | One pod: remove it — one replica cannot satisfy `minAvailable: 1`. Several: find the unready pod (`kubectl get pods`); while PostgreSQL is down every pod is unready |
| `helm upgrade` waits; the new API pod is `Pending` beside the old one, which keeps serving | `ReadWriteOnce`: the new pod must run on the node that holds the volume, and that node has no room for a second API pod | Free `resources.requests` worth of one API pod on that node, or upgrade with `--set strategy.type=Recreate` (a short outage) |
| Many users get 429 at sign-in from the same moment | `TRUST_PROXY` too low: every client looks like the proxy, one bucket for everyone | `config.trustProxy` = the number of proxies that append to `X-Forwarded-For` ([15](15-SCALING-AND-HA.md#trust_proxy-how-many-proxies-to-believe)) |
| Sign-in loops or CORS errors | `appUrl` differs from the URL in the browser | Set `appUrl` to exactly that URL; the ingress host follows it |
| `pre-upgrade-backup` Job `Pending` | The backups claim cannot be bound | `kubectl describe pvc tasksense-backups`; storage class, quota |

Collecting logs for support: `kubectl -n tasksense logs deploy/tasksense --since=1h`
(one pod; with several, `kubectl -n tasksense logs -l app.kubernetes.io/instance=tasksense,app.kubernetes.io/component=api --prefix --since=1h`),
`kubectl -n tasksense get events --sort-by=.lastTimestamp`, `helm get values tasksense -n tasksense`
(remove secrets before sending). More in [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md).

---

## Values reference

Environment variables are documented one by one in [17-ENVIRONMENT](17-ENVIRONMENT.md).
**(S)** = rendered into the Secret (with `existingSecret`, a key there instead).

| Value | Default | Environment / effect |
|---|---|---|
| `appUrl` | — (required) | `APP_URL`; its origin → `CORS_ALLOWED_ORIGINS`; default Ingress/Route host |
| `databaseUrl` | — (required without `existingSecret`) | `DATABASE_URL` **(S)** — replaces the previous version's `mongodbUri` |
| `storageSecret` | — (required without `existingSecret`) | `STORAGE_SECRET` **(S)**, ≥ 32 characters; from the previous version, the same value |
| `firstAdminEmail` | `""` | `FIRST_ADMIN_EMAIL` (first install) |
| `licenseKey` | `""` | `LICENSE_KEY` **(S)** |
| `existingSecret` | `""` | Secret with the **(S)** keys |
| `replicaCount` | `1` | API pods, up to 20. More than one needs `ReadWriteMany` (or attachments in an object store); no Redis |
| `strategy.type` | `""` | How API pods are replaced. Rolling updates need no Redis; `RollingUpdate` on `ReadWriteOnce` keeps the API on the volume's node. `Recreate` for a release that is not rolling-safe, and on `ReadWriteOncePod` |
| `strategy.rollingUpdate.maxSurge` / `maxUnavailable` | `1` / `0` | With `RollingUpdate` |
| `autoscaling.enabled` / `minReplicas` / `maxReplicas` | `false` / `2` / `10` | HorizontalPodAutoscaler (`autoscaling/v2`); at most 20; shared file storage as for `replicaCount` |
| `autoscaling.targetCPUUtilizationPercentage` / `targetMemoryUtilizationPercentage` | `70` / `""` | Of `resources.requests`; empty = that metric is not used |
| `podDisruptionBudget.enabled` | `false` | `maxUnavailable: 1` |
| `preStopSleepSeconds` | `10` | preStop sleep with more than one API pod or `RollingUpdate`; `0` = none |
| `topologySpreadConstraints` | `[]` | API pods; an entry without `labelSelector` gets the API's |
| `heapMb` | see `values.yaml` | API memory target in MiB → `GOMEMLIMIT` (the Go runtime's soft memory limit). Keep it at 75–80 % of the memory limit |
| `resources` | see `values.yaml` | API pod. A Go API process typically uses 256–512 MiB; a 1–2 GiB limit leaves headroom ([11-SIZING](11-SIZING.md)) |
| `terminationGracePeriodSeconds` | `45` | API drain time; at least `preStopSleepSeconds` + 20 when the sleep applies |
| `config.database.maxConns` / `minConns` | the application's `20` / `2` | `DB_MAX_CONNS` / `DB_MIN_CONNS` — the pool of each process; budget: [16](16-EXTERNAL-DATABASES.md#the-connection-budget) |
| `config.database.statementTimeout` / `connectTimeout` | the application's `30s` / `30s` | `DB_STATEMENT_TIMEOUT` / `DB_CONNECT_TIMEOUT` |
| `redis.*` | empty | Kept exactly as in the previous version (`url`, `existingSecret`, `sentinels`, …) but **not used by TaskSense** — kept for a possible later use. TaskSense only checks that a `REDIS_URL`, if set, is a `redis://` or `rediss://` URL |
| `upgrade.fromV1` | `false` | The in-place upgrade of a release of the previous version (Node.js + MongoDB): hook Jobs copy the configuration, dump its MongoDB, migrate and import. Set it back to `false` afterwards — [08-UPGRADE](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift) |
| `upgrade.mongodbUri` / `mongodbDatabase` | `""` / `tasksense` | The previous version's MongoDB to import from (or `MONGODB_URI` in `existingSecret` — the previous version's Secret already has it) |
| `upgrade.backupMongo` / `importData` / `acceptFindings` / `allowRunningV1` | `true` / `true` / `false` / `false` | The previous version's `mongodump` to the backups volume first; run the import; go on despite blocking preflight findings; allow its API pods still running |
| `worker.enabled` | `false` | Import worker; API gets `WORKER_ROLE=api` |
| `worker.heapMb` / `worker.resources` | see `values.yaml` | Import worker `GOMEMLIMIT` and pod resources |
| `jiraSync.enabled` | `true` | The sync worker Deployment and Service; API gets `JIRA_SYNC_RUNNER=external` (`inline` when `false`) |
| `jiraSync.heapMb` / `jiraSync.resources` | see `values.yaml` | Sync worker `GOMEMLIMIT` and pod resources |
| `jiraSync.port` | `3100` | `SYNC_WORKER_PORT`: `/live`, `/ready` |
| `jiraSync.terminationGracePeriodSeconds` | `45` | Time to hand a run back at its checkpoint |
| `jiraSync.nodeSelector` / `tolerations` / `affinity` / `priorityClassName` / `podAnnotations` / `podLabels` | empty | Sync worker pod; `affinity` is merged after the chart's own co-location rule (ReadWriteOnce) |
| `automationWorker.enabled` | `false` | The automation worker Deployment and Service; every pod gets `AUTOMATION_RUNNER=external` (`inline` when `false`) |
| `automationWorker.replicas` | `1` | Automation worker pods; they share the work through PostgreSQL |
| `automationWorker.heapMb` | see `values.yaml` | Automation worker `GOMEMLIMIT` |
| `automationWorker.port` | `3200` | `AUTOMATION_WORKER_PORT`: `/live`, `/ready` |
| `assistant.enabled` | `false` | The Tilo AI chat's own Deployment and Service (`WORKER_ROLE=assistant`); the Ingress / Route sends `/api/v1/assistant` there |
| `assistant.replicas` | `1` | Assistant pods; conversations live in PostgreSQL, any pod takes the next message |
| `assistant.heapMb` / `resources` | see `values.yaml` | Assistant pod `GOMEMLIMIT` and resources |
| `assistant.terminationGracePeriodSeconds` | `120` | Time for a stopping pod to finish the answers it streams |
| `assistant.nodeSelector` / `tolerations` / `affinity` / `priorityClassName` / `podAnnotations` / `podLabels` | empty | Assistant pod; `affinity` is merged after the chart's own co-location rule (ReadWriteOnce) |
| `ingress.assistantTimeoutSeconds` | `900` | Read/send timeout of the chat's Ingress (and its Route) |
| `config.sessionTtlHours` | `12` | `SESSION_TTL_HOURS` (app default 720; 0 = never) |
| `config.apiDocsEnabled` | unset: renders `false` | `API_DOCS_ENABLED` — the API reference at `/api-docs`. The previous version called it `config.swaggerEnabled`, which is still honoured while this is unset (the install notes ask you to rename it) |
| `config.ownerEmails` | `""` | `OWNER_EMAILS` — keep empty |
| `config.agentDispatcher` | `"off"` | `AGENT_DISPATCHER` |
| — | — | `AGENT_EXECUTOR` is always `off`; setting `config.agentExecutor` fails |
| `config.egressAllowlist` | `[]` | `EGRESS_ALLOWLIST` (list or CSV) |
| `config.trustProxy` | `""` | `TRUST_PROXY`, only when set (the API's default is 1, the ingress controller or router) |
| `config.storageMaxFileMb` | `25` | `STORAGE_MAX_FILE_MB` |
| `config.storageMaxVideoFileMb` | `200` | `STORAGE_MAX_VIDEO_FILE_MB` |
| `config.stateTaskLimit` | `5000` | `STATE_TASK_LIMIT` |
| `config.reportsMaxTasks` | `150000` | `REPORTS_MAX_TASKS` |
| `config.automationProcessingMinutesPer12h` | `0` | `AUTOMATION_PROCESSING_MINUTES_PER_12H` (0 = no budget) |
| `config.corsAllowedOrigins` | `[]` | Extra `CORS_ALLOWED_ORIGINS` |
| `config.oidc.issuer` / `clientId` / `redirectUri` / `label` | `""` | `OIDC_ISSUER` / `OIDC_CLIENT_ID` / `OIDC_REDIRECT_URI` / `OIDC_LABEL` |
| `config.oidc.clientSecret` | `""` | `OIDC_CLIENT_SECRET` **(S)** |
| `config.smtp.host` / `port` / `secure` / `user` | `""` / `587` / `false` / `""` | `SMTP_HOST` / `SMTP_PORT` / `SMTP_SECURE` / `SMTP_USER` |
| `config.smtp.ignoreTls` / `tlsRejectUnauthorized` | `false` / `true` | `SMTP_IGNORE_TLS` / `SMTP_TLS_REJECT_UNAUTHORIZED` (rendered only when not the default) |
| `config.smtp.pass` | `""` | `SMTP_PASS` **(S)** |
| `config.emailFrom` | `""` | `EMAIL_FROM` |
| `logging.format` / `level` | `json` / see `values.yaml` | `LOG_FORMAT` / `LOG_LEVEL` (`debug`, `info`, `warn`, `error`; the previous version's `verbose`, `log`, `fatal` are read as `debug`, `info`, `error`) |
| `metrics.enabled` / `token` | `false` / `""` | `METRICS_ENABLED` / `METRICS_TOKEN` **(S)** |
| `metrics.serviceMonitor.enabled` | `false` | Prometheus Operator ServiceMonitor |
| `extraEnv` / `extraEnvFrom` | `{}` / `[]` | Anything else (chart-owned names are refused) |
| — | — | Always: `DEPLOYMENT_MODE=onprem`, `APP_ENV=production`, `TMPDIR=/app/data/tmp`, `STORAGE_LOCAL_ROOT=/app/data/uploads`, `BACKUP_DIR=/app/data/backups`, `MIGRATE_ON_START=false` with the migration Job (`true` without it) |
| `certs.files` / `existingConfigMap` / `existingSecret` | — | Mounted at `/certs`; the chart then sets `SSL_CERT_DIR=/certs` |
| `extraVolumes` / `extraVolumeMounts` | `[]` | API, workers, migration Job |
| `serviceAccount.create` / `automountToken` | `true` / `false` | |
| `migrations.enabled` | `true` | Hook Job running `tasksense-migrate up`; `false` → the processes migrate at start (`MIGRATE_ON_START=true`) |
| `migrations.backupBeforeUpgrade` | `true` | Pre-upgrade dump (needs `backup.enabled`) |
| `migrations.prebuild.enabled` | `true` | The migration Job's init container `tasksense-migrate prebuild`; `false` → the migrations build their large indexes in their transactions (also for an image older than the command) |
| `migrations.activeDeadlineSeconds` / `ttlSecondsAfterFinished` / `backoffLimit` | `7200` / `86400` / `0` | The deadline covers the pre-build and the migration together |
| `persistence.enabled` / `accessMode` / `size` / `storageClass` / `existingClaim` | `true` / `ReadWriteOnce` / `50Gi` / `""` / `""` | Data volume, mounted at `/app/data` (the previous version: `/app/api/data` — the same claim, the same files) |
| `backup.enabled` / `schedule` / `timeZone` / `retentionDays` / `suspend` | `false` / `0 2 * * *` / `""` / `30` / `false` | |
| `backup.image.repository` / `tag` | `postgres` / `17` | `pg_dump`; through `global.imageRegistry` |
| `backup.persistence.size` / `storageClass` / `accessMode` / `existingClaim` | `50Gi` / `""` / `ReadWriteOnce` / `""` | Backups volume (kept) |
| `ingress.enabled` / `className` / `hosts` / `tls` | `false` / `nginx` / appUrl's host / `[]` | |
| `ingress.maxBody` / `timeoutSeconds` | `25m` / `3600` | Main object |
| `ingress.streamTimeoutSeconds` | `86400` | Event streams |
| `ingress.uploadMaxBody` / `uploadTimeoutSeconds` / `uploadPaths` | `21g` / `14400` / the upload routes | Upload object |
| `ingress.annotations` / `streamAnnotations` / `uploadAnnotations` | `{}` | |
| `route.enabled` / `host` / `tls` / `annotations` | `false` / appUrl's host / edge + Redirect / `{}` | OpenShift |
| `networkPolicy.enabled` / `egressCIDRs` / `extraEgress` / `ingressNamespaceSelectors` | `false` / `[]` / `[]` / `[]` | PostgreSQL (5432) goes in `egressCIDRs` or `extraEgress` |
| `networkPolicy.redis.*` | as in the previous version | Rendered only with Redis configured; not needed by TaskSense |
| `global.imageRegistry` | `""` | Mirror host for every image |
| `image.repository` / `tag` / `digest` | `registry.meiksense.com/tasksense/mks-tasksense` / appVersion / `""` | |
| `imagePullSecrets` | `[meiksense-registry]` | |
| `imageCredentials.create` / `registry` / `username` / `password` | `false` / `registry.meiksense.com` / `""` / `""` | Chart-rendered pull secret; `username` (your robot account) is required with `create: true` |
| `openshift.enabled` | `""` (detect) | Force the OpenShift posture |
| `podSecurityContext` | `{}` | Kubernetes uid/fsGroup overrides |

Removed since the previous version's chart: `mongodbUri` (now `databaseUrl`;
the Secret key `MONGODB_URI` → `DATABASE_URL`), every `config.mongodb*` value,
`config.rateLimitStore` (TaskSense always counts in PostgreSQL),
`config.jiraBackupMaxGb` and `config.jiraBackupRetentionDays` (the Jira backup
import is not in 1.1.0), and the `prepare-data` init container.

---

## Uninstalling

```bash
helm uninstall tasksense -n tasksense
```

The data and backups volumes survive on purpose (`resource-policy: keep`), so
attachments and dumps outlive an accidental uninstall. To remove everything:

```bash
kubectl -n tasksense delete pvc tasksense-data tasksense-backups
kubectl -n tasksense delete secret meiksense-registry tasksense-secrets
kubectl delete namespace tasksense               # if it was only for this
```

The database is yours — drop the `tasksense` database there separately if it
should go.
