# Sign-in: Active Directory, LDAP and SSO

How to connect TaskSense to your identity provider. Applies to **TaskSense
1.1.0** and later.

Whatever you configure, **keep at least one local administrator account**. An
identity-provider outage should not lock you out of your own installation.

| Method | Configured in | Restart needed |
| --- | --- | --- |
| Active Directory / LDAP | the application — Admin → Authentication | no |
| OIDC (Keycloak, AD FS, Entra ID, Okta) | `compose/.env` / Helm values and Secret | yes |
| Local passwords | always on unless an admin turns them off | — |
| Session lifetime, password minimum | `SESSION_TTL_HOURS`; Admin → Security | no (Admin), yes (`.env`) |

What to ask your directory and IdP teams for, before the install window:
[18-PRE-INSTALL-CHECKLIST](18-PRE-INSTALL-CHECKLIST.md#5-identity-ldaps-and-oidc).

> **Upgrading from the previous version (Node.js + MongoDB): sign-in is
> unchanged.** The directories in Admin →
> Authentication, the `OIDC_*` variables, local passwords, sessions and
> personal access tokens all carry over as they are stored. Nobody is signed
> out and nobody has to reset a password. The one condition is
> `STORAGE_SECRET`: the LDAP bind passwords were sealed under the previous
> version's value and open in TaskSense 1.1.0 only under the same one
> ([08-UPGRADE](08-UPGRADE.md#storage_secret-carries-over)).

---

## Active Directory / LDAP

The common case for an on-premise installation, and the one to start with if you
run AD.

**LDAP is configured inside the application, not in `.env`.** There are no
`LDAP_*` environment variables: a workspace administrator opens
**Admin → Authentication** and manages the directories there — several
independent domains if the organisation has them (head office and each
subsidiary's own forest), tried in order at every sign-in. Bind passwords are
stored AES-256-GCM encrypted (keyed off `STORAGE_SECRET`), the CA certificate
is pasted as PEM text (no file on the server, no mount), every directory has a
live **Test connection** that runs the same code sign-in does, and a save
applies at the next sign-in — no restart, no container access.

### Getting to the screen on a fresh install

1. Set `FIRST_ADMIN_EMAIL` in `.env` (the wizard asks for it). First boot
   creates that account **without a password**.
2. Open TaskSense, choose **Create account** with that email and set a
   password — this claims the bootstrap admin. (The register form stays
   visible until the claim happens, even though self-registration is closed
   by default on-premise.)
3. Go to **Admin → Authentication**, add your directories, run each one's
   **Test connection**, save.

### What TaskSense does at sign-in

1. Binds as a read-only service account.
2. Searches for the user with the filter you supply.
3. Binds **as that user** with the password they typed — this is the only thing
   that checks it. No password is stored locally, so a compromised TaskSense
   database yields no directory credentials.
4. Reads their group membership and maps it to a role.
5. First sign-in creates the account on the spot, in the installation's single
   workspace. There is ONE login form: people type an email **or** a directory
   username — the directories are tried first, the local account is the
   fallback.

A directory that does not answer is skipped for 30 seconds, so one domain's
outage does not make every other domain's staff wait for its timeout.

### What you need from your directory team

| | Example |
| --- | --- |
| An `ldaps://` URL | `ldaps://dc01.corp.internal:636` |
| A read-only service account | `CN=svc-tasksense,OU=Service Accounts,DC=corp,DC=internal` |
| The subtree to search | `DC=corp,DC=internal` |
| Your issuing CA, as PEM text | contents of `corp-ca.pem` |
| Two groups, for admins and users | `CN=TaskSense-Admins,OU=Groups,DC=corp,DC=internal` |

All of it goes into the Admin → Authentication form. Use `ldaps://` — the
application refuses plain `ldap://` on-premise unless the directory's
lab-only "allow an insecure connection" switch is set.

Directories need no `EGRESS_ALLOWLIST` entry unless you turn on
`EGRESS_GUARD_LDAP`
([04-CONFIGURATION](04-CONFIGURATION.md#internal-hosts-the-application-calls-egress_allowlist)).

### Choosing the user filter

`{{username}}` is replaced with what the user typed, escaped so it cannot alter
the query.

| Directory | Filter | Users sign in with |
| --- | --- | --- |
| Active Directory | `(sAMAccountName={{username}})` | `jdoe` |
| Active Directory, by email | `(userPrincipalName={{username}})` | `jdoe@corp.internal` |
| Either, accepting both | `(\|(sAMAccountName={{username}})(userPrincipalName={{username}}))` | either |
| OpenLDAP / 389DS | `(uid={{username}})` | `jdoe` |

Restrict it if you do not want every directory account to have access:

```
(&(sAMAccountName={{username}})(memberOf=CN=TaskSense-Users,OU=Groups,DC=corp,DC=internal))
```

### Group to role mapping

Semicolon-separated `<group DN>=<role>` in the directory's "group to role
mapping" field. Roles: `admin`, `lead`, `member`, `viewer`, or any custom role
you have defined.

Re-read at **every** sign-in. Removing someone from a group in AD drops their
access at their next login, with no action in TaskSense. The corollary: role
changes made inside TaskSense to a directory-managed account do not persist —
manage those accounts through your directory.

Someone in several mapped groups gets the most privileged of them. Someone in
none signs in with the default member role; add `(memberOf=…)` to the filter if
they should not sign in at all.

### Testing it

Use the directory's own **Test connection** button: it signs in as the service
account, and — given a real username, optionally with that user's password —
also checks the filter, the attributes, and the resolved role, end to end.
Nothing is saved by a test. To cross-check from the host first:

```bash
ldapsearch -H ldaps://dc01.corp.internal:636 \
  -D "CN=svc-tasksense,OU=Service Accounts,DC=corp,DC=internal" -W \
  -b "DC=corp,DC=internal" "(sAMAccountName=jdoe)" mail displayName memberOf
```

If that returns the user, TaskSense will find them too. Sign-in activity lands
in the application log:

```bash
docker compose -f compose/docker-compose.yml logs app | grep -i ldap
```

### When it does not work

| Symptom | Cause |
| --- | --- |
| "The directory is not reachable" | Service account credentials, or the host/port. The Test connection result names the actual reason. |
| "clear text" refusal | The server URL uses `ldap://`. Use `ldaps://` (or, for an isolated lab only, the insecure switch). |
| Certificate errors | The pasted CA is missing or the wrong one. Paste the issuing CA's PEM into the directory's CA field. |
| "Invalid username or password" for a user you know exists | The filter does not match them. Run Test connection with their username. |
| Everyone signs in as a plain member | The group → role mapping's DNs do not match. Copy them exactly from `ldapsearch` output — the whole DN, not the `CN`. |
| "Your directory account has no email address" | The entry has no `mail` attribute. Email is how TaskSense joins the directory identity to a local record. Change the email attribute field if yours uses another. |
| "… is on a private or link-local network" | `EGRESS_GUARD_LDAP` is on and the directory's host is not in `EGRESS_ALLOWLIST`. Add it, or turn the switch off. |
| Directory sign-in silently stopped after an upgrade or a `STORAGE_SECRET` change | Stored bind passwords can no longer be decrypted; the log says `stored bind password cannot be decrypted — was STORAGE_SECRET changed?`. Put the previous `STORAGE_SECRET` back, or re-enter the passwords in Admin → Authentication. |

---

## OIDC — Keycloak, AD FS, Entra ID, Okta

One configuration covers all of them; only the issuer URL differs. OIDC is the
way to get **multi-factor authentication** — it is enforced by your IdP, not by
TaskSense.

### 1. Register the client at your IdP

| | Value |
| --- | --- |
| Client type | Confidential, authorization-code flow |
| Redirect URI | `https://tasksense.corp.internal/api/v1/auth/oidc/callback` — exactly `<APP_URL>/api/v1/auth/oidc/callback` |
| Scopes | `openid`, `profile`, `email` |
| Claims | `email` is **required** — it is how the identity is joined to a TaskSense account. Issue only verified addresses: TaskSense does not check `email_verified` |

### 2. Configure TaskSense

```dotenv
OIDC_ISSUER=https://sso.corp.internal/realms/corporate
OIDC_CLIENT_ID=tasksense
OIDC_CLIENT_SECRET=<from your IdP>
OIDC_REDIRECT_URI=https://tasksense.corp.internal/api/v1/auth/oidc/callback
OIDC_LABEL=Sign in with corporate account
EGRESS_ALLOWLIST=sso.corp.internal          # the IdP is an internal host
```

On Helm, `OIDC_CLIENT_SECRET` goes in the Secret, the rest in values.

Discovery, the token exchange and the userinfo call are server-to-server HTTPS
requests, and they go through the same outbound check as every other request
the application makes. An IdP on an internal address must therefore be in
`EGRESS_ALLOWLIST`
([04-CONFIGURATION](04-CONFIGURATION.md#internal-hosts-the-application-calls-egress_allowlist)).
If its certificate is issued by your own CA, put the CA file in
`compose/certs/` (Helm: `certs.*`); every PEM there is trusted
([17-ENVIRONMENT](17-ENVIRONMENT.md#7-trusting-your-certificate-authority)).

Apply with `docker compose -f compose/docker-compose.yml up -d`.

### 3. Verify

```bash
curl -s https://sso.corp.internal/realms/corporate/.well-known/openid-configuration | head -c 200
```

Expected, from the TaskSense host: JSON starting with `{"issuer":"https://sso.corp.internal/realms/corporate"`.
Then open TaskSense: the sign-in page shows the `OIDC_LABEL` button; sign in
with it and you land on the board.

Register `OIDC_REDIRECT_URI` at the provider **exactly** as written, including
scheme and trailing path. A mismatch is the single most common failure, and the
error page comes from the IdP, not from us.

Issuer URLs:

| Provider | Issuer |
| --- | --- |
| Keycloak | `https://<host>/realms/<realm>` |
| AD FS | `https://<host>/adfs` |
| Entra ID (Azure AD) | `https://login.microsoftonline.com/<tenant-id>/v2.0` |
| Okta | `https://<org>.okta.com` |

> Entra ID is a cloud service. An installation with no route to the internet
> cannot use it; use AD FS, Keycloak or LDAP against your on-premise directory
> instead.

Known simplifications of the OIDC implementation — no PKCE, identity read from
the userinfo endpoint — are listed in
[06-SECURITY](06-SECURITY.md#known-limitations).

---

## Local passwords

Available unless an administrator turns the method off in
Admin → Authentication (directory-only installations). **Self-registration is
closed by default on-premise**: accounts come from the directory, from an
admin invite, or from the one bootstrap exception — `FIRST_ADMIN_EMAIL`, whose
unclaimed account keeps the register form reachable until its password is set.
An admin can reopen self-registration on the same screen. Password
requirements are set in Admin → Security (minimum length, 6–32 characters);
the policy applies to new accounts as well as to password changes. There is no
complexity or history rule — directory accounts follow your AD policy instead.

"Forgot password?" works for local accounts only when SMTP is configured: a
single-use link valid for one hour. Without mail, an administrator sets a
password in Admin → Users.

Ten failed sign-ins for one identifier within 15 minutes lock that identifier
until the window has passed; sign-in routes are also limited to ten requests a
minute per client address. Both counters are kept in PostgreSQL, so they hold
across every API process and survive a restart.

### Sign-in codes by e-mail

Optional, and off: Admin → Authentication → Sign-in verification can require a
code sent by e-mail after the password, separately for directory sign-in and
for e-mail + password sign-in, and optionally only for the people listed. It
needs a working e-mail channel and is refused without one. It is a second step
by e-mail, not a replacement for your IdP's MFA.

---

## Sessions

| | |
| --- | --- |
| `SESSION_TTL_HOURS` | How long a sign-in lasts. Default **720** (30 days). **Recommended: 12** — `.env.example` and the chart set it. |
| Admin → Security → Session lifetime | Overrides the environment value for the workspace, without a restart. Empty follows the server default; `0` means never. |
| Admin → Security → sign everyone out | Ends every session except yours — use it after shortening the lifetime, because sessions issued before a lifetime applied carry no expiry. |

A disabled directory account cannot sign in again, but a session it already
has lives until it expires. The session lifetime is therefore your
deprovisioning delay; set it to what your access-control policy allows.

---

## Personal access tokens

For scripts and integrations rather than people. Created by each user in their
profile, scoped, with an optional expiry. Only a SHA-256 hash is stored; the
token is shown once. Tokens made in the previous version keep working after the upgrade.

```bash
curl -H "Authorization: Bearer tsk_..." https://tasksense.corp.internal/api/v1/tasks
```

---

## Not supported

- **SAML 2.0** — if your IdP only speaks SAML, raise it before signing. OIDC
  covers Keycloak, AD FS 2016+, Entra ID and Okta.
- **SCIM provisioning** — accounts are created on first sign-in and their role
  follows directory group membership. There is no push from your IdP, so a
  disabled directory account cannot sign in, but an existing session survives
  until it expires. Set `SESSION_TTL_HOURS` accordingly (recommended: 12).
- **Multi-factor authentication inside TaskSense** — get it from your identity
  provider by signing in through OIDC. The optional e-mailed sign-in code above
  is the only second step TaskSense itself offers.
