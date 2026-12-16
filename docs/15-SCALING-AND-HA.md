# Scaling and high availability

The short version, stated plainly so it is not discovered during an audit:

- **By default the TaskSense API is one process.** That is the default on
  Compose and Helm, and it is the right layout up to profile L in
  [11-SIZING](11-SIZING.md).
- **The API can run as 2 to 20 processes** behind a round-robin load
  balancer, without sticky sessions — **with PostgreSQL alone. No Redis.**
  What the processes share lives in PostgreSQL.
- **Background work runs once on every topology.** Work a write sets off is a
  row in PostgreSQL that exactly one process claims; a periodic job runs once
  per period across all processes, under a PostgreSQL advisory lock.
- **An unreachable PostgreSQL is an outage, not a fallback.** Readiness fails
  in every process until the database answers again; nothing is restarted.
- Several API processes need **shared files**: a `ReadWriteMany` data volume
  on Kubernetes, or attachments in an S3-compatible store (Admin → Storage).
- **Upgrades** on Kubernetes can roll pod by pod for a release marked
  rolling-safe, without Redis. On Compose every API process stops first.
- **PostgreSQL's own availability is yours**: a standby and a failover
  mechanism your DBAs run. TaskSense reconnects when the endpoint answers
  again.

Applies to **TaskSense 1.1.0** and later.

---

## Two topologies

| | One process | Several processes |
| --- | --- | --- |
| Compose | the `app` service, container `tasksense-app` | the `replicas` profile: `APP_REPLICAS` app containers (`tasksense-app-1`, `-2`, …) behind a bundled load balancer, `tasksense-lb` |
| Helm | `replicaCount: 1` (the default) | `replicaCount: 2`–`20`, or `autoscaling.enabled: true` |
| Also required | nothing | shared files: a `ReadWriteMany` data volume (Helm), or attachments in object storage; a PostgreSQL connection budget for every process |
| Recommended | | pods spread over nodes; the disruption budget |
| Redis | not used | not used |
| Upgrade | stop, migrate, start | Helm: migrate, then roll pod by pod for a rolling-safe release; Compose: stop, migrate, start |

---

## What the processes share, and how

Everything below is in PostgreSQL; there is nothing to configure.

| What | How |
| --- | --- |
| Work a write sets off — notifications, mail, webhooks, the audit trail's events, automation events | A row in a **transactional outbox**, written in the same transaction as the change: a rolled-back write sends nothing, and a crash between the write and the work loses nothing. Any process claims rows with `SELECT … FOR UPDATE SKIP LOCKED`, so each is taken by exactly one, with retries and a dead-letter state. An effect that must not happen twice (a mail, a web request) is recorded before it is repeated on a retry |
| Periodic jobs — due-date sweep, digests, the nightly per-workspace archives, metric snapshots, retention, scheduled automation rules | **Once per period across all processes.** Each job's period is claimed on its row in `scheduler_jobs`, which also records who ran it last, when and how it ended; the job runs under a PostgreSQL **session advisory lock**. PostgreSQL releases the lock the moment its holder's connection ends, so a crashed process is replaced at the next due time, not after a lease runs out |
| Live updates (server-sent events) | Each process keeps the streams of the browsers connected to it. A change is announced with `NOTIFY` from the writing transaction — delivered only on commit — and every process hears it on **one `LISTEN` connection** of its own, then tells its own browsers. A process that loses that connection reconnects and tells its tabs to re-read |
| `?ticket=` credentials for the streams and video, sign-in lockout counts, sign-in codes, sessions | Rows in PostgreSQL |
| Rate-limit counters | An `UNLOGGED` table in PostgreSQL, shared by every process — every limit counts the whole installation, whichever process a request reached. Each process counts in memory and writes its counts there once a second (`RATE_LIMIT_SYNC`, default `1s`; `0` writes every request), so another process's requests count within that second; sign-in routes are written request by request. Counters are worth nothing after a database crash, so they are not written to the WAL |
| Files | The data volume, or the object store configured in Admin → Storage — [Shared storage](#shared-storage) |

The live-update connection and the scheduler's lock are why TaskSense must
reach PostgreSQL **directly or through PgBouncer in session mode**. Transaction
pooling hands a session to someone else between transactions: notifications
are lost and the lock does not hold.
[16-EXTERNAL-DATABASES › Connection pooling and PgBouncer](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer)

---

## Redis

The Redis settings (`bundled-redis`, `redis.*`, `REDIS_*`) are kept exactly as
in the previous version (Node.js + MongoDB), but TaskSense does not use Redis —
they are kept for a possible later use after load tests. TaskSense only checks
that a `REDIS_URL`, if set, is a
`redis://` or `rediss://` URL. Several API processes never need Redis.

An installation upgraded from the previous version with Redis can leave the
values in place;
they do no harm. Redis is not in the health check, and its state does not
affect readiness. The Compose `bundled-redis` profile still starts a Redis
container if you list it, which then sits unused — drop it from
`COMPOSE_PROFILES` when convenient. Details:
[16-EXTERNAL-DATABASES › Redis](16-EXTERNAL-DATABASES.md#redis).

---

## Shared storage

Every API process must see the same files:

| Path | What |
| --- | --- |
| `/app/data/uploads` (`STORAGE_LOCAL_ROOT`) | attachments, unless they are on object storage (Admin → Storage) |
| `/app/data/backups` (`BACKUP_DIR`) | the application's own nightly per-workspace archives |
| `/app/data/tmp` (`TMPDIR`) | upload staging |

- **Kubernetes:** `persistence.accessMode: ReadWriteMany` — NFS, CephFS / ODF,
  Azure Files, EFS — or attachments in an S3-compatible store (Admin →
  Storage).
- **Compose:** the replicas run on one host and share the `tasksense-app-data`
  volume. Nothing to do.

---

## The import worker

A second process from the **same image** — `tasksense-worker` with
`WORKER_ROLE=worker` — that runs imports and nothing user-facing, so a large
import never competes with the people using the product. It has no HTTP
listener for users; it answers `/live` and `/ready` on port 3200.

The Jira site-backup (`entities.xml`) import is not yet available in 1.1.0; it
follows in a later release. Until then the import worker has nothing to land,
and there is no reason to turn it on for a 1.1.0 installation.

| | API (`WORKER_ROLE=api`) | Worker (`WORKER_ROLE=worker`) |
| --- | --- | --- |
| Serves users, HTTP, the live feed | yes | no |
| Notifications, mail, webhooks, periodic jobs | yes | no |
| Imports | no | yes |

- **Zero or one.** The worker is for migration-sized work, not throughput.
- On Kubernetes it mounts the API's data volume, which then needs to be
  `ReadWriteMany`.

| | Compose (`compose/.env`) | Helm |
| --- | --- | --- |
| Enable | add `import-worker` to `COMPOSE_PROFILES` | `worker.enabled: true` |
| API role | `WORKER_ROLE=api` (`preflight.sh` enforces it) | set automatically (`WORKER_ROLE=all` without the worker) |
| Memory | `WORKER_MEMORY_LIMIT`, `WORKER_HEAP_MB` | `worker.resources`, `worker.heapMb` |
| Shared staging | the same `tasksense-app-data` volume | `persistence.accessMode: ReadWriteMany` |

---

## Several API processes on Kubernetes

```yaml
replicaCount: 3                 # 2–20; or autoscaling below
persistence:
  accessMode: ReadWriteMany
  storageClass: <an RWX class>
podDisruptionBudget:
  enabled: true
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
config:
  database:
    maxConns: 20                # DB_MAX_CONNS, per pod — mind the budget below
```

- **The cap is 20.** `replicaCount` and `autoscaling.maxReplicas` above 20 are
  refused. Beyond it, talk to us (info@meiksense.com).
- **Shared files.** Several pods need a `ReadWriteMany` data volume, or
  attachments in an object store.
- **The connection budget.** Every API pod opens up to `DB_MAX_CONNS` connections
  plus up to 7 of its own: 20 pods at the default are 540 connections, and
  the workers and Jobs come on top. Size PostgreSQL's `max_connections` for
  `maxReplicas`, or lower `config.database.maxConns`
  ([16-EXTERNAL-DATABASES › The connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget)).
- **No Redis.** The `redis.*` values are kept and unused.
- **Spread.** `topologySpreadConstraints` is rendered as given; an entry
  without a `labelSelector` gets the API pods' own. `affinity` works as
  before.

### Draining: the preStop sleep

When a pod is deleted, Kubernetes removes it from the Service's endpoints and
starts shutting the container down at the same time; the ingress controller
hears about the endpoint change a moment later. A process that stopped at once
would have requests routed to it after it closed. So the API container gets a
**preStop `sleep`** of `preStopSleepSeconds` (default 10): it keeps serving
while the routes are withdrawn, then receives SIGTERM.

From SIGTERM on, the API stops accepting connections, closes its idle
keep-alive connections, ends the open live-update streams (the browsers
reconnect to another pod) and waits up to `SHUTDOWN_TIMEOUT` (25 s) for the
requests in flight. Keep `terminationGracePeriodSeconds` (default 45) above
`preStopSleepSeconds` + `SHUTDOWN_TIMEOUT`; the defaults are.
`preStopSleepSeconds: 0` turns the sleep off.

### Autoscaling and the disruption budget

| | Values | Renders |
| --- | --- | --- |
| HorizontalPodAutoscaler | `autoscaling.enabled: true`, `minReplicas` (2), `maxReplicas` (10, at most 20), `targetCPUUtilizationPercentage` (70), `targetMemoryUtilizationPercentage` (empty = off) | `autoscaling/v2` on the API Deployment, which then has no `replicas:` field — the HPA owns it, and a `helm upgrade` does not reset it |
| PodDisruptionBudget | `podDisruptionBudget.enabled: true` | `policy/v1`, `maxUnavailable: 1`: a node drain evicts one API pod at a time; on Kubernetes 1.27 and later also `unhealthyPodEvictionPolicy: AlwaysAllow` |

Utilisation targets are percentages of `resources.requests`, which the chart
sets by default. The API's memory stays low (256–512 MiB typical), so CPU is
the better signal. Size the PostgreSQL connection budget for `maxReplicas`,
not for today's count. A drain waits for each evicted pod's replacement to
become ready; on Kubernetes 1.25 and 1.26 (OpenShift 4.12, 4.13) a drain also
waits while the budget is exhausted — for example while PostgreSQL is
unreachable and every API pod is unready.

### Upgrades: Recreate or RollingUpdate

| | `strategy.type: Recreate` | `strategy.type: RollingUpdate` |
| --- | --- | --- |
| What happens | the dump and the migration Job run while the old pods still serve; then every old pod stops before the first new one starts | the dump and the migration Job run first, as with Recreate; then one new pod starts, becomes ready, one old pod goes, and so on |
| Outage | a minute or two plus migrations | none, if the release is rolling-safe |
| Requires | nothing | a release that is **rolling-safe**. No Redis |

During a rolling update **two releases serve side by side** for as long as it
lasts, behind one round-robin Service. A release is rolling-safe only when its
release notes say so, which means both of:

1. **Its migrations are backwards compatible.** The migration Job finishes
   before the first new pod starts, so the old release runs against the
   migrated schema for the whole rollout.
2. **Its API and the previous release's web build work with each other in
   both directions.** A browser that loaded the old interface calls new pods,
   and one that loaded the new interface calls old pods.

A release not marked rolling-safe is upgraded with `Recreate`:
`helm upgrade … --set strategy.type=Recreate`
([08-UPGRADE](08-UPGRADE.md#kubernetes-and-openshift)). The upgrade from the previous
version is never a rolling update: its pods are stopped before the import
([08-UPGRADE](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift)).

**On `ReadWriteOnce`.** The volume attaches to one node, so the pods that
mount it — the API and the workers — are kept on that node. During an upgrade
that node needs room for one more API pod; without it the new pod stays
`Pending`, the old one keeps serving, and `helm upgrade --wait` times out. All
API pods then share one node, which is why more than one pod for good still
needs `ReadWriteMany` (or an object store).

---

## Several API processes on Docker Compose

The `replicas` profile adds `compose/docker-compose.replicas.yml` to the
stack ([01-INSTALL-COMPOSE](01-INSTALL-COMPOSE.md)):

```dotenv
COMPOSE_PROFILES=bundled-postgres,jira-sync,replicas
APP_REPLICAS=3
```

| Service | Container | What it does |
| --- | --- | --- |
| `app` | `tasksense-app-1` … `-N` | `APP_REPLICAS` API processes (1–20, default 3), no host port, `WORKER_ROLE=api`, `TRUST_PROXY=2` |
| `lb` | `tasksense-lb` | Caddy on `BIND_ADDRESS:HTTP_PORT`: round robin over the `app` containers found through Docker's DNS, health checks on `/api/v1/health/ready` (active) and on refused connections (passive), streams flushed immediately, `X-Forwarded-For` appended to. No TLS — the host's reverse proxy still terminates it, pointed at the same `127.0.0.1:HTTP_PORT` as before |

No Redis is needed. Every replica opens its own database pool: with the
bundled PostgreSQL, `APP_REPLICAS × (DB_MAX_CONNS + 7)` plus the workers
(`DB_MAX_CONNS + 1` each) must stay under `POSTGRES_MAX_CONNECTIONS` (200) — 3
replicas at the default use up to 81. For many replicas raise
`POSTGRES_MAX_CONNECTIONS`, or lower `DB_MAX_CONNS`.

All replicas run on one host, so this buys headroom on a large host and
survives one process crashing — not the loss of the host. The override uses
Compose's `!reset` tag and needs **Docker Compose 2.24.4 or newer**;
`preflight.sh` refuses it on an older Compose and on podman-compose. Upgrades
stop every replica, back up, migrate and start them again — the same window
as one process.

**Changing the number of replicas.** Set `APP_REPLICAS` in `compose/.env`,
then run:

```bash
docker compose --env-file compose/.env -f compose/docker-compose.yml \
  -f compose/docker-compose.replicas.yml up -d --no-recreate app
```

The running replicas keep serving. Compose starts the new ones, or stops the
extra ones, and `tasksense-lb` routes to a new replica once it reports ready.

Leave out `--no-recreate`, as `./tasksense configure` does, and every replica is
recreated at once: `APP_REPLICAS` is part of every container's environment.
That is a short outage.

---

## TRUST_PROXY: how many proxies to believe

The API takes the client's address from `X-Forwarded-For`, believing exactly
`TRUST_PROXY` proxies in front of it (default 1 — the nginx, Caddy, ingress
controller or router every installation has). Count every proxy that appends
to `X-Forwarded-For`:

| Topology | Proxies | `TRUST_PROXY` |
| --- | --- | --- |
| Compose, one process | host proxy | `1` (default) |
| Compose, `replicas` | host proxy → `tasksense-lb` | `2` (set by the override) |
| Compose, `replicas`, another load balancer in front of the host proxy | LB → host proxy → `tasksense-lb` | `3` |
| Kubernetes / OpenShift | ingress controller / router | `1` (default); `config.trustProxy` if another proxy in front of it appends |

Wrong in either direction is a security problem. Too few, and every client
looks like the nearest proxy: the per-address sign-in limit becomes **one
bucket for the whole installation** — a morning's sign-ins get 429s, and one
anonymous client can lock everyone out. Too many, and a client can choose its
own address with a header. `preflight.sh` refuses `TRUST_PROXY` below 2 with
the `replicas` profile. The application accepts 0 to 5.

---

## What you can scale, in the order that helps

1. **Memory for PostgreSQL** (`POSTGRES_MEMORY_LIMIT` with
   `POSTGRES_SHARED_BUFFERS`, or your DBA's sizing). PostgreSQL wants its hot
   tables and indexes in memory; starved, every query becomes disk I/O. If
   requests feel slow before the API's CPU is busy, this is why. How much, by
   data size:
   [16-EXTERNAL-DATABASES › Sizing PostgreSQL memory](16-EXTERNAL-DATABASES.md#sizing-postgresql-memory).
2. **The database host.** Your own PostgreSQL, on its own hosts with a
   standby, removes the memory contention between application and database
   and adds availability — [16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md).
3. **CPU for the API** (`APP_CPU_LIMIT`; Helm `resources`). A Go process uses
   every core it is given, but past about 4 a second process is the simpler
   way to add capacity.
4. **Memory for the API** (`APP_MEMORY_LIMIT` with `APP_HEAP_MB`; Helm
   `resources.limits.memory` with `heapMb`) — rarely the limit; keep
   `GOMEMLIMIT` at 75–80 % of the limit ([11-SIZING](11-SIZING.md)).
5. **Attachments on object storage** (Admin → Storage: S3, MinIO, WebDAV).
   Removes disk growth from the application host.
6. **More API processes** — profile XL in [11-SIZING](11-SIZING.md), within
   the PostgreSQL connection budget.

---

## The Jira sync worker

The Jira sync over the API does two kinds of work in the background: **full
migrations** of a Jira or Confluence site, and **the two-way sync's queue**,
which applies Jira's changes to TaskSense and TaskSense's changes to Jira.
Both are being ported; the sync worker (`WORKER_ROLE=sync`) is in place and
runs them as they arrive — the release notes of your version say what is
there.

The sync worker is a separate process from the **same image**
(`tasksense-worker` with `WORKER_ROLE=sync`) that does this work and nothing
else. A migration reading a whole Jira site therefore never competes with the
people using the product.

| | API (`JIRA_SYNC_RUNNER=external`) | Sync worker (`WORKER_ROLE=sync`) |
| --- | --- | --- |
| Serves users, HTTP, the live feed | yes | no |
| Jira webhooks, work a user waits for | yes, and it queues the rest | no |
| Full migrations, the two-way sync's queue and sweeps | no | yes |
| Port | 3000 | `SYNC_WORKER_PORT` (3100): `/live`, `/ready` only, cluster-internal |

How it behaves:

- **Shared through PostgreSQL.** Its work is claimed in the database like
  every other background job, and its writes reach open browsers through the
  same `NOTIFY` every process uses. No Redis.
- **Readiness** (`/ready`) depends on PostgreSQL alone.
- **Storage.** It writes attachments into the storage the workspace has
  active (Admin → Storage), the same storage an upload uses. With the local
  storage provider it mounts the API's data volume:
  - with `ReadWriteMany`, it can run on any node;
  - with `ReadWriteOnce`, the chart schedules it onto the API's node;
  - `ReadWriteOncePod`, and `persistence.enabled: false`, cannot share the
    volume: turn the worker off there (below).
- **Egress.** It is the process that calls Jira. Add the Jira site to
  `EGRESS_ALLOWLIST`.
- **Zero or one.**
- **Idle until used.** With no Jira connection it does nothing but answer its
  probes. It needs no configuration of its own.

**It is on by default, on both platforms:**

| | Compose (`compose/.env`) | Helm |
| --- | --- | --- |
| On | `jira-sync` in `COMPOSE_PROFILES`, with `JIRA_SYNC_RUNNER=external` — the example's values | `jiraSync.enabled: true`, the chart's default |
| API side | `JIRA_SYNC_RUNNER=external`; `preflight.sh` refuses a mismatch with the profile | set automatically |
| Memory | `SYNC_MEMORY_LIMIT`, `SYNC_HEAP_MB` | `jiraSync.resources`, `jiraSync.heapMb` |
| Turn it off | remove `jira-sync` from `COMPOSE_PROFILES` and set `JIRA_SYNC_RUNNER=inline`, then `up -d` | `jiraSync.enabled: false` |

Turned off, the API runs the Jira sync itself (`JIRA_SYNC_RUNNER=inline`).
That suits a small site, or a host with no room for the extra process.

---

## The automation worker

Automation rules normally run in the API process, beside the people using the
product (`AUTOMATION_RUNNER=inline`). On a busy installation a burst of rules
competes with page loads for CPU and database connections.

The automation worker is a separate process from the **same image**
(`tasksense-worker` with `WORKER_ROLE=automation`) that runs the rules and
nothing else.

| | API and the other workers (`AUTOMATION_RUNNER=external`) | Automation worker (`WORKER_ROLE=automation`) |
| --- | --- | --- |
| Serves users, HTTP, the live feed | the API | no |
| An event a write triggers | written to the queue in PostgreSQL | runs it |
| Scheduled rules, retries and delayed steps | no | yes |
| Port | 3000 | `AUTOMATION_WORKER_PORT` (3200): `/live`, `/ready` only |

- **Helm:** `automationWorker.enabled: true`. Every other pod then gets
  `AUTOMATION_RUNNER=external`. `automationWorker.replicas` may be more than
  one: events are claimed in PostgreSQL one process at a time, and scheduled
  rules run once per period, so replicas share the work and a crash loses
  nothing.
- **No Redis** is involved: the events are rows in PostgreSQL, and the worker
  claims them as they arrive.
- **Storage:** like the sync worker it mounts the API's data volume (a rule
  that attaches a file writes there): `ReadWriteMany`, or `ReadWriteOnce` with
  the worker scheduled onto the API's node.
- **Off by default.** A small installation gains nothing from another pod.

---

## The AI chat's pods

The Tilo AI chat answers as a stream that lasts seconds to minutes while the
model writes and TaskSense runs the actions it asks for. On a busy
installation those long requests are better kept off the API's pods.

- **Helm:** `assistant.enabled: true` adds `<release>-assistant`
  (`WORKER_ROLE=assistant`). The chart's `<release>-assistant` Ingress — or a
  second Route on OpenShift — sends `/api/v1/assistant` there; all other
  traffic stays on the API. No other setting changes.
- **What it runs:** the API's routes, and nothing in the background — no queue,
  no scheduled job, not the nightly archives.
- **Replicas:** conversations, pending confirmations and the daily budgets are
  rows in PostgreSQL, so `assistant.replicas` may be more than one and any pod
  can take the next message.
- **Egress:** these pods call the AI provider an administrator connects in
  Admin → AI; they share the release's NetworkPolicy and `extraEnv` (a forward
  proxy).
- **Storage:** like the other workers it mounts the API's data volume —
  `ReadWriteMany`, or `ReadWriteOnce` with the pods on the API's node.
- **Compose** keeps the chat in the `app` process; nothing to configure.

---

## High availability

### What fails, and what happens

| Failure | One process | Several processes | Data lost |
| --- | --- | --- | --- |
| An API process crashes | Docker / the kubelet restarts it — a Go process is back in seconds | The others keep serving; the load balancer or Service routes around it while it restarts | Nothing |
| An API process hangs | Compose: not restarted automatically — Docker does not act on an unhealthy healthcheck; alert on it ([09-MONITORING](09-MONITORING.md)). Kubernetes: the liveness probe (`/api/v1/health/live`) restarts it | Kubernetes: the same; Compose: `tasksense-lb`'s health checks take it out of rotation | Nothing |
| A process stops in the middle of background work | The work is still a row in PostgreSQL; the restarted process (or another) claims it again. A periodic job's lock is released with the connection, and the job runs at its next due time | Same | Nothing |
| PostgreSQL is unreachable | Readiness (`/api/v1/health/ready`) answers 503 until it is back; liveness never touches the database, so nothing is restarted | Same, in every process | Nothing TaskSense held — requests in flight fail |
| PostgreSQL fails over to a standby (yours) | Connections to the old primary drop; requests in flight fail; the pool reconnects to the endpoint once it points at the new primary, the live-update listeners reconnect and the tabs re-read, and the scheduler takes its lock again | Same | Depends on your replication: nothing with synchronous replication; with asynchronous, the transactions not yet replicated |
| The host / node fails | Compose with hypervisor HA (vSphere HA, Hyper-V) on shared storage: the VM restarts elsewhere in minutes; without: rebuild and restore — target 1 hour. Kubernetes: the pod is rescheduled once the node is declared lost (about 5 min by default), plus the time to move a `ReadWriteOnce` volume (up to about 6 min) | Kubernetes, pods spread over nodes: the others serve; the `ReadWriteMany` volume is already mounted elsewhere. Compose: the same as one process — every replica is on that host | Nothing with shared storage and a database that survives; otherwise everything since the last backup |
| The bundled PostgreSQL's volume is lost | Restore the last backup | Same | Since the last backup (≤ 24 h) |
| Someone deletes a lot of work | Admin → Trash (60 days), or restore into a scratch instance | Same | Nothing, if caught within 60 days |

### PostgreSQL availability is yours

TaskSense does not replicate or fail over its database. For a database that
survives a node, run PostgreSQL with a streaming-replication standby and a
failover mechanism — a Kubernetes operator, Patroni, or your platform's
managed service — and give TaskSense **one endpoint that always points at the
primary**: a virtual IP, a DNS name the failover updates, or the read-write
Service an operator provides.

- That endpoint must be a **session-mode** connection: PostgreSQL itself, or
  PgBouncer with `pool_mode = session`. Transaction pooling is not supported
  ([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer)).
- TaskSense reads and writes the primary only; it sends nothing to standbys.
- `DB_CONNECT_TIMEOUT` (30 s) bounds how long a starting process waits for the
  database; a running process keeps retrying on its own.
- The bundled PostgreSQL (Compose) is one container on the same host: Docker
  restarts it after a crash, and PostgreSQL recovers from its write-ahead log.
  It is not a highly available database.

### Recovery targets

With a nightly backup on storage that survives the host:

| | Target | Depends on |
| --- | --- | --- |
| **RPO** | 24 hours | Backup frequency. Run `backup.sh` more often, or use your DBA's point-in-time recovery of your own PostgreSQL ([07-BACKUP-DR](07-BACKUP-DR.md#point-in-time-recovery)), to narrow it. |
| **RTO** | 1 hour | Provision (15 min) + install (10 min) + restore. Restore time grows with attachment volume and database size — rehearse it and record the real number ([07-BACKUP-DR](07-BACKUP-DR.md)). |

### Making the most of it

- **Run PostgreSQL with a standby** — the part that holds the data then
  survives a node.
- **Compose:** run the VM under hypervisor HA with its disks on shared
  storage; enable Docker at boot (`systemctl enable docker`). Keep backups off
  the host.
- **Kubernetes, one process:** set a `PriorityClass` so the pod is not the
  first evicted, avoid nodes that are drained often, and prefer storage that
  re-attaches quickly (or `ReadWriteMany`). A PodDisruptionBudget with
  `minAvailable: 1` on a single pod blocks every node drain.
- **Kubernetes, several processes:** spread the pods over nodes
  (`topologySpreadConstraints`), turn on the disruption budget, and run
  PostgreSQL's standby in another failure domain.
- **Upgrades** have a short outage by default (the old version stops before the
  new one starts) — a minute or two plus migrations. Plan them in a change
  window ([08-UPGRADE](08-UPGRADE.md)); on Kubernetes, a rolling-safe release
  can roll instead.
