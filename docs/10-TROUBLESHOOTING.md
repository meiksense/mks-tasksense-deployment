# Troubleshooting

Common problems, each as **symptom → cause → fix**. Applies to **TaskSense
1.1.0** and later.

Start with these four — they answer most questions:

```bash
./scripts/preflight.sh                                          # .env and host, known mistakes
docker compose -f compose/docker-compose.yml ps -a              # running / exited / unhealthy (-a shows the migrator)
docker compose -f compose/docker-compose.yml logs --tail 50 app # also: migrate | postgres | sync | worker
curl -s http://127.0.0.1:3000/api/v1/health
```

The application prints why it will not start on the **first** lines of its
log, and a configuration problem is reported in full — every invalid setting at
once, each with what is wrong.

There is **no shell in the image** (it is distroless): `docker compose exec app
sh` fails with `executable file not found`. Run the tools by name instead —
`docker compose -f compose/docker-compose.yml exec app tasksense-migrate
version`. `psql` is in the bundled PostgreSQL's container:
`docker compose -f compose/docker-compose.yml exec postgres psql -U tasksense tasksense`.

On Kubernetes the equivalents are `kubectl -n tasksense get pods`,
`kubectl -n tasksense logs job/tasksense-migrate`,
`kubectl -n tasksense logs deploy/tasksense` and `helm test tasksense -n tasksense --logs`
— chart-specific problems are in [02-INSTALL-KUBERNETES](02-INSTALL-KUBERNETES.md)
and [03-INSTALL-OPENSHIFT](03-INSTALL-OPENSHIFT.md).

---

## Installing

### `docker login` / pull fails with `denied`, `unauthorized` or `manifest unknown`

**Cause:** the robot account's username or token is wrong, the token has
expired or was pasted with a newline, or the shell expanded the `$` in an
unquoted username; or
`TASKSENSE_VERSION` names a version that does not exist; or `TASKSENSE_IMAGE`
names the wrong repository.

**Fix:**

```bash
echo '<TOKEN>' | docker login registry.meiksense.com -u 'robot$example-corp' --password-stdin   # your robot account, single-quoted
```

`manifest unknown` → check `TASKSENSE_VERSION` against the releases page, and
that `TASKSENSE_IMAGE` is `registry.meiksense.com/tasksense/mks-tasksense` (or your mirror of
it). Everything else: [13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md).

### Compose says `Additional property required is not allowed` or ignores the profiles

**Cause:** Docker Compose older than v2.20. The stack uses profiles and
optional dependencies (`depends_on.required`).

**Fix:** install a current Compose plugin; `docker compose version` must print
`v2.20.0` or newer. `preflight.sh` checks it.

### `preflight.sh`: `COMPOSE_PROFILES` and `DATABASE_URL` disagree

**Cause:** `DATABASE_URL` is set but `bundled-postgres` is still listed (two
databases, and the application would use yours while a second one runs empty),
or `bundled-postgres` was removed without setting a `DATABASE_URL` (no
database at all).

**Fix:** both halves or neither — `bundled-postgres` with an empty
`DATABASE_URL`, or your `DATABASE_URL` without `bundled-postgres`
([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md)).

### `preflight.sh`: `POSTGRES_PASSWORD` is missing or not URL-safe

**Cause:** with `bundled-postgres` the stack builds the connection URL from
`POSTGRES_PASSWORD`, so it is required and must not contain characters a URL
would have to encode.

**Fix:** `openssl rand -hex 24`. On an existing installation it must stay the
value the volume was created with —
[below](#password-authentication-failed-for-user-tasksense).

### `preflight.sh`: `import-worker` requires `WORKER_ROLE=api`

**Cause:** with the import worker running and the API still on
`WORKER_ROLE=all`, both processes would take imports.

**Fix:** `WORKER_ROLE=api` in `.env`.

### `preflight.sh`: a CA file does not exist

**Cause:** `sslrootcert=/certs/…` in `DATABASE_URL` names a file that is not in
`compose/certs/` — usually a host path where the container path belongs.

**Fix:** copy the PEM into `compose/certs/` and use `/certs/<name>.pem` in
`.env`. The path is the one **inside** the container. Every PEM there is also
trusted for SMTP, OIDC, object storage and the model gateway
(`SSL_CERT_DIR=/certs`).

### `preflight.sh`: `AGENT_EXECUTOR` must be `off`

**Cause:** an `.env` written by hand with `on`, `auto` or `unsafe-host`. No
sandbox ships, so tool-using execution is not available.

**Fix:** `AGENT_EXECUTOR=off`.

### `preflight.sh` refuses the `replicas` profile

**Cause**, one of:

- Docker Compose older than 2.24.4, or podman-compose — the override file uses
  Compose's `!reset` tag, which they do not understand;
- `APP_REPLICAS` outside 1–20, or above 1 without the `replicas` profile;
- `TRUST_PROXY` below 2: behind the host proxy and `tasksense-lb`, one hop would
  make every user look like the load balancer.

Several API processes need no Redis; the `bundled-redis` profile and the
`REDIS_*` settings are optional and currently unused.

**Fix:** the line names which.
[15-SCALING-AND-HA](15-SCALING-AND-HA.md).

---

## It will not start

### `tasksense-migrate` exited with 1, and the application never started

**Symptom:** `ps -a` shows `tasksense-migrate  Exited (1)`; `tasksense-app` is
`Created` but not running.

**Cause:** the application starts only after the migration succeeds — by
design, so it never serves a half-migrated database. The migration failed.

**Fix:**

```bash
docker compose -f compose/docker-compose.yml logs migrate
```

Usually the database connection or the account's rights ([The
database](#the-database), below). After fixing it,
`docker compose -f compose/docker-compose.yml up -d` runs the migration again —
it applies only what is still missing. If the log ends with
`Dirty database version …`, a migration failed half-way: [The migration failed
half-way](#the-migration-failed-half-way-dirty).

### `invalid configuration`

Exactly what it says, and it lists everything:

```
tasksense-worker: invalid configuration:
  - DATABASE_URL is required
  - STORAGE_SECRET must be at least 32 characters in production and on-premise
```

**Fix:** one edit to `.env`, one `up -d`. Every variable: [17-ENVIRONMENT](17-ENVIRONMENT.md).

### Exits immediately with no useful message

**Cause:** almost always a mangled `.env` — an unquoted value containing `#`, a
stray newline in a pasted secret, or a key listed twice (`preflight.sh` reports
duplicates).

**Fix:**

```bash
grep -nE '^[A-Z_]+=' compose/.env | grep -E '#|\s$'
```

### The container restarts under load, or is killed for memory

**Cause:** the container's memory limit is too small for the workload, or
`GOMEMLIMIT` — set from `APP_HEAP_MB`, `WORKER_HEAP_MB`, `SYNC_HEAP_MB`, or
`heapMb` on Helm — is at or above the limit, so the kernel kills the process
before the Go runtime starts to hold back.

```bash
docker inspect tasksense-app --format '{{.State.OOMKilled}} {{.RestartCount}}'
```

**Fix:** raise the limit and the heap setting together, keeping the heap at
about 75–80 % of the limit — [11-SIZING](11-SIZING.md).

### Port already in use

```bash
ss -ltnp | grep 3000
```

Change `HTTP_PORT`, or stop what is holding the port — often a container of
another stack (next entry). After removing the `replicas` profile by hand, it
is often `tasksense-lb` still running:
`./scripts/install.sh` stops it, or `docker stop tasksense-lb`.

### `The container name "/tasksense-app" is already in use`

```
Error response from daemon: Conflict. The container name "/tasksense-app" is already in use by container "…".
You have to remove (or rename) that container to be able to reuse that name.
```

**Cause:** a container with that name exists outside this Compose project: a
stack started from another directory — running, or stopped but not removed —
or a container left from a manual `docker run`.

**Fix:** see what holds the names, then remove the containers from the
directory that created them:

```bash
docker ps -a --filter name=tasksense --format '{{.Names}}\t{{.Status}}\t{{.Label "com.docker.compose.project.working_dir"}}'
cd <that directory> && docker compose -f compose/docker-compose.yml down     # NO -v
```

A single stopped container can also go with `docker rm <name>`.

### `permission denied` on `/app/data/…`

**Symptom:** uploads fail with a 500; the log names a file or directory under
`/app/data` (`open /app/data/uploads/…: permission denied`, `mkdir
/app/data/tmp: permission denied`).

**Cause:** the process runs as uid **1001**, group **0**, and every file on the
data volume must be readable and writable by that user or that group. The
error comes from files TaskSense did not write: a volume created or restored
by hand as root, files copied in from the host, or a storage class that
mounts the PVC owned by root.

**Fix — Compose:** a one-off from a throwaway container, with the application
stopped. The `postgres` image is already on the host and carries `chown`:

```bash
docker compose -f compose/docker-compose.yml stop app worker sync
docker run --rm --user 0 --entrypoint sh -v tasksense-app-data:/data postgres:17-alpine \
  -c 'chown -R 1001:0 /data && chmod -R g+rwX /data'
docker compose -f compose/docker-compose.yml up -d
```

**Fix — Kubernetes:** the pod's `fsGroup` makes the kubelet give the volume to
that group on mount, for storage that supports it. On OpenShift the uid is
arbitrary and the group is always 0, so the files must be group 0 and
group-writable (`chgrp -R 0` and `chmod -R g+rwX`, from a one-off pod your
platform team allows to run as root).

---

## The database

### `database: unreachable after … attempts`

**Cause:** the process waits up to `DB_CONNECT_TIMEOUT` (30 s) for PostgreSQL,
logging `database not reachable yet, retrying` once a second, then exits rather
than serve nothing. The error after the colon names the reason:
`connection refused`, `i/o timeout` or `no such host` is the network or DNS;
the entries below cover the rest.

**Fix — bundled:** PostgreSQL is still starting, or did not start:

```bash
docker compose -f compose/docker-compose.yml ps postgres
docker compose -f compose/docker-compose.yml logs postgres | tail -20
```

**Fix — your own:** `preflight.sh` tests TCP to the host and port in
`DATABASE_URL`. No `localhost` in it — inside a container that is the
container itself; use the server's DNS name, and make sure PostgreSQL listens
on that interface (`listen_addresses`).
[16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md).

### `password authentication failed for user "tasksense"`

```
FATAL: password authentication failed for user "tasksense" (SQLSTATE 28P01)
```

**Cause — bundled:** the bundled PostgreSQL sets its user's password **once**,
when it first creates its data volume; every later start ignores
`POSTGRES_PASSWORD`. A volume left by an earlier install keeps the password it
was made with. It comes up after an install that did not finish: the second
attempt generates a new password and meets the first attempt's database.

```bash
docker volume ls | grep tasksense-postgres-data     # is one there?
```

**Fix — the volume holds nothing you need:**

```bash
docker compose -f compose/docker-compose.yml down
docker volume rm tasksense-postgres-data
./scripts/install.sh
```

Remove only that volume: `tasksense-app-data` holds the attachments.

**Fix — it holds data you need:** put the original password back in `.env` —
it is in the `.env` of the install that created the volume, inside any
`backup.sh` archive (`tar xzf <archive> -O ./env`), or in your vault. It cannot
be read back from the database.

**Cause — your own:** a wrong password, or a password with characters a URL
treats specially. In `DATABASE_URL` the password must be percent-encoded if it
contains `@ : / ? # [ ] %` — `p@ss/w0rd` is written `p%40ss%2Fw0rd`. Unencoded,
the URL is either refused at startup (`DATABASE_URL must be a postgres:// URL`)
or read with the wrong user or host. A hex password (`openssl rand -hex 24`)
needs no encoding.

### `no pg_hba.conf entry for host …`

```
FATAL: no pg_hba.conf entry for host "10.0.0.12", user "tasksense", database "tasksense", no encryption (SQLSTATE 28000)
```

**Cause:** the server's `pg_hba.conf` has no rule letting this client address
in as this user to this database — or only one for TLS connections while the
URL does not ask for TLS (`no encryption`).

**Fix:** your DBA adds a `hostssl` line for the TaskSense hosts (on Kubernetes,
the nodes' or pods' egress range) and reloads PostgreSQL. With TLS, put
`sslmode=verify-full` in the URL.

### TLS: `certificate signed by unknown authority`, or `certificate is valid for …, not …`

**Cause:**

- `x509: certificate signed by unknown authority` — the server's certificate is
  issued by your CA and the connection does not trust it: `sslrootcert` is
  missing from `DATABASE_URL`, or names the wrong file.
- `x509: certificate is valid for pg-1.corp.internal, not pg.corp.internal` —
  `sslmode=verify-full` checks the host name in the URL against the
  certificate, and the URL uses a name (or an IP address) the certificate does
  not list.
- `server refused TLS connection` — the URL asks for TLS and the server does
  not offer it.

**Fix:** `sslmode=verify-full&sslrootcert=/certs/corp-ca.pem`, with the PEM in
`compose/certs/` (Helm: `certs.*`), and the host name exactly as it appears in
the certificate's SAN. Do not fall back to `sslmode=require` outside a lab: it
encrypts but does not check who answers.

### `permission denied to create extension`, or `extension … is not available`

```
ERROR: permission denied to create extension "pg_trgm" (SQLSTATE 42501)
ERROR: extension "citext" is not available
ERROR: permission denied for schema public (SQLSTATE 42501)
```

**Cause:** the first migration creates the extensions `citext`, `pg_trgm` and
`fuzzystrmatch`. All three ship with PostgreSQL's contrib package and are
trusted extensions, so an account with `CREATE` on the database may create
them — the database's owner can. *Not available* means the contrib package is
not installed on the server. *Permission denied for schema public* means the
account may not create tables there (the default since PostgreSQL 15 for
anyone but the database's owner).

**Fix:** make the TaskSense account the owner of its database, or have a DBA
run, in that database:

```sql
CREATE EXTENSION IF NOT EXISTS citext;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;
```

Then `up -d` again. [16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md#what-tasksense-needs-from-the-database).

### The migration failed half-way (dirty)

**Symptom:** `/api/v1/health` answers **503** in every process; the log says
`schema migration is dirty; resolve it with migrate force`; the migrate step
ends with `Dirty database version 31. Fix and force version.`

```bash
docker compose -f compose/docker-compose.yml run --rm --entrypoint tasksense-migrate migrate version
```

Expected in this state: `schema version 31 (dirty=true)`.

**Cause:** a migration stopped before it finished — the database restarted, the
disk filled, a statement ran into existing data it did not expect. The
bookkeeping table `schema_migrations` then records that version as **dirty**,
and nothing serves until an operator has looked: running on a half-applied
schema would be worse than not running.

**Fix:**

1. Read why it failed — the end of `docker compose … logs migrate` (Helm:
   `kubectl -n tasksense logs job/tasksense-migrate`) — and fix that cause.
2. Record the **last good version**. Each migration runs as one statement
   batch, so PostgreSQL normally rolled the failed one back as a whole and the
   last good version is the one before it — `30` above:

   ```bash
   docker compose -f compose/docker-compose.yml run --rm --entrypoint tasksense-migrate migrate force 30
   # Kubernetes, from a running API pod (it runs, but reports not ready):
   kubectl -n tasksense exec deploy/tasksense -- tasksense-migrate force 30
   ```

   Expected: `schema version 30 (dirty=false)`.
3. Run the migrations again: `docker compose -f compose/docker-compose.yml up -d`
   (or `helm upgrade` again, whose migration Job runs `tasksense-migrate up`).

`force` changes only the bookkeeping, never the schema. If the log shows that
part of the failed migration did take effect, or you are not sure, do not
guess: restore the backup taken before the upgrade
([08-UPGRADE › Rolling back](08-UPGRADE.md#rolling-back)), or send the migrate
log to support.

### The pre-build of the new indexes stopped

**Symptom:** `upgrade.sh` stops at "the pre-build of 1.y.z's indexes failed"
with the installed version still serving, or the Helm upgrade fails in the
migration Job's `prebuild` container
(`kubectl -n tasksense logs job/tasksense-migrate -c prebuild`).

**Cause:** usually the database's disk — an index needs its own size free,
and its write-ahead log about as much again while it builds — or the Job's
`activeDeadlineSeconds` on a large database. A build that stops half-way
leaves its index marked **INVALID**: PostgreSQL keeps maintaining it but no
query uses it.

**Fix:** free the space (or raise the deadline) and run the upgrade again.
Nothing has to be cleaned up by hand: the next pre-build drops an INVALID
index it declares and builds it again, keeps the ones it finished, and
`tasksense-migrate up` drops such a leftover before its migration builds the
index itself. To look:

```bash
docker compose -f compose/docker-compose.yml exec postgres \
  psql -U tasksense -d tasksense -c "SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid"
```

Expected after a successful upgrade: no rows.

### `sorry, too many clients already`

```
FATAL: sorry, too many clients already (SQLSTATE 53300)
FATAL: remaining connection slots are reserved for roles with the SUPERUSER attribute (SQLSTATE 53300)
```

**Cause:** the TaskSense processes together want more connections than the
server's `max_connections`. Every process — each API replica and each worker —
holds its own pool of up to `DB_MAX_CONNS` (20) plus connections of its own —
up to 7 in an API process, up to 2 in a worker — so adding replicas adds
connections.

**Fix:** keep API processes × (`DB_MAX_CONNS` + 7), plus workers ×
(`DB_MAX_CONNS` + 2), under `max_connections`, minus what your DBAs reserve.
Lower `DB_MAX_CONNS`, or raise `max_connections`
(bundled: `POSTGRES_MAX_CONNECTIONS`, default 200).
[16-EXTERNAL-DATABASES › The connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget).

### Behind PgBouncer: live updates stop, prepared statements fail, scheduled jobs misbehave

**Symptom**, any of:

- the interface stops updating until a refresh, for everyone, now and then;
- `prepared statement "stmtcache_…" already exists` or `does not exist` in the
  log;
- a scheduled job (digests, purges, the nightly archive) runs twice, or not at
  all;
- a slow statement is not cut off at `DB_STATEMENT_TIMEOUT`.

**Cause:** PgBouncer in `transaction` or `statement` pooling mode. TaskSense
needs **session-mode** connections: processes keep connections listening for
notifications (live updates, the background queue), the scheduler holds a
session advisory lock so a job runs once across all processes, the pool sets
session parameters (`statement_timeout`, `timezone` …) when it connects, and
statements are prepared and cached per connection. Transaction pooling hands
the server connection to another client after every transaction, and all four
break.

**Fix:** `pool_mode = session` for the TaskSense database in PgBouncer (it can
be set per database), or connect TaskSense to PostgreSQL directly. Transaction
and statement pooling are not supported.
[16-EXTERNAL-DATABASES › Connection pooling](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer).

---

## It starts, but nobody can reach it

### The reverse proxy returns 502

**Cause:** the container is published on `127.0.0.1` (the default); a proxy on
another host cannot reach it.

**Fix:** check from the TaskSense host first:

```bash
curl -fsS http://127.0.0.1:3000/api/v1/health
```

If that works and the proxy does not, set `BIND_ADDRESS` to the interface the
proxy reaches and allow only the proxy in the firewall — or fix the proxy.

With the `replicas` profile the port belongs to `tasksense-lb`, which answers
502 or 503 itself while no replica is ready — `curl` above then shows the
cause, or `docker compose … ps` shows replicas still starting.

### The interface loads, but nothing updates until you refresh

**Cause:** the live-update streams (server-sent events) are being buffered, cut
by a short read timeout, or stripped of their query string — or, behind
PgBouncer, the [pooling mode](#behind-pgbouncer-live-updates-stop-prepared-statements-fail-scheduled-jobs-misbehave).

**Fix:** on the proxy, for `/api/v1/sync/stream` and
`/api/v1/agents/events/stream`: buffering off, read timeout 24 h, and the query
string passed through unchanged — it carries the `?ticket=` the stream
authenticates with. `examples/nginx.conf` does all three. A `401` on those
paths in the proxy log means the ticket did not arrive.

### Uploads fail at a certain size

**Cause:** two limits apply, and both must allow it: the application's (the
attachment and video caps in Admin → Storage, which start at
`STORAGE_MAX_FILE_MB` and `STORAGE_MAX_VIDEO_FILE_MB` and can never exceed
`STORAGE_UPLOAD_CEILING_MB`) and the proxy's body limit. An HTML `413` page
comes from the proxy; a JSON one comes from TaskSense. Ordinary JSON requests
have their own ceiling, `HTTP_BODY_LIMIT_BYTES` (10 MiB):
`The request body is too large`.

**Fix:** raise the one that answered. The upload routes and their limit are in
`examples/nginx.conf`.

### An upload climbs to 100 %, then starts again — or fails with 408

**Cause:** a timeout or an idle-connection race between the proxy and the
application drops the connection with no response, and the browser silently
re-sends the whole body. Or the proxy buffers the body to its own disk, and
that disk is full.

**Fix:** on the upload routes — `proxy_request_buffering off`, long read and
send timeouts, upstream keep-alive shorter than the application's 120 s
(`examples/nginx.conf`). Check the proxy host's free disk.

---

## Jira and Confluence sync

The Jira two-way sync and the Jira and Confluence migrations over the API come
in a later release; the sync worker (`WORKER_ROLE=sync`) is in place and runs
them as they arrive — the release notes of your version say what is there. The
Jira site-backup (`entities.xml`) import is not yet available in 1.1.0; it
follows in a later release.

### `preflight.sh`: the `jira-sync` profile and `JIRA_SYNC_RUNNER` disagree

**Cause:** the two settings say where the sync runs, and they must agree —
the profile with `JIRA_SYNC_RUNNER=external`, no profile with `inline`.

**Fix:** to keep the worker, put `jira-sync` back in `COMPOSE_PROFILES`.
Otherwise set `JIRA_SYNC_RUNNER=inline`.

### The sync worker is not ready

```bash
docker compose -f compose/docker-compose.yml ps sync
docker compose -f compose/docker-compose.yml logs sync | tail -30
# Kubernetes
kubectl -n tasksense get pods -l app.kubernetes.io/component=sync
kubectl -n tasksense describe pod -l app.kubernetes.io/component=sync | tail -20
```

**Cause:** its `/ready` on port 3100 answers only while PostgreSQL does. On
Kubernetes a **Pending** pod usually means the namespace quota has no room
for it, or — on `ReadWriteOnce` storage — the API's node has none.

Nothing is lost while it is down: its work waits in PostgreSQL and is taken up
when it is back.

### A run stops: `TaskSense may not reach https://<site> …`

**Cause:** the Jira site is on a private address, and the egress guard refuses
private addresses that are not allowed explicitly — or DNS, a firewall or the
NetworkPolicy blocks it.

**Fix:** add the host to `EGRESS_ALLOWLIST` (Helm: `config.egressAllowlist`),
and open the path from the sync worker, not just the API: O15 in
[18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md).

---

## Sign-in

### Directory sign-in says "The directory is not reachable"

**Cause:** the service account's credentials, or the host/port — the directory's
**Test connection** in Admin → Authentication names the actual reason. A
changed `STORAGE_SECRET` does it too: the bind password then does not open.

**Fix:** test the same bind from the host before changing anything:

```bash
ldapsearch -H ldaps://dc01.corp.internal:636 -D "CN=svc-tasksense,OU=Service Accounts,DC=corp,DC=internal" -W \
  -b "DC=corp,DC=internal" "(sAMAccountName=<user>)" mail memberOf
```

More in [05-IDENTITY](05-IDENTITY.md).

### "Invalid username or password" for a user who exists

**Cause:** the search filter does not match them. TaskSense deliberately gives
the same answer for "no such user" and "wrong password".

**Fix:** run the directory's **Test connection** with that username; it shows
the filter result and the resolved role.

### "Too many failed sign-in attempts — wait 15 minutes and try again"

**Cause:** ten failed attempts for that identifier within 15 minutes.

**Fix:** wait for the window to pass. The counters are kept in PostgreSQL,
shared by every API process, so a restart does not clear them. Repeated
occurrences for one account are worth a look in the proxy log — that is what
the lock is for.

### Many people get 429 at sign-in at the same time

**Cause:** `TRUST_PROXY` is lower than the number of proxies in front of the
application, so every client looks like the nearest proxy and they all share
one rate-limit bucket. Typical after adding the `replicas` profile, or a load
balancer in front of the reverse proxy.

**Fix:** set `TRUST_PROXY` to the number of proxies that append to
`X-Forwarded-For` (Helm: `config.trustProxy`) —
[15-SCALING-AND-HA › TRUST_PROXY](15-SCALING-AND-HA.md#trust_proxy-how-many-proxies-to-believe).

### SSO returns "redirect_uri mismatch"

**Cause:** `OIDC_REDIRECT_URI` does not match the registration at the IdP
**exactly**, including scheme and path. The most common SSO failure.

**Fix:** register `<APP_URL>/api/v1/auth/oidc/callback` verbatim.

### SSO fails with `certificate signed by unknown authority`

**Cause:** the IdP's certificate is issued by your CA, and the application's
server-to-server calls (discovery, token exchange) do not trust it.

**Fix:** put the CA's PEM in `compose/certs/` (Helm: `certs.*`) and restart.
Everything there is mounted at `/certs` and trusted in addition to the system
roots (`SSL_CERT_DIR=/certs`). The same fixes SMTP and object storage with
internal certificates.

### Everyone signs in as a plain member

**Cause:** the group → role mapping does not match what the directory returns.

**Fix:** copy the group DNs from `ldapsearch` output — the full DN, not the
`CN` — and re-run Test connection with a real username.

### Users are signed out every day

**Cause:** `SESSION_TTL_HOURS=12` (or the workspace policy in Admin → Security)
— working as configured.

**Fix:** none needed; it is the recommended value. Change the policy if yours
differs.

### Locked out entirely

**Cause:** the directory is down and no local administrator password exists, or
every administrator was demoted.

**Fix:** sign in with the break-glass local account. Failing that, add your
address to `OWNER_EMAILS` and restart — those accounts are always
administrators — then remove it again:

```bash
echo 'OWNER_EMAILS=you@corp.internal' >> compose/.env
docker compose -f compose/docker-compose.yml up -d
```

---

## Licence: somebody cannot be added, or the plan says Free

```bash
curl -s -H "Authorization: Bearer <token>" http://127.0.0.1:3000/api/v1/billing/status | jq .licence
```

| `state` | Cause | Fix |
| --- | --- | --- |
| `absent` | No licence installed in Admin → Licence (and no `LICENSE_KEY`) | Free-tier limits are correct behaviour — [14-LICENSING](14-LICENSING.md) |
| `invalid` | The key was copied short or altered | It must start with `tsl_` and include everything after it. Admin → Licence → **Check** shows the problem before anything is applied |
| `expired` | The date inside the key has passed | Renew at info@meiksense.com. Your data is untouched |
| `valid` | The licence is fine | The limit hit is the one in the key — check `over` on `/api/v1/team/seats` |

**On-premise, exceeding the seat count does not block sign-in.** If somebody
cannot get in, the cause is not seats. A licence applied in Admin → Licence is in
force on every server within 30 seconds; a change to `LICENSE_KEY` takes effect
on restart, and only while no licence has been installed from the Admin page.

---

## Health and performance

### `/api/v1/health` answers 503

**Cause:** one of two, and the log line `request failed` for that request
names which:

- PostgreSQL did not answer within 3 seconds — [The database](#the-database);
- a migration is dirty — [above](#the-migration-failed-half-way-dirty).

The liveness check (`/api/v1/health/live`) keeps answering either way, so
nothing is restarted for it.

### Everything is slow

```bash
docker stats --no-stream
docker compose -f compose/docker-compose.yml exec postgres psql -U tasksense tasksense \
  -c "SELECT application_name, state, wait_event_type, now() - query_start AS running, left(query, 80)
      FROM pg_stat_activity WHERE datname = 'tasksense' AND state <> 'idle' ORDER BY running DESC NULLS LAST;"
```

**Cause and fix:**

- The bundled PostgreSQL at its memory limit → raise `POSTGRES_MEMORY_LIMIT`
  and `POSTGRES_SHARED_BUFFERS` together (about a quarter of the limit for the
  buffers) — [11-SIZING](11-SIZING.md#postgresql).
- Long-running statements in the query above, or `tasksense_pg_pool_acquires_waited_total`
  climbing with latency → the database is the bottleneck: its CPU, memory or
  disk, or one expensive report. Your DBAs' view of the server
  ([09-MONITORING](09-MONITORING.md)) shows which.
- The API pinned at its CPU limit → raise `APP_CPU_LIMIT`, or run more API
  processes ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)) — no Redis needed.

### Disk filling up

```bash
docker system df -v | grep tasksense
```

Attachments (`tasksense-app-data`) and the database (`tasksense-postgres-data`)
dominate. Move attachments to object storage (Admin → Storage), lower the
upload caps, remove old images (`docker image prune`), check old backups are
pruned, or add disk.

---

## Upgrades and restores

### `upgrade.sh` refuses: the target is older than what is installed

**Cause:** going down is not an upgrade — migrations only go forward.

**Fix:** `./scripts/rollback.sh` ([08-UPGRADE](08-UPGRADE.md#rolling-back)).

### `restore.sh` refuses: the backup is from a newer version

**Cause:** older code against a newer schema misbehaves quietly.

**Fix:** install that version first (`upgrade.sh <version>`), then restore.

### Attachments will not download after a restore, or directory sign-in stopped

**Cause:** the restore ran with a different `STORAGE_SECRET` than the backup was
taken with (a `--no-config` backup restored onto a new host). The data is
there; the stored credentials cannot be opened.

**Fix:** put the original `STORAGE_SECRET` back and restart. Without it,
re-enter the credentials in Admin → Authentication, Storage and Email delivery.

### Something was deleted

Admin → Trash. Deleted tasks and projects are kept for 60 days and restore with
their comments and attachments.

---

## Getting help

```bash
./scripts/collect-diagnostics.sh
```

Bundles versions, container status, recent logs of the TaskSense containers, the
schema version (`tasksense-migrate version`) and your configuration with every
secret replaced by `<redacted>`. **Review it before sending** — logs contain
user names and task titles:

```bash
tar tzf tasksense-diagnostics-*.tar.gz
```

Send it to **info@meiksense.com** (or your support contact) with what you
expected and what happened instead. Never send `compose/.env`, a Secret or a
backup archive — they contain credentials.
