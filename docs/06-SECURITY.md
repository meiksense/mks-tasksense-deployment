# Security

Written for a security review. It describes what the software does, where the
boundaries are, and how to verify the claims rather than take them on trust.
Where something is *not* implemented, it says so.

Applies to **TaskSense 1.1.0** and later, and these deployment files. TaskSense
1.1.0 is the same product as the previous version (Node.js + MongoDB) with a new
server — written in Go, on PostgreSQL 17 instead of MongoDB.
The web interface, the API, the sign-in methods and the stored credential
formats are unchanged; what changed for a reviewer is below.

- [What runs, and where it can reach](#what-runs-and-where-it-can-reach)
- [Verifying "no external calls"](#verifying-no-external-calls)
- [Authentication](#authentication)
- [Sessions and URL tickets](#sessions-and-url-tickets)
- [Authorisation and tenancy](#authorisation-and-tenancy)
- [Data at rest and in transit](#data-at-rest-and-in-transit)
- [Outbound requests and SSRF](#outbound-requests-and-ssrf)
- [AI features and the agent executor](#ai-features-and-the-agent-executor)
- [API documentation endpoints](#api-documentation-endpoints)
- [Audit and logging](#audit-and-logging)
- [Containers and supply chain](#containers-and-supply-chain)
- [Hardening checklist](#hardening-checklist)
- [Known limitations](#known-limitations)
- [Reporting a vulnerability](#reporting-a-vulnerability)

---

## What runs, and where it can reach

Every TaskSense process is the same image, `registry.meiksense.com/tasksense/mks-tasksense`,
running the same program, `tasksense-worker`; `WORKER_ROLE` decides what it
does.

| Process | Command | Listens on | Talks to |
| --- | --- | --- | --- |
| **API** (`app`) | `tasksense-worker`, `WORKER_ROLE=all` (or `api` beside an import worker) | port 3000; Compose publishes it on `127.0.0.1:3000` for your reverse proxy | PostgreSQL; whatever you configure — directory, IdP, SMTP, object storage, model gateway, webhook targets |
| **migrate** (one-shot) | `tasksense-migrate up` | nothing | PostgreSQL; exits after the schema is current |
| **Sync worker** (on by default) | `tasksense-worker`, `WORKER_ROLE=sync` | port 3100: `/live` and `/ready` only | PostgreSQL; the Jira / Confluence site, once one is connected |
| **Import worker** (optional) | `tasksense-worker`, `WORKER_ROLE=worker` | port 3200: `/live` and `/ready` only | PostgreSQL; the data volume |
| **Automation worker** (Helm, optional) | `tasksense-worker`, `WORKER_ROLE=automation` | port 3200: `/live` and `/ready` only | PostgreSQL; the targets of rules' web requests |
| **PostgreSQL** (Compose, optional) | `postgres:17-alpine` | nothing published; internal Compose network only | nothing |
| **MongoDB 7** (Compose profile `v1-mongo`, upgrade only) | `mongo:7`, on the previous version's volume | nothing published | nothing; read by the importer during the upgrade from the previous version (Node.js + MongoDB), then stopped |

The API serves both the REST API and the web interface from one port: one
origin, no cross-origin requests, no second web server.

**Nothing calls out to the vendor.** There is no telemetry, no licence
activation server, no update check and no crash reporting. The licence is an
Ed25519-signed token verified locally against a public key compiled into the
image.

On-premise the application sends a Content-Security-Policy that limits
scripts, styles, fonts, images, media and connections to the installation's
own origin (`default-src 'self'`, `connect-src 'self'`, `frame-ancestors
'none'`), so a browser will not fetch anything from a third party even if a
page named one. Check it from the proxy:

```bash
curl -sI https://tasksense.corp.internal/ | grep -i content-security-policy
```

The image has no shell, so it cannot be searched from inside. To read the web
bundle, copy it out:

```bash
id=$(docker create registry.meiksense.com/tasksense/mks-tasksense:1.1.0)
docker cp "$id":/app/web ./tasksense-web && docker rm "$id"
grep -ohrE "https://[a-zA-Z0-9._-]+" ./tasksense-web | sort -u
```

Network rules for the whole installation, in and out:
[18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md#2-firewall-matrix).

---

## Verifying "no external calls"

Do not take the claim on faith. Run the installation with the internet removed
and watch the wire.

```bash
# 1. Install from the offline bundle onto a host with no route out
#    (docs/13-REGISTRY-ACCESS.md#no-route-out-air-gapped).
# 2. Capture everything that is not local traffic, and use the product:
#    sign in, create tasks, upload a file, open reports, run a backup.
sudo tcpdump -i any -n 'not net 10.0.0.0/8 and not net 172.16.0.0/12 and not net 192.168.0.0/16 and not host 127.0.0.1'
```

Expected: nothing, for as long as you care to watch.

A lighter check on a normal host — block the application user's egress except
to private ranges and confirm the product still works end to end:

```bash
sudo iptables -I OUTPUT -m owner --uid-owner 1001 ! -d 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16 -j REJECT
```

---

## Authentication

| Method | How the password is checked | Notes |
| --- | --- | --- |
| Active Directory / LDAP | The directory, by binding **as the user** | No password stored locally. LDAPS only |
| OIDC (Keycloak, AD FS, Entra ID, Okta) | The identity provider | Authorization-code flow; MFA comes from the IdP |
| Local e-mail and password | scrypt hash in the database | Self-registration closed on-premise; keep one as a break-glass account |
| Personal access tokens | SHA-256 hash of the token | For scripts and integrations; scoped, optional expiry |

An optional second step by e-mailed code can be required at sign-in (Admin →
Authentication → Sign-in verification); it needs a working mail channel. SAML
and SCIM are **not implemented** ([known limitations](#known-limitations)).

The formats are those of the previous version — the password hashes, session and token hashes
and sealed credentials are carried over as stored by the upgrade, so nobody is
signed out and no password has to be reset.

### Directory sign-in, in detail

Directory settings live in the application (Admin → Authentication), not in
`.env`. Bind passwords are stored AES-256-GCM encrypted, keyed off
`STORAGE_SECRET`, and never returned by any endpoint. At sign-in:

1. Bind as the read-only service account.
2. Search for the user with the configured filter. The username is RFC 4515
   escaped first, so `*)(objectClass=*` cannot rewrite the filter.
3. Bind **as the user** with the password they typed — the only thing that
   verifies it. The application never stores or sees a password hash for a
   directory account.
4. Read group membership and map it to a role.

Behaviours worth knowing:

- **An empty password is refused before the directory is contacted.** An LDAP
  bind without a password is an *unauthenticated* bind, which most directories
  answer with success.
- **"No such user" and "wrong password" return the same message** — no
  account enumeration.
- **A filter matching two entries is refused** rather than binding as the
  first.
- **`ldap://` is rejected** on-premise unless the directory's lab-only
  "allow an insecure connection" switch is set.
- **Several independent directories** are tried in order; one domain's outage
  does not lock out the others.
- **Enabling a directory requires a passed connection test**, and a
  configuration that would disable every sign-in method is refused.
- **Group membership is re-read at every sign-in.** Removing someone from a
  directory group takes effect at their next sign-in; a disabled directory
  account cannot sign in again. An existing session lives until it expires —
  hence a short `SESSION_TTL_HOURS`.

### Brute force

- Sign-in routes are rate-limited to **10 requests a minute per client
  address** (the proxy's `X-Forwarded-For`, `TRUST_PROXY` hops trusted — 1 by
  default, 2 behind the Compose `replicas` load balancer).
- Independently, **10 failed sign-ins for one identifier within 15 minutes**
  lock that identifier for the rest of the window (HTTP 429) — counted whether
  or not the account exists, so the lock does not reveal which accounts do. A
  successful sign-in clears it.
- Both counters live in PostgreSQL, so every API process shares them and a
  restart of a process does not reset them. Directory accounts are also
  subject to your AD lockout policy.

---

## Sessions and URL tickets

- **Opaque bearer tokens**, held in the browser's local storage. Not JWTs,
  no cookies — so no CSRF surface. Only the SHA-256 hash is stored server-side,
  so revocation is immediate.
- **Lifetime: `SESSION_TTL_HOURS`**, default 720 hours (30 days). **Set 12 for
  production** — `.env.example` and the chart do. A workspace policy in
  Admin → Security overrides it. Sessions issued before a lifetime applied
  carry no expiry and are ended with Admin → Security → sign everyone out.
  There is no idle timeout and no refresh token.
- Twenty concurrent sessions per account; the oldest is evicted beyond that.
- A suspended member is refused at once, with every session and token they
  hold; changing a password ends every session on that account.

**URL tickets.** `EventSource` (the two live-update streams) and `<video src>`
cannot send an `Authorization` header, so those routes authenticate from the
query string. The query string never carries the session: the browser mints a
**ticket** — random bytes — from its header-authenticated session, scoped to
one use:

| Scope | Routes | Lifetime |
| --- | --- | --- |
| `stream` | `/api/v1/sync/stream`, `/api/v1/agents/events/stream` | 60 seconds (one connect; a reconnect mints a new one) |
| `media` | attachment playback and downloads | 1 hour |

Tickets are stored in PostgreSQL by their hash, with the credential they stand
for encrypted AES-256-GCM under a key derived from the ticket itself, so the
table — or a backup of it — opens nothing on its own. A ticket is resolved
against its session at the moment it is used, so signing out, suspension or a
password change makes every ticket that session minted worthless. What reaches
a proxy log or a `Referer` is therefore a value that expires within the hour
and opens only those routes — and the example proxy configurations do not log
query strings at all.

---

## Authorisation and tenancy

Deny by default: every route requires authentication unless explicitly marked
public (sign-in, health, version, the web interface, and the token-addressed
endpoints below). A second guard checks the caller's role against the
per-workspace permission matrix (editable in Admin → Roles & permissions), plus
space permission schemes, issue security levels and the token's scope ceiling
— a personal access token can never do more than its owner.

Data is scoped to the caller's workspace. On-premise runs a **single
workspace**: everyone who signs in joins it; self-service tenant creation is
off. There is no demo-data reset route.

**Token-addressed public endpoints**, by design without a session because your
systems or your users' mail clients call them:

| Path | Credential |
| --- | --- |
| `/api/v1/inbound-mail/<token>` | the token in the path (stored as a SHA-256 hash) |
| `/api/v1/automation/hooks/<token>` | the token in the path (stored as a hash) |
| `/api/v1/meetings/answer/<token>`, `/api/v1/meetings/ics/<token>` | a signed link from a meeting e-mail |
| invite links | the invite token |
| `/api/v1/metrics` | `METRICS_TOKEN`; answers 404 while metrics are off |

If you do not use inbound mail or automation hooks, block those paths at the
proxy; if you do, allow them only from the mail relay or the calling system's
segment.

---

## Data at rest and in transit

**In transit.**

| Hop | Protection |
| --- | --- |
| Browser / API client → reverse proxy | Your TLS certificate. The application sends HSTS (2 years, `includeSubDomains`), a same-origin Content-Security-Policy, `X-Frame-Options: SAMEORIGIN` with `frame-ancestors 'none'`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: strict-origin-when-cross-origin` |
| Proxy → application | Plain HTTP on loopback (Compose) or the cluster network |
| Application → directory | LDAPS, certificate verified against the CA pasted per directory |
| Application → PostgreSQL | TLS when `DATABASE_URL` says `sslmode=verify-full`, verified against `sslrootcert=/certs/…`. The bundled container is on the internal Compose network without TLS |
| Application → SMTP, IdP, object storage, model gateway, Jira | TLS, verified against the system roots plus every PEM in `/certs` (`SSL_CERT_DIR`) |

**At rest.** Two layers, and they are different:

| Data | Protection |
| --- | --- |
| Stored credentials — LDAP bind passwords, the SMTP relay password, object-storage keys, model-provider keys, outgoing-webhook signing secrets, Jira API tokens | AES-256-GCM; one key per purpose, derived with scrypt from `STORAGE_SECRET`. Same format as the previous version |
| Local passwords | scrypt, per-account salt |
| Session tokens, personal access tokens, URL tickets, password-reset tokens, inbound-mail and automation-hook tokens | SHA-256; the token itself is never stored |
| **Everything else** — tasks, documents, comments, attachments, audit history | **Not encrypted by the application** |

That last row matters. Business content is stored as ordinary PostgreSQL rows
and ordinary files. If your policy requires encryption at rest, provide it
underneath: encrypted volumes for the database and the data volume (LUKS /
dm-crypt, encrypted storage classes, your DBAs' encrypted storage), and an
object store that encrypts. On your own PostgreSQL that is your DBAs' layer.

`STORAGE_SECRET` must be at least 32 characters; on-premise the application
refuses to start without it. There is no re-encryption tool: rotating it means
re-entering the stored credentials. On an upgrade from the previous version it must be
its value, or every credential above stops opening
([08-UPGRADE](08-UPGRADE.md#storage_secret-carries-over)). Back it up
separately from the backups that contain it.

---

## Outbound requests and SSRF

Some URLs are supplied by users rather than operators — webhook targets, a
Jira site, a model provider's address, an object-storage endpoint. Each is a
request the server makes from inside your network. Every such request is
checked:

- The **address actually dialled** is judged, not the name
  (`evil.example.com` can have an A record of `127.0.0.1`): the check runs on
  the connection itself, so a name that resolves differently a second time
  gains nothing.
- Private, loopback, link-local and carrier-grade-NAT ranges are refused —
  including `169.254.169.254`, the cloud metadata endpoint.
- Only `http` and `https`; redirects are re-checked at every hop, dropping
  credentials when the origin changes.
- `EGRESS_ALLOWLIST` re-opens named internal hosts, so reaching a self-hosted
  Jira, MinIO, model gateway or IdP is a decision recorded in configuration.
  A listed host is dialled as named.

Covered: object storage, webhooks and automation web requests, the Jira and
Confluence site, model providers, Knowledge Base data connections and the OIDC
provider. Not covered: PostgreSQL, and — unless you turn on
`EGRESS_GUARD_SMTP` / `EGRESS_GUARD_LDAP` — the SMTP relay and the LDAP
directories, which reach only the hosts you configured
([04-CONFIGURATION](04-CONFIGURATION.md#internal-hosts-the-application-calls-egress_allowlist)).
**Enforce egress at the network layer too** — a firewall on the VM, or the
chart's NetworkPolicy — with the list in
[18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md#2-firewall-matrix).

---

## AI features and the agent executor

The AI features are off unless an administrator connects a model provider.
Point them at a gateway inside your network; nothing is sent to us. Prompts
contain task text; they do not contain credentials or attachments.
[12-AI-MODELS](12-AI-MODELS.md)

Every agent result lands as a **draft in a review lane**: a person with the
`approve_agent_work` permission (lead and admin by default) accepts it.
Starting runs (`run_agents`) and approving them are separate permissions.

**The agent executor — running agent tasks with shell and file tools — is not
available.** It would need an isolated sandbox runtime, and none ships with
TaskSense, and TaskSense contains no execution backend at all. `AGENT_EXECUTOR=off` is
the only supported value:

- any other value is logged as an error at startup and execution stays off;
- `preflight.sh` fails on any other value; the wizard and the Helm chart never
  set anything but `off`.

What remains is "knowledge mode": planning, decomposition, descriptions,
acceptance criteria — a single structured completion per step, no tools.

---

## API documentation endpoints

| Path | What | Default |
| --- | --- | --- |
| `/api-docs` | The API reference: the endpoint list, `openapi.json` and the integration guides | Reachable without sign-in while `API_DOCS_ENABLED` is on — the application's default. `API_DOCS_ENABLED=false`, the value in `.env.example` and the chart, answers `404` for everything under it |
| `/docs` | The product guide | Reachable without sign-in |

The previous version's interactive API browser at `/api/v1/swagger` is not
served; the API reference at `/api-docs` replaces it.

Neither grants access — every API call still needs a credential — but a
reference publishes the API surface. If your policy treats it as
reconnaissance, keep `API_DOCS_ENABLED=false`, or limit `/api-docs` (and
`/docs`) to an internal segment at the proxy; `examples/nginx.conf` and
`examples/Caddyfile` show how.

---

## Audit and logging

**Audit trail.** Changes to tasks, documents, epics, sprints, releases, users,
settings and the other administered objects are recorded with actor, object,
field, old value, new value and time, in the `history` table. The
application offers no route to edit or delete it. Administrative actions —
role changes, suspensions, security policy, sign-in settings, revoked sessions
and tokens — are included. Automation runs and agent runs keep their own
trails. Each history row is written in the same transaction as the change it
records.

**Application logs.** `LOG_FORMAT=json` (the on-premise default): one object
per line on stdout. Every request gets an id, returned as `X-Request-Id` (a
sane id sent by the proxy is kept), so proxy and application logs correlate.
The request log records method, path, status, size and duration — **no
headers, no bodies and no query strings**. The database URL is logged with its
password replaced.

The request log does record the **path** as requested, and the inbound-mail,
automation-hook and meeting-answer routes carry their token in the path.
Treat the application log as sensitive, or mask those path segments in your
log shipper.

What is missing is listed under [known limitations](#known-limitations):
sign-in events and client addresses are not in the audit trail. SIEM
integration: [09-MONITORING](09-MONITORING.md#logs).

`scripts/collect-diagnostics.sh` bundles logs and configuration for support
with every secret replaced by `<redacted>`. Review the archive before sending
it — logs contain user names, task titles and request paths.

---

## Containers and supply chain

**Runtime hardening.**

- **Distroless static** base: the runtime image holds the TaskSense binaries
  (`/app/bin`), the built web interface (`/app/web`) and CA roots — no shell,
  no package manager, no interpreter, no compiler, no source.
- Runs as **UID 1001, GID 0**, files owned by group 0, so OpenShift's
  arbitrary UIDs work unmodified. **Read-only root filesystem**; writable
  only: `/app/data` (the data volume: uploads, backups, upload staging) and
  `/tmp` (a small tmpfs or emptyDir).
- The container health check is `tasksense-healthcheck`, a binary in the
  image — there is no `curl` or `sh` to run one.
- **Compose:** read-only root filesystem, `cap_drop: ALL`,
  `no-new-privileges`, `/tmp` as a small tmpfs; memory and CPU limits; log
  rotation.
- **Helm:** `runAsNonRoot`, `seccompProfile: RuntimeDefault`,
  `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, all capabilities
  dropped; runs under OpenShift's `restricted-v2` SCC unmodified; its own
  ServiceAccount with no API token mounted; an optional default-deny
  NetworkPolicy.

Without a shell, `docker exec … sh` and `kubectl exec … -- sh` do not work.
That is deliberate. The tools in the image run by name, for example
`docker compose -f compose/docker-compose.yml exec app tasksense-migrate version`.

**What we publish, and how to check it.**

| | |
| --- | --- |
| Signatures | Images, the Helm chart and the offline bundle's `SHA256SUMS` are signed with cosign (key-based). `cosign.pub` is on the public releases page; compare its fingerprint with the one we give you out-of-band. |
| `scripts/verify-signature.sh` | Checks the bundle's checksum **and** signature, and **fails closed** when cosign is missing. |
| SBOM and provenance | CycloneDX SBOM (`sbom.cdx.json` in the offline bundle) and build provenance, both as attestations on the image. |
| Platforms | `linux/amd64` and `linux/arm64`. |
| Vulnerability scan | Trivy, fixable CRITICAL and HIGH findings, `trivy-report.json` in the offline bundle. It reports rather than blocks the release; re-scan in your registry and gate on it if your policy requires. |

```bash
cosign verify --key cosign.pub registry.meiksense.com/tasksense/mks-tasksense:1.1.0
./scripts/verify-signature.sh tasksense-onprem-1.1.0.tar.gz
```

The image and the bundle are private in the registry; access is a per-customer,
pull-only robot account whose token can be revoked at any time
([13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md)).

---

## Hardening checklist

Before going live:

- [ ] Image (and chart) signature verified; key fingerprint compared out-of-band
- [ ] `STORAGE_SECRET` generated with `openssl rand -base64 32` (or, on an upgrade, the previous version's value), stored in the vault separately from the backups
- [ ] `POSTGRES_PASSWORD` generated (bundled), or a dedicated PostgreSQL account that owns only the `tasksense` database, over TLS (`sslmode=verify-full`)
- [ ] `compose/.env` mode `600`, owned by the service account, in no repository (`preflight.sh` warns)
- [ ] TLS on the reverse proxy with a certificate your clients trust; proxy logs without query strings
- [ ] `BIND_ADDRESS=127.0.0.1`, or the proxy's interface plus a firewall rule
- [ ] `SESSION_TTL_HOURS=12` (or your policy)
- [ ] `API_DOCS_ENABLED=false`, or `/api-docs` restricted at the proxy if your policy requires it
- [ ] `AGENT_EXECUTOR=off`; `AGENT_DISPATCHER=off` unless an AI pilot is approved
- [ ] `OWNER_EMAILS` empty
- [ ] `EGRESS_ALLOWLIST` empty, or only hosts you intend
- [ ] Every directory in Admin → Authentication on `ldaps://`, CA pasted, insecure switch off
- [ ] At least one local administrator with a strong password, in the break-glass procedure
- [ ] Your CA files in `compose/certs/` (Helm: `certs.*`) instead of any "skip verification" setting
- [ ] Egress limited at the network layer (firewall / NetworkPolicy)
- [ ] `LOG_FORMAT=json`, logs shipped to the SIEM with the path tokens masked; audit export or webhook in place
- [ ] `METRICS_TOKEN` generated; metrics scraped from the monitoring segment only
- [ ] Backups scheduled off-host, encrypted, *and a restore rehearsed* ([07-BACKUP-DR](07-BACKUP-DR.md))
- [ ] Helm: `networkPolicy.enabled: true`, with egress to PostgreSQL narrowed to where it runs

---

## Known limitations

Stated plainly, so they are not discovered during an audit:

1. **Business content is not encrypted at rest by the application.** Use
   encrypted storage underneath.
2. **No SAML, no SCIM.** OIDC and LDAP only. Deprovisioning is by directory
   status and group membership at the next sign-in; an existing session lives
   until it expires.
3. **No multi-factor authentication inside TaskSense** beyond the optional
   e-mailed sign-in code. Get MFA from your IdP through OIDC.
4. **The audit trail has gaps:** sign-ins, sign-outs and failed sign-ins are not
   recorded, and no record carries the client IP or user agent. There is no
   retention setting and no built-in export to syslog. Compensate with the
   request log, the proxy's access log, and a periodic export or webhook.
5. **OIDC is simplified:** no PKCE, identity read from the userinfo endpoint
   rather than a locally verified ID token, `email_verified` not checked —
   accounts are linked by e-mail. Low practical risk against your own IdP over
   HTTPS when it only issues verified addresses.
6. **Invite tokens are stored as issued** in the database (short-lived,
   single-use), and the **request log carries the path tokens** of the
   inbound-mail, automation-hook and meeting-answer routes. Protect database
   dumps and logs accordingly.
7. **`STORAGE_SECRET` cannot be rotated in place** — rotation is re-entering
   the stored credentials.
8. **PostgreSQL, the SMTP relay and the LDAP directories are outside the
   outbound guard** by default (the last two can be put under it). Enforce
   egress at the network.
9. **Every API process depends on PostgreSQL.** Availability comes from
   restarts, several API replicas and your PostgreSQL's own failover; while
   the database is unreachable the whole service is unavailable
   ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).
10. **No IP allowlist inside the application.** Enforce at the proxy or
    firewall.
11. **Uploaded files are not virus-scanned.** Restrict extensions in
    Admin → Storage, or scan at the proxy (ICAP) or on the volume.
12. **The licence cannot be revoked remotely** — an instance that never calls
    us cannot be told anything. Protect the licence key like a secret; only
    the admin role can see or install it (Admin → Licence).
13. **No agent executor.** Tool-using agent execution needs a sandbox that
    does not ship; it is off and cannot be turned on.

---

## Reporting a vulnerability

Privately, not as a public issue: **security@meiksense.com**. Include the version
(`curl https://<your-host>/api/v1/version`), what you observed, and how to
reproduce it. We acknowledge within two business days and aim to ship a fix
for a confirmed critical issue within five. Details: [SECURITY.md](../SECURITY.md).
