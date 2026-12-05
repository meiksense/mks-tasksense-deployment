# Upgrading and rolling back

Two different things are called an upgrade here.

**From one release of TaskSense 1.1.0 or later to the next** — a new image
over the same PostgreSQL database:

```bash
git pull                       # 1. the deployment files first — always
./scripts/upgrade.sh 1.2.0     # 2. backup, migrate, start, verify
```

**From the previous version (Node.js + MongoDB) to TaskSense 1.1.0** — a new
application on a new database. TaskSense 1.1.0 runs on PostgreSQL instead of
MongoDB, so the upgrade moves your data across with an importer, and you
choose one of three ways to do it. Both lines number their releases 1.1.x:
going from the previous version's 1.1.6 to TaskSense 1.1.0 is this upgrade,
although the number is lower. Read
[Upgrading from the previous version](#upgrading-from-the-previous-version) in
full before you plan it.

**Two facts everything below follows from:**

- **Migrations only go forward.** A release can change the shape of the data;
  going back is not a "down" migration. Putting the older image back does not
  put the older data back.
- **So a real rollback is a restore.** From 1.1.0 on it is the version you
  upgraded from *plus* the backup taken just before the upgrade: `upgrade.sh`
  takes that backup, records it, and `rollback.sh` restores it. From TaskSense
  1.1.0 back to the previous version (Node.js + MongoDB) it is that
  installation and its MongoDB, which the upgrade never changes.

---

## Upgrading from one release to the next

On Docker Compose expect a short outage: every API process of the old version
stops before the new one starts. Typically a minute or two, plus migration
time on a large database. Tell users, and use a change window.

On Kubernetes, a release marked **rolling-safe** in its notes is replaced pod
by pod without an outage ([Rolling updates](#rolling-updates)); one that is
not is upgraded with `Recreate`. Neither needs Redis.

### Before you upgrade

- [ ] Read the release notes for every version between yours and the target —
      <https://github.com/meiksense/mks-tasksense-deployment/releases>.
- [ ] Confirm last night's backup exists, is a plausible size, and is off the
      host.
- [ ] Look for new settings: compare `compose/.env` with the new
      `compose/.env.example` (below).
- [ ] If the release notes say the reverse-proxy configuration changed,
      update it from `examples/` in the same window.
- [ ] For a minor or major version: rehearse on a restored copy first.

New settings since your `.env` was written:

```bash
comm -13 <(grep -oE '^[A-Z_]+' compose/.env | sort -u) \
         <(grep -oE '^#?[A-Z_]+=' compose/.env.example | tr -d '#=' | sort -u)
```

Expected: a list of variable names your `.env` does not set yet. Every one has
a safe default; read its entry in [17-ENVIRONMENT](17-ENVIRONMENT.md) and decide.

### Docker Compose

#### 1. Refresh the deployment files

```bash
cd /opt/mks-tasksense-deployment
git pull                         # or: git fetch --tags && git checkout v1.2.0
```

Releases change these files too — the compose stack, the scripts, the
examples. Skipping this step upgrades the image but leaves you on the old
scripts.

#### 2. Run the upgrade

```bash
./scripts/upgrade.sh 1.2.0
```

What it does, in order:

1. **Preflight** against the target version. A blocking problem stops the
   upgrade before anything has changed.
2. **Fetches the new image** — pulls it, or loads it with `--offline` — while
   the old version is still serving.
3. **Pre-builds the new version's large indexes**, still while the old
   version is serving: `tasksense-migrate prebuild` from the new image
   ([Large indexes](#large-indexes-built-before-the-outage)). For most
   releases it has nothing to do and says so at once.
4. **Stops the application and the workers** — with the `replicas` profile,
   every API container — then takes a **backup**
   (`backups/tasksense-pre-upgrade-<timestamp>.tar.gz`: a `pg_dump` of the
   database, bundled or your own, the data volume and the configuration).
   Nothing writes after it is taken, so it is exact. If the backup fails, the
   installed version is started again and nothing has changed.
5. **Records the rollback point** in `.previous-version`: the version it
   upgrades from and which backup belongs to it.
6. **Switches `TASKSENSE_VERSION`** and runs the new version's **migrations**
   (the one-shot `migrate` service, `tasksense-migrate up`).
7. **Starts the new version** and waits for its health check.

It ends by printing the version it verified, the path of the pre-upgrade
backup, and the command that goes back. Then check:

```bash
curl -s http://127.0.0.1:3000/api/v1/version
curl -s http://127.0.0.1:3000/api/v1/health
```

Expected: `{"version":"1.2.0","commit":"…","builtAt":"…","service":"tasksense-api"}`,
and `"status":"ok"`, `"database":"up"`, `"schema":{"state":"ok","version":…}`.

Sign in, open a board, open a document, download an attachment. Watch the log
for a few minutes:

```bash
docker compose -f compose/docker-compose.yml logs -f app
```

With the `replicas` profile, name both files
(`-f compose/docker-compose.yml -f compose/docker-compose.replicas.yml`); the
log then interleaves every replica, each line prefixed with its container.
Compose has no rolling update: the `replicas` topology upgrades with the same
stop–backup–migrate–start window as one process.

#### Large indexes: built before the outage

Each migration runs in one transaction. An index a release adds to a large
table — tasks, comments, history, worklogs, the search tables — built inside
that transaction holds every write to the table until the commit, and on a
large database it is most of the migration's time. So a release marks such
indexes, and `upgrade.sh` builds them first, with `CREATE INDEX
CONCURRENTLY`, while the old version is still serving:

- **Nobody waits on it.** Users keep working; the build reads every row of
  the tables it indexes, so their writes are a little slower, not held. It
  waits, in turn, for transactions that were already running when it
  started: a long one — a `pg_dump` of the database in progress — delays its
  last phase until it ends.
- **The migration then skips them** — it creates them with `CREATE INDEX IF
  NOT EXISTS`, under the same names and definitions — and takes seconds.
- **It is safe to run again.** The indexes it finished stay; one left
  half-built by an interruption is dropped and built again on the next run.
  `tasksense-migrate up` drops such a leftover itself as well, so a migration
  never keeps an index that was not finished.
- **A fresh database has nothing to pre-build**: every new install, and the
  upgrade from the previous version (Node.js + MongoDB), whose PostgreSQL
  database is new.

What to plan for, as an example — a database of 2 million tasks and 10
million comments, and a release that adds four search indexes over the task
titles, descriptions and comments:

| | |
| --- | --- |
| Time | About an hour, while users work. It reads each table it indexes twice and waits for running transactions between its phases, so it takes about twice as long as the same indexes built inside the migration — about 30 minutes, which on Docker Compose is 30 more minutes of outage. |
| Free disk on the database | About 2 GB for the indexes, and about as much again of write-ahead log while they build — kept longer where WAL is archived or replicated, until it is shipped. |
| The migration afterwards | Under a second for those indexes. |
| Writes while it runs | None waits for it. They are slower while it competes for CPU and disk: on the test machine a task edit's 95th percentile went from about 60 to about 120 ms, a comment's from about 30 to about 75 ms. |

A release that has such indexes says so in its release notes, with its own
estimate. To see what one would build, and on which tables, without changing
anything (the old version keeps running):

```bash
cd compose
TASKSENSE_VERSION=1.2.0 docker compose --env-file .env run --rm -T migrate \
  tasksense-migrate prebuild -dry-run
```

`--no-prebuild` skips the step: the migrations then build the indexes
themselves, while the application is stopped. The pre-upgrade backup is taken
after the pre-build, so it contains the new indexes; restoring it — a rollback
— rebuilds them with the rest, and the older version ignores them.

#### Which versions you can go to

| From → to | |
| --- | --- |
| Patch (`1.1.0 → 1.1.1`) | Directly. |
| Minor, skipping some (`1.1.1 → 1.4.0`) | Directly. Every migration in between runs, in order, in the `migrate` step. Read every release note in between. |
| The previous version (Node.js + MongoDB) → TaskSense 1.1.0 and later | Only with `--from-v1` — [Upgrading from the previous version](#upgrading-from-the-previous-version). Refused without it. Starts from the previous version's 1.1.x (best its last release, 1.1.6); `1.1.6 → 1.1.0` is allowed although the number is lower. |
| Older than what is installed | **Refused.** Use `rollback.sh` — going down is a restore, not an upgrade. |
| Below 1.1.0 | **Refused** by `preflight.sh`: "older than these deployment files support (1.1.0+, PostgreSQL)". Releases below 1.1.0 are the previous version's and run from its own deployment files. |

#### If it fails

`upgrade.sh` tells you which of these happened, and does not claim more than
is true:

| What failed | State afterwards | What it does |
| --- | --- | --- |
| The pre-build of the new indexes | Nothing was stopped: the installed version is still serving. The indexes it finished stay (the installed version ignores them) | Stops the upgrade. Fix the cause — usually free disk on the database — and re-run; or `--no-prebuild`. |
| Before the migration (preflight, backup, pulling the image) | The database is untouched | Starts the installed version again. Fix the cause and re-run. |
| The migration, or the new version's start, **after** migrations ran | The database has the new shape; the old version cannot be trusted on it | **Restores the pre-upgrade backup and the version it upgraded from.** Because the application was stopped before the backup, this loses nothing. |

A migration that fails half-way leaves the schema marked **dirty**:
`GET /api/v1/health` answers `503`, and `tasksense-migrate version` prints
`dirty=true`. The restore above is the clean way out; fixing it by hand is in
[10-TROUBLESHOOTING](10-TROUBLESHOOTING.md).

Before rolling back a version that **started but misbehaves**, collect
diagnostics first, so the problem can be fixed rather than only avoided:

```bash
./scripts/collect-diagnostics.sh
```

---

## Rolling back

```bash
./scripts/rollback.sh
```

Goes back to the version in `.previous-version` **and restores the backup
`upgrade.sh` took just before upgrading** (it shows which, and asks; `--yes`
for automation). It takes a safety backup of the current state first, so the
rollback itself is recoverable. The result is the installation exactly as it
was before the upgrade. `./scripts/rollback.sh 1.1.0` names the version
explicitly; it refuses a version newer than the installed one, and one below
1.1.0 (that is the previous version, Node.js + MongoDB, which runs from its own
deployment files).

> **Everything written after the upgrade is lost by a rollback** — tasks,
> comments, uploads made on the new version. That is what "restore the
> pre-upgrade backup" means. Roll back soon, or not at all; after a day of
> work, fixing forward is usually better.

Putting only the older image back over a migrated database is not a
rollback: the older version's `migrate` step does not know the newer schema
version and stops. Restore the backup.

After the upgrade from the previous version (Node.js + MongoDB), `rollback.sh`
goes back to **the previous version** instead —
[Rolling back to the previous version](#rolling-back-to-the-previous-version).

---

## Air-gapped upgrades

On a machine with internet, fetch and verify the new bundle exactly as for the
first install ([13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md#no-route-out-air-gapped)):

```bash
echo '<TOKEN>' | oras login registry.meiksense.com -u 'robot$example-corp' --password-stdin
oras pull registry.meiksense.com/tasksense/mks-tasksense-offline:1.2.0
./scripts/verify-signature.sh tasksense-onprem-1.2.0.tar.gz
```

Carry it in. On the server, unpack it **over** the existing installation
directory — that refreshes the deployment files and the `images/` directory,
and keeps what is yours (`compose/.env`, `compose/certs/`, `backups/`,
`.previous-version`), none of which the bundle contains:

```bash
cd /opt/mks-tasksense-deployment
tar xzf /path/to/tasksense-onprem-1.2.0.tar.gz --strip-components=1
./scripts/upgrade.sh 1.2.0 --offline
```

The bundle's single top-level directory is `tasksense-onprem-<version>/`, which
is what `--strip-components=1` removes.

Or mirror the new images into your registry first
([13-REGISTRY-ACCESS](13-REGISTRY-ACCESS.md#mirroring-into-your-own-registry))
and upgrade normally.

---

## Kubernetes and OpenShift

```bash
helm upgrade tasksense oci://registry.meiksense.com/tasksense/charts/tasksense \
  --version 1.2.0 -n tasksense -f my-values.yaml
```

The chart version is the application version. What happens:

1. **Pre-upgrade hooks:** with backups enabled,
   `migrations.backupBeforeUpgrade` dumps the database (`pg_dump -Fc`) to the
   backup PVC; then the migration Job runs `tasksense-migrate prebuild` in an
   init container — the new release's large indexes, built `CONCURRENTLY`
   while the previous release still serves
   ([Large indexes](#large-indexes-built-before-the-outage)) — and
   `tasksense-migrate up`.
2. The API, sync, automation and import-worker pods are replaced — pod by
   pod for a rolling-safe release, all at once with `Recreate`.

Check:

```bash
kubectl -n tasksense logs job/tasksense-migrate -c prebuild
kubectl -n tasksense logs job/tasksense-migrate
kubectl -n tasksense rollout status deploy/tasksense
kubectl -n tasksense rollout status deploy/tasksense-sync    # the sync worker, unless jiraSync.enabled: false
helm test tasksense -n tasksense --logs
```

`migrations.activeDeadlineSeconds` (default 7200, two hours) covers the pre-build
and the migration together, and `helm --timeout 2h` matches it. The example in
[Large indexes](#large-indexes-built-before-the-outage) needs about an hour,
within the default; when the release notes announce a longer pre-build, raise
both past their estimate. If the deadline
stops the Job, the upgrade fails with the previous release still serving, and
the next `helm upgrade` carries on with the indexes not built yet.
`migrations.prebuild.enabled: false` leaves them to the migration, which then
holds writes to those tables while it builds them — and is also the setting
for an image older than the pre-build step.

> The hook Jobs run while the **old** release is still serving, because
> Helm runs pre-upgrade hooks before it changes the Deployments — writes made
> during the dump may or may not be in it. For a strictly consistent
> pre-upgrade dump, stop the application first:
> `kubectl -n tasksense scale deploy -l app.kubernetes.io/instance=tasksense --replicas=0`
> — `helm upgrade` brings them back (the chart's `replicaCount` is
> re-applied). With `autoscaling.enabled` the Deployment has no replica count
> of its own: scale it back to `autoscaling.minReplicas` after the upgrade,
> and the autoscaler takes over.

### Rolling updates

The API pods are replaced one at a time: the hook Jobs run first, then a new
pod starts, becomes ready, and only then does an old one go. For that time
**two releases serve side by side** behind one Service. TaskSense needs no
Redis for it: what the processes share lives in PostgreSQL
([15-SCALING-AND-HA](15-SCALING-AND-HA.md)).

That is safe for a release that is **rolling-safe**, which means both of:

1. **Its migrations are backwards compatible.** The migration Job finishes
   before the first new pod starts, so the previous release runs against the
   migrated schema until the rollout ends — it must still read and write it
   correctly.
2. **Its API and the previous release's web interface work with each other,
   both ways.** A browser that loaded the previous interface calls new pods,
   and a browser that loaded the new interface calls old ones.

Rolling-safe is a statement about the release immediately before it. The
release notes say when a release is **not**. Upgrading across several
releases, or to a release that is not rolling-safe, uses `Recreate` for that
upgrade:

```bash
helm upgrade tasksense oci://registry.meiksense.com/tasksense/charts/tasksense \
  --version 1.2.0 -n tasksense -f my-values.yaml --set strategy.type=Recreate
```

**Rolling back on Kubernetes:** `helm rollback tasksense -n tasksense` puts the
previous chart and image back — **application only**; it runs no migration
and restores no data. After a release that migrated, restore the pre-upgrade
dump from the backup PVC as well:
[02-INSTALL-KUBERNETES › Rollback](02-INSTALL-KUBERNETES.md#rollback).

---

## Upgrading from the previous version

The previous version of TaskSense ran on Node.js and MongoDB; its releases are
1.0.0 to 1.1.6. TaskSense 1.1.0 is the same product on a new foundation: the
backend is rewritten in Go, and the database is **PostgreSQL 17** instead of
MongoDB. The upgrade starts from the previous version's 1.1.x — best its last
release, 1.1.6 — and going from 1.1.6 to 1.1.0 is supported although the number
is lower: the two lines are told apart by their data store, not their number
([below](#how-a-configuration-of-the-previous-version-is-recognised)). What
people see does not change:

- the same web interface, the same REST API (`/api/v1`) and the same
  Jira-compatible API (`/rest/...`);
- the same accounts, passwords, sessions and API tokens — **nobody is signed
  out and nobody resets a password**;
- the same attachments, on the same data volume.

What changes for you:

| | The previous version (Node.js + MongoDB) | TaskSense 1.1.0 and later |
| --- | --- | --- |
| Deployment files | `github.com/meiksense/tasksense-deployment` | `github.com/meiksense/mks-tasksense-deployment` (this repository) |
| Image | `ghcr.io/meiksense/tasksense` | `registry.meiksense.com/tasksense/mks-tasksense` |
| Versions | 1.0.0 to 1.1.6 (the last) | 1.1.0 and later |
| Registry access | a token for `ghcr.io` | a robot account for `registry.meiksense.com` (username `robot$<customer>` + token) — a new pull secret, `meiksense-registry`, on Kubernetes ([13](13-REGISTRY-ACCESS.md)) |
| Chart | `oci://ghcr.io/meiksense/charts/tasksense` (the previous version's releases) | `oci://registry.meiksense.com/tasksense/charts/tasksense`: the same chart name, versions 1.1.0 and later — resource and PVC names do not change |
| Database | MongoDB 7 | PostgreSQL 17 — bundled on Compose (`bundled-postgres`), yours on Kubernetes |
| Data volume mount path | `/app/api/data` | `/app/data` — the same volume (`tasksense-app-data`, the `<release>-data` PVC), the same `uploads/` layout |
| Processes | API, import, sync and automation workers, `WORKER_ROLE` | the same roles and ports, one binary (`tasksense-worker`) |
| Several API processes | need Redis | need no Redis ([15-SCALING-AND-HA](15-SCALING-AND-HA.md)) |
| Image base | Node.js | distroless, no shell; read-only root filesystem ([06-SECURITY](06-SECURITY.md)) |

### What is not in TaskSense 1.1.0

**The service desk, ITSM and ITAM** — the customer portal, SLAs, queues,
request types and assets — **are not in TaskSense 1.1.0.** They are designed
separately and come in a later release. **An installation that uses them stays
on the previous version until then**; its deployment files stay at
<https://github.com/meiksense/tasksense-deployment>. The importer reports their
collections as *not loaded (out of scope)* and leaves them in MongoDB
untouched.

Not yet available in 1.1.0, following in a later release:

- **The Jira site-backup (`entities.xml`) import.**
- **The Jira two-way sync and the Jira and Confluence migrations over the
  API** are being ported. The sync worker (`WORKER_ROLE=sync`) is in place
  and runs them as they arrive — the release notes of your version say what is
  there. If your teams work through the Jira sync every day, read
  those notes before you choose a date.

Agent task execution stays off (`AGENT_EXECUTOR=off`), as in the previous
version.

### Before you start

- [ ] **You run the previous version's 1.1.x.** Any 1.1 patch; best its last
      release, 1.1.6. On 1.0.x, upgrade to 1.1.6 first with the previous
      version's own deployment files; the importer reads the data as 1.1 left
      it. From 1.1.6 to TaskSense 1.1.0 is the supported step, although the
      number is lower.
- [ ] **Nobody depends on the service desk, ITSM or ITAM** — [above](#what-is-not-in-tasksense-110).
- [ ] **You have the previous version's `STORAGE_SECRET`** — [below](#storage_secret-carries-over).
- [ ] **A recent backup of the previous version is off the host**, as for any
      upgrade. The upgrade
      takes its own as well.
- [ ] **PostgreSQL is decided:** bundled (Compose) or yours, prepared as in
      [16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md) — version 17, the
      three extensions, session-mode connections only.
- [ ] **Disk:** room for one more backup of the previous version and for the
      PostgreSQL database.
      Plan the database at about the size of the MongoDB data and measure it
      on the rehearsal.
- [ ] **The robot account** pulls `registry.meiksense.com/tasksense/mks-tasksense:1.1.0`
      (`docker pull` it, or `helm pull` the chart). If it is refused, ask us
      for access before the window.
- [ ] **A rehearsal** on a copy — a cloned VM, a restored backup, or path B —
      so you know how long the import takes and what its reports say.
- [ ] **The window.** From the moment the previous version stops until
      TaskSense 1.1.0 is healthy nobody works: the backup, the migration and the import. Minutes on a small
      installation; with millions of tasks, plan hours (about 1–1.5 h for
      2 M tasks and 40 M history rows in our measurements). The rehearsal
      gives you your own number.
- [ ] **Automation is quiet.** Before the freeze, let the previous version
      finish the rules it is running. A *Delay* step still waiting there does
      not move to TaskSense 1.1.0.
- [ ] **The reverse proxy is updated** from [examples/nginx.conf](../examples/nginx.conf)
      or [examples/Caddyfile](../examples/Caddyfile), in the same window.
      TaskSense 1.1.0's live-update stream is `/api/v1/sync/stream`, which must
      be unbuffered like the previous version's stream, and more upload routes
      take the large body limit. The examples keep the previous version's paths
      too, so the new file can go in before the upgrade.

### Which way: A, B or C

| | Choose it when | Downtime | Back to the previous version |
| --- | --- | --- | --- |
| **A. In place** *(recommended)* | Most installations. One command on Compose, one `helm upgrade` on Kubernetes | the whole import | `rollback.sh` / `helm rollback` — the previous version against its untouched MongoDB |
| **B. Side by side** | You want TaskSense 1.1.0 running and checked before the switch, or the import is long and you want to rehearse it in production conditions | the final import only | switch the proxy back; the previous version was never touched |
| **C. Fresh install + Jira re-sync** | TaskSense was only a front-end for Jira, and nothing lives only in TaskSense | none for Jira; TaskSense-only data is not carried | the previous version is untouched |

In every path the importer **only reads** MongoDB. The previous version keeps
its data exactly as it was at the moment you stopped it.

### STORAGE_SECRET carries over

**`STORAGE_SECRET` must be the same value as in the previous version.**
Credentials it sealed — object-storage keys, model-provider API keys, LDAP bind
passwords, the SMTP relay password, webhook secrets — are copied as stored and
open in TaskSense 1.1.0 only under the same value. With another value TaskSense
starts, but those integrations stop working: directory sign-in, mail, storage
and webhooks among them.

The in-place paths keep it for you (the previous version's `.env`, its
Secret). For path
B and a new values file, copy it across deliberately, and compare without
printing it:

```bash
for f in ../tasksense-deployment/compose/.env compose/.env; do
  grep '^STORAGE_SECRET=' "$f" | sha256sum
done
```

Expected: the same checksum twice.

### How a configuration of the previous version is recognised

Both lines number their releases 1.1.x — the previous version 1.0.0 to 1.1.6,
this one 1.1.0 and later — so the deployment files do not tell them apart by
`TASKSENSE_VERSION`. They look at the data store the configuration runs on.

**On Docker Compose** a `.env` is the previous version's (Node.js + MongoDB)
when any of these holds:

- `COMPOSE_PROFILES` lists `bundled-mongo`, the previous version's bundled
  database (this version's is `bundled-postgres`);
- `TASKSENSE_IMAGE` names the previous version's image,
  `ghcr.io/meiksense/tasksense` (or `ghcr.io/yurdtech/tasksense`, its name
  before the move);
- it names a MongoDB — `MONGODB_URI`, `MONGO_USER` or `MONGO_PASSWORD` — and no
  PostgreSQL of its own: no `bundled-postgres` profile, no `POSTGRES_PASSWORD`,
  no `DATABASE_URL`. A `DATABASE_URL` added to the previous version's `.env`
  ahead of the upgrade, for your own PostgreSQL, does not change that: beside a
  MongoDB it counts only in a file these deployment files wrote — one with the
  `Converted from` line, or with a setting only this version has
  (`POSTGRES_USER`, `POSTGRES_DB`, `API_DOCS_ENABLED`).

A `.env` written from this repository's `.env.example` or by the wizard is read
as TaskSense 1.1.0 or later, and so is one that `upgrade.sh --from-v1`
converted: the conversion keeps `MONGO_*` / `MONGODB_*` for the import and adds
a `Converted from <version>` line, and neither makes it the previous version's
again.

What follows from it:

- Every script but `upgrade.sh --from-v1` refuses a configuration of the
  previous version and names `./scripts/upgrade.sh 1.1.0 --from-v1`.
- `--from-v1` starts from the previous version's 1.1.x and goes to 1.1.0 or
  later. It does not compare the two numbers, so 1.1.6 → 1.1.0 is allowed.
  `--from-v1` on a configuration of this version is refused.
- `preflight.sh` refuses a `TASKSENSE_VERSION` below 1.1.0: "older than these
  deployment files support (1.1.0+, PostgreSQL)".
- After `--from-v1`, `rollback.sh` — with no version, or the recorded version of
  the previous version — goes back to the previous version
  ([below](#rolling-back-to-the-previous-version)). Any other rollback to a
  version below 1.1.0 is refused: it runs on MongoDB, from its own deployment
  files.

**On Kubernetes** the chart reads the running release's ConfigMap,
`<release>-env`: `MONGODB_DB` without `DB_MAX_CONNS` is the previous version's
chart. A release older than that ConfigMap is told by its version, below 1.1.0.
An in-place `helm upgrade` of such a release is refused unless
`upgrade.fromV1=true`; `upgrade.fromV1=true` on a release that already runs on
PostgreSQL is refused too ([below](#a-in-place-on-kubernetes-and-openshift)).

### A. In place on Docker Compose

The deployment files of TaskSense 1.1.0 go into a directory of their own,
beside the previous version's; that directory stays as it is, for a
rollback.

```bash
cd /opt
git clone https://github.com/meiksense/mks-tasksense-deployment.git
cd mks-tasksense-deployment
cp ../tasksense-deployment/compose/.env compose/.env && chmod 600 compose/.env
cp ../tasksense-deployment/compose/certs/*.pem compose/certs/ 2>/dev/null   # your CA, if any
./scripts/upgrade.sh 1.1.0 --from-v1
```

(With `TASKSENSE_ENV_FILE` pointing at your configuration, keep it set
instead of copying the file.)

`upgrade.sh` refuses a configuration of the previous version without
`--from-v1` ([how it tells](#how-a-configuration-of-the-previous-version-is-recognised)).
With it, in order:

1. **Keeps the previous version's configuration** as `backups/env-v1-<stamp>`
   and converts
   `.env`: `bundled-mongo` becomes `bundled-postgres` with a generated
   `POSTGRES_PASSWORD` — unless you have set `DATABASE_URL` to your own
   PostgreSQL first. `MONGO_USER`, `MONGO_PASSWORD`, `MONGODB_URI` and
   `MONGODB_DB` stay, for the import. `TASKSENSE_VERSION` becomes the target,
   `1.1.0`. A `TASKSENSE_IMAGE` that names the previous version's default image
   is dropped; one that names your mirror stays — point it at your copy of the
   `mks-tasksense` image.
2. **Preflight**, then **fetches the TaskSense 1.1.0 image and the `postgres`
   image** while the previous version still serves.
3. **Stops the previous version's application, import worker and sync
   worker.**
4. **Takes the previous version's backup** exactly as its `backup.sh` does — a
   `mongodump` of `MONGODB_DB`, the data volume and `.env` — as
   `backups/tasksense-pre-v2-<stamp>.tar.gz`. It is an archive of the previous
   version: its own `restore.sh` restores it.
5. **Starts PostgreSQL** and runs `tasksense-migrate up`. The pre-build
   step of an ordinary upgrade runs before it, and has nothing to do: the
   database is new, so the migrations create every index on empty tables
   and the import fills them, while nothing serves on PostgreSQL yet.
6. **Imports**, unless `--no-import`: starts the previous version's MongoDB
   **read-only for the import** (profile `v1-mongo`, the same `tasksense-mongo-data` volume —
   or reads your own `MONGODB_URI`) and runs `tasksense-mongo-import`
   `preflight`, `load` and `reconcile` ([The import](#the-import)). Blocking
   preflight findings stop the upgrade unless you pass `--accept-findings`; a
   reconcile mismatch stops it. The reports are in `backups/v1-import-<stamp>/`.
7. **Stops the previous version's MongoDB, starts TaskSense 1.1.0** and waits
   for its health check.

| Flag | |
| --- | --- |
| `--from-v1` | Required for the previous version → TaskSense 1.1.0 and later. |
| `--accept-findings` | Go on past blocking preflight findings: the loader applies its default for each class and records every row it did not write as stored. Use it after you have read the preflight report on a rehearsal — not to make a first run pass. |
| `--no-import` | Skip step 6: TaskSense 1.1.0 starts on an empty database, MongoDB stays as it was. Path C on the same host. |
| `--offline` | Load the images from the offline bundle instead of pulling ([Air-gapped](#air-gapped-upgrades)). |

If a step fails, TaskSense 1.1.0 is not started and the previous version stays
stopped: go back with `./scripts/rollback.sh`
([below](#rolling-back-to-the-previous-version)), fix the cause — on a
rehearsal, if it is a finding in the data — and upgrade again.

Then check:

```bash
docker compose -f compose/docker-compose.yml ps -a
#    → tasksense-app (healthy), tasksense-postgres (healthy), tasksense-sync (healthy),
#      tasksense-migrate Exited (0); tasksense-mongo, if listed, stopped after the import
curl -s http://127.0.0.1:3000/api/v1/version
#    → {"version":"1.1.0",…,"service":"tasksense-api"}
curl -s http://127.0.0.1:3000/api/v1/health
#    → {"status":"ok",…,"database":"up","schema":{"state":"ok","version":…}}
cat backups/v1-import-*/reconcile.md
```

Sign in with an existing account — your session from the previous version is
still valid —
open a board, a document, an attachment, and sign in once through LDAP or
OIDC if you use them. Watch a board update live in a second browser.

**Keep the `tasksense-mongo-data` volume and the previous version's
directory** until you have decided you will not go back. Nothing in TaskSense
1.1.0 uses them.

### A. In place on Kubernetes and OpenShift

Write the TaskSense 1.1.0 values file from your previous version's one:

| The previous version's value | TaskSense 1.1.0 |
| --- | --- |
| `mongodbUri`, or `MONGODB_URI` in `existingSecret` | `databaseUrl`, or `DATABASE_URL` in `existingSecret` — your PostgreSQL ([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md)). The chart bundles none. |
| — | `upgrade.fromV1: true` — on the command line, for this one upgrade |
| — | `upgrade.mongodbUri`: the previous version's MongoDB to import from. The previous version's `existingSecret` that has `MONGODB_URI` already provides it |
| `config.mongodbDatabase` | `upgrade.mongodbDatabase` (default `tasksense`) |
| `config.mongodb*`, `config.rateLimitStore`, `config.jiraBackupMaxGb`, `config.jiraBackupRetentionDays` | remove them |
| `image.repository` (a mirror) | your copy of `registry.meiksense.com/tasksense/mks-tasksense` |
| `imagePullSecrets`, `imageCredentials` (pulling from us) | a pull secret for `registry.meiksense.com` with your robot account — the chart's default name is `meiksense-registry` ([13](13-REGISTRY-ACCESS.md#kubernetes-and-openshift)). Create it before `helm upgrade`; the previous version's secret for `ghcr.io` does not open the new registry |
| `backup.image` (a mirror) | your copy of `postgres:17-alpine` |
| `heapMb` and the workers' heap values | keep them: they now set `GOMEMLIMIT` |
| `certs.*` | keep them; the chart sets `SSL_CERT_DIR=/certs`, and `DATABASE_URL` names the CA in `sslrootcert` |
| `redis.*` | keep or remove — TaskSense does not use Redis |
| `existingSecret` | keep it; `STORAGE_SECRET` in it must stay the previous version's value |

The rest of the upgrade values:

| Value | Default | |
| --- | --- | --- |
| `upgrade.backupMongo` | `true` | A `mongodump` of the previous version's database to the backups PVC before anything else. Needs `backup.enabled` on in the previous version already; otherwise set `false` and take your own dump first. |
| `upgrade.importData` | `true` | `false` starts TaskSense 1.1.0 on an empty database (path C). |
| `upgrade.acceptFindings` | `false` | As `--accept-findings` above. |
| `upgrade.allowRunningV1` | `false` | Lets the upgrade run while the previous version's API pods still serve. Not for a real upgrade — the import would miss what they write meanwhile. |

Then freeze the previous version and upgrade:

```bash
kubectl -n tasksense scale deploy -l app.kubernetes.io/instance=tasksense --replicas=0   # freeze the previous version's writes
helm upgrade tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version 1.1.0 -n tasksense \
  -f my-values-1.1.0.yaml --set upgrade.fromV1=true --wait --timeout 6h
```

With `autoscaling.enabled` in the previous version, the autoscaler scales the
API back up: delete it first
(`kubectl -n tasksense delete hpa -l app.kubernetes.io/instance=tasksense`);
the TaskSense 1.1.0 release creates it again. `--timeout` covers the import — set it from
your rehearsal.

The chart **refuses**, on the live cluster — it tells the previous version by
the release's ConfigMap, not by its version number
([how](#how-a-configuration-of-the-previous-version-is-recognised)):

- upgrading a release of the previous version without `upgrade.fromV1`;
- `upgrade.fromV1` while the previous version's API pods still run (unless
  `upgrade.allowRunningV1`);
- `upgrade.fromV1` when the release already runs on PostgreSQL (TaskSense 1.1.0
  or later) — the import runs once.

What runs, in order, as hook Jobs before the TaskSense 1.1.0 Deployments
replace the previous version's (same names, same data PVC):

1. copies of the configuration the Jobs need;
2. the previous version's `mongodump` to the backups PVC
   (`upgrade.backupMongo`);
3. `tasksense-migrate up` — the migration Job (its pre-build init container
   has nothing to do on the new database);
4. the import: `preflight`, `load`, `reconcile`.

Check:

```bash
kubectl -n tasksense get jobs                          # the hook Jobs, each Complete
kubectl -n tasksense logs job/tasksense-migrate
kubectl -n tasksense rollout status deploy/tasksense
helm test tasksense -n tasksense --logs
```

The import Job (`tasksense-v1-import`: `preflight` and `load` as init
containers, `reconcile` as the container) logs each step's summary
(`kubectl -n tasksense logs job/tasksense-v1-import --all-containers`); with
`backup.enabled` the full reports are also written to the backups PVC as
`v1-import-rev<N>-{preflight,load,reconcile}.{json,md}`. A blocking finding or a
reconcile mismatch fails the Job, and with it the upgrade: TaskSense 1.1.0 does
not start, and `helm rollback` goes back to the previous version.

**After the upgrade**, remove `upgrade.fromV1` from anything that runs
`helm upgrade` (it defaults to `false`). The chart refuses a second import, so
leaving it on fails the next upgrade.

### B. Side by side

Install TaskSense 1.1.0 next to the previous version with its own PostgreSQL,
import from the previous version's MongoDB, look at it, then move the users.

1. **Install TaskSense 1.1.0 apart from the previous version.** On Kubernetes,
   a new namespace: `helm install` with `upgrade.fromV1=true` and
   `upgrade.mongodbUri` set to the previous version's MongoDB (a rehearsal
   while the previous version serves may need `upgrade.allowRunningV1=true`).
   On Compose, **another host** — the containers and volumes of both versions
   have the same names, so the two stacks cannot share one Docker host.
   Install it as in [01-INSTALL-COMPOSE](01-INSTALL-COMPOSE.md), with the
   previous version's `STORAGE_SECRET`, up to the first sign-in — do not sign
   in or change anything yet: the import brings the previous version's
   accounts and settings. Then:

   ```bash
   ./scripts/import-v1.sh --drop-first-admin-seed --mongo-uri 'mongodb://tasksense-ro:<pw>@mongo-1.corp.internal:27017,…/?replicaSet=rs0&authSource=admin&tls=true&tlsCAFile=/certs/corp-ca.pem'
   ```

   It runs `preflight`, `load` and `reconcile` against this host's PostgreSQL
   database and writes the reports to `backups/v1-import-<stamp>/`;
   `--accept-findings` as above. Without `--mongo-uri` it reads the `v1-mongo`
   volume on this host — the way to rehearse on a clone of a VM of the
   previous version whose MongoDB is the bundled one, which publishes no port.
   `--drop-first-admin-seed`: TaskSense's first start wrote its administrator
   (`FIRST_ADMIN_EMAIL`, its workspace and membership), and the load will not
   merge the previous version into those rows. The flag removes exactly them,
   in one transaction, before loading. An installation that holds anything
   more — a sign-in, a
   changed setting, a space — is refused with or without it: import into an
   empty database instead. The later runs of step 4 do not need it.
2. **Rehearse.** Read the reports, sign in, compare a few boards with the
   previous version. Treat the new side as read-only meanwhile.
3. **Freeze the previous version** — `docker compose … stop` in its directory,
   or scale it to 0.
4. **Run the import again.** A run over a database that already holds an
   earlier import copies only what changed, so the final window is short.
   If people edited data in TaskSense 1.1.0 during the rehearsal, start the
   final run on
   an empty database instead. On Kubernetes the chart imports once per
   release: the final run is a fresh `helm install` into an empty database.
5. **Switch** the reverse proxy, Ingress or Route to TaskSense 1.1.0. `APP_URL`
   stays the address users type.

The previous version stays untouched throughout. Going back is switching the
proxy back and starting the previous version again; anything written in
TaskSense 1.1.0 since is not in it.

With the previous version's bundled MongoDB and no clone to rehearse on, path A
is simpler.

### C. A fresh install and a Jira re-sync

For an installation that used TaskSense only as a front-end to Jira: install
TaskSense 1.1.0 empty, connect Jira again (Admin → Integrations), and let the migration
bring the projects in.

- **What is lost:** everything that lives only in TaskSense — pages,
  automation rules, comments and worklogs that are not in Jira, local
  accounts' history, attachments added only here.
- **Needs** the Jira migration over the API, which is being ported: check the
  release notes of the version you install before choosing C.
- **Compose:** a new host, or `./scripts/upgrade.sh 1.1.0 --from-v1
  --no-import` on this one (the previous version's backup is still taken).
  **Kubernetes:** a new namespace, or the in-place upgrade with
  `--set upgrade.importData=false`.
- The first administrator is `FIRST_ADMIN_EMAIL`, as on any first install.

### The import

`tasksense-mongo-import` ships in the TaskSense 1.1.0 image. The scripts and the chart run
its three steps for you; this is what they do.

| Step | What it does | Stops the upgrade when |
| --- | --- | --- |
| `preflight` | Reads MongoDB only. Counts every collection per workspace and finds what would stop or bend the import: duplicate keys, e-mails that collide ignoring case, references to rows that do not exist, legacy shapes, values PostgreSQL refuses. Each finding has a class, a severity (blocking, warning, info) and the default resolution. | a blocking finding exists (exit 2), unless findings are accepted |
| `load` | Copies the data into the freshly migrated database in dependency order, in batches of 2,000 documents — one transaction and one checkpoint each. Every row, list entry or value it does not write as stored is recorded, with its reason, in the `mongo_import_rejects` table: nothing is dropped silently. | it cannot write (an error) |
| `reconcile` | Compares source and target per workspace and table — source rows = target rows + rejects — and spot-checks a sample of tasks: assignees, links, comments, history. Sealed credentials are checked to open under `STORAGE_SECRET`. | anything does not add up (exit 2) |

**The reports** are in `backups/v1-import-<stamp>/` on Compose:
`preflight.json`/`.md`, `load.json`/`.md`, `reconcile.json`/`.md`. The `.md`
summaries hold counts and classes only and are safe to send to support. The
`.json` reports name example rows by id — keep them inside.

**What is carried:** accounts with their passwords, sessions and API tokens;
workspaces, settings, roles and groups; spaces, boards, sprints, tasks with
every relation, comments, worklogs, history; attachments (their records — the
files stay where they are on the data volume); pages and diagrams; automation
rules and their history; notifications, dashboards, releases and the rest of
the 1.1 data.

**What is not:**

- the service desk, ITSM and ITAM collections — *not loaded (out of scope)*,
  left in MongoDB;
- the previous version's runtime state: the automation queue (drain it before
  the freeze), job leases, sync signals and similar; TaskSense 1.1.0 starts its
  own;
- anything else the reports list as not loaded, each with its reason.

**It never writes to MongoDB.** On Compose the previous version's MongoDB runs
only for the import and is stopped again afterwards.

**It refuses a database that is not at the exact schema version of its
image**, or whose last migration is dirty — which is why the migration runs
first.

**A second run** over the same source writes nothing that has not changed,
and a run that stopped can resume after its last committed batch.

**Its bookkeeping** stays in the PostgreSQL database, in tables named
`mongo_import_*`: checkpoints, rejects and the record of each run. Leave them;
a re-run reads them.

### Settings from the previous version

TaskSense 1.1.0 reads the previous version's variable names wherever the
setting still exists, so the previous version's `.env` works after the
conversion `upgrade.sh` makes. Every variable, with its meaning now:
[17-ENVIRONMENT](17-ENVIRONMENT.md).

**Kept — same name, same meaning:** `PORT`, `APP_URL`, `CORS_ALLOWED_ORIGINS`,
`TRUST_PROXY`, `DEPLOYMENT_MODE`, `FIRST_ADMIN_EMAIL`, `OWNER_EMAILS`,
`STORAGE_SECRET`, `LICENSE_KEY`, `SESSION_TTL_HOURS`, `AUTH_DEMO_LOGIN`,
`OIDC_ISSUER`, `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET`, `OIDC_REDIRECT_URI`,
`OIDC_LABEL`, `SMTP_HOST`, `SMTP_PORT`, `SMTP_SECURE`, `SMTP_IGNORE_TLS`,
`SMTP_TLS_REJECT_UNAUTHORIZED`, `SMTP_USER`, `SMTP_PASS`, `EMAIL_FROM`,
`GMAIL_USER`, `GMAIL_APP_PASSWORD`, `RESEND_API_KEY` and `GOOGLE_CLIENT_ID`
(both refused on-premise), `STRIPE_*` (hosted only, refused on-premise),
`STORAGE_LOCAL_ROOT`, `STORAGE_MAX_FILE_MB`, `STORAGE_MAX_VIDEO_FILE_MB`,
`STORAGE_UPLOAD_CEILING_MB`, `BACKUP_DIR`, `STATE_TASK_LIMIT`,
`STATE_NOTIFICATION_LIMIT`, `TASKS_MAX_UNPAGED`, `EXPORT_JSON_MAX_ROWS`,
`REPORTS_MAX_TASKS`,
`EGRESS_ALLOWLIST`, `LOG_FORMAT`, `LOG_LEVEL`, `METRICS_ENABLED`,
`METRICS_TOKEN`, `SLACK_WEBHOOK_URL`, `AGENT_DISPATCHER`, `AGENT_EXECUTOR`
(always `off`), `AGENT_MODEL`, `AGENT_TICK_MS`, `AGENT_MAX_CONCURRENT`,
`AGENT_AUTO_DECOMPOSE`, `AGENT_EVENT_RETENTION_DAYS`, `STATE_AGENT_RUN_LIMIT`,
`STATE_AGENT_EVENT_LIMIT`, `STATE_WORKLOG_LIMIT`,
`AUTOMATION_PROCESSING_MINUTES_PER_12H`, `WORKER_ROLE`, `AUTOMATION_RUNNER`,
`JIRA_SYNC_RUNNER`, `SYNC_WORKER_PORT`, `AUTOMATION_WORKER_PORT`, `TMPDIR`; on
Compose also `TASKSENSE_VERSION`, `TASKSENSE_IMAGE`, `COMPOSE_PROFILES`,
`BIND_ADDRESS`, `HTTP_PORT`, `APP_REPLICAS`, every `*_CPU_LIMIT` and
`*_MEMORY_LIMIT`, `CADDY_IMAGE`, `CADDY_VERSION`.

`LOG_LEVEL` accepts the previous version's levels: `verbose` and `debug` mean
`debug`, `log` means `info`, `fatal` means `error`; TaskSense 1.1.0 also takes
`info`.

**Kept, not used:** `REDIS_URL`, `REDIS_SENTINELS`,
`REDIS_SENTINEL_NAME`, `REDIS_SENTINEL_PASSWORD`, `REDIS_CLUSTER_NODES`,
`REDIS_USERNAME`, `REDIS_PASSWORD`, `REDIS_TLS`, `REDIS_KEY_PREFIX`,
`BUNDLED_REDIS_PASSWORD`, `REDIS_IMAGE`, `REDIS_VERSION`, `REDIS_CPU_LIMIT`,
`REDIS_MEMORY_LIMIT`. The Redis settings are kept exactly as in the previous
version, but TaskSense does not use Redis — they are kept for a possible later
use after load tests. TaskSense only checks that a `REDIS_URL`, if set, is a
`redis://` or `rediss://` URL.

**Renamed, or changed meaning:**

| The previous version | TaskSense 1.1.0 and later |
| --- | --- |
| `MONGODB_URI` | `DATABASE_URL` — a `postgres://` URL. `MONGODB_URI` and `MONGODB_DB` stay only as the **import source** of the upgrade, read by `tasksense-mongo-import`. |
| `NODE_ENV` | `APP_ENV` (`production`); `NODE_ENV` is still accepted as a fallback. |
| `SWAGGER_ENABLED` | `API_DOCS_ENABLED` — the API reference at `/api-docs`; the previous version's API browser at `/api/v1/swagger` is not served. The conversion renames the line and keeps its value. Helm: `config.swaggerEnabled` is `config.apiDocsEnabled`; the old key is honoured while the new one is unset, and the install notes ask you to rename it. |
| `MIGRATE_ON_BOOT` (`auto` / `manual`) | `MIGRATE_ON_START` (`true` / `false`, default `false`). Compose and Helm keep it `false`: a migrate step runs first. |
| `NODE_EXTRA_CA_CERTS` | `SSL_CERT_DIR=/certs`: every PEM under `/certs` is trusted in addition to the system roots. Compose sets it; Helm sets it when certificates are mounted. PostgreSQL's CA goes in `DATABASE_URL` (`sslrootcert=/certs/<ca>.pem`). |
| `APP_HEAP_MB`, `WORKER_HEAP_MB`, `SYNC_HEAP_MB` (Compose), `heapMb` (Helm) | Still read; they now set `GOMEMLIMIT`, the Go runtime's soft memory limit in MiB, instead of `NODE_OPTIONS`. Keep them at about 75–80 % of the memory limit. |
| `MONGO_USER`, `MONGO_PASSWORD`, `MONGO_IMAGE`, `MONGO_VERSION` | Only for the `v1-mongo` profile: the previous version's bundled MongoDB, read during the upgrade import. |

**New in 1.1.0:** `DATABASE_URL`, `DB_MAX_CONNS` (20), `DB_MIN_CONNS` (2),
`DB_CONN_MAX_LIFETIME` (30m), `DB_CONN_MAX_IDLE_TIME` (5m),
`DB_STATEMENT_TIMEOUT` (30s), `DB_CONNECT_TIMEOUT` (30s), `MIGRATE_ON_START`,
`HTTP_BODY_LIMIT_BYTES` (10 MiB), `HTTP_REQUEST_TIMEOUT` (60s),
`SHUTDOWN_TIMEOUT` (25s), `EGRESS_GUARD_SMTP` (off),
`EGRESS_GUARD_LDAP` (off), `SSL_CERT_DIR`, `GOMEMLIMIT`; set by the image:
`WEB_ASSETS_DIR`, `APP_VERSION`, `APP_COMMIT`, `APP_BUILT_AT`. On Compose:
`POSTGRES_USER` (`tasksense`), `POSTGRES_PASSWORD` (required with
`bundled-postgres`), `POSTGRES_DB` (`tasksense`), `POSTGRES_IMAGE`
(`postgres`), `POSTGRES_VERSION` (`17-alpine`), `POSTGRES_SHARED_BUFFERS`
(`512MB`), `POSTGRES_MAX_CONNECTIONS` (`200`), `POSTGRES_CPU_LIMIT` (`2`),
`POSTGRES_MEMORY_LIMIT` (`2g`).

**Removed — ignored by TaskSense 1.1.0 and later; delete them when convenient,
they do no harm:**
`MONGODB_COMPRESSORS`, `MONGODB_TIMEOUT_MS`, `MONGODB_OP_TIMEOUT_MS`,
`MONGODB_MIN_POOL_SIZE`, `MONGODB_MAX_POOL_SIZE`, `MONGODB_COMMAND_MONITORING`,
`MONGO_CACHE_GB`, `MONGO_CPU_LIMIT` and `MONGO_MEMORY_LIMIT` (unless
`v1-mongo` is used), `NODE_OPTIONS`, `RATE_LIMIT_STORE` (TaskSense always counts in
PostgreSQL), `STATE_BUILD_CONCURRENCY`, `STATE_BUILD_MAX_WAIT_MS`,
`STATE_COMMENT_LIMIT`, `STATE_HISTORY_LIMIT`, `STATE_DOC_BODY_BUDGET`,
`SETTINGS_CACHE_TTL_MS`, `WEB_ASSETS_SHARED_DIR`, `WEB_DIST_DIR`,
`AGENT_WORKSPACE_ROOT`, `AGENT_EXEC_MAX_TURNS`, `AGENT_EXEC_ALLOW_NETWORK`,
`REPLICATION_MIN_FREE_MB`, `AUTOMATION_WORKSPACE_CONCURRENCY`,
`JIRA_BACKUP_MAX_GB`, `JIRA_BACKUP_RETENTION_DAYS` (the Jira backup landing is
not in 1.1.0).

**Kept as they are:** `NODE_USE_ENV_PROXY=1` with `HTTPS_PROXY` / `HTTP_PROXY`
/ `NO_PROXY` still sends the outbound calls through your proxy, with the same
rules ([17-ENVIRONMENT](17-ENVIRONMENT.md#2-address-and-network)).

The Helm values change the same way: `databaseUrl` replaces `mongodbUri`;
`config.database.{maxConns, minConns, statementTimeout, connectTimeout}` are
new; `config.mongodb*`, `config.rateLimitStore`, `config.jiraBackupMaxGb` and
`config.jiraBackupRetentionDays` are gone; `backup.image` is `postgres:17-alpine`;
`upgrade.*` is new; `redis.*` is kept and unused. Full list:
[02-INSTALL-KUBERNETES › Values reference](02-INSTALL-KUBERNETES.md#values-reference).

### Rolling back to the previous version

**Compose**, after an upgrade with `--from-v1`:

```bash
./scripts/rollback.sh                            # in this repository's directory
cd ../tasksense-deployment && ./scripts/install.sh
```

`rollback.sh` — with no version, or with the previous version's number it
recorded (`./scripts/rollback.sh 1.1.6`) — stops TaskSense 1.1.0
(`compose down`; volumes are kept) and puts the previous version's `.env`
back; `install.sh` in the previous version's directory starts it again.
MongoDB was never modified, so the previous version comes back with its data
exactly as it was at the upgrade.

**Kubernetes:**

```bash
helm history tasksense -n tasksense              # the last revision of the previous version
helm rollback tasksense <revision> -n tasksense
```

The previous version starts against the untouched MongoDB; its Deployments
and the data PVC are the ones TaskSense 1.1.0 used.

> **Anything written in TaskSense 1.1.0 since the upgrade is not in the
> previous version** — it lives only in PostgreSQL. Decide soon: on the first
> day a rollback costs little; after a week it costs a week.

If the previous version's MongoDB had to be restored after all, the pre-v2
archive is a backup of the previous version: restore it with its own
`restore.sh`, or from the `mongodump` on the backups PVC.

---

## The bundled PostgreSQL

It has its own lifecycle: it stays on major 17 until a release note says
otherwise. A new major version of PostgreSQL cannot start on the data
directory of an older one, so moving to it is a dump and restore (or
`pg_upgrade`) — never just a bigger `POSTGRES_VERSION` in `.env`. When a
TaskSense release requires it, the release notes carry the procedure. Minor
versions (`17.x`) are safe to take with the image.

---

## Version support

The current minor release and the one before it receive security fixes
([SECURITY.md](../SECURITY.md)). Because skipping minor versions is supported,
catching up from further behind is one upgrade — but read every release note
on the way.
