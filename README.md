# TaskSense — On-Premise Deployment

Everything needed to run **TaskSense 1.1.0 and later** inside your own network: the Docker
Compose stack, the Helm chart (Kubernetes and OpenShift), install / upgrade /
backup scripts, reverse-proxy and alerting examples, and the operations
documentation.

TaskSense is a task-intelligence platform — boards, sprints, backlog, a docs
knowledge base, automation, reporting and optional AI agents, with a
Jira-compatible API. This repository is the **deployment surface only**: there
is no application source here. The image is pre-built, signed and versioned,
and you pull it from our private registry with a pull-only robot account.

**TaskSense 1.1.0** runs on **Go and PostgreSQL 17** (the previous version ran
on Node.js and MongoDB). The web interface, the API and sign-in are unchanged.

**No component of a running installation contacts the internet.** Identity,
mail, object storage and — if you use the AI features — the language model all
point at services inside your own network.
[docs/06-SECURITY.md](docs/06-SECURITY.md) shows how to verify that rather than
take our word for it.

> **Upgrading from the previous version (Node.js + MongoDB)?** Read
> [docs/08-UPGRADE.md](docs/08-UPGRADE.md#upgrading-from-the-previous-version)
> first. An installation on the previous version's 1.1.x (best its last
> release, 1.1.6) upgrades to TaskSense 1.1.0 in place, side by side, or as a
> fresh install with a Jira re-sync — although 1.1.0 is a lower number than
> 1.1.6. Its data moves from MongoDB to PostgreSQL, and MongoDB is never
> changed, so the previous version stays available for a rollback.
>
> **Not in TaskSense 1.1.0:** the service desk, ITSM and ITAM (customer portal,
> SLAs, queues, request types, assets). They are designed separately and come
> in a later release. **An installation that uses them stays on the previous
> version until then.**
>
> **Installing or running the previous version?** Use its own deployment files:
> <https://github.com/meiksense/tasksense-deployment>.

---

## Choose your deployment

Two equal, fully supported options. Both run the same image and the same
feature set; pick the one that fits your infrastructure.

| | **Option A — Docker Compose** | **Option B — Helm chart** |
| --- | --- | --- |
| Runs on | one Linux VM with Docker + Compose v2.20+ | Kubernetes 1.27+ / OpenShift 4.12+ (`restricted-v2`) |
| Full guide | [docs/01-INSTALL-COMPOSE.md](docs/01-INSTALL-COMPOSE.md) — or the `./tasksense` wizard | [docs/02-INSTALL-KUBERNETES.md](docs/02-INSTALL-KUBERNETES.md), [docs/03-INSTALL-OPENSHIFT.md](docs/03-INSTALL-OPENSHIFT.md) |
| Configuration | `compose/.env` — the only file you edit | `my-values.yaml` + a Kubernetes Secret |
| Database | bundled PostgreSQL 17 (profile `bundled-postgres`), or yours via `DATABASE_URL` | yours — the chart bundles none |
| Exposure / TLS | loopback port + your reverse proxy ([examples/](examples/)) | Ingress or OpenShift Route |
| Scaling | one API process by default, sized with CPU/memory limits; 2–20 API processes on one host (profile `replicas`, Compose v2.24.4+) — no Redis | one API pod by default; with `ReadWriteMany` storage (or attachments in an object store), `replicaCount` up to 20, or an HPA, and a PodDisruptionBudget — no Redis |
| High availability | Docker restarts the process; VM-level HA; your PostgreSQL with replicas | Kubernetes restarts / reschedules the pod; several pods over several nodes; your PostgreSQL with replicas |
| Upgrades | `scripts/upgrade.sh` — backup, migrate, verify; `rollback.sh` restores the pre-upgrade backup | `helm upgrade` — pre-upgrade dump + migration Job; rolling for releases marked rolling-safe |
| Air-gapped installs | offline bundle + `install.sh --offline` | `scripts/helm-airgap-bundle.sh` / `helm-airgap-load.sh` |

One API process or several, what they share through PostgreSQL, and what "HA"
honestly means here: [docs/15-SCALING-AND-HA.md](docs/15-SCALING-AND-HA.md).

Before installing, start with [docs/18-PRE-INSTALL-CHECKLIST.md](docs/18-PRE-INSTALL-CHECKLIST.md)
— firewall matrix, certificates, directory, database and who does what.

---

## Option A — Docker Compose quick start

> New to this? Follow the full guide instead — it shows what every command
> should print: **[docs/01-INSTALL-COMPOSE.md](docs/01-INSTALL-COMPOSE.md)**.
> Or run `./tasksense`, which asks the questions and does all of this.

```bash
# 0. Requirements: Docker 24+ and Docker Compose v2.20+, and the registry robot account (username + token) we gave you.

# 1. Get the deployment files
git clone https://github.com/meiksense/mks-tasksense-deployment.git
cd mks-tasksense-deployment

# 2. Log in to the private registry (one time) with your robot account.
#    Single quotes: the $ is part of the username.
echo '<TOKEN>' | docker login registry.meiksense.com -u 'robot$example-corp' --password-stdin
#    → Login Succeeded

# 3. Create the configuration
cp compose/.env.example compose/.env && chmod 600 compose/.env
#    → edit compose/.env: APP_URL, CORS_ALLOWED_ORIGINS, FIRST_ADMIN_EMAIL,
#      STORAGE_SECRET (openssl rand -base64 32), POSTGRES_PASSWORD (openssl rand -hex 24).
#      The licence is pasted into Admin → Licence after the first sign-in
#      (docs/14-LICENSING.md). The template already carries the recommended defaults
#      (SESSION_TTL_HOURS=12, API_DOCS_ENABLED=false, AGENT_EXECUTOR=off) — keep them.

# 4. Check it before starting anything
./scripts/preflight.sh
#    → ✓ preflight passed.

# 5. Pull, migrate and start (waits for the health check)
./scripts/install.sh

# 6. Verify
docker compose -f compose/docker-compose.yml ps -a
#    → tasksense-app running (healthy), tasksense-postgres running (healthy),
#      tasksense-sync running (healthy), tasksense-migrate Exited (0) — the one-shot migrator, finished
curl -s http://127.0.0.1:3000/api/v1/health
#    → {"status":"ok","service":"tasksense-api",…,"database":"up","schema":{"state":"ok",…}}
```

Then put TLS in front ([examples/nginx.conf](examples/nginx.conf)), sign in as
`FIRST_ADMIN_EMAIL` (it has no password until you claim it), and schedule
backups ([docs/07-BACKUP-DR.md](docs/07-BACKUP-DR.md)).

---

## Option B — Helm chart quick start

> Full guide, with OpenShift Routes, Ingress, NetworkPolicy, backups and the
> values reference: **[docs/02-INSTALL-KUBERNETES.md](docs/02-INSTALL-KUBERNETES.md)**.

```bash
# 0. Requirements: kubectl + Helm 3.14+, a cluster, a PostgreSQL 17 you run, and the registry robot account.
#    The database: docs/16-EXTERNAL-DATABASES.md — three extensions, session-mode connections only.

# 1. Namespace + image pull secret (same robot account as Option A)
kubectl create namespace tasksense
kubectl -n tasksense create secret docker-registry meiksense-registry \
  --docker-server=registry.meiksense.com --docker-username='robot$example-corp' --docker-password='<TOKEN>'

# 2. The secrets, as one Kubernetes Secret (or from Vault / External Secrets)
kubectl -n tasksense create secret generic tasksense-secrets \
  --from-literal=DATABASE_URL='postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem' \
  --from-literal=STORAGE_SECRET="$(openssl rand -base64 32)"
#    → secret/tasksense-secrets created
#    (the licence is pasted into Admin → Licence after the first sign-in)

# 3. Your CA, mounted at /certs and trusted process-wide (SSL_CERT_DIR=/certs)
kubectl -n tasksense create configmap tasksense-ca --from-file=corp-ca.pem

# 4. A minimal values file
cat > my-values.yaml <<'EOF'
appUrl: https://tasksense.corp.internal
firstAdminEmail: tasksense-admin@corp.internal
existingSecret: tasksense-secrets
certs:
  existingConfigMap: tasksense-ca
config:
  sessionTtlHours: 12              # the chart's defaults already; stated for the reviewer
  apiDocsEnabled: false
EOF

# 5. Install from the OCI registry (migrations run first, as a hook Job)
echo '<TOKEN>' | helm registry login registry.meiksense.com -u 'robot$example-corp' --password-stdin
helm install tasksense oci://registry.meiksense.com/tasksense/charts/tasksense \
  --version 1.1.0 -n tasksense -f my-values.yaml --wait --timeout 15m
#    → STATUS: deployed

# 6. Verify
kubectl -n tasksense get pods            # → tasksense-… 1/1 Running
kubectl -n tasksense logs job/tasksense-migrate
helm test tasksense -n tasksense --logs  # → Phase: Succeeded
```

The API runs as one pod by default. More than one — `replicaCount` up to 20,
autoscaling, a disruption budget — needs `ReadWriteMany` storage or
attachments in an object store, and no Redis
([docs/15-SCALING-AND-HA.md](docs/15-SCALING-AND-HA.md)). Expose it with an
Ingress or, on OpenShift, a Route —
[docs/03-INSTALL-OPENSHIFT.md](docs/03-INSTALL-OPENSHIFT.md).

---

## Bundled PostgreSQL, or your own?

**Bundled (Compose default).** TaskSense runs PostgreSQL 17 in a container on
an internal network with no published port; the data lives in the
`tasksense-postgres-data` volume. Nothing to configure but its password. Good
for small installations.

**Your own (Compose option, Helm always).** If your DBAs run PostgreSQL, point
TaskSense at it — a dedicated account that owns one database, the extensions
`citext`, `pg_trgm` and `fuzzystrmatch`, TLS with your CA, and direct or
**session-mode** connections (PgBouncer in transaction mode is not supported):

```dotenv
# compose/.env — drop bundled-postgres, set the URL
COMPOSE_PROFILES=jira-sync
DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
```

You never edit `docker-compose.yml` or the chart templates. `backup.sh` backs
up either kind. Full guide: [docs/16-EXTERNAL-DATABASES.md](docs/16-EXTERNAL-DATABASES.md).

---

## Getting the software

| Your servers can… | Use | |
| --- | --- | --- |
| reach `registry.meiksense.com` during installs | `docker login` / `helm registry login` with the robot account | [13 › Pulling directly](docs/13-REGISTRY-ACCESS.md#pulling-directly) |
| reach only your Harbor / Nexus / Artifactory | `./scripts/load-images.sh --registry harbor.corp.internal/tasksense --version 1.1.0` | [13 › Mirroring](docs/13-REGISTRY-ACCESS.md#mirroring-into-your-own-registry) |
| reach nothing | the offline bundle: `oras pull registry.meiksense.com/tasksense/mks-tasksense-offline:1.1.0`, `verify-signature.sh`, carry in, `install.sh --offline` | [13 › Air-gapped](docs/13-REGISTRY-ACCESS.md#no-route-out-air-gapped) |

The robot account is pull-only and per customer: a username of the form
`robot$<customer>` (single-quote it in commands) and a token. The offline bundle — deployment files, the TaskSense and
`postgres:17-alpine` images (and `mongo:7`, for the upgrade import from the previous version),
checksums, cosign signature, SBOM and Trivy report — is private and pulled
with the same robot account. The public
[Releases](https://github.com/meiksense/mks-tasksense-deployment/releases) page
carries only the deployment files (`mks-tasksense-deployment-<version>.tar.gz`),
the chart (`tasksense-<version>.tgz`), `SHA256SUMS`, `SHA256SUMS.sig` and
`cosign.pub`.

Verify before installing — the script fails closed without cosign:

```bash
cosign verify --key cosign.pub registry.meiksense.com/tasksense/mks-tasksense:1.1.0
./scripts/verify-signature.sh tasksense-onprem-1.1.0.tar.gz
```

---

## What you need

|              | Minimum (≤ 50 users)         | Recommended (≈ 200 users)       |
| ------------ | ---------------------------- | ------------------------------- |
| CPU          | 2 vCPU                       | 4 vCPU                          |
| Memory       | 4 GB                         | 8 GB                            |
| Disk         | 40 GB                        | 100 GB SSD                      |
| Platform     | Docker 24+, Compose v2.20+   | or Kubernetes 1.27+ / OpenShift 4.12+ |
| Database     | PostgreSQL 17 (bundled)      | PostgreSQL 17, yours, with a replica |

A TaskSense process is small (an API process typically 256–512 MiB);
PostgreSQL and attachments take the rest. Sizing:
[docs/11-SIZING.md](docs/11-SIZING.md).

---

## Documentation

| Document | Read it if you are |
| --- | --- |
| [00-OVERVIEW](docs/00-OVERVIEW.md) | deciding whether and how to deploy |
| [01-INSTALL-COMPOSE](docs/01-INSTALL-COMPOSE.md) | installing on a VM |
| [02-INSTALL-KUBERNETES](docs/02-INSTALL-KUBERNETES.md) | installing on Kubernetes |
| [03-INSTALL-OPENSHIFT](docs/03-INSTALL-OPENSHIFT.md) | installing on OpenShift |
| [04-CONFIGURATION](docs/04-CONFIGURATION.md) | learning where settings live and how to change one |
| [05-IDENTITY](docs/05-IDENTITY.md) | wiring up Active Directory, LDAP or SSO |
| [06-SECURITY](docs/06-SECURITY.md) | **reviewing this for a security committee** |
| [07-BACKUP-DR](docs/07-BACKUP-DR.md) | responsible for backups and recovery (RPO 24 h / RTO 1 h) |
| [08-UPGRADE](docs/08-UPGRADE.md) | planning an upgrade — **from the previous version (Node.js + MongoDB) to 1.1.0**, from one 1.1.0-or-later release to the next, or a rollback |
| [09-MONITORING](docs/09-MONITORING.md) | wiring up Prometheus, alerts or a SIEM |
| [10-TROUBLESHOOTING](docs/10-TROUBLESHOOTING.md) | debugging a broken install |
| [11-SIZING](docs/11-SIZING.md) | working out CPU, memory and disk |
| [12-AI-MODELS](docs/12-AI-MODELS.md) | connecting an internal language model |
| [13-REGISTRY-ACCESS](docs/13-REGISTRY-ACCESS.md) | handling the registry robot account, a mirror or an air-gap |
| [14-LICENSING](docs/14-LICENSING.md) | asking what the licence key does |
| [15-SCALING-AND-HA](docs/15-SCALING-AND-HA.md) | asking "can we run two?" — and what HA means here |
| [16-EXTERNAL-DATABASES](docs/16-EXTERNAL-DATABASES.md) | connecting your own PostgreSQL |
| [17-ENVIRONMENT](docs/17-ENVIRONMENT.md) | looking up any setting, with the recommended value and its name in the previous version |
| [18-PRE-INSTALL-CHECKLIST](docs/18-PRE-INSTALL-CHECKLIST.md) | **preparing an on-premise install**: firewall, certificates, accounts, who does what |

---

## What's in this repository

| Path | Purpose |
| --- | --- |
| [`tasksense`](tasksense) | The guided installer and operations panel (`./tasksense`) |
| [`compose/docker-compose.yml`](compose/docker-compose.yml) | **Option A** — the stack: `app`, one-shot `migrate`, bundled `postgres`, optional `worker` and `sync` (profiles) |
| [`compose/.env.example`](compose/.env.example) | Option A configuration template — copy to `compose/.env`. **The only file you edit.** |
| [`compose/certs/`](compose/certs/) | Your CA bundle; mounted read-only at `/certs` in every container |
| [`helm/tasksense/`](helm/tasksense/) | **Option B** — the Helm chart, also published at `oci://registry.meiksense.com/tasksense/charts/tasksense` |
| [`scripts/`](scripts/) | `preflight`, `install`, `upgrade`, `rollback`, `backup`, `restore`, `import-v1`, `load-images`, `verify-signature`, `collect-diagnostics`, `helm-airgap-bundle` / `-load` |
| [`examples/nginx.conf`](examples/nginx.conf), [`examples/Caddyfile`](examples/Caddyfile) | Reverse-proxy configurations: streams, uploads, keep-alive, safe logging |
| [`examples/prometheus-alerts.yaml`](examples/prometheus-alerts.yaml) | Alert rules for Compose and Kubernetes |
| [`docs/`](docs/) | Everything above |

---

## Operating it (Compose)

```bash
./scripts/preflight.sh                  # check the host and .env
./scripts/install.sh                    # first install
./scripts/upgrade.sh 1.2.0              # preflight, backup, migrate, start, verify
./scripts/upgrade.sh 1.1.0 --from-v1    # the upgrade from the previous version (Node.js + MongoDB) — read docs/08-UPGRADE.md first
./scripts/rollback.sh                   # the version before the last upgrade AND its pre-upgrade data
./scripts/backup.sh                     # database (pg_dump) + files + config (bundled or your PostgreSQL)
./scripts/restore.sh <archive>          # restore from a backup
./scripts/collect-diagnostics.sh        # bundle logs for support (secrets masked)
```

**Every upgrade starts with `git pull`** (or the new deployment archive):
releases change these files too. Migrations only go forward; a real rollback
restores the backup `upgrade.sh` took — [docs/08-UPGRADE.md](docs/08-UPGRADE.md).

---

## Licensing and support

TaskSense is commercial software. A signed licence, pasted into **Admin →
Licence**, enables the licensed tier; it is **verified offline** — no activation
server, no phone-home, no usage reporting. An expired licence never blocks
access to your data. See [14-LICENSING](docs/14-LICENSING.md).

- **Support, licences, registry tokens:** [info@meiksense.com](mailto:info@meiksense.com)
- **Security issues:** [security@meiksense.com](mailto:security@meiksense.com) — see [SECURITY.md](SECURITY.md)

When you contact support, send the output of `./scripts/collect-diagnostics.sh`
(Compose) or `kubectl -n tasksense get pods` plus the failing pod's log (Helm).
**Never send `compose/.env`, a Secret, or a backup archive** — they contain
credentials. We have no remote access to your environment.

Bug reports about *deployment* — a script, a manifest, a document — are welcome
as issues here. Application bugs go through support.
