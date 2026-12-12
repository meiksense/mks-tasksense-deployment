# Overview

What TaskSense is, what running it on your own infrastructure involves, and what
to decide before you start. Applies to **TaskSense 1.1.0** and later. For an
installation of the previous version (Node.js + MongoDB), use its own
deployment files:
<https://github.com/meiksense/tasksense-deployment>.

---

## What it is

A task-intelligence platform: boards and sprints, a backlog, epics and
releases, a documents knowledge base, automation, reporting, and optional AI
agents, with a Jira-compatible REST API. Think of the scope as Jira plus
Confluence, in one application, running entirely inside your network.

TaskSense 1.1.0 is the same product as the previous version (Node.js +
MongoDB) on a new foundation: a backend written in Go, and **PostgreSQL 17**
instead of MongoDB. The web interface,
the API and the sign-in formats are unchanged.

**Not in TaskSense 1.1.0:** the service desk, ITSM and ITAM (customer portal,
SLAs, queues, request types, assets) are designed separately and come in a
later release; an installation that uses them stays on the previous version
until then. Not yet in 1.1.0, following in a later release: the Jira
site-backup import; the Jira two-way sync and the Jira and Confluence
migrations over the API are being ported.
[08-UPGRADE › What is not in TaskSense 1.1.0](08-UPGRADE.md#what-is-not-in-tasksense-110)

## What it is made of

One image, a database, and your reverse proxy.

```
            your users
                 │ HTTPS
        ┌────────▼─────────┐
        │  reverse proxy   │  nginx / HAProxy / F5 / Ingress / Route — yours, terminates TLS
        └────────┬─────────┘
                 │ HTTP, loopback or cluster network
        ┌────────▼─────────┐          ┌───────────────────┐
        │  tasksense  API  │─────────▶│   PostgreSQL 17   │
        │  + web interface │          │ bundled container │
        │  one process, or │          │ or yours          │
        │  2–20            │          │                   │
        └───┬──────────┬───┘          └────────▲──────────┘
            │          │                       │
   data volume      ┌──▼───────────────┐       │
   (attachments,    │ import worker    │───────┤
   upload staging)  │ optional, 0 or 1 │       │
                    └──────────────────┘       │
                    ┌──────────────────┐       │
                    │ sync worker      │───────┘
                    │ on by default    │──────▶ your Jira site, once connected
                    └──────────────────┘
        migrate: a one-shot run of the same image before every start
```

| Part | What it does |
| --- | --- |
| **API** | Serves the web interface and the REST API from one port, so there is one origin, one certificate and no CORS to configure. **One process** by default; 2 to 20 behind a load balancer when you need them, with nothing added but shared file storage — see [15-SCALING-AND-HA](15-SCALING-AND-HA.md). |
| **migrate** | Brings the database schema up to the installed version (`tasksense-migrate up`), then exits. The API starts only after it succeeded. |
| **Import worker** *(optional)* | The same image running only imports, so a large one never competes with users. The Jira site-backup import it runs follows in a later release. |
| **Sync worker** *(on by default)* | The same image running only the Jira sync, so reading a Jira site never competes with users. The two-way sync and the migrations over the API are being ported; the worker runs them as they arrive and otherwise only answers its health check. [15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-jira-sync-worker) |
| **Automation worker** *(optional, Kubernetes)* | The same image running only automation rules, for a busy installation. [15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-automation-worker) |
| **PostgreSQL 17** | The only data store: data, background work queues, live-update fan-out, sessions. Bundled as a container on Docker Compose, or yours (required on Kubernetes). |
| **Data volume** | Attachments (unless you use object storage), upload staging, the application's own nightly archives. Shared by every API process (`ReadWriteMany` on Kubernetes, or attachments in an object store). |

Every process is the same binary in the same image; `WORKER_ROLE` decides
what it runs. The image has no shell, runs as a non-root user and needs no
writable root filesystem ([06-SECURITY](06-SECURITY.md)).

There is **no Redis**. The Redis settings from the previous version are kept
but not used ([16-EXTERNAL-DATABASES › Redis](16-EXTERNAL-DATABASES.md#redis)).

**Optional, and off unless you configure them:**

| | What it needs |
| --- | --- |
| Sign-in via Active Directory / LDAP | your directory, over LDAPS |
| Sign-in via OIDC (and MFA) | Keycloak, AD FS, Entra ID, Okta |
| E-mail notifications | an internal SMTP relay |
| Shared file storage | MinIO, WebDAV, or any S3-compatible service |
| AI features | an OpenAI-compatible model gateway you host (vLLM, Ollama) |
| Metrics | Prometheus |

Every one points at a host you name. **Nothing contacts the vendor** — no
telemetry, no licence activation, no update check. See
[06-SECURITY](06-SECURITY.md) for how to verify that rather than believe it.

---

## Sizing

| Users | Host | Notes |
| --- | --- | --- |
| up to 50 | 2 vCPU · 4 GB · 40 GB | One VM, everything on it — the defaults |
| up to 200 | 4 vCPU · 8 GB · 100 GB SSD | One VM; or your PostgreSQL elsewhere |
| up to 1 000 | 8 vCPU · 16 GB · 250 GB SSD | Your PostgreSQL; object storage for attachments |
| about 1 000 – 10 000 | several API processes — *an estimate* | Your PostgreSQL sized as *large*, Kubernetes for the upper end ([11-SIZING](11-SIZING.md)) |
| more | — | Talk to us |

A TaskSense process is small — an API process typically uses 256–512 MiB.
What needs memory, CPU and fast disk is **PostgreSQL**; what needs space is
attachments. Detail: [11-SIZING](11-SIZING.md).

---

## Choosing a platform

| | Choose it when | Guide |
| --- | --- | --- |
| **Docker Compose** on a VM | You want the simplest thing that works. Most installations. | [01](01-INSTALL-COMPOSE.md) |
| **Kubernetes** (Helm) | You have a cluster and a platform team already running things on it, and a PostgreSQL to point at. | [02](02-INSTALL-KUBERNETES.md) |
| **OpenShift** | Same, on Red Hat. The image runs under `restricted-v2` unmodified. | [03](03-INSTALL-OPENSHIFT.md) |

Compose is not the lesser option. Up to about 1 000 users TaskSense is one
process either way, so a cluster adds no capacity — it adds automatic
rescheduling and fits your existing operations. A single well-backed-up VM is
easier to operate, to reason about and to restore. Choose Kubernetes because you
already run Kubernetes — or because you need several API processes spread over
several nodes; Compose runs them only on one host.

## Choosing how to get the software

| | When | Guide |
| --- | --- | --- |
| Pull from `registry.meiksense.com` | The host, or a proxy it uses, can reach it during installs and upgrades | [13](13-REGISTRY-ACCESS.md#pulling-directly) |
| Mirror into your registry | You run Harbor, Nexus or Artifactory | [13](13-REGISTRY-ACCESS.md#mirroring-into-your-own-registry) |
| Offline bundle | The host has no route out at all | [13](13-REGISTRY-ACCESS.md#no-route-out-air-gapped) |

All three use the same **pull-only robot account** from us (username
`robot$<customer>` and a token). The offline bundle
— deployment files, images, checksums, signature, SBOM and vulnerability
report — is pulled privately with that account (`oras pull`), verified where you
have internet, then carried in. A running installation never needs the
internet.

---

## Licensing

A signed licence enables the licensed tier. The first administrator pastes it
into **Admin → Licence**, which shows what it says before it is applied; no
configuration file and no restart (releases after 1.1.0 — 1.1.0 reads it from
`LICENSE_KEY`, which later releases still honour). It is **verified offline**
with an Ed25519 signature: no activation server, no phone-home, no usage
reporting. The key encodes your organisation, a seat count and an optional
expiry. A key of the previous version keeps working.

Without a key the instance runs on free-tier limits: **10 accounts** and **500
automation runs a month**. Everything else is the same software.

**An expired licence never blocks access to your data**, and going over the seat
count never stops anybody signing in: on-premise the overage is reported, not
enforced. [14-LICENSING](14-LICENSING.md)

---

## How you install it

```bash
git clone https://github.com/meiksense/mks-tasksense-deployment.git
cd mks-tasksense-deployment
./tasksense
```

`./tasksense` is a guided installer: it checks the host, asks for the registry
token, asks whether PostgreSQL is bundled or yours, walks through the settings
with each one explained, tests them against your real directory, mail relay and
database, and installs. It is also the operations panel afterwards — status,
upgrades, backups, diagnostics.

The same installation can be done by hand, from `compose/.env` and
`scripts/install.sh` — the right route for configuration management, a golden
image, or a change ticket that wants every command written down
([01-INSTALL-COMPOSE](01-INSTALL-COMPOSE.md)). Both write the same file and run
the same installer. On Kubernetes it is `helm install` from
`oci://registry.meiksense.com/tasksense/charts/tasksense`.

## Coming from the previous version

An installation of the previous version (Node.js + MongoDB) on 1.1.x — best its
last release, 1.1.6 — upgrades to TaskSense 1.1.0 with its data, although 1.1.0
is the lower number: accounts, passwords and sessions, tasks, documents,
attachments, automation rules. The importer copies MongoDB into PostgreSQL and
never changes MongoDB, so the previous version stays available for a
rollback. Three ways — in place, side by side, or a fresh install with a Jira
re-sync — and the one rule that matters most: **keep `STORAGE_SECRET`**.
[08-UPGRADE › Upgrading from the previous version](08-UPGRADE.md#upgrading-from-the-previous-version)

---

## What you decide before installing

The wizard asks about these, but it cannot decide them for you. The full
list, with what each team prepares, is
[18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md).

1. **Hostname and certificate.** Users type `https://<this>`. Sign-in redirects
   are built from it, so changing it later means reconfiguring your IdP.
2. **How people sign in.** Active Directory (LDAPS), OIDC (for MFA), or local
   passwords. Keep at least one local administrator regardless, as an escape
   hatch.
3. **Session lifetime.** 30 days unless you say otherwise; production installs set 12 hours.
4. **Where PostgreSQL lives.** The bundled container is fine for small
   installations. A production install with an availability or recovery
   target uses its own PostgreSQL, with replicas and point-in-time recovery
   ([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md)).
5. **Where attachments live.** The data volume by default; MinIO, S3 or WebDAV
   for shared or replicated storage.
6. **Where backups go.** A path on this host is not a backup. See
   [07-BACKUP-DR](07-BACKUP-DR.md).
7. **Whether you come from the previous version** — and if so, which of the three ways, and
   whether anybody uses the service desk, ITSM or ITAM (then not yet).
8. **One API process or several.** Several need shared storage for files and
   a PostgreSQL connection budget, and change how upgrades and monitoring work
   ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).
9. **Whether you want the AI features.** They need a model gateway inside your
   network. Everything else works without them.

---

## Roughly how long it takes

| | |
| --- | --- |
| Pre-install checklist with your teams | 1–2 weeks of lead time, an hour of meetings |
| Provision the VM, install Docker | 30 min |
| Configure and install (`./tasksense`) | 15–30 min |
| Reverse proxy and certificate | 30 min |
| Connect the directory, test sign-in | 1 hour |
| Backups configured and a restore rehearsed | 1 hour |
| An upgrade from the previous version | a rehearsal first; the window depends on the data — minutes to hours |
| Security review | your timeline |

A working installation in an afternoon is realistic once the checklist is
done. Do not skip the restore rehearsal — a backup you have never restored is a
hypothesis.

---

## Where to go next

- Preparing your environment: [18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md)
- Installing: [01-INSTALL-COMPOSE](01-INSTALL-COMPOSE.md) — or just run `./tasksense`
- Upgrading from the previous version: [08-UPGRADE](08-UPGRADE.md#upgrading-from-the-previous-version)
- Every setting: [17-ENVIRONMENT](17-ENVIRONMENT.md)
- For the security review: [06-SECURITY](06-SECURITY.md)
- Backups and recovery: [07-BACKUP-DR](07-BACKUP-DR.md)
