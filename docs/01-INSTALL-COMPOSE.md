# Installing on a VM with Docker Compose

A complete, copy-paste walkthrough. Follow the steps in order; each command is
followed by what it should print. A first install takes about 30 minutes, most
of it waiting for downloads and for your reverse proxy change.

**What you end up with:** on one Linux server, the TaskSense application (API
and web interface on one port), a one-shot `migrate` service that prepares the
database before the application starts, the Jira sync worker, and — unless you
bring your own — a PostgreSQL 17 container. Optionally, for a large
installation on one large host, several API processes behind a bundled load
balancer ([the `replicas` profile](#several-api-processes-the-replicas-profile)).

> **This guide installs TaskSense 1.1.0 or later.** Upgrading an existing
> installation of the previous version (Node.js + MongoDB) is not a fresh
> install: its data moves from MongoDB to PostgreSQL. Follow
> [08-UPGRADE › Upgrading from the previous version](08-UPGRADE.md#upgrading-from-the-previous-version)
> instead. For a new installation of the previous version, use its own
> repository, <https://github.com/meiksense/tasksense-deployment>.

> **Not in TaskSense 1.1.0:** the service desk, ITSM and ITAM (customer portal,
> SLAs, queues, request types, assets). They are designed separately and come
> in a later release; an installation that uses them stays on the previous
> version until then ([08-UPGRADE](08-UPGRADE.md#what-is-not-in-tasksense-110)).

There are two ways through it, and they produce the same installation:

- **The guided installer** — `./tasksense` asks the questions (including the
  bundled PostgreSQL or your own), tests your answers against your real
  directory, mail relay and database, writes `compose/.env` and runs
  `scripts/install.sh`. About fifteen minutes.
- **By hand** — the steps below. Read them if you are automating, if you want
  to know what the wizard writes, or if change control wants every command on
  paper. The wizard does exactly this.

Before the maintenance window, work through
[18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md) with your network,
directory and database teams. Almost every failed first install is a firewall
rule, a certificate or a database account that was not ready.

---

## 0. Before you start

**A 64-bit Linux server** (x86_64 or arm64) with:

- **Docker Engine 24+ and Docker Compose v2.20 or newer** — the stack uses
  Compose profiles and optional dependencies, which older Compose does not
  understand:
  ```bash
  docker --version
  docker compose version
  ```
  Expected: two version lines, the second `v2.20.0` or newer — **`v2.24.4` or
  newer** if you will run several API processes (the `replicas` profile).
  Podman 4+ works too, with `docker-compose` as its compose provider; the
  scripts detect it. podman-compose cannot run the `replicas` profile.
- **Resources** for your size — [11-SIZING](11-SIZING.md). The smallest
  supported host is 2 vCPU, 4 GB RAM and 40 GB of disk for Docker's data root.
- **A DNS name** for the installation and a **TLS certificate** for it from
  your CA, installed on your reverse proxy (nginx, HAProxy, F5…).
- A user in the `docker` group; root only for the reverse proxy.

**From us, before you begin:**

| What | Used for |
| --- | --- |
| **Registry robot account** | Username (`robot$<customer>`) and token for pulling the private images (step 2). Pull-only. |
| **Version number** | `TASKSENSE_VERSION` (step 4), at least `1.1.0`. |
| **Licence key** | A single `tsl_…` line, pasted into Admin → Licence after the first sign-in ([14-LICENSING](14-LICENSING.md)). Optional — without it the free-tier limits apply. |

No internet on the server? Use the offline bundle instead of steps 1–2 —
[13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md#no-route-out-air-gapped), then
continue at step 3.

---

## 1. Get the deployment files

```bash
git clone https://github.com/meiksense/mks-tasksense-deployment.git
cd mks-tasksense-deployment
git checkout v1.1.0          # the release you were told to install
```

This repository holds **only** deployment files — the Compose stack, the Helm
chart, scripts and these documents. There is no application source; the image
comes from our registry. Keep the clone: every upgrade starts with a
`git pull` here, because releases change these files too.

> No git on the server? Each release on
> <https://github.com/meiksense/mks-tasksense-deployment/releases> carries
> `mks-tasksense-deployment-<version>.tar.gz` — the same files, no images —
> with `SHA256SUMS`, `SHA256SUMS.sig` and `cosign.pub`.

Every command below runs from this directory.

---

## 2. Log in to the image registry (one time)

The image is private. Authenticate Docker with the robot account we gave you:
a username of the form `robot$<customer>` and a token. Keep the username in
**single quotes** — the `$` is part of it, and the shell would expand it
otherwise.

```bash
echo '<TOKEN>' | docker login registry.meiksense.com -u 'robot$example-corp' --password-stdin
```

Expected:

```
Login Succeeded
```

`denied` or `unauthorized` means the token is wrong, expired, or was pasted
with a stray newline — [13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md).
Docker stores the credential in `~/.docker/config.json`; nothing in this
repository writes it anywhere else.

---

## 3. Choose your database

**Bundled (default).** TaskSense runs PostgreSQL 17 (`postgres:17-alpine`) in
a container beside the application, `tasksense-postgres`, on an internal
network with no published port. Its data lives in the `tasksense-postgres-data`
volume. Nothing to decide — continue to step 4.

**Your own.** If your DBAs run PostgreSQL 17 (with their backups, monitoring
and failover), point TaskSense at it instead. It is two lines in `.env`:

```dotenv
COMPOSE_PROFILES=jira-sync             # drop "bundled-postgres", keep the sync worker
DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
```

Read [16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md) first — the database
and its account, the three extensions the migrations create, TLS with your CA,
the connection budget and how to verify the connection. One rule to know now:
TaskSense connects **directly, or through PgBouncer in `session` mode** —
transaction pooling is not supported
([16 › Connection pooling](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer)).
The settings go into the file you create in the next step. You never edit
`docker-compose.yml`.

---

## 4. Create your configuration

```bash
cp compose/.env.example compose/.env
chmod 600 compose/.env        # it will hold passwords and the storage key
${EDITOR:-vi} compose/.env
```

The file explains every setting where it appears. These have no default:

```dotenv
TASKSENSE_VERSION=1.1.0                          # pin it; never "latest"
APP_URL=https://tasksense.corp.internal          # what users type
CORS_ALLOWED_ORIGINS=https://tasksense.corp.internal
FIRST_ADMIN_EMAIL=tasksense-admin@corp.internal  # becomes the administrator
STORAGE_SECRET=                                  # openssl rand -base64 32
POSTGRES_PASSWORD=                               # openssl rand -hex 24 (bundled PostgreSQL only)
```

Generate the two secrets:

```bash
openssl rand -base64 32     # → STORAGE_SECRET
openssl rand -hex 24        # → POSTGRES_PASSWORD  (hex: it goes into a URL)
```

> **`STORAGE_SECRET` is not recoverable.** It encrypts every credential you
> later store in the application — LDAP bind passwords, SMTP, object storage,
> model providers, webhook secrets. Put a copy in your secrets vault next to
> the database backups. A restore without it gives you credentials nobody can
> decrypt.

> **`POSTGRES_PASSWORD` is applied once**, when the bundled database volume
> is first created. Changing it in `.env` later does not change it inside
> PostgreSQL — see [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md).

The template already carries the values we recommend for production — keep them
(the reasons are in [17-ENVIRONMENT](17-ENVIRONMENT.md)) and add your licence:

```dotenv
SESSION_TTL_HOURS=12            # one working day; without the line the application uses 30 days
API_DOCS_ENABLED=false          # the API reference at /api-docs; on while somebody builds an integration
AGENT_EXECUTOR=off              # the only supported value
AGENT_DISPATCHER=off            # until an AI pilot is approved
```

The licence is not part of this file: after the first sign-in, paste it into
**Admin → Licence** ([14-LICENSING](14-LICENSING.md)). An existing
`LICENSE_KEY=tsl_...` line keeps working until you do.

**Your CA.** If your PostgreSQL, the mail relay, the OIDC provider or the
model gateway use certificates issued by your own CA, put the CA bundle (root
and issuing CAs, PEM, concatenated) in `compose/certs/`. The folder is mounted
read-only at `/certs` in every container, and the stack sets
`SSL_CERT_DIR=/certs`: every PEM file there is trusted **in addition to** the
system roots, for every outbound TLS connection. Nothing to name in `.env`:

```bash
cp /etc/pki/ca-trust/source/anchors/corp-ca.pem compose/certs/corp-ca.pem
chmod 644 compose/certs/corp-ca.pem
```

Your own PostgreSQL names the same file in its URL, by the path **inside** the
container: `sslmode=verify-full&sslrootcert=/certs/corp-ca.pem`.

The directory (LDAP) CA does not go here — it is pasted as text per directory
in Admin → Authentication (step 9).

Sign-in methods are configured later: OIDC in this file
([05-IDENTITY](05-IDENTITY.md)), LDAP in the application. You can install with
local passwords first.

Every other setting has a safe default. Full reference:
[17-ENVIRONMENT](17-ENVIRONMENT.md).

---

## 5. Check the configuration and the host

```bash
./scripts/preflight.sh
```

It reads `.env` and the host and reports anything that would fail once
containers start: Docker and Compose versions, placeholders left in, duplicated
keys, the file's permissions, a short `STORAGE_SECRET`, `COMPOSE_PROFILES`
that do not match `DATABASE_URL`, a `POSTGRES_PASSWORD` that is not safe
inside a URL, your own PostgreSQL not answering on its host and port, an
`AGENT_EXECUTOR` other than `off`, free disk, a port already taken, and
whether Compose accepts the file. It needs no MongoDB and no Redis. It changes
nothing.

Expected ending:

```
✓ preflight passed.
```

Lines marked `✗` block the install — the summary then reads
`✗ <n> problem(s) must be fixed first.` and the script exits 1; fix them and
run it again. Lines marked `!` are warnings; the summary counts them
(`✓ preflight passed. 2 warning(s) — review them above.`). They do not stop
you, but read them.

---

## 6. Install

```bash
./scripts/install.sh
```

It runs the preflight again, pulls the images, starts PostgreSQL (if bundled),
runs the `migrate` service once, starts the application only after the
migration succeeded, and waits until the application answers its health check.

Expected ending (abridged):

```
==> Installed
  {"version":"1.1.0","commit":"…","builtAt":"…","service":"tasksense-api"}

  TaskSense is running.

  Address        https://tasksense.corp.internal
  Administrator  tasksense-admin@corp.internal
  Containers     tasksense-app tasksense-sync tasksense-postgres
```

If it stops at `did not become healthy`, it prints the log: a configuration
problem is reported in full on the first lines — the application validates
the whole environment at startup and lists every problem at once:

```
invalid configuration:
  - DATABASE_URL is required
  - STORAGE_SECRET must be at least 32 characters in production and on-premise
```

[10-TROUBLESHOOTING](10-TROUBLESHOOTING.md) covers the common ones.

> **The same by hand**, if your runbook wants plain Compose commands:
> ```bash
> docker compose -f compose/docker-compose.yml pull
> docker compose -f compose/docker-compose.yml up -d
> ```
> Compose reads `compose/.env`, including `COMPOSE_PROFILES`, on its own.

---

## 7. First-run checks

Run each command and compare with the expected result.

**a) The services:**

```bash
docker compose -f compose/docker-compose.yml ps -a
```

Expected — `tasksense-app` **running (healthy)**; `tasksense-sync` **running
(healthy)**; with the bundled database `tasksense-postgres` **running
(healthy)**; `tasksense-migrate` **Exited (0)**. The migrator is a one-shot
job: exited with 0 is correct. (`-a` matters — without it Compose hides exited
containers.)

**b) The migration:**

```bash
docker compose -f compose/docker-compose.yml logs migrate
```

Expected: it ends with the schema version it left the database at, and not
dirty:

```
schema version <n> (dirty=false)
```

**c) Health, from the server itself:**

```bash
curl -s http://127.0.0.1:3000/api/v1/health
```

Expected (HTTP 200):

```json
{"status":"ok","service":"tasksense-api","timestamp":"…","database":"up","schema":{"state":"ok","version":<n>}}
```

A **503** means the application cannot reach PostgreSQL, or the last migration
failed half-way (it is *dirty*) — the log says which;
[10-TROUBLESHOOTING](10-TROUBLESHOOTING.md) has both.

**d) The version:**

```bash
curl -s http://127.0.0.1:3000/api/v1/version
```

Expected: `{"version":"1.1.0","commit":"…","builtAt":"…","service":"tasksense-api"}`.
Confirm a deployment by the commit, not only the tag.

To watch the log live:

```bash
docker compose -f compose/docker-compose.yml logs -f app
```

> **There is no shell in the image.** It is a distroless image: no `sh`, no
> package manager, no `curl` — `docker compose exec app sh` fails. Run the
> tools it ships by name instead, for example the schema version:
> ```bash
> docker compose -f compose/docker-compose.yml exec app tasksense-migrate version
> ```
> Expected: `schema version <n> (dirty=false)`. For SQL, `psql` is in the
> bundled database's container:
> `docker compose -f compose/docker-compose.yml exec postgres psql -U tasksense tasksense`.

---

## 8. Put TLS in front

The container listens on `127.0.0.1:3000` and speaks plain HTTP. Terminate TLS
on your reverse proxy. Ready-made configurations:

- **nginx** — [`examples/nginx.conf`](../examples/nginx.conf)
- **Caddy** — [`examples/Caddyfile`](../examples/Caddyfile)
- **HAProxy, F5, others** — reproduce the settings below.

Whatever the proxy, it must:

| Setting | Why |
| --- | --- |
| Send `Host`, `X-Forwarded-For`, `X-Real-IP`, `X-Forwarded-Proto` on **every** path, appending to `X-Forwarded-For` | The application trusts `TRUST_PROXY` proxy hops for the client address (rate limits, sign-in lockout) — see below — and builds links from the scheme. |
| Not buffer the live-update streams (`/api/v1/sync/stream`, `/api/v1/agents/events/stream`), read timeout 24 h | Live updates are server-sent events. Buffered, the interface looks frozen. |
| Large bodies, unbuffered, long timeouts on the upload routes; 25 MB elsewhere | Attachments and imports. The routes are listed in `examples/nginx.conf`. |
| Keep idle upstream connections for less than 120 s | The application closes idle connections after 120 s; the proxy must close first (the examples use 60 s). |
| Not add its own CSP / HSTS / frame headers | The application sets them; two sets contradict each other. |
| Not log query strings | Live updates and video playback authenticate with a short-lived `?ticket=`. |

How many proxies the application believes is `TRUST_PROXY` — every proxy that
appends to `X-Forwarded-For`, counted from the application outwards:

| In front of the application | `TRUST_PROXY` |
| --- | --- |
| This reverse proxy (one API process) | `1` — the default; nothing to set |
| This reverse proxy, then `tasksense-lb` (the `replicas` profile) | `2` — set by the profile |
| Another load balancer, then this reverse proxy (one API process) | `2` in `.env` |
| Another load balancer, then this reverse proxy, then `tasksense-lb` | `3` in `.env` |

Too low, and every user looks like the proxy: one rate-limit bucket for the
whole installation, and sign-ins fail with 429 in the morning rush. Too high,
and a client can pick its own address with a header.
[15-SCALING-AND-HA](15-SCALING-AND-HA.md#trust_proxy-how-many-proxies-to-believe)

Install and reload (nginx):

```bash
sudo cp examples/nginx.conf /etc/nginx/conf.d/tasksense.conf
sudo ${EDITOR:-vi} /etc/nginx/conf.d/tasksense.conf    # host name, certificate paths
sudo nginx -t && sudo systemctl reload nginx
```

Expected: `nginx: configuration file /etc/nginx/nginx.conf test is successful`.

Verify from a workstation:

```bash
curl -fsS https://tasksense.corp.internal/api/v1/health
curl -fsS https://tasksense.corp.internal/api/v1/version
```

Expected: the same two answers as in step 7. Then open the address in two
browser windows side by side and move a card on the board in one — it should
move in the other within a second. If it only moves after a refresh, the proxy
is buffering the streams.

---

## 9. First sign-in

Open `https://tasksense.corp.internal`.

The `FIRST_ADMIN_EMAIL` account exists and is an administrator, but **has no
password** — no default credential ships with the product. Claim it one of two
ways:

- **Through your directory or IdP**, once configured: sign in with that
  address.
- **Set a local password**: choose **Create account**, enter the same address
  and a password. The existing administrator is claimed, not duplicated.
  (Self-registration is otherwise closed on-premise.)

Keep that local password in your break-glass procedure — it is how you get in
when the directory is down.

Then, in **Admin**:

1. **Authentication** — add your directories (LDAPS, CA pasted as text), run
   each one's **Test connection**, save. [05-IDENTITY](05-IDENTITY.md)
2. **Security** — confirm the session lifetime (12 h) and set the minimum
   password length for local accounts.
3. **Email delivery** — send a test message.
4. **Storage** — leave attachments on the volume, or connect S3 / MinIO /
   WebDAV. An internal endpoint's host must be in `EGRESS_ALLOWLIST` first
   ([04-CONFIGURATION](04-CONFIGURATION.md#internal-hosts-the-application-calls-egress_allowlist)).
5. **Users** — invite your team, or let them sign in through the directory.

---

## 10. Backups

Configure this on day one, not after the first incident.

```bash
./scripts/backup.sh --output /mnt/backup/tasksense
```

Expected ending:

```
==> Done
  ✓ /mnt/backup/tasksense/tasksense-20261016-020000Z.tar.gz
  1.2G, taken live
```

One archive holds the database (`postgres.dump`, a `pg_dump` in custom
format), the data volume (`app-data.tar.gz`), the configuration (`env`) and a
`manifest.json`. Nightly, as the service account (`crontab -e`), keeping the
last 30:

```cron
0 2 * * * cd /opt/mks-tasksense-deployment && ./scripts/backup.sh --output /mnt/backup/tasksense --keep 30 >> /var/log/tasksense-backup.log 2>&1
```

`/mnt/backup` must be storage that survives this host. It works the same for
the bundled and for your own PostgreSQL. Then **rehearse a restore** on a
second VM — a backup you have never restored is a hypothesis.
[07-BACKUP-DR](07-BACKUP-DR.md)

---

## 11. Secure the install

Before handing it to users — the full list, with the reasoning, is in
[06-SECURITY](06-SECURITY.md):

- `compose/.env` mode `600`, owned by the service account, in no repository.
- `BIND_ADDRESS=127.0.0.1` unless the proxy is another host (then that
  interface, and a firewall rule allowing only the proxy).
- `API_DOCS_ENABLED=false`, `SESSION_TTL_HOURS=12`, `AGENT_EXECUTOR=off`,
  `OWNER_EMAILS` empty.
- Every directory on `ldaps://` with your CA pasted.
- Your own PostgreSQL over TLS with `sslmode=verify-full`.
- Logs shipped to your SIEM (`LOG_FORMAT=json`, the default on-premise).
- Metrics on, with a token, scraped only from the monitoring segment
  ([09-MONITORING](09-MONITORING.md)).
- Image signature verified ([13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md)).

---

## The Jira sync worker (on by default)

The Jira two-way sync and the Jira and Confluence migrations over the API run
in their own container, `tasksense-sync`, from the same image
(`WORKER_ROLE=sync`), so reading a whole Jira site never shares memory with the
people using the product. These are **being ported**: the sync worker is in
place and runs them as they arrive — the release notes of your version say what
is there. Until an administrator connects Jira it only answers its
health check.

It is on in `.env.example`:

```dotenv
COMPOSE_PROFILES=bundled-postgres,jira-sync    # jira-sync alone with your own PostgreSQL
JIRA_SYNC_RUNNER=external                      # the API leaves the sync to it
```

```bash
docker compose -f compose/docker-compose.yml ps sync
```

Expected: the container `healthy`.

What it needs:

- **Memory and CPU.** Up to `SYNC_MEMORY_LIMIT` and `SYNC_CPU_LIMIT`;
  `SYNC_HEAP_MB` sets the Go runtime's soft memory limit (`GOMEMLIMIT`), about
  75–80 % of the memory limit. Add that to the host's sizing.
- **Disk.** It writes Jira attachments to the same data volume as the API
  (or to the object store the workspace uses).
- **Network.** It is the container that calls Jira and Confluence: the site on
  443. Put the site in `EGRESS_ALLOWLIST`. No inbound port: 3100 (`/live`,
  `/ready`) is open only inside the compose network.
- **Redis.** Not needed.

**Turning it off** — a small host with no room for the extra process:

```dotenv
COMPOSE_PROFILES=bundled-postgres           # jira-sync removed
JIRA_SYNC_RUNNER=inline                     # the API runs the sync itself
```

Then:

```bash
./scripts/preflight.sh
docker compose -f compose/docker-compose.yml stop sync    # compose leaves a container of a removed profile running
docker compose -f compose/docker-compose.yml up -d
```

The scripts (`upgrade.sh`, `backup.sh --stop-app`, `restore.sh`) stop
`tasksense-sync` themselves when the profile is off. `preflight.sh` refuses a
profile and a `JIRA_SYNC_RUNNER` that disagree. More:
[15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-jira-sync-worker).

---

## Optional: the import worker

The import worker is a second process from the same image
(`WORKER_ROLE=worker`) that runs imports only — nothing user-facing — so a
long import never competes with users for memory and CPU. Its main workload,
the Jira site-backup (`entities.xml`) import, **is not yet available in
1.1.0; it follows in a later release.** On 1.1.0 there is no reason to turn it
on.

When a release that needs it says so:

```dotenv
COMPOSE_PROFILES=bundled-postgres,import-worker,jira-sync    # or import-worker,jira-sync with your own PostgreSQL
WORKER_ROLE=api                                             # the API must stop running imports itself
```

```bash
./scripts/preflight.sh
docker compose -f compose/docker-compose.yml up -d
docker compose -f compose/docker-compose.yml ps worker
```

Expected: `tasksense-worker` **running**. `preflight.sh` refuses
`import-worker` without `WORKER_ROLE=api`. The worker has no published port;
its health check answers on 3200 inside the compose network. Uploads are
staged on the data volume (`/app/data/tmp`), shared by both processes.

To turn it off, remove `import-worker` from `COMPOSE_PROFILES`, set
`WORKER_ROLE=all` (or delete the line) and `up -d` again.

---

## Several API processes: the replicas profile

One API process serves most installations ([11-SIZING](11-SIZING.md)). Beyond
that, on one large host, the `replicas` profile runs `APP_REPLICAS` API
processes behind a load balancer. **No Redis is needed:** the processes share
everything through PostgreSQL — background work through a transactional
outbox, scheduled jobs under an advisory lock (each runs once per period),
live updates through `LISTEN`/`NOTIFY`, sessions, sign-in lockouts and
rate-limit counters as rows. All of them are on this host: it adds capacity
and survives one process crashing, not the loss of the host. Read
[15-SCALING-AND-HA](15-SCALING-AND-HA.md) first.

It needs:

- **Docker Compose v2.24.4 or newer** — the override file uses Compose's
  `!reset` tag. Not podman-compose. `preflight.sh` refuses both.
- **Memory** for every replica: `APP_REPLICAS × APP_MEMORY_LIMIT`, plus the
  sync worker, PostgreSQL (`POSTGRES_MEMORY_LIMIT`) and the load balancer
  (`LB_MEMORY_LIMIT`).
- **Database connections** for every process: each holds up to
  `DB_MAX_CONNS` (20) plus up to 7 of its own in an API process, 1 in a
  worker. The bundled PostgreSQL allows `POSTGRES_MAX_CONNECTIONS` (200) —
  enough for six API processes beside the sync worker; beyond that raise it or
  lower `DB_MAX_CONNS`
  ([16 › The connection budget](16-EXTERNAL-DATABASES.md#the-connection-budget)).

In `compose/.env`:

```dotenv
COMPOSE_PROFILES=bundled-postgres,jira-sync,replicas
APP_REPLICAS=3                  # 1–20
```

```bash
./scripts/preflight.sh
./scripts/install.sh
```

The scripts add `compose/docker-compose.replicas.yml` to every Compose command
when `replicas` is in `COMPOSE_PROFILES`. What then runs:

| Service | Container | |
| --- | --- | --- |
| `app` | `tasksense-app-1` … `tasksense-app-3` | No host port of their own; `WORKER_ROLE=api`, `TRUST_PROXY=2` |
| `lb` | `tasksense-lb` | Caddy on `BIND_ADDRESS:HTTP_PORT` — where `tasksense-app` was. Round robin over the healthy replicas, found through Docker's DNS; checks `/api/v1/health/ready`; streams flushed immediately; appends to `X-Forwarded-For`. Plain HTTP: your reverse proxy (step 8) stays as it is |
| `sync`, `migrate`, `postgres` | as before | |

The `bundled-redis` profile still exists, exactly as in the previous version,
but TaskSense does not use Redis — leave it out.

Check it:

```bash
docker compose -f compose/docker-compose.yml -f compose/docker-compose.replicas.yml ps -a
curl -s http://127.0.0.1:3000/api/v1/health/ready
```

Expected: every `tasksense-app-N` and `tasksense-lb` **running (healthy)**,
`tasksense-sync` healthy, `tasksense-migrate` **Exited (0)**; the health
answer with `"status":"ok"` and `"database":"up"`.

**Commands by hand need both files**:
`docker compose -f compose/docker-compose.yml -f compose/docker-compose.replicas.yml …`.
Without the second, Compose sees one `app` with a host port and no load
balancer. `logs app` then shows every replica, each line prefixed with its
container name.

**Upgrades, backups and restores** stop every replica first and start them all
again — the same window as one process ([08-UPGRADE](08-UPGRADE.md)).

**Back to one process:** remove `replicas` from `COMPOSE_PROFILES`, then
`./scripts/install.sh`. It stops `tasksense-lb`, which would otherwise keep
the port, and starts the single `tasksense-app`.

---

## Operating it

```bash
./tasksense status                                         # health, version, containers
docker compose -f compose/docker-compose.yml logs -f app   # follow the log (replicas: add -f compose/docker-compose.replicas.yml)
./scripts/upgrade.sh 1.2.0                                 # backup, migrate, restart, verify
./scripts/rollback.sh                                      # back to the version before the upgrade, and its data
./scripts/backup.sh                                        # database + files + configuration
./scripts/restore.sh <archive>                             # restore from a backup
./scripts/collect-diagnostics.sh                           # bundle for support (secrets masked)
```

Every service is `restart: unless-stopped`, so enabling Docker at boot starts
TaskSense with the server:

```bash
sudo systemctl enable docker
```

Upgrading: [08-UPGRADE](08-UPGRADE.md) — always `git pull` (or the new
deployment archive) first. Coming from the previous version (Node.js +
MongoDB):
[08-UPGRADE › Upgrading from the previous version](08-UPGRADE.md#upgrading-from-the-previous-version).

---

## Stopping and removing

```bash
docker compose -f compose/docker-compose.yml stop      # pause everything, keep containers and data
docker compose -f compose/docker-compose.yml down      # remove containers; DATA is kept
```

With the `replicas` profile, add `-f compose/docker-compose.replicas.yml` to
every Compose command in this section, `down -v` below included.

Remove it completely, data included:

```bash
./scripts/backup.sh                                     # last chance
docker compose -f compose/docker-compose.yml down -v    # -v DELETES the volumes
rm -f compose/.env                                      # holds the secrets
```

`down -v` deletes `tasksense-app-data` (attachments, staged uploads, the
application's own snapshots) and `tasksense-postgres-data` (the bundled
database). On a host upgraded from the previous version it can also remove
`tasksense-mongo-data`, the previous version's MongoDB kept untouched for a
rollback — keep a backup of the previous version before you run it. Backups
under `./backups/` and anything in `compose/certs/` are plain files it never
touches. An external database is not
touched either — drop the `tasksense` database there with your DBA.

---

## Where to go next

| Task | Guide |
| --- | --- |
| Every setting explained | [17-ENVIRONMENT](17-ENVIRONMENT.md) |
| Your own PostgreSQL | [16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md) |
| Upgrading from the previous version | [08-UPGRADE](08-UPGRADE.md#upgrading-from-the-previous-version) |
| Directory and SSO sign-in | [05-IDENTITY](05-IDENTITY.md) |
| Backups and disaster recovery | [07-BACKUP-DR](07-BACKUP-DR.md) |
| Capacity and availability | [11-SIZING](11-SIZING.md), [15-SCALING-AND-HA](15-SCALING-AND-HA.md) |
| Something is wrong | [10-TROUBLESHOOTING](10-TROUBLESHOOTING.md) |
