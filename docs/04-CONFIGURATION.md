# Configuration

How TaskSense is configured, where each kind of setting lives, and how to change
one safely. The table of **every** variable — required or not, default, what it
does, what we recommend for production — is [17-ENVIRONMENT](17-ENVIRONMENT.md).
Applies to **TaskSense 1.1.0** and later.

Coming from the previous version (Node.js + MongoDB): almost every setting kept
its name and meaning. What was renamed, added or removed is listed in
[17-ENVIRONMENT › Settings from the previous version](17-ENVIRONMENT.md#settings-from-the-previous-version);
the upgrade itself is [08-UPGRADE](08-UPGRADE.md#upgrading-from-the-previous-version).

---

## Where settings live

| Kind | Docker Compose | Helm | Restart to apply |
| --- | --- | --- | --- |
| Deployment settings — address, database, secrets, OIDC, limits, logging | `compose/.env` | `my-values.yaml` (`config.*` and friends) | yes |
| Secrets — `STORAGE_SECRET`, `DATABASE_URL`, `OIDC_CLIENT_SECRET`, `SMTP_PASS`, `METRICS_TOKEN`, `LICENSE_KEY` | `compose/.env` (mode `600`) | a Kubernetes Secret (yours, or the chart's) | yes |
| Several API processes — replica count | `COMPOSE_PROFILES` (`replicas`), `APP_REPLICAS` | `replicaCount`, `autoscaling.*` | yes |
| CA certificates for outbound TLS | `compose/certs/` → `/certs` | `certs.*` values → `/certs` | yes |
| Directory sign-in (LDAP / AD), self-registration | **in the application** — Admin → Authentication | same | no |
| Session lifetime, password minimum | `SESSION_TTL_HOURS`; overridable in Admin → Security | same | no (Admin) |
| SMTP | `SMTP_*`; overridable in Admin → Email delivery | same | no (Admin) |
| Attachment storage (S3, MinIO, WebDAV) | Admin → Storage | same | no |
| AI connections, the Tilo AI chat, its limits and audit | Admin → AI | same | no |

Credentials entered in the application are encrypted at rest with
`STORAGE_SECRET`. **You never edit `docker-compose.yml` or the chart
templates** — that is what keeps upgrades a `git pull` away.

Every setting reaches the application as an environment variable, read once at
startup. There is no configuration file inside the container to edit, and no
shell to edit it with: the image is distroless
([06-SECURITY](06-SECURITY.md#containers-and-supply-chain)). A change is always
an edit to `.env` or the values, then a restart.

The Redis settings (`bundled-redis`, `redis.*`, `REDIS_*`) are kept exactly as
in the previous version, but TaskSense does not use Redis — they are kept for a possible
later use after load tests. Several API processes never need Redis
([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).

---

## How settings are checked

Three layers, each before the next can fail more confusingly:

1. **`./scripts/preflight.sh`** (Compose) reads `.env` and the host:
   placeholders left in, duplicate keys, permissions, `STORAGE_SECRET` length,
   `COMPOSE_PROFILES` against `DATABASE_URL`, a `POSTGRES_PASSWORD` that is not
   safe inside a URL, an external PostgreSQL that does not answer on its host
   and port, the import worker without `WORKER_ROLE=api`, `TRUST_PROXY` below 2
   behind the `replicas` load balancer, CA files missing from `certs/`,
   `AGENT_EXECUTOR` other than `off`, the API reference on, a session lifetime of `0`,
   free disk, the port, and whether Compose accepts the file. Exit 0 = ready,
   1 = blocking problem; warnings do not fail.
2. **Helm** refuses to render an unsupported values file: more than 20
   replicas, the import worker without a `ReadWriteMany` volume, a short
   `storageSecret`, and — on the upgrade from the previous version — the cases
   listed in
   [08-UPGRADE](08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift).
3. **The application** validates its whole environment at startup and refuses
   to run on an invalid one, listing every problem at once:

```
invalid configuration:
  - DATABASE_URL is required
  - STORAGE_SECRET must be at least 32 characters in production and on-premise
```

One edit, one restart fixes the file. A variable the application does not know
is ignored — a misspelt name is not an error, which is why `preflight.sh`
exists. So are the previous version's variables TaskSense no longer reads
(`MONGODB_*`, `NODE_OPTIONS`, `RATE_LIMIT_STORE` and the others in
[17-ENVIRONMENT › Settings from the previous version](17-ENVIRONMENT.md#settings-from-the-previous-version)):
they do no harm; delete them when convenient.

---

## The minimum

These have no default; the stack does not start without them.

| Setting | Example | |
| --- | --- | --- |
| `TASKSENSE_VERSION` | `1.1.0` | Pin it; never `latest`. |
| `APP_URL` | `https://tasksense.corp.internal` | What users type. Sign-in redirects and e-mail links are built from it. Required on-premise. |
| `CORS_ALLOWED_ORIGINS` | same as `APP_URL` | |
| `STORAGE_SECRET` | `openssl rand -base64 32` | At least 32 characters. **Not recoverable — back it up.** On an upgrade from the previous version, **its value, unchanged** ([08](08-UPGRADE.md#storage_secret-carries-over)). |
| `FIRST_ADMIN_EMAIL` | `tasksense-admin@corp.internal` | First install only. Becomes the administrator, with no password. |
| `POSTGRES_PASSWORD` | `openssl rand -hex 24` | **Bundled PostgreSQL only.** Hex — it goes into a URL. |
| or `DATABASE_URL` | `postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem` | **Your own PostgreSQL**, together with `COMPOSE_PROFILES` without `bundled-postgres`. [16](16-EXTERNAL-DATABASES.md) |

For production, add the settings in
[17-ENVIRONMENT › A hardened baseline](17-ENVIRONMENT.md#a-hardened-baseline):
`SESSION_TTL_HOURS=12`, `API_DOCS_ENABLED=false`, `AGENT_EXECUTOR=off`, your CA
in `compose/certs/`, metrics with a token.

---

## Optional services: profiles

Compose decides which optional services run from `COMPOSE_PROFILES` in `.env`:

| Profile | Service | Use it when |
| --- | --- | --- |
| `bundled-postgres` | PostgreSQL 17 beside the application (`tasksense-postgres`) | You do not bring your own database. The default in `.env.example`. |
| `jira-sync` | The Jira and Confluence sync worker (`tasksense-sync`, `WORKER_ROLE=sync`) | On in `.env.example`. Requires `JIRA_SYNC_RUNNER=external`; without the profile set `JIRA_SYNC_RUNNER=inline` and the API runs the sync itself ([15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-jira-sync-worker)). Jira two-way sync and the Jira/Confluence migrations over the API are being ported; the sync worker is in place and runs them as they arrive — the release notes of your version say what is there. |
| `import-worker` | The import worker (`tasksense-worker`, `WORKER_ROLE=worker`) | Jira backup landings run here. The Jira site-backup (`entities.xml`) import is not yet available in 1.1.0; it follows in a later release. Requires `WORKER_ROLE=api`. |
| `replicas` | `APP_REPLICAS` API containers behind a load balancer, `tasksense-lb` (`compose/docker-compose.replicas.yml`) | One process is not enough ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)). No Redis needed. Requires Docker Compose 2.24.4 or newer. |
| `bundled-redis` | Redis beside them (`tasksense-redis`) | Kept from the previous version; **not used by TaskSense**. Leave it out. |
| `v1-mongo` | The previous version's bundled MongoDB (`tasksense-mongo`, on its volume `tasksense-mongo-data`) | Only during the upgrade from the previous version, to read its data for the import. `upgrade.sh --from-v1` and `import-v1.sh` start and stop it themselves ([08](08-UPGRADE.md#the-import)). |

Comma-separated, e.g. `COMPOSE_PROFILES=bundled-postgres,jira-sync`; empty runs
none of them. The `migrate` service always runs, once, before the application.
On Helm the same choices are `worker.enabled`, `jiraSync.enabled` (on by
default), `automationWorker.enabled`, `replicaCount` — and, always, your own
PostgreSQL: the chart bundles none.

With `replicas`, the scripts run Compose with both files —
`docker compose -f docker-compose.yml -f docker-compose.replicas.yml`. Do the
same by hand: without the second `-f`, Compose sees one `app` container with a
host port and no load balancer.

---

## Trusting your CA

TaskSense makes outbound TLS connections to PostgreSQL, the SMTP relay, the
OIDC provider, object storage, the model gateway and the Jira site. For any of
them with a certificate from your own CA:

**Compose:**

```bash
cat corp-root-ca.pem corp-issuing-ca.pem > compose/certs/corp-ca.pem    # one bundle, several CAs
```

`compose/certs/` is mounted read-only at `/certs` in every container, and the
stack sets `SSL_CERT_DIR=/certs`: **every PEM file in it is trusted in addition
to the system roots**, for every outbound connection. Nothing else to set.
PostgreSQL names its CA in the URL as well, with the path **inside** the
container:

```dotenv
DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
```

`preflight.sh` checks the files exist.

**Helm:** provide the bundle through the chart's `certs` values (an existing
ConfigMap or Secret, or inline files); it is mounted at `/certs` and the chart
sets `SSL_CERT_DIR=/certs`. See
[02-INSTALL-KUBERNETES](02-INSTALL-KUBERNETES.md#private-ca).

`NODE_EXTRA_CA_CERTS` from the previous version is no longer read: put the same file in
`compose/certs/` (or `certs.*`) and it is trusted.

The **LDAP** CA is the exception: it is pasted as PEM text per directory in
Admin → Authentication, with no file and no restart.

Certificates are public; private keys do not belong in `certs/`. TLS for the
address users type is terminated by your reverse proxy, not by TaskSense.

---

## Internal hosts the application calls (`EGRESS_ALLOWLIST`)

Every HTTP(S) address the application requests on someone's behalf is checked
first: the name is resolved, and a private, loopback or link-local address is
refused unless its host is in `EGRESS_ALLOWLIST`. The check is on on-premise
and covers:

- **object storage**: the S3 / MinIO endpoint, the WebDAV base URL;
- webhooks and automation web requests;
- the Jira and Confluence site;
- the model gateway's base URL and Knowledge Base data connections;
- **the OIDC provider**: discovery, the token exchange and userinfo.

On-premise these are internal hosts, so **each one you use must be listed**:

```dotenv
EGRESS_ALLOWLIST=minio.corp.internal,llm-gateway.corp.internal,sso.corp.internal
```

Use the host exactly as it appears in the URL, without scheme or port: a name
(`minio.corp.internal`) or an IP literal (`10.20.30.40`). Without it, Admin →
Storage refuses to save with *"… is on a private or link-local network. Add it
to EGRESS_ALLOWLIST if this is intentional."* Change it with `up -d`, or
`helm upgrade` with `config.egressAllowlist`.

These need **no** allowlist entry by default: PostgreSQL, the SMTP relay and
LDAP / Active Directory. Two switches put the last two under the same check,
for installations whose policy wants every outbound address listed:

| Setting | Default | When on |
| --- | --- | --- |
| `EGRESS_GUARD_SMTP` | off | A mail relay set in Admin → Email delivery on a private address must be in `EGRESS_ALLOWLIST`. |
| `EGRESS_GUARD_LDAP` | off | Every directory in Admin → Authentication on a private address must be in `EGRESS_ALLOWLIST`. |

Both are off because an on-premise relay and directory live on private
addresses; turning one on without listing those hosts stops mail or directory
sign-in. Your firewall or NetworkPolicy still has to let all of them through
(see [18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md), section 2).

---

## Changing a setting

```bash
${EDITOR:-vi} compose/.env
./scripts/preflight.sh
docker compose -f compose/docker-compose.yml up -d     # with replicas: add -f compose/docker-compose.replicas.yml
curl -fsS http://127.0.0.1:3000/api/v1/health
```

Expected: `preflight passed`; Compose recreates only the containers whose
configuration changed; the health check answers `"status":"ok"` within about a
minute. Sessions survive the restart; open live-update streams reconnect on
their own.

On Helm: change the values or the Secret, then
`helm upgrade tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version <installed version> -n tasksense -f my-values.yaml`.

Settings that deserve care:

- **`STORAGE_SECRET`** — changing it makes every stored credential unreadable:
  LDAP bind passwords, SMTP, storage, model providers, webhook secrets. They
  must be re-entered. There is no re-encryption tool. On an upgrade from the previous
  version it must be the previous version's value ([08](08-UPGRADE.md#storage_secret-carries-over)).
- **`APP_URL`** — changing it breaks OIDC until the redirect URI at your IdP is
  updated to match, and changes every link in e-mails already sent.
- **`POSTGRES_PASSWORD`** — only applied when the bundled database volume is
  first created. Changing it in `.env` afterwards locks the application out
  ([10-TROUBLESHOOTING](10-TROUBLESHOOTING.md)).
- **`COMPOSE_PROFILES` / `DATABASE_URL`** — switching between the bundled and
  an external database does not move the data; restore a backup
  ([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md)).
- **`replicas`** — adding or removing the profile changes which container holds
  the port. Apply it with `./scripts/install.sh` rather than a bare
  `docker compose up`: when the profile goes, the scripts stop the load
  balancer, which would otherwise keep the port.

---

## Refused on-premise

`DEPLOYMENT_MODE=onprem` and `APP_ENV=production` are set by the stack.
Together they enable the strict configuration contract, disable the demo
sign-in, close self-registration and turn on the strict security headers. A
configuration copied from a hosted setup fails loudly instead of quietly
reaching a cloud service — `AUTH_DEMO_LOGIN`, `GOOGLE_CLIENT_ID`, `STRIPE_*`
and `RESEND_API_KEY` are rejected at startup.
[17-ENVIRONMENT](17-ENVIRONMENT.md)
