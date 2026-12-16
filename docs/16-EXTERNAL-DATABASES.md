# Using your own PostgreSQL

With Docker Compose, TaskSense runs its own PostgreSQL by default. If your
organisation already operates PostgreSQL — with replicas and failover, its own
backups and point-in-time recovery, monitoring, disk encryption and DBAs —
point TaskSense at it instead. With Helm, your own PostgreSQL is the only
option: the chart bundles none. Applies to **TaskSense 1.1.0** and later.

**You never edit `docker-compose.yml` or the chart templates.** Everything
below is configuration: `compose/.env`, or Helm values and the Secret. That is
what keeps upgrades painless.

PostgreSQL is TaskSense's **only** data store. There is no queue, cache or
search server beside it: background work, live-update fan-out, rate limits and
sessions all live in it too. There is no fallback either: a process that
cannot reach the database within `DB_CONNECT_TIMEOUT` at startup exits rather
than serve an empty workspace that looks like data loss.

Two other databases appear in this repository and are covered at the end:
**MongoDB**, only as the source of the upgrade from the previous version
(Node.js + MongoDB) ([below](#mongodb--the-previous-versions-import-source)),
and **Redis**, whose settings are kept from the previous version but not used
([below](#redis)).

---

## What TaskSense needs from the database

| | |
| --- | --- |
| Version | **PostgreSQL 17** — the version we build and test against. 16 is not tested. |
| Extensions | `citext`, `pg_trgm` and `fuzzystrmatch`, all in PostgreSQL's contrib modules. The first migration creates them (`CREATE EXTENSION IF NOT EXISTS`). All three are *trusted* extensions: the database owner may create them without superuser rights, as long as the server has the contrib modules installed. Managed services offer all three. `pg_stat_statements` is recommended for diagnostics, and optional. |
| One database | Named in `DATABASE_URL` (by convention `tasksense`), UTF-8, owned by TaskSense's account. The migrations create every table, index and trigger in it; nothing else has to be prepared. |
| One account | Its own login role, the owner of that database. Never a superuser, never shared with another application. |
| Connections | **Session-mode connections only** — directly, or through PgBouncer in `session` mode. Transaction and statement pooling are **not supported** ([below](#connection-pooling-and-pgbouncer)). Up to 27 connections per API process and 21–22 per worker at the default pool ([the budget](#the-connection-budget)). |
| Network | TCP from the TaskSense host (or pods) to the server on its port (usually 5432) — or to the address that always leads to the current primary. |
| Size | [11-SIZING › PostgreSQL](11-SIZING.md#postgresql); memory by data size: [below](#sizing-postgresql-memory). |

---

## 1. Create the database and the account

Run as a DBA, in `psql` against the primary:

```sql
CREATE ROLE tasksense LOGIN;
\password tasksense
CREATE DATABASE tasksense OWNER tasksense ENCODING 'UTF8' TEMPLATE template0;
```

Expected: `CREATE ROLE`, a password prompt twice, `CREATE DATABASE`.
`\password` keeps the password out of the server log and your shell history.

| Privilege | Why |
| --- | --- |
| Owner of the database | The migrations create and change tables, indexes, functions and triggers in its `public` schema. From PostgreSQL 15 the `public` schema belongs to the database owner, so owning the database is enough. |
| `CREATE EXTENSION` for the three trusted extensions | Comes with owning the database. If your policy forbids even that, create them as a DBA before the first start — below — and the migration finds them there. |
| `LOGIN`, nothing more | No `SUPERUSER`, `CREATEDB`, `CREATEROLE` or `REPLICATION`. |

Extensions created by a DBA, connected to the new database:

```sql
\connect tasksense
CREATE EXTENSION IF NOT EXISTS citext;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;
```

Expected: `CREATE EXTENSION` three times. `ERROR: extension "citext" is not
available` means the contrib modules are not installed on the server (the
`postgresql-contrib` package on most distributions).

Then allow the TaskSense hosts in `pg_hba.conf`, with TLS:

```
hostssl  tasksense  tasksense  192.0.2.0/24  scram-sha-256     # the TaskSense hosts or pod network
```

Generate the password, rather than choosing it, and prefer one without URL
punctuation so you do not have to encode it:

```bash
openssl rand -hex 24
```

---

## 2. Write the connection string

TaskSense takes one URL. The database is its path; TLS and everything else
ride in it as query parameters.

```dotenv
DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
```

Rules:

- **`sslmode=verify-full`** checks the server certificate against your CA
  *and* that the host name in the URL is in it. `require` encrypts without
  checking who answers — a lab setting. `disable` sends passwords and data in
  clear.
- **Percent-encode the password** if it contains `/ : @ ? # [ ] %`: `p@ss/w0rd`
  is written `p%40ss%2Fw0rd`. A hex password needs nothing.
- **Point it at the primary, and keep pointing at it.** With replicas and
  failover, use the address that moves with the primary — a virtual IP, a DNS
  name your failover updates, or the read-write Service of a Kubernetes
  operator. A list of hosts with `target_session_attrs=read-write`
  (`postgres://…@pg-1.corp.internal:5432,pg-2.corp.internal:5432/tasksense?target_session_attrs=read-write&…`)
  also works. TaskSense writes everywhere; a read-only replica alone is not
  enough.
- **No `localhost`.** Inside a container, `localhost` is the container itself.
  A PostgreSQL running directly on the Docker host is reached by the host's
  own DNS name or address, and must listen on that interface
  (`listen_addresses`) and allow it in `pg_hba.conf`.
- **No separate direct URL.** Split URLs as the previous version had them do
  not exist: migrations, the API and the workers all use `DATABASE_URL`.

TaskSense names its connections (`application_name`), so `pg_stat_activity`
shows which process holds which.

---

## 3. TLS with your own CA

**Compose.** Put the PEM (root and issuing CAs concatenated) in
`compose/certs/` — mounted read-only at `/certs` in every container — and name
it in the URL:

```bash
cp /etc/pki/ca-trust/source/anchors/corp-ca.pem compose/certs/corp-ca.pem
```

```dotenv
DATABASE_URL=postgres://…/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
```

The path is the one **inside** the container. The same directory is
`SSL_CERT_DIR`, so SMTP, OIDC and the rest trust the same bundle
([17-ENVIRONMENT](17-ENVIRONMENT.md#7-trusting-your-certificate-authority)).
The file must be readable by UID 1001 or group 0.

**Helm.** Mount the same bundle at `/certs` — `certs.existingConfigMap` (a
ConfigMap you manage), `certs.existingSecret`, or inline `certs.files`. The URL
stays the same; the bundle is mounted in the API, the workers, the migration
Job and the backup Jobs alike.
[02-INSTALL-KUBERNETES › Private CA](02-INSTALL-KUBERNETES.md#private-ca)

```yaml
certs:
  existingConfigMap: tasksense-ca      # kubectl create configmap tasksense-ca --from-file=corp-ca.pem
```

**Client certificates** (`sslcert=/certs/<client>.crt&sslkey=/certs/<client>.key`
in the URL) are understood by the driver but are not part of our test matrix.
The key must be readable by UID 1001 / GID 0 and is a private key — on
Kubernetes mount it from a Secret, not a ConfigMap.

---

## 4. Point TaskSense at it

**Compose** — in `compose/.env`:

```dotenv
COMPOSE_PROFILES=jira-sync         # was: bundled-postgres,jira-sync   (keep import-worker / replicas if you use them)
DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
POSTGRES_PASSWORD=                 # only ever created the bundled container
```

Both halves, or neither: removing `bundled-postgres` without a URL, or setting
a URL while `bundled-postgres` is still listed, fails `preflight.sh`.

**Helm** — `DATABASE_URL` goes in the Secret (it carries a password), the pool
settings in values:

```bash
kubectl -n tasksense create secret generic tasksense-secrets \
  --from-literal=DATABASE_URL='postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem' \
  --from-literal=STORAGE_SECRET="$(openssl rand -base64 32)"
```

```yaml
existingSecret: tasksense-secrets
config:
  database:
    maxConns: 20                   # DB_MAX_CONNS, per pod
    minConns: 2                    # DB_MIN_CONNS
    statementTimeout: 30s          # DB_STATEMENT_TIMEOUT
    connectTimeout: 30s            # DB_CONNECT_TIMEOUT
```

`databaseUrl` in values works too, for a URL without a secret in it. The
other Secret keys and values:
[02-INSTALL-KUBERNETES](02-INSTALL-KUBERNETES.md#step-2--the-secret).

---

## 5. Verify it worked

The point is to prove the application reached **your** server, not a leftover
bundled one.

```bash
./scripts/preflight.sh
```

Expected, among the other checks: the host and port in `DATABASE_URL` answer,
and the CA file exists.

```bash
docker compose -f compose/docker-compose.yml up -d
docker compose -f compose/docker-compose.yml ps -a
```

Expected: **no** `tasksense-postgres`; `tasksense-migrate` **Exited (0)**;
`tasksense-app` **healthy**.

```bash
docker compose -f compose/docker-compose.yml logs migrate | tail -1
```

Expected: `schema version <n> (dirty=false)`.

On the database, as the DBA:

```sql
SELECT application_name, client_addr, state
  FROM pg_stat_activity WHERE usename = 'tasksense';
```

Expected: the TaskSense processes, from the TaskSense host's address.

```bash
curl -s http://127.0.0.1:3000/api/v1/health
```

Expected: HTTP 200, `"database":"up"`. A **503** means the application cannot
reach it now, or the last migration failed half-way; the log names the
reason.

On Kubernetes: `kubectl -n tasksense logs job/tasksense-migrate` shows the
migration against your server.

---

## Connection pooling and PgBouncer

TaskSense needs **session-mode** connections: a client connection keeps the
same server connection for its whole life. Connect directly, or through
PgBouncer with `pool_mode = session`. **PgBouncer in `transaction` or
`statement` mode is not supported**, because every process relies on
its connections being its own:

- processes keep `LISTEN` connections open — an API process for live
  updates, the background queue and AI agent events, the automation worker
  for the background queue;
- the scheduler holds a session **advisory lock**, so a periodic job runs once
  per period across all processes;
- the pool sets session parameters when it connects — `statement_timeout`,
  `idle_in_transaction_session_timeout`, `plan_cache_mode`, `jit`,
  `timezone` — and caches prepared statements per connection.

What transaction pooling looks like when it slips in anyway: boards stop
updating live, scheduled jobs run twice or not at all, errors such as
`prepared statement "stmtcache_…" already exists` or `… does not exist`, and
long queries that are no longer cut at `DB_STATEMENT_TIMEOUT`.

PgBouncer in session mode saves no server connections — each TaskSense
connection holds one for as long as it lives. It earns its place only as a
stable address in front of a failover pair. A minimal configuration:

```ini
[databases]
tasksense = host=pg-primary.corp.internal port=5432 dbname=tasksense

[pgbouncer]
pool_mode = session
max_client_conn = 300
default_pool_size = 250                 ; at least the TaskSense budget
ignore_startup_parameters = statement_timeout, idle_in_transaction_session_timeout, plan_cache_mode, jit
```

PgBouncer refuses startup parameters it does not track, and TaskSense sends
those four when it connects. `ignore_startup_parameters` lets the connection
through but drops them, so set the same values on the role:

```sql
ALTER ROLE tasksense SET statement_timeout = '30s';                    -- DB_STATEMENT_TIMEOUT
ALTER ROLE tasksense SET idle_in_transaction_session_timeout = '60s';
ALTER ROLE tasksense SET plan_cache_mode = 'force_custom_plan';
ALTER ROLE tasksense SET jit = off;
```

There is no separate direct URL for migrations: with session mode they
run through the same address.

---

## The connection budget

Every TaskSense process opens its own pool of up to `DB_MAX_CONNS` (20). Beside
the pool it holds connections of its own, which `DB_MAX_CONNS` does not cap.
How many depends on the process's role (`WORKER_ROLE`):

| Process | Connections | At `DB_MAX_CONNS=20` | Beside the pool |
| --- | --- | --- | --- |
| API (`all`, `api`) | `DB_MAX_CONNS` + 7 | 27 | live updates: a pool of 3 and its `LISTEN` connection; the background queue's `LISTEN` connection; the scheduler's lock; the AI agent events' `LISTEN` connection, opened with the first agent activity stream |
| Automation worker (`automation`) | `DB_MAX_CONNS` + 2 | 22 | the background queue's `LISTEN` connection; the scheduler's lock |
| Sync worker (`sync`), import worker (`worker`) | `DB_MAX_CONNS` + 1 | 21 | the scheduler's lock |

So:

**connections = API processes × (`DB_MAX_CONNS` + 7) + AI chat pods ×
(`DB_MAX_CONNS` + 6) + automation workers × (`DB_MAX_CONNS` + 2) + sync and
import workers × (`DB_MAX_CONNS` + 1)**, which
must fit under PostgreSQL's `max_connections`, after what your DBAs reserve for
themselves and other applications.

| Topology | Processes | Connections at `DB_MAX_CONNS=20` |
| --- | --- | --- |
| Compose default: API (`all`) + sync worker | 2 | 48 |
| + import worker | 3 | 69 |
| `replicas` with 3 API containers + sync worker | 4 | 102 |
| Helm: 5 API pods + sync + automation workers | 7 | 178 |
| Helm: 20 API pods + sync + automation workers | 22 | 583 — lower `DB_MAX_CONNS` or raise `max_connections` |

Add, while they run: the migration (a couple of connections), a backup
(`pg_dump`, one), one more API pod during a rolling update, and the import
during an upgrade from the previous version. The bundled PostgreSQL allows 200
(`POSTGRES_MAX_CONNECTIONS`).

With many pods, a smaller pool each is usually right: `DB_MAX_CONNS=10` for
twenty pods still leaves each one ten connections for requests. Whether a pool
is too small shows in `tasksense_pg_pool_acquires_waited_total` and
`tasksense_pg_pool_acquire_wait_seconds_total` ([09-MONITORING](09-MONITORING.md)).

---

## Sizing PostgreSQL memory

PostgreSQL answers from memory what it finds in `shared_buffers` or in the
operating system's file cache, and reads the rest from disk. Size its memory
for the **hot indexes** ([below](#which-indexes-are-hot)). In a load test at
2 million tasks with 2 GB of `shared_buffers` they came to 15 GB, and reading
data files from disk (`IO/DataFileRead`) was the top database wait in every
phase.

| Tasks | Database | Hot indexes | RAM (database host) | `shared_buffers` | `effective_cache_size` | `work_mem` | `maintenance_work_mem` | `max_connections` (API processes) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 50 000 *(extrapolated)* | 1 GB | 0.6 GB | 4 GB | `1GB` | `3GB` | `8MB` | `256MB` | `100` (1–2) |
| **200 000** *(measured)* | 4 GB | 2.4 GB | 8 GB | `2GB` | `6GB` | `16MB` | `512MB` | `100` (1–2) |
| 500 000 *(extrapolated)* | 8 GB | 4.5 GB | 16 GB | `4GB` | `11GB` | `16MB` | `1GB` | `100` (1–2) |
| 1 million *(extrapolated)* | 15 GB | 8 GB | 16 GB | `4GB` | `11GB` | `16MB` | `1GB` | `150` (up to 4) |
| **2 million** *(measured)* | 29 GB | 15 GB | 32 GB | `8GB` | `22GB` | `16MB` | `2GB` | `200` (up to 6) |

- **Tasks** counts every task in the database, open and closed, with a
  typical history: about 20 trail rows, 5 comments and 1.7 worklogs each.
- **Measured** on two copies of one test workspace with that mix: 200 000
  tasks, and the same grown to 2 million. The other rows are extrapolated
  from them: 50 000 at the 200 000 row's size per task; 500 000 and 1 million
  on the straight line between the measured rows, about 15 kB of database and
  7.4 kB of hot index for each further task.
- **RAM** keeps the hot indexes at about half of it or less, so they fit in
  `shared_buffers` plus the file cache with room left for the rows the reads
  need. 4 GB is the floor.
- **`max_connections`** covers the API processes in brackets, the sync worker,
  and about ten more for the migration, a backup and your DBAs. Each further
  worker brings its own pool ([the connection budget](#the-connection-budget)).
  Every connection costs memory, so do not set it far above the budget.
- **The bundled PostgreSQL** (Compose) takes the RAM column as
  `POSTGRES_MEMORY_LIMIT`, and `POSTGRES_SHARED_BUFFERS`,
  `POSTGRES_EFFECTIVE_CACHE_SIZE` and `POSTGRES_MAX_CONNECTIONS`. `work_mem`
  and `maintenance_work_mem` keep PostgreSQL's defaults there (4 MB and 64 MB).

### Which indexes are hot

The indexes every write adds to. A task write puts a new version of the task's
row into up to 29 indexes of `tasks`: the revision it stamps is indexed, so no
update can skip them. Every trail row goes into five indexes of `history`, and
each write records at least one. A comment goes into five indexes of
`task_comments`, two of them full-text; a new or retitled task into
`task_search`; a worklog into `worklogs`. Most of these entries land on a page
anywhere in the index, not at its end, so the whole index is in play. A page
that is not in memory is a disk read inside the write — and a workspace's
writes commit one at a time, so the next write waits for that read too.

Check yours in `psql`, connected to the TaskSense database:

```sql
SELECT coalesce(relname, 'total')                AS "table",
       pg_size_pretty(sum(pg_indexes_size(oid)))  AS hot_indexes,
       pg_size_pretty(sum(pg_relation_size(oid))) AS rows
  FROM pg_class
 WHERE relnamespace = 'public'::regnamespace
   AND relname IN ('tasks', 'history', 'task_comments', 'task_search', 'worklogs')
 GROUP BY ROLLUP (relname)
 ORDER BY sum(pg_indexes_size(oid)) DESC;
```

At 2 million tasks:

```
     table     | hot_indexes |  rows
---------------+-------------+---------
 total         | 15 GB       | 11 GB
 history       | 8385 MB     | 4755 MB
 task_comments | 3304 MB     | 2638 MB
 tasks         | 1961 MB     | 2759 MB
 task_search   | 1573 MB     | 990 MB
 worklogs      | 299 MB      | 293 MB
```

A `total` above about half the RAM: add memory before anything else. The
indexes grow with use, not only with the data: one filled by daily writes is
less tightly packed than one built in a single pass, as after a restore. The
200 000-task database, grown by inserts and test writes, holds 12.6 kB of hot
index per task; the 2 million one, built in one pass, 7.9 kB. Measure again as
the data grows.

### Rules of thumb

- **`shared_buffers`: about 25 % of RAM.** PostgreSQL's own cache. The file
  cache holds much of the rest, so far more than a quarter mostly keeps the
  same pages twice. A change needs a restart.
- **`effective_cache_size`: about 70–75 % of RAM.** It reserves nothing; it
  tells the planner how much of the data is likely in memory. Set too low, the
  planner turns away from the index reads TaskSense's queries are built on.
- **`work_mem` 16 MB, `maintenance_work_mem` about 1/16 of RAM.** `work_mem`
  is per sort or hash step of a statement, not per connection; the 2 million
  test ran at 16 MB. Raise it only if `temp_files` in `pg_stat_database`
  keeps growing. `maintenance_work_mem` serves index builds during upgrades and
  vacuum; each autovacuum worker may use as much.
- **`random_page_cost = 1.1` on SSD.** The default, 4.0, prices a random page
  read at four sequential ones, as on a spinning disk. On SSD the two cost
  about the same, and at 4.0 the planner reads whole large tables where an
  index would find the rows in a few pages. The bundled PostgreSQL sets 1.1.
- **`huge_pages` on Linux**, from about 8 GB of `shared_buffers`. Every
  connection maps `shared_buffers`; in 4 kB pages that costs up to 16 MB of
  page tables per connection at 8 GB, about 3 GB for 200 connections. Reserve
  huge pages (`vm.nr_hugepages`; with the server stopped,
  `postgres -D <data directory> -C shared_memory_size_in_huge_pages` prints
  how many) and set `huge_pages = on`. The default, `try`, falls back to
  normal pages without a word.
- **JIT off.** TaskSense turns it off on every connection it opens
  (`jit = off`, set as the connection starts). Its statements are short and
  planned on every run; at 2 million tasks JIT spent 3 s compiling a 2 ms
  statement that runs every minute. Nothing to set on the server; behind
  PgBouncer, set it on the role ([above](#connection-pooling-and-pgbouncer)).
- **Autovacuum on, with PostgreSQL's defaults.** TaskSense's migrations set no
  autovacuum options on any table.

---

## Moving from the bundled database to yours

```bash
./scripts/backup.sh --output /mnt/backup/tasksense      # on the bundled database
# create the database and account (steps 1–3), then edit compose/.env as in step 4
./scripts/preflight.sh
./scripts/restore.sh /mnt/backup/tasksense/tasksense-<timestamp>.tar.gz
```

`restore.sh` stops the application, restores the dump into the database
`DATABASE_URL` now points at (`pg_restore` in a throwaway `postgres` tools
container, with the account from step 1, the password never on a command
line), restores the files, and starts again — the migration step runs first.
The old `tasksense-postgres-data` volume is left on disk; remove it
deliberately once you are satisfied: `docker volume rm tasksense-postgres-data`.

## Switching back to the bundled database

```dotenv
COMPOSE_PROFILES=bundled-postgres,jira-sync
DATABASE_URL=
POSTGRES_PASSWORD=<the password the bundled volume was created with>
```

Then `docker compose -f compose/docker-compose.yml up -d`. If the old volume
still exists, the bundled PostgreSQL starts with **that** data, not a copy of
your external one — restore a backup to bring the data across.

---

## Failover

- Writes need the primary. While a failover runs, requests that need the
  database fail quickly instead of hanging, and the pool opens new
  connections to whatever `DATABASE_URL` leads to once it answers again.
- The liveness probe (`/api/v1/health/live`) never touches the database, so a
  failover never restarts TaskSense; the readiness probe
  (`/api/v1/health/ready`) takes it out of rotation until the database is
  back.
- Point `DATABASE_URL` at an address that follows the primary (step 2), and
  keep the pooler, if any, in session mode.
- `tasksense_postgres_up` and the pool metrics show what the application saw
  ([09-MONITORING](09-MONITORING.md)).

---

## Things that go wrong

| Symptom | Cause | Fix |
| --- | --- | --- |
| `database: unreachable after … attempts: … connection refused` / `i/o timeout` | Firewall, DNS, or the server listens on `127.0.0.1` only | `preflight.sh` tests TCP to the host; check `listen_addresses` and the firewall |
| `no pg_hba.conf entry for host "…", user "tasksense", database "tasksense"` | The server does not admit this client, or not without TLS | A `hostssl` line for the TaskSense hosts (step 1); `sslmode=verify-full` in the URL |
| `password authentication failed for user "tasksense"` | Wrong password, or unencoded URL characters | Percent-encode the password, or use a hex one |
| `x509: certificate signed by unknown authority` | Your CA is not trusted | CA bundle in `certs/`, `sslrootcert=/certs/<file>.pem` |
| `x509: certificate is valid for …, not …` | The URL uses a name or IP that is not in the server certificate | Use a name in the certificate's SAN |
| `extension "citext" is not available` | Contrib modules not installed on the server | Install them (`postgresql-contrib`) |
| `permission denied to create extension "…"` | The account may not create extensions | A DBA creates the three (step 1) |
| `permission denied for schema public` | The account does not own the database | `ALTER DATABASE tasksense OWNER TO tasksense` |
| `sorry, too many clients already` / `remaining connection slots are reserved` | Over `max_connections` | [The budget](#the-connection-budget): lower `DB_MAX_CONNS` or raise `max_connections` |
| `unsupported startup parameter: statement_timeout` (or `jit`) | PgBouncer in front | `ignore_startup_parameters` and the role settings above |
| `prepared statement "stmtcache_…" already exists`, live updates stop, jobs run twice | PgBouncer in `transaction` mode | `pool_mode = session` |
| `GET /api/v1/health` answers 503, `tasksense-migrate version` says `dirty=true` | A migration failed half-way | [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md) |
| The application log names the wrong host | `bundled-postgres` still in `COMPOSE_PROFILES` | `preflight.sh` flags the conflict |

More in [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md).

---

## What you take on

With your own database, these become your DBAs' responsibility:

- **Backups.** `scripts/backup.sh` still dumps it (with `pg_dump` in a
  throwaway container, password never on a command line) together with the
  files and configuration, and `upgrade.sh` still takes one before every
  upgrade. Your DBAs' own tooling — continuous WAL archiving with base
  backups — is better for a narrow RPO
  ([07-BACKUP-DR › Point-in-time recovery](07-BACKUP-DR.md#point-in-time-recovery)).
  Either way the attachments on the data volume must be backed up too.
- **Availability.** TaskSense serves nothing while PostgreSQL is unreachable.
- **Encryption at rest.** Business content is not encrypted by the
  application ([06-SECURITY](06-SECURITY.md#data-at-rest-and-in-transit)); use
  encrypted storage under PostgreSQL.
- **Maintenance.** Autovacuum on (the default), minor updates within 17, and
  major upgrades only when a TaskSense release says so.

---

## MongoDB — the previous version's import source

TaskSense 1.1.0 and later do not use MongoDB. It appears only while you upgrade
from the previous version (Node.js + MongoDB): the importer,
`tasksense-mongo-import`, **reads** the previous version's database once
(or twice, with a rehearsal) and **never writes to it**
([08-UPGRADE › The import](08-UPGRADE.md#the-import)).

| The previous version's MongoDB | How the import reaches it |
| --- | --- |
| Bundled (the previous version's profile `bundled-mongo`) | Compose: the `v1-mongo` profile starts it again on the same `tasksense-mongo-data` volume, read only for the import, and stops it afterwards. No network, nothing to configure: `MONGO_USER` / `MONGO_PASSWORD` stay from the previous version's `.env`. |
| Yours | `MONGODB_URI` and `MONGODB_DB` from the previous version's configuration (Compose), or `upgrade.mongodbUri` and `upgrade.mongodbDatabase` (Helm — the previous version's `existingSecret` with `MONGODB_URI` already provides it). TCP from the TaskSense host or pods to every member of the replica set. |

The previous version's application account works. A dedicated account with
only `read` on its database is enough for the import and for the `mongodump` the upgrade
takes:

```javascript
use admin
db.createUser({ user: "tasksense-ro", pwd: passwordPrompt(), roles: [ { role: "read", db: "tasksense" } ] })
```

The URI rules are the previous version's: `authSource`, a percent-encoded password,
`tls=true&tlsCAFile=/certs/<ca>.pem`, every replica-set member listed.

Keep the previous version's MongoDB, untouched, until you have decided not to
go back to it — it is the rollback
([08-UPGRADE › Rolling back to the previous version](08-UPGRADE.md#rolling-back-to-the-previous-version)).
Then retire it under your own data-retention policy. On Compose its data is
the `tasksense-mongo-data` volume; nothing in TaskSense 1.1.0 removes it.

---

## Redis

The Redis settings (`bundled-redis`, `redis.*`, `REDIS_*`) are kept exactly as
in the previous version, but **TaskSense does not use Redis** — they are kept
for a possible later use after load tests. TaskSense only checks that a
`REDIS_URL`, if set, is a
`redis://` or `rediss://` URL. Several API processes never need Redis: live
updates fan out through PostgreSQL `LISTEN`/`NOTIFY`, rate-limit counters,
sign-in tickets, lockouts and sessions are PostgreSQL rows, and periodic jobs
take a PostgreSQL advisory lock ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).

Coming from an installation of the previous version with Redis:

- the settings may stay where they are, or go; nothing in TaskSense connects to
  Redis, and `/api/v1/health` reports no `redis` field;
- a `bundled-redis` left in `COMPOSE_PROFILES` still starts its container,
  which nothing uses — remove the profile to save the memory;
- your own Redis can be returned to whoever runs it, as far as TaskSense is
  concerned.

The variables and their meaning in the previous version:
[17-ENVIRONMENT › Redis](17-ENVIRONMENT.md#redis--kept-not-used).
