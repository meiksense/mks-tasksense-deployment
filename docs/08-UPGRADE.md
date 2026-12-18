# Upgrading and rolling back

An upgrade takes TaskSense from one release to the next — a new image over
the same PostgreSQL database:

```bash
git pull                       # 1. the deployment files first — always
./scripts/upgrade.sh 1.2.0     # 2. backup, migrate, start, verify
```

**Two facts everything below follows from:**

- **Migrations only go forward.** A release can change the shape of the data;
  going back is not a "down" migration. Putting the older image back does not
  put the older data back.
- **So a real rollback is a restore.** It is the version you upgraded from
  *plus* the backup taken just before the upgrade: `upgrade.sh` takes that
  backup, records it, and `rollback.sh` restores it.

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
- **A fresh database has nothing to pre-build**: every new install.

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
| Older than what is installed | **Refused.** Use `rollback.sh` — going down is a restore, not an upgrade. |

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
explicitly; it refuses a version newer than the installed one.

> **Everything written after the upgrade is lost by a rollback** — tasks,
> comments, uploads made on the new version. That is what "restore the
> pre-upgrade backup" means. Roll back soon, or not at all; after a day of
> work, fixing forward is usually better.

Putting only the older image back over a migrated database is not a
rollback: the older version's `migrate` step does not know the newer schema
version and stops. Restore the backup.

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
