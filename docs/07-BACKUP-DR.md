# Backup and disaster recovery

Set this up on day one. Then restore from it once, on another machine, before
you need to. Applies to **TaskSense 1.1.0** and later.

**Targets** with a nightly backup on storage that survives the host:
**RPO 24 hours, RTO 1 hour.** What they depend on is at the
[end of this page](#recovery-targets).

---

## What has to be backed up

| | Where | Without it |
| --- | --- | --- |
| **The database** | PostgreSQL, the database named in `DATABASE_URL` (`tasksense`) — the bundled container, or yours | Nothing — every task, document, user, setting and audit entry is here |
| **Attachments** | the data volume (`tasksense-app-data`, `/app/data/uploads`) — or your object storage, if configured in Admin → Storage | Every file is gone; the database still lists them. The most common way an on-premise backup turns out incomplete |
| **`STORAGE_SECRET`** | `compose/.env`, or the Kubernetes Secret | Stored credentials (LDAP bind passwords, the SMTP relay password, object storage, model providers, webhook secrets) cannot be opened after a restore |
| **The rest of the configuration** | `compose/.env`, `compose/certs/` | Rebuildable by hand, slowly |

Two different things, do not confuse them:

| | What it is | Use it for |
| --- | --- | --- |
| **`scripts/backup.sh`** | Database dump + attachments + configuration, in one archive | **Disaster recovery.** Rebuilds an installation from nothing |
| Admin → Backup & export | The application's nightly per-workspace archive of the workspace's content (`BACKUP_DIR`, the newest 14 kept) | Undoing a mistake, exporting content, moving one workspace ([restoring it](#restoring-a-workspace-from-its-archive)). It deliberately excludes credentials, token hashes and attachments, so it cannot rebuild an installation |

**When the nightly archive is written, and by whom.** Once a day per
workspace, starting within the hour that begins at `BACKUP_HOUR` (UTC; `0` by
default, so between 00:00 and 01:00 UTC), never when a process starts. A
night that was missed is made up the next night. One process writes it at a
time: a process whose `WORKER_ROLE` is not `api` (`all`, `worker`, `sync` or
`automation`) when one is running, otherwise an `api` process, so an
installation that runs only `api` processes still gets its archives. Every
process must see the same `BACKUP_DIR`. The archive reads the database gently
(`BACKUP_PAUSE_MS`). It holds the whole workspace, including the structure of
spaces the administrator is not allowed to browse. `GET
/api/v1/export/workspace.ndjson` writes the same archive on demand; the JSON
export in Admin → Backup & export holds only what the downloading account may
see. See [17-ENVIRONMENT](17-ENVIRONMENT.md).

### Restoring a workspace from its archive

Admin → Backup & export → **Restore** takes one of those archives (a nightly
one from `BACKUP_DIR`, a downloaded `.ndjson` export, or an archive written by
the previous version of TaskSense, on Node.js + MongoDB) and puts it back into
the workspace you are signed in to. Only someone who manages access can, at
most twenty times a minute.

- **Whole or nothing.** The restore runs as one database transaction. An
  archive that was cut off (no end line, or fewer rows than it declares) is
  refused before anything is written; a row the database refuses part-way
  undoes everything the restore did. The answer says why, and the workspace is
  as it was.
- **Nothing is deleted.** Every task, comment, worklog, history entry and page
  is written back by its id — replacing the workspace's own row with that id,
  leaving rows the archive does not hold where they are. Running the same
  archive twice writes the same rows. The configuration lists the archive
  holds whole (the structure, epics, KPIs, custom fields, workflows, schemes,
  the AI roster, kudos) replace the workspace's.
- **One at a time.** A second restore of the same workspace is refused while
  one runs. Task changes in that workspace wait for it.
- **People.** A person the archive names who has an account keeps it
  unchanged — a restore adds nobody to a workspace they did not join; invite
  them. A person with no account gets one **without a password**, a member of
  the workspace — they sign in through your directory or single sign-on, or
  set a password by reset. A person whose e-mail already belongs to an
  account (the administrator who set up a new installation, for example) is
  that account. Someone the work names who is no longer a member keeps their
  assignments through an account that cannot sign in and belongs to no
  workspace.
- **Not in the archive, not restored:** attachments (their files stay in the
  storage they were in), credentials and API tokens, notifications, the
  agents' run logs, the trash.

Size it like the data: the upload is staged in the application's temporary
directory (the archive's size), and PostgreSQL writes the restored rows in
one transaction. A workspace of 200,000 tasks with a million comments and
four million history entries (a 1.3 GB archive) took about 22 minutes on a
busy test machine — most of it the search indexes of the comments and tasks.
Restore at a quiet time, and use the API (`POST /api/v1/import/archive`, the
file as the multipart field `file`) where a browser upload of that size is
impractical.

---

## Docker Compose

### 1. Take a backup

```bash
./scripts/backup.sh --output /mnt/backup/tasksense
```

It works the same for the bundled PostgreSQL and for your own. With the
bundled one it runs `pg_dump` inside the `tasksense-postgres` container. With
your own it runs `pg_dump` in a throwaway tools container from
`POSTGRES_IMAGE` (`postgres:17-alpine`), reaching the database the way the
application does, with the password passed through the environment or a
pgpass file inside the container — never on a command line where `ps` would
show it.

The dump is `pg_dump --format=custom`: compressed, consistent in itself (one
snapshot of the database, even while the application writes), and restorable
with `pg_restore`. By default the application keeps running while it is taken;
the files on the data volume are copied right after, so an upload that lands
in between may be in one and not the other. `--stop-app` stops the
application and the workers for the duration (a short outage) and gives an
exact copy of both; `upgrade.sh` always does that.

Expected ending:

```
==> Done
  ✓ /mnt/backup/tasksense/tasksense-20261016-020000Z.tar.gz
  1.2G, taken live
```

The archive (mode `600`, with a `.sha256` file beside it) contains:

| | |
| --- | --- |
| `postgres.dump` | `pg_dump --format=custom` of the TaskSense database |
| `app-data.tar.gz` | The data volume — attachments, the application's own archives — **without** the staging area (`/app/data/tmp`) |
| `env` | `compose/.env`, unless `--no-config` |
| `manifest.json` | TaskSense version, date, database mode (`bundled` or `external`) and name, whether it was taken with the application stopped, and what it contains — checked at restore |

It stages the archive in the output directory, not in `/tmp`, so that
directory needs room for about twice one archive while it runs.

> **The archive contains `STORAGE_SECRET` and the database password in clear
> text.** Store it as you would a database dump, and encrypt it (below).
> `--no-config` leaves `.env` out — then keep `STORAGE_SECRET` in your vault,
> because a restore without it recovers credentials nobody can open.

### 2. Schedule it, off the host

`crontab -e` as the service account:

```cron
0 2 * * * cd /opt/mks-tasksense-deployment && ./scripts/backup.sh --output /mnt/backup/tasksense --keep 30 >> /var/log/tasksense-backup.log 2>&1 && echo "tasksense_backup_last_success_timestamp_seconds $(date +\%s)" > /var/lib/node_exporter/textfile/tasksense_backup.prom
```

- `/mnt/backup` must be storage that survives this host — NFS, a backup
  appliance's share, object storage synchronised by your backup agent. A copy
  on the same disk survives a mistake; it does not survive the disk.
- `--keep 30` keeps the newest 30 nightly archives in that directory (default
  14; `0` keeps everything). Rotation only touches archives of the same kind,
  so it never removes the `tasksense-pre-upgrade-…` copies `upgrade.sh` takes,
  nor the `tasksense-pre-v2-…` archive of the upgrade from the previous version
  (Node.js + MongoDB). Move the first of each month somewhere colder if policy
  wants longer.
- The part after `&&` feeds the **backup-age alert**
  ([09-MONITORING](09-MONITORING.md#backup-age)); it runs only when the backup
  succeeded. Drop it if you do not run node_exporter.

Encrypting at rest, if your policy requires it:

```bash
./scripts/backup.sh --output /var/tmp/tasksense-staging
gpg --encrypt --recipient backup@corp.internal /var/tmp/tasksense-staging/tasksense-*.tar.gz
mv /var/tmp/tasksense-staging/*.gpg /mnt/backup/tasksense/
shred -u /var/tmp/tasksense-staging/tasksense-*.tar.gz
```

Keep the private key of `backup@corp.internal` where a disaster cannot take it
along with the server.

### 3. Restore

```bash
./scripts/restore.sh /mnt/backup/tasksense/tasksense-20261016-020000Z.tar.gz
```

What it does, in order:

1. Shows what the archive is (version, date, database mode) and where it is
   going, and asks for confirmation (`--yes` for automation).
2. Stops the application and the workers — nothing writes while data is
   replaced.
3. Takes a safety backup of the current state — a restore aimed at the wrong
   host or the wrong archive is itself recoverable.
4. Restores the dump with `pg_restore --clean --if-exists --no-owner`: every
   TaskSense table, index and sequence is dropped and recreated from the dump,
   into the database `DATABASE_URL` points at (bundled, or your own through a
   tools container). Nothing from the current state survives next to the
   restored one.
5. Replaces the files on the data volume.
6. Starts the stack. The `migrate` service runs first, so a dump from an
   older version (1.1.0 or later) is brought forward before the application
   starts.

`compose/.env` is never overwritten. If the archive's `STORAGE_SECRET` differs
from the installed one, the archive's configuration is saved beside the
backups and the restore says so — reconcile it before users sign in, or
stored credentials will not open.

Expected ending: the version line and `==> Restored`, then

```bash
curl -s http://127.0.0.1:3000/api/v1/health
```

answers `"status":"ok"` with `"database":"up"`.

It **refuses an archive from a newer version** than the one installed —
migrations only go forward, and older code against a newer schema misbehaves
quietly. Install that version first, then restore. Restoring an older
archive (1.1.0 or later) into a newer version is normal.

### Archives from the previous version

An archive of the previous version (Node.js + MongoDB) holds a `mongodump` of
MongoDB, which TaskSense 1.1.0 and later cannot read. `restore.sh` recognises
one by its contents — not by its version number — and refuses it, with a
pointer to the previous version's deployment repository
(<https://github.com/meiksense/tasksense-deployment>), whose `restore.sh`
restores it into an installation of the previous version. To bring the
previous version's data into TaskSense 1.1.0, use the import of the upgrade,
not a restore:
[08-UPGRADE](08-UPGRADE.md#upgrading-from-the-previous-version).

The archive the upgrade from the previous version takes before it changes
anything, `backups/tasksense-pre-v2-<stamp>.tar.gz`, is such an archive on
purpose: it is the way back to the previous version, restorable by its own
`restore.sh`
([08-UPGRADE › Rolling back to the previous version](08-UPGRADE.md#rolling-back-to-the-previous-version)).
Keep it until you are sure you will stay on TaskSense 1.1.0.

---

## Your own PostgreSQL

`backup.sh` covers it (see above), and `upgrade.sh` takes one before every
upgrade. For a narrower RPO than nightly, your DBAs' own tooling — base
backups with WAL archiving, storage snapshots, the backup feature of a managed
service — is the better primary backup ([Point-in-time
recovery](#point-in-time-recovery)). Then keep running `backup.sh` (or at
least back up the data volume and `STORAGE_SECRET`): a database-only backup
restores an installation with every attachment missing.

`restore.sh` restores through the application's own account. That works
because the account owns the objects it created with its migrations, and
`pg_restore --clean` drops and recreates exactly those. If your DBAs created
objects for it — the extensions, most often — or your policy keeps the
application account from dropping anything, restore the database as your DBA,
then the files. With the application stopped:

```bash
tar xzf tasksense-20261016-020000Z.tar.gz ./postgres.dump
PGPASSFILE=~/.pgpass pg_restore --clean --if-exists --no-owner \
  --host=pg.corp.internal --username=dba --dbname=tasksense postgres.dump
```

Use a `pg_restore` of version 17 (it reads dumps of the same or an older
major). `--no-owner` gives every object to the account that runs the restore:
if that is not the application's account, hand them back afterwards
(`REASSIGN OWNED BY dba TO tasksense;` run in that database, if the DBA account
owns nothing else there — otherwise `ALTER … OWNER TO tasksense` per object).
Then put `app-data.tar.gz` back into the `tasksense-app-data` volume and start
the stack.

---

## Point-in-time recovery

`pg_dump` gives you the database as it was at one moment each night. To
recover to any moment — just before a mass deletion, a minute before a disk
failed — PostgreSQL needs **continuous WAL archiving** plus periodic base
backups. That is your DBAs' tooling on **your own PostgreSQL**, for example
pgBackRest, WAL-G or Barman, or the point-in-time restore of a managed
service. The bundled PostgreSQL does not archive WAL; use your own PostgreSQL
when the RPO must be shorter than a night.

Two things to keep together when you use it:

- **The files.** Attachments are on the data volume (or in your object store),
  not in PostgreSQL. Restore them from a snapshot of the same moment, or as
  close before it as you have: a database restored to 10:42 with files from
  02:00 lists attachments uploaded in between that no longer exist.
- **`STORAGE_SECRET`.** The credentials in the restored database open only
  under the value they were sealed with.

After a point-in-time restore, start TaskSense against it as after any
restore: the `migrate` step runs first, and `/api/v1/health` must answer
`"status":"ok"`.

---

## Kubernetes and OpenShift

| | How |
| --- | --- |
| Database, nightly | The chart's backup CronJob (`backup.enabled: true`) runs `pg_dump -Fc` against `DATABASE_URL` onto its own PVC (`backup.persistence`, kept on `helm uninstall`), with retention (`backup.retentionDays`). The image is `postgres:17-alpine` (`backup.image`). Copy that PVC's contents off the cluster with your backup tooling. |
| Database, before every upgrade | `migrations.backupBeforeUpgrade` (on when backups are enabled) dumps to the same PVC before the migration Job runs. |
| Database, point in time | Your own PostgreSQL's tooling — [above](#point-in-time-recovery). The chart bundles no database. |
| Attachments | On the data PVC — the CronJob does **not** cover them. Use VolumeSnapshots or your backup agent (Velero, Kasten, Trilio…) for that PVC, or put attachments on object storage. |
| `STORAGE_SECRET` | In your vault, with the Secret it came from. |

### Restoring a dump

Stop everything that writes, restore with `pg_restore`, start again:

```bash
kubectl -n tasksense scale deploy -l app.kubernetes.io/instance=tasksense --replicas=0
```

Then run `pg_restore` from a pod that mounts the backups PVC
(`tasksense-backups`, or `backup.persistence.existingClaim`), with the
connection in libpq's environment variables from a Secret — so the password
is never on a command line. A minimal Job, for an account allowed to drop and
recreate the TaskSense objects (the application's own, normally):

```bash
kubectl -n tasksense create secret generic tasksense-restore \
  --from-literal=PGHOST=pg.corp.internal --from-literal=PGPORT=5432 \
  --from-literal=PGDATABASE=tasksense --from-literal=PGUSER=tasksense \
  --from-literal=PGPASSWORD='<pw>' \
  --from-literal=PGSSLMODE=verify-full --from-literal=PGSSLROOTCERT=/certs/corp-ca.pem
```

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: tasksense-restore
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: restore
          image: postgres:17-alpine          # the image backup.image names (your mirror)
          command: ["pg_restore", "--clean", "--if-exists", "--no-owner", "--exit-on-error",
                    "--dbname=tasksense", "/backups/<the dump file>"]
          envFrom:
            - secretRef: { name: tasksense-restore }
          volumeMounts:
            - { name: backups, mountPath: /backups, readOnly: true }
            - { name: certs,   mountPath: /certs,   readOnly: true }
      volumes:
        - name: backups
          persistentVolumeClaim: { claimName: tasksense-backups }
        - name: certs
          configMap: { name: tasksense-ca }
```

`--dbname=tasksense` is the database name only; host, account and password
come from the environment. List the dumps first (`ls -l /backups` from any pod
that mounts the PVC) and pick the one you mean. On OpenShift the Job runs
under `restricted-v2` as it is.

When the Job has completed, delete it and the Secret, put the files back on
the data PVC from the snapshot of the same night if they are needed too, and
let Helm bring the Deployments back:

```bash
kubectl -n tasksense logs job/tasksense-restore     # → empty, or only notices
kubectl -n tasksense delete job/tasksense-restore secret/tasksense-restore
helm upgrade tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version <installed> -n tasksense -f my-values.yaml
```

The migration Job runs first, as on every `helm upgrade`, so a dump from an
older version (1.1.0 or later) is brought forward. Restore a dump into the version it was
taken with, or a newer one — never an older one. Rolling back an upgrade this
way: [02-INSTALL-KUBERNETES › Rollback](02-INSTALL-KUBERNETES.md#rollback).

---

## Rehearsing it

Do this once before go-live, and at least once a year — quarterly is better for
production. Twenty minutes plus restore time.

On a **scratch VM**, not the production host (the Compose project and volume
names are fixed — `tasksense`, `tasksense-app-data`, `tasksense-postgres-data`
— so a second install on the same host would reattach the live data):

```bash
git clone https://github.com/meiksense/mks-tasksense-deployment.git && cd mks-tasksense-deployment
git checkout v<the version production runs>
tar xzf /mnt/backup/tasksense/<latest>.tar.gz -O ./env > compose/.env   # or your vault copy
chmod 600 compose/.env
./scripts/preflight.sh
./scripts/install.sh
./scripts/restore.sh /mnt/backup/tasksense/<latest>.tar.gz
curl -fsS http://127.0.0.1:3000/api/v1/health
```

If production uses your own PostgreSQL, point the scratch copy at a scratch
database — never at production's: set its own `DATABASE_URL` in the copied
`.env` (or switch it to `bundled-postgres` with an empty `DATABASE_URL`)
before `install.sh`.

Then sign in and check: are the tasks there, the documents, the members? Does
directory sign-in work (it proves `STORAGE_SECRET` opened the bind password)?
**Open an attachment** — that is the part a database-only backup silently
loses. Check the licence state in Admin → Plan & billing.

Record how long it took. That number is your real RTO, not the one in the
table below.

---

## Recovery targets

| | Target | What it depends on |
| --- | --- | --- |
| **RPO** — work at risk | 24 hours | Backup frequency. Run `backup.sh` more often, or use point-in-time recovery of your own PostgreSQL ([above](#point-in-time-recovery)). |
| **RTO** — time to recover | 1 hour | 15 min provision + 10 min install + restore time + checks |

Restore time is dominated by attachment volume: a 10 GB archive restores in
minutes; 500 GB does not. Put attachments on replicated object storage to take
them out of the restore path. On the database side, `pg_restore` rebuilds
every index after loading the rows; on a large database that is most of its
time.

A streaming replica protects against losing a database **server**; it does
not protect against a mistake, which replicates instantly. It complements
backups; it does not replace them.

---

## Scenarios

**The application will not start after a configuration change.** Not a
restore. The log names the problem on its first lines; fix `.env` and
`docker compose -f compose/docker-compose.yml up -d`.

**An upgrade went wrong.** `upgrade.sh` took a backup before migrating and, if
the new version fails after migrations ran, offers to restore it together with
the version it upgraded from (`--yes` answers for you). If you declined, or it could
not:

```bash
./scripts/rollback.sh
```

restores the pre-upgrade backup it recorded **and** the version you upgraded
from. Details: [08-UPGRADE](08-UPGRADE.md#rolling-back). After the upgrade from
the previous version (Node.js + MongoDB) the way back is different — its
MongoDB was never changed:
[08-UPGRADE › Rolling back to the previous version](08-UPGRADE.md#rolling-back-to-the-previous-version).

**Someone deleted a lot of work.** Try Admin → Trash first — deleted tasks and
projects are kept for 60 days and restore with their comments and attachments.
Only if that is not enough, restore a backup into a **scratch** instance, find
what is missing, and copy it across. Restoring over the live installation to
recover one item discards everything done since the backup. With your own
PostgreSQL and WAL archiving, a point-in-time restore into a scratch database
gets you to the minute before the deletion.

**The host is gone.** Provision a new one, install the **same** version,
restore. This is the path the rehearsal exercises.

**The database is corrupt.** Stop the application, restore. Corruption usually
means failing storage — move to different disks before restoring onto them.
