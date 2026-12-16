# Sizing

TaskSense is a set of small Go processes in front of PostgreSQL. The
processes need little: an API process typically uses **256–512 MiB** and is
given a limit of 1–2 GiB. What needs memory, CPU and fast disk is
**PostgreSQL**, and what needs space is **attachments**. Size the database
first.

Up to about 1 000 users one API process is enough. Beyond that the API runs as
**several processes**, which needs shared storage for files — and no Redis
([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).

"Users" below means people with accounts. Concurrency is what costs resources,
and in practice about a fifth of a team is active at once.

Applies to **TaskSense 1.1.0** and later.

---

## The table

| Profile | Users | Host (Compose, all-in-one) | API | Bundled PostgreSQL |
| --- | --- | --- | --- | --- |
| **S** | up to 50 | 2 vCPU · 4 GB RAM · 40 GB disk | `APP_CPU_LIMIT=2` `APP_MEMORY_LIMIT=2g` `APP_HEAP_MB=1536` *(defaults)* | `POSTGRES_CPU_LIMIT=2` `POSTGRES_MEMORY_LIMIT=2g` `POSTGRES_SHARED_BUFFERS=512MB` *(defaults)* |
| **M** | up to 200 | 4 vCPU · 8 GB RAM · 100 GB SSD | the defaults | `2` · `4g` · `1GB` |
| **L** | up to 1 000 | 8 vCPU · 16 GB RAM · 250 GB SSD | the defaults | Your own PostgreSQL, *medium* in [the PostgreSQL table](#postgresql); if bundled: `4` · `8g` · `2GB` |
| **XL** *(estimate)* | about 1 000 – 10 000 | Kubernetes, or one large Compose host with `replicas` | several API processes, each as above; Helm `replicaCount` or the autoscaler | Your own PostgreSQL, *large* in [the PostgreSQL table](#postgresql) |
| more | — | — | — | Talk to us |

**XL is an estimate.** TaskSense has not yet been load-tested with several
processes at that scale. Size a pilot from the row, watch the metrics under
[When to grow](#when-to-grow), and adjust.

With your own PostgreSQL on separate hosts, the TaskSense host needs only the
API column and the workers: 2 vCPU and 4 GB is enough up to profile L.

Add **always** — the Jira sync worker is on by default
([15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-jira-sync-worker)). It sits
idle until Jira is connected. Size it like the API: a limit of 1–2 GiB is
ample (`SYNC_CPU_LIMIT`, `SYNC_MEMORY_LIMIT`, `SYNC_HEAP_MB`; Helm
`jiraSync.resources`, `jiraSync.heapMb`).

The **automation worker** (Helm, off by default) and the **import worker**
(`import-worker` profile, `worker.enabled`) are processes of the same size.
The Jira site-backup (`entities.xml`) import is not yet available in 1.1.0; it
follows in a later release, and the import worker has nothing to land until
then.

**Helm** uses the same numbers: `resources.limits.memory` and `heapMb` for the
API, `jiraSync.resources` / `jiraSync.heapMb`, `worker.resources` /
`worker.heapMb` and the automation worker's values for the workers. With
several API pods the numbers are per pod. PostgreSQL is yours — size it with
your DBA from [the PostgreSQL section](#postgresql).

---

## The rules behind the numbers

1. **`GOMEMLIMIT` ≈ 75–80 % of the container limit.** `APP_HEAP_MB`,
   `WORKER_HEAP_MB` and `SYNC_HEAP_MB` (Helm: `heapMb` and the workers'
   `heapMb`) set `GOMEMLIMIT`, the Go runtime's soft memory limit, in MiB. As
   a process nears it, the runtime collects garbage harder instead of growing.
   The rest of the limit is stacks, buffers and sockets. A `GOMEMLIMIT` at or
   above the limit gets the container killed by the kernel before the runtime
   has reacted.
2. **PostgreSQL's `shared_buffers` ≈ 25 % of its memory.**
   `POSTGRES_SHARED_BUFFERS` for the bundled container: 512 MB of its 2 GB is
   the default. PostgreSQL also relies on the operating system's file cache
   for the rest — leave it room.
3. **Limits are ceilings, not reservations.** On profile S the containers'
   limits add up to more than the host; they are rarely at their ceilings at
   the same time. From profile M up, leave 1–2 GB for the operating system.
   With the Compose `replicas` profile every app container has its own
   `APP_MEMORY_LIMIT`: `APP_REPLICAS × APP_MEMORY_LIMIT`, plus the workers, the
   load balancer and the bundled PostgreSQL, must fit the host.
4. **Every process needs database connections.** Each one opens a pool of up
   to `DB_MAX_CONNS` (20) plus up to 7 connections of its own. More processes
   means a larger connection budget on PostgreSQL —
   [16-EXTERNAL-DATABASES › The connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget).

---

## PostgreSQL

PostgreSQL 17. A rule of thumb for the server — your own, or the bundled
container from profile M up:

| Size | Installation | vCPU | RAM | Disk |
| --- | --- | --- | --- | --- |
| **Small** | up to 200 users, up to 100 000 tasks | 2 | 4 GB | 20 GB |
| **Medium** | up to 1 000 users, up to 1 million tasks | 4 | 16 GB | 100 GB SSD |
| **Large** | about 2 million tasks, 40 million history rows | 8 | 32 GB | 250 GB SSD |

The settings that matter, on a server of your own:

| Setting | Value |
| --- | --- |
| `shared_buffers` | about 25 % of RAM |
| `effective_cache_size` | about 75 % of RAM |
| `random_page_cost` | `1.1` on SSD |
| `max_connections` | at least the connection budget below, plus what your DBAs reserve |

Measured sizes by number of tasks, with `work_mem`, `maintenance_work_mem`,
huge pages and the query that sizes your own data:
[16-EXTERNAL-DATABASES › Sizing PostgreSQL memory](16-EXTERNAL-DATABASES.md#sizing-postgresql-memory).

**Connections.** Every TaskSense process — each API process, the sync,
automation and import workers — opens a pool of up to `DB_MAX_CONNS` (default
20) and keeps connections of its own beside it: up to 7 in an API process (live
updates, its listeners and the scheduler's lock), 6 in an AI chat pod
(`assistant.enabled`), 2 in the automation worker, 1 in the sync and import
workers. The migration and backup Jobs add a few
while they run. The sum must fit under `max_connections`:

```
connections = API processes at most × (DB_MAX_CONNS + 7)
            + AI chat pods × (DB_MAX_CONNS + 6)
            + automation workers × (DB_MAX_CONNS + 2)
            + sync and import workers × (DB_MAX_CONNS + 1)
```

"Processes at most" counts `autoscaling.maxReplicas`, not today's replica
count. The bundled container accepts 200 (`POSTGRES_MAX_CONNECTIONS`), which
covers the default Compose stack many times over. Connect directly or through
PgBouncer in **session** mode only — transaction pooling is not supported. The
detail: [16-EXTERNAL-DATABASES › The connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget)
and [Connection pooling and PgBouncer](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer).

**The bundled container** (`bundled-postgres`, `postgres:17-alpine`) is sized
by `.env`: `POSTGRES_CPU_LIMIT` (2), `POSTGRES_MEMORY_LIMIT` (2g),
`POSTGRES_SHARED_BUFFERS` (512MB) and `POSTGRES_MAX_CONNECTIONS` (200). Raise
memory and `shared_buffers` together, keeping the 25 % rule.

---

## The upgrade from the previous version

The upgrade from the previous version (Node.js + MongoDB) to TaskSense 1.1.0
copies every workspace from MongoDB into PostgreSQL
([08-UPGRADE](08-UPGRADE.md#the-import)). Plan for it:

| | |
| --- | --- |
| PostgreSQL disk | comparable to the MongoDB data it replaces, plus the indexes. Measure it on a rehearsal rather than guessing. |
| Time | about **1–1.5 hours for 2 million tasks and 40 million history rows** in one run; smaller installations take minutes. Rehearse on a copy to measure yours. |
| Re-runs | the import is resumable at any batch, and a re-run over the same source copies only what changed — so a rehearsal followed by a final run keeps the cutover window short. |
| Docker data root (Compose) | room for the previous version's backup `upgrade.sh` takes first (database dump + attachments + configuration), and for its MongoDB volume `tasksense-mongo-data`, which stays on disk untouched until you remove it. |

---

## What consumes what

**Disk is attachments,** then the database. Estimate attachments as

```
users × files per user per month × average size × months retained
```

200 users at 5 files a month averaging 2 MB is about 24 GB a year. Cap it with
`STORAGE_MAX_FILE_MB`, or move files to object storage (Admin → Storage) so the
application host stops growing.

Docker's data root (or the PVCs) also holds:

| | Size |
| --- | --- |
| Images (TaskSense + PostgreSQL) | per version kept — prune old ones once an upgrade has settled |
| Upload staging (`/app/data/tmp`) | up to the largest upload in flight |
| The application's own nightly per-workspace archives (`/app/data/backups`) | the last 14, each an export of a workspace's content without attachments |
| The bundled PostgreSQL (`tasksense-postgres-data`) | the database, from the table above |
| `./backups/` if you leave backups on the host | each archive ≈ database dump + all attachments — move them off the host |

**Memory is PostgreSQL's cache,** then the processes. A database whose hot
tables and indexes fit in `shared_buffers` plus the file cache answers from
memory; a starved one answers from disk.

**CPU is query execution and request handling,** and it is rarely the limit
for the API. It is not the limit at all for the AI features with a local
model, which run on their own hardware ([12-AI-MODELS](12-AI-MODELS.md)).

---

## When to grow

Watch, rather than guess:

```bash
docker stats --no-stream
```

With metrics enabled ([09-MONITORING](09-MONITORING.md)):

| Symptom | Metric | Do |
| --- | --- | --- |
| Requests slow before the API's CPU is busy | `tasksense_http_request_duration_seconds` p95 rising; PostgreSQL busy in your exporter | Give PostgreSQL memory (`POSTGRES_MEMORY_LIMIT` with `POSTGRES_SHARED_BUFFERS`, or your server's), and look at its slowest statements (`pg_stat_statements`) |
| Requests waiting for a database connection | `tasksense_pg_pool_acquires_waited_total` and `tasksense_pg_pool_acquire_wait_seconds_total` rising; `tasksense_pg_connections_in_use` at `tasksense_pg_connections_max` | Find the slow statements first; then `DB_MAX_CONNS` — within the [connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget) |
| Restarts, the container killed for memory | `tasksense_process_rss_bytes` near the limit | Raise `APP_MEMORY_LIMIT` and `APP_HEAP_MB` together |
| API pinned at its CPU limit | `docker stats` | Raise `APP_CPU_LIMIT`; beyond about 4, more API processes |
| Several processes, all busy | `tasksense_http_request_duration_seconds` p95 rising on every pod | More API processes (`replicaCount`, `autoscaling.maxReplicas`, `APP_REPLICAS`) — and check the [connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget) first |
| Database unreachable | `tasksense_postgres_up` is `0` | [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md) |
| Disk above 80 % | your node exporter | Object storage for attachments, prune old backups, or more disk |

`tasksense_http_request_duration_seconds` p95 above a second under normal load
means one of the above needs attention.

---

## Growing beyond one host

In order of what actually helps:

1. **Object storage** for attachments. Removes disk growth from the equation.
2. **PostgreSQL on its own hosts**, with a standby your DBAs fail over to.
   Removes the memory contention between application and database, and gives
   you a database that survives a node
   ([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md)).
3. **More memory for PostgreSQL** — the medium and large rows above.
4. **More API processes**, once one process is not enough. They need shared
   files — `ReadWriteMany` storage on Kubernetes, or attachments in object
   storage — and a connection budget PostgreSQL can carry; no Redis. Up to 20.
   [15-SCALING-AND-HA](15-SCALING-AND-HA.md).
