# Licensing

What a licence is, how you install it, what it changes, and what happens when
it lapses.

The short version: it is one line you paste into **Admin → Licence**, it is
checked on your own hardware, and **nothing about it can stop you reaching your
data**.

**Which release does what:**

- **Releases after 1.1.0:** the licence is installed from the Admin panel, kept
  in the database and applied within a minute on every server — no
  configuration file, no restart. `LICENSE_KEY` in the configuration is still
  read while no licence has been installed from the panel, so an upgrade keeps
  the licence you have.
- **TaskSense 1.1.0:** the licence is the `LICENSE_KEY` line in the
  configuration, read once at startup.

**Upgrading from the previous version** (Node.js + MongoDB) **or from 1.1.0:**
keep your `LICENSE_KEY` line. It is the same key, verified the same way; there
is nothing to request or re-issue. When convenient, paste it into Admin →
Licence (below) and remove the line.

---

## Without a licence

The instance runs. Two limits apply:

| | Free | Licensed |
| --- | --- | --- |
| People with accounts | **10** | as many as the licence says, or unlimited |
| Automation rule runs | **500 per calendar month** | unlimited |

Everything else is the same software: boards, sprints, the docs knowledge base,
reporting, LDAP and OIDC sign-in, backups, the API, the audit log. There is no
feature behind the licence — only those two numbers.

## Getting one

Email **info@meiksense.com** with the organisation the licence is for and how
many people will have accounts. You will receive a single line that starts with
`tsl_`:

```
tsl_eyJvcmciOiJFeGFtcGxlIENvcnAiLCJwbGFuIjoicHJv…
```

The key is not a password, but it cannot be revoked (below): keep it with your
other secrets, not in a ticket or a wiki page.

## Installing it

After the installation is up, the first administrator signs in. Until a licence
is installed, **Admin → Overview** says so, with a button to the licence page.

1. Open **Admin → Licence** (on-premise installations, administrators only).
2. Paste the line, or **Upload a file** that holds it. Line breaks and spaces
   added by an e-mail client are ignored.
3. Select **Check**. Nothing is saved yet. The page shows what the licence says:
   the organisation it is issued to, the plan, the seats, the date it ends and
   the days left. It also says when something needs a second look — the licence
   is issued to another organisation, it ends earlier than the one in force, or
   it allows fewer seats than are in use.
4. Select **Apply licence**. It is in force on the server you are using at
   once, and on every other server of the installation within 30 seconds. No
   restart.

A licence that does not verify, or that has already expired, cannot be applied;
the page says why. Each licence it replaces is kept under **Previous
licences**, and every change is recorded in the audit log.

That is the whole process. There is no account to create, no portal to sign in
to, and nothing to install on the servers.

### With `LICENSE_KEY` instead

Installations set up before the Admin page existed, or that prefer
configuration, can keep the licence as the `LICENSE_KEY` line: in
`compose/.env` applied with `docker compose -f compose/docker-compose.yml up -d`,
or as the `LICENSE_KEY` key of the Secret the chart reads, followed by
`helm upgrade`. It is read at startup, and only while no licence has been
installed from the Admin page — **a licence installed from the page wins**.
Admin → Licence shows which one is in force ("Installed here" or "LICENSE_KEY in
the server's environment").

## How it is checked

The key is two parts: a payload and an Ed25519 signature. The payload is your
organisation's name, a seat count and an optional expiry date. The signature is
made with a private key that never leaves us, and verified against a public key
compiled into the image you are already running.

**Verification is local.** No activation server, no phone-home, no usage
reporting, no update check. An air-gapped installation validates its licence the
same way one with internet access does, because neither one uses the network for
it. `docs/06-SECURITY.md` describes how to confirm that rather than take our word
for it.

The payload is signed, not encrypted — you can read it. **Check** on Admin →
Licence shows it. From the shell, for a key in `compose/.env`:

```bash
p=$(grep '^LICENSE_KEY=' compose/.env | sed 's/^LICENSE_KEY=tsl_//' | cut -d. -f1 | tr '_-' '/+')
while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done
printf '%s' "$p" | base64 -d; echo
```

Expected — your organisation, seats and expiry:

```json
{"org":"Example Corp","plan":"pro","seats":200,"exp":"2027-08-01"}
```

(The key is `tsl_<payload>.<signature>`, both base64url; the second and third
lines turn the payload into the padded alphabet `base64 -d` reads.)

You should be able to see what you were sold. What nobody can do is change a
number in it: altering the payload breaks the signature, and the instance falls
back to free-tier limits.

## When it expires

Nothing is locked, nothing is deleted, and nobody is signed out.

The two limits above come back. Your data, your history, your attachments and
your integrations are untouched and fully accessible — an expired licence is a
billing state, not a kill switch.

A renewal is a new key: paste it into Admin → Licence and apply it (or replace
the `.env` line, on an installation that keeps it there). Email
**info@meiksense.com** before the date on the key.

## Going over the seat count

On-premise, **nothing is blocked**. If your organisation grows past the number on
the licence, people keep signing in and working; the overage is reported so that
we can settle it in a renewal rather than at somebody's sign-in prompt.

You can see it three ways:

```bash
curl -s -H "Authorization: Bearer <token>" \
  http://127.0.0.1:3000/api/v1/team/seats
```

Expected, for example:

```json
{"used":210,"limit":200,"plan":"pro","over":10}
```

- **Admin → Licence** and **Admin → Plan & billing** show seats used against the
  licence
- **`tasksense_seats_over_limit`** in the Prometheus metrics — `0` while within
  it. [09-MONITORING](09-MONITORING.md) has an alert for it
- The **application log** repeats the licence line daily

## Checking the state

**Admin → Licence** shows the licence in force, where it came from and the ones
it replaced. From the shell (an administrator's token):

```bash
curl -s -H "Authorization: Bearer <token>" \
  http://127.0.0.1:3000/api/v1/licence | jq '{source, licence}'
```

or, on any release:

```bash
curl -s -H "Authorization: Bearer <token>" \
  http://127.0.0.1:3000/api/v1/billing/status | jq .licence
```

| `state` | What it means | What to do |
| --- | --- | --- |
| `absent` | No licence installed (and no `LICENSE_KEY` set) | Free-tier limits apply. Nothing is wrong |
| `valid` | Verified | `expiresInDays` counts down; `null` means perpetual |
| `expired` | Verified, but the date has passed | Renew. Free-tier limits are in force |
| `invalid` | Present, signature does not verify | Usually a key copied short. It must start with `tsl_` and include everything after it. Admin → Licence refuses such a key before it is applied |

The same four states appear in the log at startup and once a day after that, in
Admin → Licence and Admin → Plan & billing, and as the `tasksense_license_*`
metrics.

## Questions we get asked

**Does the licence tie the software to one machine?**
No. There is no hardware binding and no instance count. Restoring a backup onto
new hardware, standing up a test environment, running several API replicas, or
moving to a new host needs nothing from us.

**Does anything about our usage reach you?**
No. Nothing in a running installation contacts us, licence included — see
`docs/06-SECURITY.md`, which is written for a security review.

**Can a licence be revoked remotely?**
No, and this follows from the above: an instance that never calls us cannot be
told anything. A licence is good until the date inside it.

**Is the registry robot account the same thing?**
No. The robot account controls *downloading the image*; the licence controls the two
limits. They are independent — see `docs/13-REGISTRY-ACCESS.md`.
