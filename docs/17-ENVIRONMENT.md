# Environment reference

Every setting TaskSense 1.1.0 and later read, grouped by what it is for:
whether you must set it, its default, what it does, and what we recommend for
production. Settings new in 1.1.0 say so; everything else kept the name and
meaning it had in the previous version (Node.js + MongoDB). The map from a
configuration of the previous version is at the end:
[Settings from the previous version](#settings-from-the-previous-version).

- **Docker Compose:** all of these go in `compose/.env` (copy
  `compose/.env.example`). You never edit `docker-compose.yml`.
- **Helm:** the same settings are chart values — mostly `config.<camelCase>`
  (`SESSION_TTL_HOURS` → `config.sessionTtlHours`, `DB_MAX_CONNS` →
  `config.database.maxConns`, `SMTP_*` → `config.smtp.*`, `OIDC_*` →
  `config.oidc.*`), plus `databaseUrl`, `appUrl`, `firstAdminEmail`, `heapMb`,
  `worker.*`, `jiraSync.*`, `automationWorker.*`, `assistant.*`, `certs.*`, `logging.*`,
  `metrics.*`. Secrets — `STORAGE_SECRET`, `DATABASE_URL`,
  `OIDC_CLIENT_SECRET`, `SMTP_PASS`, `METRICS_TOKEN`, `LICENSE_KEY` — go in the
  Secret named by `existingSecret`. The full mapping is the
  [values reference](02-INSTALL-KUBERNETES.md#values-reference).
  **The chart's defaults are already the recommended values** where they
  differ from the application's: `sessionTtlHours: 12`, `apiDocsEnabled`
  rendered `false`; `AGENT_EXECUTOR` is always rendered `off`.

The application validates the whole environment at startup and refuses to run
on an invalid one, listing **every** problem at once:

```
invalid configuration:
  - DATABASE_URL is required
  - STORAGE_SECRET must be at least 32 characters in production and on-premise
```

A variable the application does not know is ignored silently, so a typo in a
name is not reported — `./scripts/preflight.sh` catches the common ones
(placeholders left in, duplicated keys, inconsistent profiles).

Durations (`DB_STATEMENT_TIMEOUT`, `HTTP_REQUEST_TIMEOUT`, …) take Go's form —
`30s`, `5m`, `1h30m` — or a bare number of milliseconds, as the previous version's
`*_MS` variables did.

In the **Required** column: **yes** means no default exists and the
installation does not start without it; **bundled** means required only with
the bundled PostgreSQL; **—** means optional.

**Recommended** is the value we suggest for a production installation. Where it is
blank, the default is the recommendation.

---

## 1. Version, images and profiles *(Compose)*

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `TASKSENSE_VERSION` | yes | `1.1.0` in `.env.example` | The release to run. Pin it; never `latest` — a restart could move you to another version. The release stamps the real version into `.env.example`. | The version approved by change control |
| `TASKSENSE_IMAGE` | — | `registry.meiksense.com/tasksense/mks-tasksense` | Image repository. Set it when you mirror into your own registry. | `harbor.corp.internal/tasksense/mks-tasksense` if mirrored |
| `POSTGRES_IMAGE` / `POSTGRES_VERSION` | — | `postgres` / `17-alpine` | *New in 1.1.0.* The bundled PostgreSQL, and the throwaway tools container `backup.sh` and `restore.sh` run `pg_dump` / `pg_restore` in for your own database. Mirror it even if you use your own PostgreSQL. | Your mirror, if you set `TASKSENSE_IMAGE`; pin a minor (`17.6-alpine`) for reproducible images |
| `COMPOSE_PROFILES` | yes | `bundled-postgres,jira-sync` | Which optional services run. `bundled-postgres`: the PostgreSQL container. `jira-sync`: the separate Jira sync worker (with `JIRA_SYNC_RUNNER=external`). `import-worker`: the separate import process. `replicas`: several API processes behind a bundled load balancer (`docker-compose.replicas.yml`). `bundled-redis`: kept from the previous version, not used. `v1-mongo`: the previous version's bundled MongoDB, started only to read it during the upgrade import. Comma-separated; empty runs none of them. | `bundled-postgres,jira-sync` for a small installation; `jira-sync` alone with your own PostgreSQL; add `replicas` for several API processes |
| `MONGO_IMAGE` / `MONGO_VERSION` | — | `mongo` / `7` | Only for the `v1-mongo` profile: the previous version's MongoDB the upgrade import reads. Unused otherwise. | Your mirror, during the upgrade |
| `REDIS_IMAGE` / `REDIS_VERSION` | — | `redis` / `7-alpine` | The bundled Redis (`bundled-redis`) — [kept, not used](#redis--kept-not-used). | |
| `CADDY_IMAGE` / `CADDY_VERSION` | — | `caddy` / `2.10-alpine` | The load balancer of the `replicas` profile (`tasksense-lb`). | Your mirror, if you set `TASKSENSE_IMAGE` |

> **`COMPOSE_PROFILES` and `DATABASE_URL` go together.** `bundled-postgres`
> with an empty `DATABASE_URL` — the stack builds it from `POSTGRES_USER`,
> `POSTGRES_PASSWORD` and `POSTGRES_DB` — or your `DATABASE_URL` without
> `bundled-postgres`. `preflight.sh` fails on a mismatch. The `replicas`
> override needs Docker Compose 2.24.4 or newer.

## 2. Address and network

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `APP_URL` | yes | — | The URL users type, with scheme, no trailing slash. Sign-in redirects, e-mail links and the OIDC redirect URI are built from it. Required on-premise. | `https://tasksense.<corp-domain>` |
| `CORS_ALLOWED_ORIGINS` | — | must be set; `.env.example` uses `APP_URL` | Browser origins allowed to call the API, comma-separated. UI and API share one origin, so this is `APP_URL`. | Same as `APP_URL` |
| `BIND_ADDRESS` *(Compose)* | — | `127.0.0.1` | Host interface the application port is published on. Loopback means only a proxy on this host reaches it. | Keep `127.0.0.1`; if the proxy is another host, that host's interface plus a firewall rule |
| `HTTP_PORT` *(Compose)* | — | `3000` | Host port. The container always listens on 3000. With `replicas` the load balancer (`tasksense-lb`) holds it instead and the app containers publish nothing. | |
| `TRUST_PROXY` | — | `1`; `2` with the Compose `replicas` profile | How many reverse proxies in front of the API to believe about the client's address (`X-Forwarded-For`): every proxy that appends to it. `0`–`5`. Too few makes every client look like the proxy — one rate-limit bucket for the whole installation; too many lets a client choose its address. Helm: `config.trustProxy`. [15-SCALING-AND-HA](15-SCALING-AND-HA.md#trust_proxy-how-many-proxies-to-believe) | `1` behind one proxy; `2` behind the host proxy and `tasksense-lb`; one more for each further load balancer that appends |
| `RATE_LIMIT_SYNC` | — | `1s` | *New in 1.1.0.* How often each process writes its rate-limit counts to the shared counters in PostgreSQL. A process counts requests in memory and writes every caller that moved in one statement per interval, instead of one database write per request: within one process a limit, its headers and its 429 are exact, and another process's requests count within the interval. `0` or `off` writes every request as it comes. At most `10s`. Sign-in routes and routes with limits of their own are always counted request by request. A stopping process writes what it counted before it exits. Compose: `compose/.env`; Helm: `extraEnv`. | |
| `HTTP_BODY_LIMIT_BYTES` | — | `10485760` (10 MiB) | *New in 1.1.0.* Largest JSON request body. Uploads are not bound by it: they stream under their own caps ([section 9](#9-files-and-uploads)). At least `1024`. | |
| `HTTP_REQUEST_TIMEOUT` | — | `60s` | *New in 1.1.0.* Ceiling for an ordinary API request. Uploads, downloads and live-update streams have their own. | |
| `SHUTDOWN_TIMEOUT` | — | `25s` | *New in 1.1.0.* How long a stopping process lets requests in flight finish before it exits. Keep it below the platform's grace period (Compose `stop_grace_period`, Helm `terminationGracePeriodSeconds`). | |
| `NODE_USE_ENV_PROXY` | with an outbound proxy | — | `1` (exactly) sends the application's own outbound HTTP calls — Jira and Confluence, outgoing webhooks, a model provider, object storage, an identity provider — through the proxy below. Without it they connect directly. The same switch as in the previous version. Compose: `compose/.env`; Helm: `extraEnv`. | `1` when the hosts reach the outside only through a proxy |
| `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` | with an outbound proxy | — | The forward proxy, e.g. `http://proxy.corp.internal:3128` — `https://` destinations use `HTTPS_PROXY`, or `HTTP_PROXY` when it is unset — and, comma-separated, what bypasses it: `.corp.internal` for every host under that domain, a plain name for that host only, `host:port` for one port, `*` for everything. Read only with `NODE_USE_ENV_PROXY=1`, with the same rules as the previous version. | `NO_PROXY` with `localhost,127.0.0.1` and every internal host the application calls (object storage, identity provider, an internal Jira) |

Behind a proxy the egress guard still judges every destination before the
request leaves, never the proxy: the destination's name must resolve from the
hosts or pods, as in the previous version, or the host must be in
`EGRESS_ALLOWLIST`.

## 3. Secrets and licence

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `STORAGE_SECRET` | yes | — | At least 32 characters. Root key for every credential stored in the database: LDAP bind passwords, SMTP, object storage, model-provider keys, webhook secrets (AES-256-GCM, one derived key per purpose). **Not recoverable, and there is no re-encryption tool** — changing it means re-entering those credentials. **On an upgrade from the previous version it must be its value** ([08-UPGRADE](08-UPGRADE.md#storage_secret-carries-over)). | `openssl rand -base64 32`, kept in your secrets vault next to the database backups |
| `LICENSE_KEY` | — | — | The `tsl_…` licence, verified offline, read at startup. A licence installed in Admin → Licence wins over it and needs neither the variable nor a restart. Without any licence the free-tier limits apply. [14-LICENSING](14-LICENSING.md) | Leave unset and use Admin → Licence; if set, treat as a secret (it cannot be revoked) |

## 4. Sign-in and sessions

LDAP / Active Directory has **no environment variables** — it is configured in
the application (Admin → Authentication). See [05-IDENTITY](05-IDENTITY.md).

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `FIRST_ADMIN_EMAIL` | first install | — | Created on first start as the administrator, with **no password**. Claimed by signing in through LDAP/OIDC with that address, or by registering with it. After an upgrade from the previous version its administrators are already there. | A named administrator's address — the break-glass account |
| `OWNER_EMAILS` | — | empty | Comma-separated addresses that are always administrators. A lockout escape hatch; nothing else on-premise needs it. | **Empty.** Use it only to recover from a lockout, then remove it |
| `SESSION_TTL_HOURS` | — | `720` (30 days); `.env.example` and the chart: `12` | How long a sign-in lasts. `0` means never. A workspace policy in Admin → Security overrides it. | **`12`** (one working day) |
| `OIDC_ISSUER` | — | — | OIDC issuer URL (`http(s)://`); discovery is read from `<issuer>/.well-known/openid-configuration`. On-premise the calls to the identity provider pass the egress guard: an IdP on an internal address must be in `EGRESS_ALLOWLIST` ([section 12](#12-security-switches)). | Your IdP (Keycloak / AD FS / Entra) |
| `OIDC_CLIENT_ID` | with OIDC | — | Client id registered at the IdP. OIDC is on when the issuer, the client id and the secret are set. | |
| `OIDC_CLIENT_SECRET` | with OIDC | — | Client secret. | Secret |
| `OIDC_REDIRECT_URI` | — | `<APP_URL>/api/v1/auth/oidc/callback` | Must match the IdP registration exactly. | Register exactly this |
| `OIDC_LABEL` | — | `Continue with SSO` | Sign-in button text. | `Sign in with <company> account` |

## 5. Database

TaskSense stores everything in **PostgreSQL 17**: bundled on Compose, or
yours. What your PostgreSQL needs — extensions, privileges, TLS, session-mode
pooling only, the connection budget — is
[16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md).

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `DATABASE_URL` | yes, unless bundled | built from `POSTGRES_*` for the bundled container | *New in 1.1.0 (the previous version: `MONGODB_URI`).* `postgres://user:password@host:5432/database?sslmode=…`. TLS rides in the URL. Percent-encode `/ : @ ? # [ ] %` in the password — or use a hex one. Direct to PostgreSQL, or through PgBouncer in **session** mode only. Helm: `databaseUrl`, or `DATABASE_URL` in `existingSecret`. | `postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem` |
| `DB_MAX_CONNS` | — | `20` | *New in 1.1.0.* Pool ceiling, per process. Each process also keeps connections of its own beside the pool — up to 7 in an API process (live updates, its listeners, the scheduler's lock), 2 in the automation worker, 1 in the sync and import workers — so budget **API processes × (`DB_MAX_CONNS` + 7)**, plus the workers, under PostgreSQL's `max_connections` ([the budget](16-EXTERNAL-DATABASES.md#the-connection-budget)). Helm: `config.database.maxConns`. | |
| `DB_MIN_CONNS` | — | `2` | *New in 1.1.0.* Connections kept open, so the first request after a quiet spell does not pay for TCP + TLS + authentication. `0` to `DB_MAX_CONNS`. Helm: `config.database.minConns`. | |
| `DB_CONN_MAX_LIFETIME` | — | `30m` | *New in 1.1.0.* A pooled connection is replaced after this long (with a little jitter). | |
| `DB_CONN_MAX_IDLE_TIME` | — | `5m` | *New in 1.1.0.* An idle connection above `DB_MIN_CONNS` is closed after this long. | |
| `DB_STATEMENT_TIMEOUT` | — | `30s` | *New in 1.1.0.* PostgreSQL's `statement_timeout` for the pool: a runaway query is cut by the server. `0` sets none. Helm: `config.database.statementTimeout`. | |
| `DB_CONNECT_TIMEOUT` | — | `30s` | *New in 1.1.0.* How long a process waits at startup for the database to answer before it exits with the reason. Helm: `config.database.connectTimeout`. | `60s` where the database may start after TaskSense |
| `MIGRATE_ON_START` | — | `false` | *New in 1.1.0 (the previous version: `MIGRATE_ON_BOOT`).* `true` applies pending migrations when the process starts. Compose and Helm keep it `false`, because a migrate step runs first ([section 14](#14-set-by-the-stack--do-not-set)). | Leave it to the stack |

### The bundled PostgreSQL *(Compose)*

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `POSTGRES_USER` | — | `tasksense` | The account the bundled container is created with. Unused with your own `DATABASE_URL`. | |
| `POSTGRES_PASSWORD` | bundled | — | Its password. Applied **only when the volume is first created**; changing it later does not change it in PostgreSQL. Hex, not base64 (it is substituted into a URL). | `openssl rand -hex 24` |
| `POSTGRES_DB` | — | `tasksense` | The database. | |
| `POSTGRES_SHARED_BUFFERS` | — | `512MB` | PostgreSQL's `shared_buffers`. About a quarter of `POSTGRES_MEMORY_LIMIT`. | See [11-SIZING](11-SIZING.md#postgresql) |
| `POSTGRES_MAX_CONNECTIONS` | — | `200` | PostgreSQL's `max_connections`. At least the connection budget of every TaskSense process. | |
| `POSTGRES_CPU_LIMIT` | — | `2` | CPU ceiling of `tasksense-postgres`. | |
| `POSTGRES_MEMORY_LIMIT` | — | `2g` | Memory ceiling of `tasksense-postgres`. | |

### The previous version's MongoDB — upgrade import only

TaskSense 1.1.0 and later do not read MongoDB. These settings matter only while
you upgrade from the previous version (Node.js + MongoDB):
`tasksense-mongo-import` and the `v1-mongo` profile read them
([08-UPGRADE](08-UPGRADE.md#the-import)). Remove them once you have decided not
to go back to the previous version. Until then they stay in a converted `.env`
without making it a configuration of the previous version: what marks one is
the data store it runs on — `bundled-mongo` in `COMPOSE_PROFILES`, the previous
version's image, or a MongoDB with no PostgreSQL beside it
([08-UPGRADE](08-UPGRADE.md#how-a-configuration-of-the-previous-version-is-recognised)).

| Variable | Default | What it is for |
| --- | --- | --- |
| `MONGODB_URI` | built from `MONGO_USER` / `MONGO_PASSWORD` for the previous version's bundled container | The previous version's database to import from, when it is your own MongoDB. |
| `MONGODB_DB` | `tasksense` | Its database name. |
| `MONGO_USER` / `MONGO_PASSWORD` | — | The credentials the previous version's bundled MongoDB volume was created with; the `v1-mongo` profile needs them. |
| `MONGO_CPU_LIMIT` / `MONGO_MEMORY_LIMIT` | as in the previous version | Ceilings of `tasksense-mongo` while it runs for the import. |

### Redis — kept, not used

The Redis settings (`bundled-redis`, `redis.*`, `REDIS_*`) are kept exactly as
in the previous version, but **TaskSense does not use Redis** — they are kept
for a possible later use after load tests. TaskSense only checks that a
`REDIS_URL`, if set, is a
`redis://` or `rediss://` URL. Several API processes never need Redis: what
they share lives in PostgreSQL ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).

Kept, unused: `REDIS_URL`, `REDIS_SENTINELS`, `REDIS_SENTINEL_NAME`,
`REDIS_SENTINEL_PASSWORD`, `REDIS_CLUSTER_NODES`, `REDIS_USERNAME`,
`REDIS_PASSWORD`, `REDIS_TLS`, `REDIS_KEY_PREFIX`, `BUNDLED_REDIS_PASSWORD`,
`REDIS_IMAGE`, `REDIS_VERSION`, `REDIS_CPU_LIMIT`, `REDIS_MEMORY_LIMIT`.
[16-EXTERNAL-DATABASES › Redis](16-EXTERNAL-DATABASES.md#redis)

## 6. Processes, memory and CPU

Every process is the same binary, `tasksense-worker`; `WORKER_ROLE` says what
it runs. One API process by default, or 2 to 20 — see
[15-SCALING-AND-HA](15-SCALING-AND-HA.md).

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `WORKER_ROLE` | — | `all` | `all`: the API and every background workload, in one process. `api`: the API and its own background work — notifications, mail, webhooks, audit fan-out, kudos, file purge, scheduled housekeeping — plus automation when `AUTOMATION_RUNNER=inline` and the Jira sync when `JIRA_SYNC_RUNNER=inline`; never imports. `worker`: imports only, nothing user-facing (the compose `worker` service forces this). `sync`: the Jira sync (the compose `sync` service and the Helm sync worker force this). `automation`: automation rules (the Helm automation worker forces this). `assistant` (*new*): the API alone, for the Tilo AI chat — no background work at all (the Helm assistant pods force this; the ingress sends them `/api/v1/assistant`). Background work is a queue in PostgreSQL that any number of processes share; periodic jobs run once per period across all of them. The nightly per-workspace archives prefer a process that is not `api`; `api` processes write them only when no other role runs (see `BACKUP_HOUR`). | **`api`** whenever the `import-worker` profile is on; the `replicas` override sets it for every API container |
| `APP_REPLICAS` *(Compose)* | — | `3` | With the `replicas` profile: how many API containers, 1–20. Without the profile it has no effect. Each gets `APP_CPU_LIMIT` / `APP_MEMORY_LIMIT`. | Fit them in the host — and in PostgreSQL's connection budget |
| `JIRA_SYNC_RUNNER` | — | `external` in `.env.example`, with the `jira-sync` profile; the application's own default is `inline` | Where the Jira sync's background work runs. `external`: in the separate sync worker; the API only takes webhooks and queues the work. `inline`: in the API process. The Jira sync and migrations are being ported; the worker runs them as they arrive. | **`external`** whenever the `jira-sync` profile is on and **`inline`** without it. Helm sets it from `jiraSync.enabled` |
| `SYNC_WORKER_PORT` | — | `3100` | The sync worker's health port (`/live`, `/ready`). | Helm: `jiraSync.port` |
| `AUTOMATION_RUNNER` | — | `inline` | Where automation rules run. `inline`: in the API processes. `external`: in the separate automation worker (`WORKER_ROLE=automation`); every other process only queues the event. | Helm: `automationWorker.enabled` sets it for every pod |
| `AUTOMATION_WORKER_PORT` | — | `3200` | The automation worker's health port (`/live`, `/ready`); the import worker answers on 3200 too. | Helm: `automationWorker.port` |
| `APP_HEAP_MB` *(Compose)* | — | `1536` | Sets `GOMEMLIMIT`, the Go runtime's soft memory limit in MiB, for the API. Keep it at about 75–80 % of `APP_MEMORY_LIMIT`. (The previous version: the Node.js heap.) | |
| `APP_CPU_LIMIT` / `APP_MEMORY_LIMIT` *(Compose)* | — | `2` / `2g` | Ceilings of each API container. An API process typically uses 256–512 MiB. | [11-SIZING](11-SIZING.md) |
| `SYNC_HEAP_MB` / `SYNC_CPU_LIMIT` / `SYNC_MEMORY_LIMIT` *(Compose)* | — | as in `.env.example` | `GOMEMLIMIT`, CPU and memory of the `sync` container. | |
| `WORKER_HEAP_MB` / `WORKER_CPU_LIMIT` / `WORKER_MEMORY_LIMIT` *(Compose)* | — | as in `.env.example` | `GOMEMLIMIT`, CPU and memory of the import worker. | |
| `LB_CPU_LIMIT` / `LB_MEMORY_LIMIT` *(Compose)* | — | `1` / `512m` | Ceilings of `tasksense-lb` (`replicas`). | |
| `GOMEMLIMIT` | — | set by the stack | *New in 1.1.0.* Compose and Helm build it from the heap settings above. Set those, not this. | |

## 7. Trusting your certificate authority

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `SSL_CERT_DIR` | — | `/certs`, set by the stack | *New in 1.1.0 (the previous version: `NODE_EXTRA_CA_CERTS`).* Every PEM file in this directory is trusted **in addition to** the system roots, for every outbound TLS connection: SMTP, OIDC, object storage, the model gateway, webhooks, a Jira site. Compose sets it always; Helm sets it when certificates are mounted. | Put the root and issuing CAs in `compose/certs/` (Compose) or `certs.*` (Helm) |

Put the file in `compose/certs/` (Compose; mounted read-only at `/certs`) or
in `certs.*` values (Helm). It must be readable by UID 1001 or group 0.
PostgreSQL gets its CA in the URL: `sslmode=verify-full&sslrootcert=/certs/corp-ca.pem`.
The LDAP CA is the exception: it is pasted as text in Admin → Authentication,
per directory.

## 8. Mail

Unset, notifications still appear in the application; only e-mail is skipped.
Admin → Email delivery overrides these once saved there.

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `SMTP_HOST` | — | — | Relay host. | The internal relay |
| `SMTP_PORT` | — | `587` | Relay port. | `25` / `587` (STARTTLS) or `465` (implicit TLS) |
| `SMTP_SECURE` | — | `false` | `true`: TLS from the first byte (port 465). `false`: plain connection, upgraded with STARTTLS when the relay offers it. | Match the relay |
| `SMTP_IGNORE_TLS` | — | `false` | `true`: never upgrade with STARTTLS, even when the relay offers it — for a plain internal relay whose STARTTLS is broken. Ignored with `SMTP_SECURE=true`. | `false` |
| `SMTP_TLS_REJECT_UNAUTHORIZED` | — | `true` | `false` accepts a relay certificate no trusted CA signed. | `true`, with your internal CA in `/certs` |
| `SMTP_USER` / `SMTP_PASS` | — | — | Relay authentication; omitted when either is empty. | Per relay policy |
| `EMAIL_FROM` | — | — | Sender, e.g. `TaskSense <tasksense@corp.internal>`. | An address the relay accepts |

## 9. Files and uploads

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `STORAGE_MAX_FILE_MB` | — | `1024` | The per-file attachment limit an installation starts with; an administrator changes it in Admin → Storage, up to `STORAGE_UPLOAD_CEILING_MB`. | Per your policy |
| `STORAGE_MAX_VIDEO_FILE_MB` | — | `1024` | The same for inline-playable video (mp4/webm/mov). | Lower, or equal to the above, if video is not wanted |
| `STORAGE_UPLOAD_CEILING_MB` | — | none | A hard ceiling on the upload caps an administrator can set. Use it when the disk or a proxy in front cannot take more. | Your proxy's body limit, if it has one |
| `TMPDIR` | — | set by the stack | `/app/data/tmp` — where uploads are staged, on the data volume. Not configurable in `.env`. | |
| `STORAGE_LOCAL_ROOT` | — | set by the stack | `/app/data/uploads` — attachments on the data volume (the previous version: `/app/api/data/uploads`; the files themselves are unchanged). Object storage (S3/MinIO/WebDAV) is configured in Admin → Storage instead. | |
| `BACKUP_DIR` | — | set by the stack | `/app/data/backups` — the application's own nightly per-workspace archives. Not a disaster-recovery backup ([07-BACKUP-DR](07-BACKUP-DR.md)). | |
| `BACKUP_PAUSE_MS` | — | `50` | *New in 1.1.0.* How gently the nightly per-workspace archives read the database. After each batch it reads, the archive waits as long as the batch took, and at least this many milliseconds, so it never reads flat out beside your users. `0` reads without waiting; at most `60000`. The archives are written once a day per workspace, starting within the hour that begins at `BACKUP_HOUR` (by default between 00:00 and 01:00 UTC) — never when a process starts; a missed night is made up the next night. A process whose `WORKER_ROLE` is `all`, `worker`, `sync` or `automation` writes them (`assistant` never does); an `api` process writes them only when no process of those roles is running, so an installation that runs only `api` processes still gets its archives. | `50`. Raise it if users notice the nightly archive; lower it if the archives do not finish before the working day starts |
| `BACKUP_HOUR` | — | `0` | *New in 1.1.0.* The UTC hour, `0` to `23`, at which the nightly per-workspace archives may start: a pass starts between that hour and the next, so `0` means 00:00–01:00 UTC and `22` means 22:00–23:00 UTC. A pass that has started runs to its end. Any other value (out of range, or not a whole number) stops the application at start-up with a message naming the variable. | The quiet hour of your installation, in UTC |

The Jira site-backup (`entities.xml`) import is not yet available in 1.1.0; it
follows in a later release. The previous version's `JIRA_BACKUP_MAX_GB` and
`JIRA_BACKUP_RETENTION_DAYS` are ignored until then.

## 10. Limits for very large workspaces

The defaults are sized for workspaces with hundreds of thousands of tasks.
Change them only on our advice.

| Variable | Default | What it bounds |
| --- | --- | --- |
| `STATE_TASK_LIMIT` | `5000` | Tasks in the initial screen load; the rest are paged, and the screen says how many were withheld. |
| `STATE_WORKLOG_LIMIT` | `5000` | Worklogs in the initial load. |
| `STATE_NOTIFICATION_LIMIT` | `500` | Notifications in the initial load. |
| `STATE_AGENT_EVENT_LIMIT` | `2000` | Agent events in the initial load. |
| `STATE_AGENT_RUN_LIMIT` | `1000` | Agent runs in the initial load. |
| `TASKS_MAX_UNPAGED` | `1000` | Ceiling of an unpaged `GET /tasks`; a longer answer is cut and says so (`X-Truncated`). |
| `EXPORT_JSON_MAX_ROWS` | `100000` | Rows a single-document JSON export may hold; above it the request is refused (`413`). |
| `REPORTS_MAX_TASKS` | `150000` | Rows one report reads; a report that hits it says so. |
| `AUTOMATION_PROCESSING_MINUTES_PER_12H` | `0` on-premise (no budget) | Automation processing time per workspace per 12 h before every rule waits for the next window (Jira's own rule). `0` lifts it. |

## 11. Logs and metrics

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `LOG_FORMAT` | — | `json` on-premise | `json`: one object per line for a SIEM. `text`: readable, not parseable. | `json` |
| `LOG_LEVEL` | — | `info` | `debug`, `info`, `warn`, `error`. The previous version's levels are accepted: `verbose` → `debug`, `log` → `info`, `fatal` → `error`. | `info` |
| `METRICS_ENABLED` | — | off | Prometheus endpoint at `/api/v1/metrics`. Needs `METRICS_TOKEN` too. `1` or `true`. | `1` |
| `METRICS_TOKEN` | with metrics | — | Bearer token the endpoint requires. Without it, or with metrics off, the endpoint answers 404; with a wrong one, 403. [09-MONITORING](09-MONITORING.md) | `openssl rand -hex 32` |

## 12. Security switches

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `API_DOCS_ENABLED` | — | on in the application; `.env.example` and the chart: `false` | The API reference at `/api-docs`: the endpoint list, `openapi.json` and the integration guides, public. `false` answers `404` for everything under `/api-docs`; the API itself is not affected. Turn it on while somebody builds an integration. *The previous version called it `SWAGGER_ENABLED`; that name is still read while the new one is unset.* | **`false`** |
| `EGRESS_ALLOWLIST` | — | empty | Internal hosts the application may call. On-premise every outbound call to a private or link-local address is refused unless its host is listed: the object-storage endpoint (S3 / MinIO / WebDAV), webhooks, automation web requests, the identity provider (OIDC), the model gateway, a Jira site on an internal address. Admin → Storage will not save an endpoint it would refuse. PostgreSQL is not affected; SMTP and LDAP only with the two switches below. See [04-CONFIGURATION](04-CONFIGURATION.md#internal-hosts-the-application-calls-egress_allowlist). | Only hosts you intend: the MinIO / S3 host if attachments are not on the volume, an internal IdP, the model gateway, the Jira host when the sync is in use |
| `EGRESS_GUARD_SMTP` | — | off | *New in 1.1.0.* `true` puts a workspace's own mail relay (Admin → Email) under the same guard: a relay on a private address then needs its host in `EGRESS_ALLOWLIST`. Off, as in the previous version, because an internal relay is the normal set-up. | Off, unless your policy wants every outbound host listed |
| `EGRESS_GUARD_LDAP` | — | off | *New in 1.1.0.* The same for the directories Admin → Authentication signs in against. | Off, as above |

## 13. AI features

Off unless you connect a model in Admin → AI. See
[12-AI-MODELS](12-AI-MODELS.md).

| Variable | Required | Default | What it does | Recommended |
| --- | --- | --- | --- | --- |
| `AGENT_DISPATCHER` | — | `off` | The scheduler that advances agent work every `AGENT_TICK_MS`. Off unless `on`, `true` or `1`: agents are not available in 1.1.0 (the Agents tab shows "Soon"). The Tilo AI chat does not use it. | `off` |
| `AGENT_EXECUTOR` | — | `off` | Running agent tasks with shell and file tools. **No execution backend ships with TaskSense, so `off` is the only supported value.** Any other value is logged as an error and execution stays off; `preflight.sh` fails on it; the wizard and the Helm chart never set anything else. | **`off`** |
| `AGENT_MODEL` | — | `claude-opus-5-5` | Default model id; usually overridden per connection in Admin → AI. | The model your gateway serves |
| `AGENT_TICK_MS` | — | `15000` | Dispatcher interval. | |
| `AGENT_MAX_CONCURRENT` | — | `2` | Parallel agent runs per workspace. | |
| `AGENT_AUTO_DECOMPOSE` | — | on | Agents may split large tasks into subtasks. `false` turns it off. | |
| `AGENT_EVENT_RETENTION_DAYS` | — | `90` | How long agent events are kept. | |
| `ANTHROPIC_API_KEY` | — | — | A server-wide fallback key for a cloud provider. | **Leave unset** — connect your internal gateway in the application, where the key is encrypted |

## 14. Set by the stack — do not set

Compose and Helm set these; a value in `.env` is overridden or rejected.

| Variable | Value | Why |
| --- | --- | --- |
| `DEPLOYMENT_MODE` | `onprem` | Turns on the strict on-premise contract: `APP_URL` and a 32-character `STORAGE_SECRET` required, strict security headers, closed self-registration, the egress guard, cloud integrations refused ([section 15](#15-refused-on-premise)). |
| `APP_ENV` | `production` | *The previous version: `NODE_ENV`, still accepted as a fallback.* |
| `PORT` | `3000` | The container port. Change `HTTP_PORT` instead. |
| `MIGRATE_ON_START` | `false` | Migrations run once, in the `migrate` service (Compose) or the migration Job (Helm), before the application starts. `true` is for a bare single container. |
| `TMPDIR`, `STORAGE_LOCAL_ROOT`, `BACKUP_DIR` | on the data volume, `/app/data` | See section 9. With several API processes every one of them must see the same volume (`ReadWriteMany` on Kubernetes), or attachments live in an object store. |
| `SSL_CERT_DIR` | `/certs` | See section 7. |
| `GOMEMLIMIT` | from the heap settings | See section 6. |
| `WEB_ASSETS_DIR`, `APP_VERSION`, `APP_COMMIT`, `APP_BUILT_AT` | baked into the image | The web interface's directory (`/app/web`), and what `/api/v1/version` reports. |

## 15. Refused on-premise

These make the application refuse to start, so a copied-in hosted
configuration fails loudly instead of quietly reaching a cloud service:

| Variable | Why |
| --- | --- |
| `AUTH_DEMO_LOGIN` | A password-less sign-in for demos. |
| `GOOGLE_CLIENT_ID` | Verifies tokens against Google. Use OIDC or LDAP. |
| `STRIPE_SECRET_KEY`, `STRIPE_PRICE_PRO` | Entitlement comes from the licence (Admin → Licence, or `LICENSE_KEY`), verified offline. |
| `RESEND_API_KEY` | Posts mail to a cloud API. Use `SMTP_*`. |

Not refused, but **leave unset on-premise**: `GMAIL_USER`, `GMAIL_APP_PASSWORD`
and `SLACK_WEBHOOK_URL` reach public cloud services.

---

## Settings from the previous version

A `.env` of the previous version (Node.js + MongoDB) keeps working once
`upgrade.sh --from-v1` has converted it: TaskSense 1.1.0 reads the previous
version's names wherever the setting still exists. The whole map, with the Helm
values, is in
[08-UPGRADE › Settings from the previous version](08-UPGRADE.md#settings-from-the-previous-version);
in short:

| The previous version | TaskSense 1.1.0 and later |
| --- | --- |
| `MONGODB_URI` | `DATABASE_URL`. `MONGODB_URI` / `MONGODB_DB` remain only as the upgrade's import source ([section 5](#the-previous-versions-mongodb--upgrade-import-only)). |
| `NODE_ENV` | `APP_ENV`; `NODE_ENV` still accepted |
| `MIGRATE_ON_BOOT` | `MIGRATE_ON_START` (`true` / `false`) |
| `NODE_EXTRA_CA_CERTS` | `SSL_CERT_DIR=/certs`; PostgreSQL's CA in `DATABASE_URL` |
| `APP_HEAP_MB`, `WORKER_HEAP_MB`, `SYNC_HEAP_MB`, Helm `heapMb` | still read; set `GOMEMLIMIT` |
| `MONGO_USER`, `MONGO_PASSWORD`, `MONGO_IMAGE`, `MONGO_VERSION` | the `v1-mongo` profile only |
| `REDIS_*`, `BUNDLED_REDIS_PASSWORD`, `REDIS_IMAGE` / `_VERSION` / `_CPU_LIMIT` / `_MEMORY_LIMIT` | kept, not used ([above](#redis--kept-not-used)) |
| `NODE_USE_ENV_PROXY`, `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` | unchanged: with `NODE_USE_ENV_PROXY=1` outbound calls go through the proxy ([section 2](#2-address-and-network)) |

**Ignored by TaskSense 1.1.0 and later — delete them when convenient, they do
no harm:**
`MONGODB_COMPRESSORS`, `MONGODB_TIMEOUT_MS`, `MONGODB_OP_TIMEOUT_MS`,
`MONGODB_MIN_POOL_SIZE`, `MONGODB_MAX_POOL_SIZE`, `MONGODB_COMMAND_MONITORING`,
`MONGO_CACHE_GB`, `MONGO_CPU_LIMIT` and `MONGO_MEMORY_LIMIT` (unless `v1-mongo`
is used), `NODE_OPTIONS`, `RATE_LIMIT_STORE` (TaskSense always counts in
PostgreSQL), `STATE_BUILD_CONCURRENCY`, `STATE_BUILD_MAX_WAIT_MS`,
`STATE_COMMENT_LIMIT`, `STATE_HISTORY_LIMIT`, `STATE_DOC_BODY_BUDGET`,
`SETTINGS_CACHE_TTL_MS`, `WEB_ASSETS_SHARED_DIR`, `WEB_DIST_DIR`,
`AGENT_WORKSPACE_ROOT`, `AGENT_EXEC_MAX_TURNS`, `AGENT_EXEC_ALLOW_NETWORK`,
`REPLICATION_MIN_FREE_MB`, `AUTOMATION_WORKSPACE_CONCURRENCY`,
`JIRA_BACKUP_MAX_GB`, `JIRA_BACKUP_RETENTION_DAYS`.

Everything else in the tables above kept the name and meaning it had in the
previous version; the settings marked *New in 1.1.0* have defaults that need no
action.

---

## A hardened baseline

What we would put in `compose/.env` for a regulated installation with its own
PostgreSQL, before site-specific values:

```dotenv
TASKSENSE_VERSION=1.1.0
COMPOSE_PROFILES=jira-sync             # your own PostgreSQL: no bundled-postgres
JIRA_SYNC_RUNNER=external
APP_URL=https://tasksense.corp.internal
CORS_ALLOWED_ORIGINS=https://tasksense.corp.internal
BIND_ADDRESS=127.0.0.1
FIRST_ADMIN_EMAIL=tasksense-admin@corp.internal
STORAGE_SECRET=<openssl rand -base64 32>
# the licence: Admin → Licence after the first sign-in (no LICENSE_KEY line)

DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem

SESSION_TTL_HOURS=12
API_DOCS_ENABLED=false
OWNER_EMAILS=
AGENT_EXECUTOR=off
AGENT_DISPATCHER=off
EGRESS_ALLOWLIST=

LOG_FORMAT=json
METRICS_ENABLED=1
METRICS_TOKEN=<openssl rand -hex 32>
```

With an internal identity provider and attachments in an internal object
store, list both hosts:

```dotenv
EGRESS_ALLOWLIST=sso.corp.internal,minio.corp.internal
```

Several API processes on one large host — no Redis:

```dotenv
COMPOSE_PROFILES=jira-sync,replicas
APP_REPLICAS=3
TRUST_PROXY=2
# 3 API processes at up to DB_MAX_CONNS + 7 = 27, the sync worker at + 1 = 21:
# 102 connections — within the max_connections your DBA gives TaskSense
```
