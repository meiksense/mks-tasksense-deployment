# Pre-install checklist

Everything your teams need to prepare **before** the installation window,
in one place: network, DNS and certificates, the reverse proxy, directory and
SSO, mail, the database, sizing, backups, registry access, and who does what.

Almost every failed first install is one of these not being ready on the day —
a firewall rule, a certificate chain, a database account. Work through this
with the network, PKI, directory, database and security teams two weeks ahead;
the install itself then takes an afternoon.

Section 12 is the **deployment profile**: the values to agree in the
kick-off meeting, and the questions still open.

Applies to TaskSense **1.1.0** or later. Upgrading an installation of the
previous version (Node.js + MongoDB)? Read
[08-UPGRADE › Upgrading from the previous version](08-UPGRADE.md#upgrading-from-the-previous-version)
first, and section 7a below.

---

## 1. Platform decision

| Decision | Options | Notes |
| --- | --- | --- |
| Platform | **Docker Compose** on one Linux VM · **Helm** on Kubernetes 1.27+ / OpenShift 4.12+ | Same image, same features. Compose is simpler to operate and restore; choose Helm because you already run a cluster ([00-OVERVIEW](00-OVERVIEW.md#choosing-a-platform)). |
| Database | Bundled PostgreSQL 17 (Compose only) · your own PostgreSQL 17 | For production, your own, with a standby ([16](16-EXTERNAL-DATABASES.md)). Bundled is fine for a pilot and small installations. Helm bundles none. |
| API processes | One · several, 2–20 (no Redis; Helm: `ReadWriteMany` storage or attachments in object storage) | One up to profile L; several from XL ([11-SIZING](11-SIZING.md), [15](15-SCALING-AND-HA.md)). |
| Software delivery | Pull from `registry.meiksense.com` · mirror into Harbor/Nexus · offline bundle | [13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md) |
| Coming from the previous version | A: in place · B: side by side · C: fresh install + Jira re-sync | [08-UPGRADE › Which way](08-UPGRADE.md#which-way-a-b-or-c). An installation that uses the service desk, ITSM or ITAM stays on the previous version for now ([what is not in TaskSense 1.1.0](08-UPGRADE.md#what-is-not-in-tasksense-110)). |
| Jira | Two-way sync and migrations over the API · none | Being ported; the release notes of your version say what is there. The Jira site-backup (`entities.xml`) import is not yet available in 1.1.0. |
| AI features | Off · internal model gateway | Off unless a pilot is approved. Tool-using execution is not available in any case. |

- [ ] Platform agreed
- [ ] Database option agreed
- [ ] One API process or several agreed
- [ ] Delivery path agreed
- [ ] For an upgrade: the way (A, B or C) agreed, and the service desk / ITSM / ITAM question answered

---

## 2. Firewall matrix

Everything not listed can be denied. TaskSense needs **no internet access at
run time**.

### Inbound

| # | From | To | Port | Purpose | Needed |
| --- | --- | --- | --- | --- | --- |
| I1 | User workstations | Reverse proxy / Ingress / Route | 443/tcp | The web interface and API | Always |
| I2 | API clients, CI, MCP workstations | Reverse proxy | 443/tcp | REST and Jira-compatible API with personal access tokens | If used |
| I4 | Mail relay | Reverse proxy, path `/api/v1/inbound-mail/*` only | 443/tcp | Tasks from e-mail | If used |
| I5 | Monitoring (Prometheus, blackbox) | Reverse proxy, `/api/v1/metrics`, `/api/v1/health/*` | 443/tcp | Metrics and probes | Recommended |
| I6 | Reverse proxy host | TaskSense host | 3000/tcp | Only when the proxy is **not** on the TaskSense host (Compose: `BIND_ADDRESS`) | If applicable |
| I7 | Administrators' jump host | TaskSense host | 22/tcp | Operations | Compose |
| I8 | Jira Cloud (Atlassian's webhook senders) | Reverse proxy, path `/api/v1/integrations/jira-sync/webhook/*` only | 443/tcp | Jira two-way sync: changes made in Jira arrive in seconds | If Jira sync |

The bundled PostgreSQL publishes **no** port. The workers publish none either;
their health ports (3100, 3200) are reached only inside the compose network or
the cluster. With the Compose `replicas` profile the load balancer takes the
place of the application on `BIND_ADDRESS:HTTP_PORT`.

### Outbound, from the TaskSense host (or pods)

| # | To | Port | Purpose | Needed |
| --- | --- | --- | --- | --- |
| O1 | Domain controllers (every domain configured) | 636/tcp (LDAPS) | Directory sign-in | If LDAP |
| O2 | OIDC identity provider | 443/tcp | Discovery, token, userinfo (server-to-server) | If OIDC |
| O3 | Your PostgreSQL endpoint — the primary, or the address your failover keeps pointing at it (VIP, DNS name, PgBouncer in session mode) | 5432/tcp (or yours) | The database | Own PostgreSQL |
| O3a | **Every** member of the previous version's MongoDB replica set | 27017/tcp (or yours) | The upgrade import from the previous version (Node.js + MongoDB) — read only, during the upgrade window | Upgrade from the previous version with your own MongoDB |
| O4 | SMTP relay | 25, 587 or 465/tcp | Notifications, invitations, password reset | If mail |
| O5 | Object storage (S3 / MinIO / WebDAV) | 443/tcp | Attachments, if not on the volume | If used |
| O6 | Internal model gateway | 443/tcp (or its port) | AI features | If AI pilot |
| O8 | Webhook receivers (e.g. a SIEM collector) | 443/tcp | Outgoing audit webhooks | If configured |
| O9 | DNS servers | 53/udp+tcp | Name resolution | Always |
| O10 | NTP | 123/udp | Time (TLS and tokens depend on it) | Always |
| O11 | Backup target (NFS 2049, SMB 445, or S3 443) | as applicable | `backup.sh` output | Compose |
| O12 | Log collector / SIEM | as applicable | Shipping container logs | Recommended |
| O13 | Internal registry (Harbor / Nexus) | 443/tcp | Image pulls | If mirrored |
| O14 | `registry.meiksense.com`, `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com` | 443/tcp | Image pulls — **install and upgrade windows only**; none with a mirror or the offline bundle | If pulling directly |
| O15 | Your Jira Cloud site (`<site>.atlassian.net`, Confluence included) | 443/tcp | Jira and Confluence sync: migrations, and the two-way sync reading and writing issues and comments and registering the webhook. **From the sync worker** (on by default), or from the API when `JIRA_SYNC_RUNNER=inline`. Add the host to `EGRESS_ALLOWLIST` ([17](17-ENVIRONMENT.md#12-security-switches)) | If Jira sync |

On Kubernetes, express O1–O13 and O15 as the chart's NetworkPolicy egress
CIDRs (default-deny otherwise) and I1/I5 as the ingress-controller and
monitoring namespaces. Redis is not needed: no rule for it.

- [ ] Inbound rules raised
- [ ] Outbound rules raised, including the PostgreSQL endpoint (and, for an upgrade, **every** member of the previous version's MongoDB)
- [ ] Rules tested from the TaskSense host before the window (`nc -vz <host> <port>`)

---

## 3. DNS and TLS certificate

| Item | Value / requirement |
| --- | --- |
| FQDN | e.g. `tasksense.corp.internal` — becomes `APP_URL`. Changing it later means re-registering the OIDC client. |
| DNS record | A/CNAME to the reverse proxy / ingress VIP |
| Server certificate | Issued by your internal CA; SAN contains the FQDN; full chain (leaf + intermediates) in PEM; key unencrypted for the proxy or in the proxy's HSM/keystore |
| Renewal | Owner and date recorded; the proxy, not TaskSense, holds it |
| CA bundle for TaskSense | One PEM file with your **root and issuing** CAs, used for outbound TLS (PostgreSQL, SMTP, IdP, object storage, gateway): `compose/certs/corp-ca.pem` (Compose) or `certs.*` (Helm), mounted at `/certs`. Every PEM there is trusted in addition to the system roots (`SSL_CERT_DIR=/certs`); PostgreSQL names it in `DATABASE_URL` (`sslrootcert=/certs/corp-ca.pem`) |
| LDAP CA | The CA that issued the domain controllers' certificates, as PEM text — pasted in Admin → Authentication |
| Workstations | Trust your internal CA (browser policy) |

- [ ] FQDN and DNS record created
- [ ] Certificate (full chain) issued and on the proxy
- [ ] CA bundle PEM handed to the installer

---

## 4. Reverse proxy / WAF

TaskSense speaks plain HTTP on port 3000; TLS terminates at your reverse proxy
(nginx, HAProxy, F5) or Ingress/Route. Ready-made: `examples/nginx.conf`,
`examples/Caddyfile`. Whatever the product, it must:

| # | Requirement | Why |
| --- | --- | --- |
| P1 | Forward `Host`, `X-Forwarded-For`, `X-Real-IP`, `X-Forwarded-Proto` on **every** path; append to `X-Forwarded-For`, do not replace it | `TRUST_PROXY` proxy hops are trusted for the client address (rate limits, sign-in lockout) and the scheme — 1 by default, 2 with the Compose `replicas` load balancer; count every further load balancer that appends ([15](15-SCALING-AND-HA.md#trust_proxy-how-many-proxies-to-believe)) |
| P2 | `/api/v1/sync/stream` and `/api/v1/agents/events/stream`: response buffering **off**, read timeout **24 h**, query string passed unchanged | Live updates (server-sent events); the query carries a short-lived ticket |
| P3 | Upload routes (attachments of tasks, documents and tests, and the import routes — the upload locations in `examples/nginx.conf`): a body limit at least the largest file you allow (`STORAGE_MAX_FILE_MB`, `STORAGE_UPLOAD_CEILING_MB`), request buffering **off**, long send/read timeouts | Uploads stream through to the application, which enforces the real per-route limits |
| P4 | Everything else: body limit **25 MB**, read timeout 300 s | JSON bodies are limited to 10 MiB by the application (`HTTP_BODY_LIMIT_BYTES`) |
| P5 | HTTP/1.1 to the upstream with keep-alive; idle upstream connections closed in **under 120 s** | The application closes idle connections at 120 s |
| P6 | Do **not** add CSP, HSTS, X-Frame-Options | The application sets them; two sets contradict |
| P7 | Access log **without query strings** (log the path only) | Defence in depth for the stream/video tickets |
| P8 | WAF: do not inspect/buffer P2 and P3 bodies; expect JSON with Markdown and HTML fragments in task descriptions (common false positives) | |
| P9 | Optional: the I4 path to the mail-relay segment; the I8 path to Atlassian's published webhook ranges | Public-by-design endpoints |

- [ ] Proxy configuration prepared and reviewed
- [ ] WAF exceptions for P2/P3 approved

---

## 5. Identity: LDAPS and OIDC

### Active Directory / LDAP (per domain)

| Item | Example |
| --- | --- |
| LDAPS URL(s) | `ldaps://dc01.corp.internal:636` (two DCs or a VIP) |
| Service account | `CN=svc-tasksense,OU=Service Accounts,DC=corp,DC=internal` — **read-only**, no interactive logon, password rotation process agreed |
| Search base | `DC=corp,DC=internal` |
| User filter | `(sAMAccountName={{username}})`, optionally `(&(…)(memberOf=CN=TaskSense-Users,…))` |
| Groups → roles | Full DNs for `admin`, `lead`, `member`, `viewer` (and `release_manager` if used) |
| Required attribute | `mail` on every user who will sign in — it joins the directory identity to the TaskSense account |
| CA | The DCs' issuing CA, PEM |
| Test users | One per role, for the connection test on the day |

### OIDC (Keycloak / AD FS / Entra ID / Okta)

| Item | Value |
| --- | --- |
| Client | Confidential, authorization-code flow |
| Redirect URI | `https://<FQDN>/api/v1/auth/oidc/callback`, exactly |
| Scopes / claims | `openid profile email`; `email` required and **verified** |
| Issuer URL | e.g. `https://sso.corp.internal/realms/corporate` |
| MFA | Enforced at the IdP (TaskSense has no MFA of its own) |
| Client secret | Delivered through the vault, into `OIDC_CLIENT_SECRET` |

### Break-glass

- [ ] A named administrator for `FIRST_ADMIN_EMAIL`, who will hold a local
      password in the break-glass procedure
- [ ] Session lifetime agreed (`SESSION_TTL_HOURS`, recommendation 12 h)
- [ ] Local password minimum agreed (6–32)

---

## 6. SMTP relay

| Item | Value |
| --- | --- |
| Relay host / port | e.g. `smtp.corp.internal:587` |
| TLS | STARTTLS (587/25) or implicit TLS (465 → `SMTP_SECURE=true`); certificate from your internal CA (covered by the CA bundle) |
| Authentication | Account or IP-based relay permission for the TaskSense host |
| Sender | `EMAIL_FROM`, e.g. `TaskSense <tasksense@corp.internal>`, allowed by the relay |

- [ ] Relay permits the TaskSense host and sender

---

## 7. PostgreSQL (if you provide it)

Skip with the bundled PostgreSQL (Compose). With Helm, or your own database on
Compose, the DBA prepares:

| Item | Requirement |
| --- | --- |
| Version | PostgreSQL **17** (16 is not tested) |
| Database | `tasksense` (or an agreed name, in `DATABASE_URL`), UTF-8 |
| Account | `tasksense`, its own, never shared: owns the database (or has `CREATE` on it and its schema), so the migrations can create and change their tables ([16](16-EXTERNAL-DATABASES.md#what-tasksense-needs-from-the-database)) |
| Extensions | `citext`, `pg_trgm`, `fuzzystrmatch` (all in contrib). The first migration creates them; on a managed or locked-down server where the account may not, a DBA creates them in the database first. `pg_stat_statements` recommended for diagnostics, optional |
| Connections | **Session mode only**: directly, or PgBouncer with `pool_mode = session`. Transaction or statement pooling is **not supported** ([16](16-EXTERNAL-DATABASES.md#connection-pooling-and-pgbouncer)) |
| Connection budget | `max_connections` covers every API process × (`DB_MAX_CONNS` + 7) and every worker × (`DB_MAX_CONNS` + 2) at most — 27 per API process and 22 per worker by default ([16](16-EXTERNAL-DATABASES.md#the-connection-budget)) |
| TLS | On; server certificate from your internal CA with a SAN matching the host in the URL; `sslmode=verify-full` |
| Availability | A standby and a failover mechanism (operator, Patroni, managed service), behind one endpoint that always points at the primary ([15](15-SCALING-AND-HA.md)) |
| Sizing | Small / medium / large in [11-SIZING](11-SIZING.md#postgresql); `shared_buffers` ≈ 25 % of RAM |
| Encryption at rest | Encrypted storage — TaskSense does not encrypt business content |
| Backups | DBA policy (base backups + WAL archiving for point-in-time recovery) **in addition to** `backup.sh` / the Helm CronJob, or those as the primary ([07-BACKUP-DR](07-BACKUP-DR.md#your-own-postgresql)) |
| Monitoring | DBA's usual tooling (a PostgreSQL exporter); TaskSense exports its pool metrics |

- [ ] Database, account and extensions created; `DATABASE_URL` handed over through the vault
- [ ] TLS tested from the TaskSense host (`psql "postgres://tasksense@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=corp-ca.pem" -c 'select version()'`)
- [ ] The pooler, if any, confirmed to be in session mode
- [ ] `max_connections` covers the [budget](16-EXTERNAL-DATABASES.md#the-connection-budget): API processes at most × (`DB_MAX_CONNS` + 7), plus the workers

Redis is **not** needed. The Redis settings are kept exactly as in the previous
version, but TaskSense does not use Redis.

---

## 7a. The previous version's MongoDB (upgrading from it only)

Skip for a new installation. An upgrade from the previous version (Node.js +
MongoDB) copies the data from its MongoDB into PostgreSQL; the importer only reads MongoDB and never writes to
it ([08-UPGRADE › The import](08-UPGRADE.md#the-import)).

| Item | Requirement / question |
| --- | --- |
| Which MongoDB | The previous version's bundled container (Compose: the `v1-mongo` profile starts it on the same `tasksense-mongo-data` volume — nothing to prepare) · your own replica set (`MONGODB_URI` from the previous version) |
| Network | From the TaskSense host or the import Job to **every** member (O3a), for the upgrade window |
| Account | The previous version's application account works; the import needs only to read its database |
| A backup of the previous version | Taken by the upgrade first (`upgrade.sh`, or `upgrade.backupMongo` on Helm — that needs the previous version's backups PVC, else take your own) |
| Rehearsal | A copy restored somewhere to rehearse on, and who reads the import's reports |
| STORAGE_SECRET | The **same value as in the previous version** ([08](08-UPGRADE.md#storage_secret-carries-over)) |

- [ ] The previous version is on a 1.1.x release, best its last one, 1.1.6 (from
      1.0, go to 1.1.6 first with its own deployment files). 1.1.6 → TaskSense
      1.1.0 is a supported upgrade although the number is lower.
- [ ] The service desk, ITSM and ITAM are not in use (otherwise stay on the
      previous version for now)
- [ ] The previous version's `STORAGE_SECRET` located in the vault
- [ ] Rehearsal scheduled

---

## 8. Sizing and storage

| Item | Value |
| --- | --- |
| Users (accounts / concurrently active) | ____ / ____ |
| Profile | S / M / L / XL — [11-SIZING](11-SIZING.md) (XL is an estimate) |
| TaskSense host | vCPU ____ · RAM ____ GB · OS ____ |
| API processes | ____ (Helm: `replicaCount` or autoscaling min / max ____; Compose: `APP_REPLICAS`) |
| Data volume (Kubernetes, several API pods) | `ReadWriteMany` storage class ______ — or attachments in object storage |
| Docker data root (`/var/lib/docker`) on its own volume | ____ GB = images + attachments + PostgreSQL (bundled) + backups kept on the host |
| PostgreSQL (own) | small / medium / large — vCPU ____ · RAM ____ GB · disk ____ GB SSD |
| Upgrade from the previous version | room for its backup the upgrade takes, and for its MongoDB volume kept until you remove it; import time measured on the rehearsal: ____ |
| Jira sync worker (on by default) | the size of an API process (a limit of 1–2 GiB) — or turn it off |
| Attachments growth | ____ GB/year — or object storage |

- [ ] Host provisioned to the profile
- [ ] Data volume and PostgreSQL sized

---

## 9. Backup and disaster recovery

| Item | Target / value |
| --- | --- |
| RPO | **24 h** (nightly `backup.sh`) — narrower with DBA point-in-time recovery of your own PostgreSQL |
| RTO | **1 h** (provision + install + restore) — confirm by rehearsal |
| Backup target | Off-host: ____ (NFS / backup appliance / S3) |
| Encryption of archives | GPG key owner: ____ (archives contain the configuration, `STORAGE_SECRET` included, unless taken with `--no-config`) |
| Retention | ____ days (recommendation 30, monthly copies colder) |
| `STORAGE_SECRET` | Stored in vault ____, separately from the archives |
| Restore rehearsal | Date ____, on a scratch VM; result recorded |
| Who restores | ____ |

- [ ] Backup target mounted on the TaskSense host
- [ ] Rehearsal scheduled before go-live

---

## 10. Registry access or air-gap

| Path | You prepare |
| --- | --- |
| Direct pull | Outbound O14 during windows; Docker daemon proxy if used |
| Harbor / Nexus mirror | A project/repository; a robot account for pushes; pulls from the TaskSense host (O13); image scanning policy. Mirror `postgres` too (and `mongo` for an upgrade from the previous version) |
| Offline bundle | A transfer process into the secure zone; `cosign` and `oras` on the internet-side machine |

In every case:

- [ ] Pull-only registry robot account received from Meiksense (username `robot$<customer>` + token)
- [ ] `cosign` installed where artefacts are verified
- [ ] cosign key fingerprint compared out-of-band with Meiksense

---

## 11. Who does what

| Task | Infrastructure | Network | PKI | Directory / IdP team | DBA | Security | Application owner | Meiksense |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| VM / cluster, OS, Docker | **R** | | | | | | | advises |
| Firewall rules, DNS | | **R** | | | | A | | provides matrix |
| Server certificate, CA bundle | | | **R** | | | | | |
| Reverse proxy / WAF | **R** | R | | | | A | | provides config |
| LDAP service account, groups | | | | **R** | | | C | |
| OIDC client, MFA policy | | | | **R** | | A | | |
| PostgreSQL database, account, extensions, session-mode pooling, TLS, standby, backups | | | | | **R** | | | advises |
| The previous version's MongoDB access for the upgrade import | | R | | | **R** | | C | advises |
| Registry robot account, licence key | | | | | | | C | **R** |
| `.env` / values, install, first admin | C | | | | | | **R** | supports |
| Backups, restore rehearsal | **R** | | | | R | A | C | supports |
| Security review, pentest | | | | | | **R** | C | answers questions |
| Upgrades | C | | | | C | A | **R** | release notes |
| Support | | | | | | | C | **R** — no remote access; diagnostics archive only |

R = responsible, A = approves, C = consulted. Meiksense has **no remote access**
to your environment; support works from the redacted output of
`./scripts/collect-diagnostics.sh`.

---

## 12. Deployment profile

To agree in the kick-off meeting. The right-hand column is for your values.

| Parameter | Options / default | Our recommendation | Your value |
| --- | --- | --- | --- |
| Deployment model | Compose (one Linux VM) · Helm (OpenShift / Kubernetes) | Compose for the pilot; OpenShift if you standardise on it | ☐ Compose ☐ Helm — host / cluster: ______ |
| Version | `TASKSENSE_VERSION` ≥ 1.1.0 | The current release | version ____ · commit ______ |
| Coming from the previous version | A in place · B side by side · C fresh + Jira re-sync; service desk / ITSM / ITAM in use → stay on the previous version | A, after a rehearsal | ☐ new install ☐ A ☐ B ☐ C · rehearsal date: ______ |
| PostgreSQL | Bundled `postgres:17-alpine` (Compose) · your own (17, TLS + CA, own account, session-mode connections) | Your own with a standby, TLS, disk encryption | ☐ bundled ☐ own: endpoint ______ · TLS ☐ · standby ☐ · disk encryption ☐ |
| TLS termination and address | Reverse proxy (nginx / HAProxy / F5) or Route / Ingress; issuing CA; `APP_URL` | | proxy: ______ · CA: ______ · `https://______` |
| Sign-in | LDAP directories (one or more forests, group → role); OIDC (Keycloak / AD FS / Entra, MFA at the IdP); local break-glass admin; registration closed | LDAPS + OIDC for MFA, break-glass local admin | directories: ______ · LDAPS ☐ · OIDC: ______ · registration off ☐ · break-glass ☐ |
| Role mapping | AD group → admin / lead / member / viewer / release_manager | | admin: ______ · lead: ______ · default: ______ |
| Session policy | `SESSION_TTL_HOURS` (default 720); password minimum (default 6) | **12 h**; minimum 12 for local accounts | TTL __ h · minimum __ |
| AI — knowledge mode | Off · internal gateway (base URL, model) | Off until a pilot is approved | ☐ off ☐ gateway: ______ · model: ______ |
| AI — tool-using execution | Not available (`AGENT_EXECUTOR=off`, no sandbox ships) | off | off |
| AI — dispatcher | `AGENT_DISPATCHER` on / off; max concurrent | off without a pilot | ☐ on ☐ off · max __ |
| MCP / external AI clients | Not used · read-only PAT pilot · full | Not used, or read-only pilot | ☐ no ☐ pilot: ______ |
| E-mail | SMTP relay (host, port, TLS, CA), `EMAIL_FROM`; or in-app only | Relay with STARTTLS | relay: ______ · port __ · ☐ STARTTLS ☐ 465 |
| Attachments | Local volume (default) · S3 / MinIO · WebDAV; size limit; an internal store's host in `EGRESS_ALLOWLIST` | Volume for the pilot; object storage for production | ☐ volume ☐ store: ______ · allowlisted ☐ · limit __ MB |
| Integrations | Inbound mail, outgoing webhooks (SIEM), `EGRESS_ALLOWLIST` | Only what is used; allowlist minimal | mail: ______ · allowlist: ______ |
| Jira | Two-way sync and migrations over the API — being ported; check the release notes of your version. A sync account and API token, the projects to bind, whether Jira may call the webhook path (I8) | A dedicated Jira account; webhook on | site: ______ · account: ______ · projects: ______ · webhook ☐ |
| Jira sync worker | On (default: `jira-sync` profile with `JIRA_SYNC_RUNNER=external`; Helm `jiraSync.enabled: true`) · off (the API runs the sync) | On; off only on a host with no room, or on `ReadWriteOncePod` storage | ☐ on ☐ off |
| Monitoring | `METRICS_ENABLED` + `METRICS_TOKEN`; Prometheus; alert rules (`examples/prometheus-alerts.yaml`); a PostgreSQL exporter | On | scrape: ______ · alert channel: ______ |
| Logging / SIEM | Container logs → SIEM; audit export or webhook; retention | JSON logs; audit via webhook or periodic export | SIEM: ______ · retention __ days · audit export: ______ |
| Backup | Nightly `backup.sh` / CronJob, encryption, off-host, quarterly restore test; PITR of your own PostgreSQL | RPO 24 h / RTO 1 h | schedule: ______ · RPO __ h · RTO __ h · owner: ______ |
| Network | Ingress 443; egress per section 2; Helm NetworkPolicy | Default-deny egress | egress list approved ☐ · NetworkPolicy ☐ |
| API processes | 1 · 2–20 (no Redis; Helm: `ReadWriteMany` or object storage; Compose: one host, `replicas` profile) | 1 up to profile L; several from XL | ☐ 1 ☐ ____ · connection budget checked ☐ |
| Upgrades | Stop–migrate–start (default) · rolling, Helm only, for releases marked rolling-safe | Stop–migrate–start in a change window | ☐ change window ☐ rolling where safe |
| Registry / air-gap | `registry.meiksense.com` pull-only robot account · Harbor mirror · offline bundle; cosign | Harbor mirror | ☐ registry.meiksense.com ☐ Harbor: ______ ☐ offline · cosign ☐ |
| Licence | `tsl_…` key, installed in Admin → Licence after the first sign-in: organisation, seats, expiry | | seats __ · expiry ______ |
| Support and SLA | Channel, response times (critical / high / medium), release cadence, vulnerability notice | | channel: ______ · SLA: ______ |
| Pentest / audit | Your pentest environment and window; third-party report | | date: ______ · report: ☐ yes ☐ no |

### Questions to settle before the install

1. **PostgreSQL ownership.** Does the DBA team run it (a standby, failover,
   disk encryption, their backups and point-in-time recovery)? May the
   TaskSense account own its database and create the three extensions, or
   does a DBA create them first? Is there a pooler in front, and can it run in
   session mode? Is the bundled PostgreSQL acceptable for the pilot only?
2. **Users.** How many accounts, and how many concurrently active? This decides
   the sizing profile.
3. **Coming from the previous version (Node.js + MongoDB).** Which way — in
   place, side by side or a fresh install with a Jira re-sync? Are the service
   desk, ITSM or ITAM in use (then the installation stays on the previous
   version until a later release)? When is the
   rehearsal, and who reads the import's reports?
4. **AI.** Is there an internal model gateway (vLLM / Ollama / LiteLLM), which
   models, an OpenAI-compatible endpoint? Is egress to a cloud provider ruled
   out? Knowledge mode only?
5. **MCP and external AI clients.** Allowed at all; if so, read-only tokens and
   the internal gateway only?
6. **MFA.** Is IdP MFA through OIDC sufficient, or will LDAP be the only path
   (then no MFA)?
7. **Audit.** Required retention; which events must reach the SIEM (sign-ins,
   permission changes, agent runs)?
8. **Jira.** Is the two-way sync or a migration over the API needed, and is it
   in the version you install? The site-backup import is not yet available in
   1.1.0.
9. **Sessions and passwords.** Your standard for session lifetime and local
   password policy; must directory deactivation cut existing sessions
   immediately (today: at session expiry)?
10. **Backup and DR.** Who owns backups and restores (infrastructure vs DBA), the
    archive encryption key, and whether RPO 24 h / RTO 1 h meet your
    classification for this system.
11. **Reverse proxy and WAF.** Which product fronts TaskSense, and can it meet
    P2–P5 (unbuffered streams, unbuffered uploads, long timeouts)? How many
    proxies append to `X-Forwarded-For` before TaskSense (`TRUST_PROXY`)?
12. **Delivery.** Harbor mirror or offline bundle; the image scanning policy and
    who signs off findings; the cosign fingerprint exchange.
13. **Incidents.** Contact and escalation channels on both sides; aligning
    vendor patch releases with your change windows.
