# Monitoring

Three feeds: **metrics** for Prometheus, **health endpoints** for probes and
uptime checks, and **structured logs** for your SIEM. Ready-made alert rules
are in [`examples/prometheus-alerts.yaml`](../examples/prometheus-alerts.yaml).
Applies to **TaskSense 1.1.0** and later.

---

## Metrics

### 1. Turn them on

`GET /api/v1/metrics`, Prometheus text format, behind its own bearer token.

```dotenv
METRICS_ENABLED=1
METRICS_TOKEN=<openssl rand -hex 32>
```

Apply with `docker compose -f compose/docker-compose.yml up -d`. On Kubernetes,
enable metrics in your values and put `METRICS_TOKEN` in the Secret; with
`metrics.serviceMonitor.enabled` the chart wires the token into a
ServiceMonitor for the Prometheus Operator.

The endpoint answers **404** while either setting is missing and **403** to a
wrong token. It is behind a token because the gauges report seat usage, user
count and licence expiry — an inventory of the installation.

### 2. Check it

```bash
curl -s -H "Authorization: Bearer $METRICS_TOKEN" http://127.0.0.1:3000/api/v1/metrics | head -3
```

Expected:

```
# HELP tasksense_http_requests_total Total HTTP requests handled.
# TYPE tasksense_http_requests_total counter
tasksense_http_requests_total{method="GET",route="…",status="200"} 42
```

### 3. Scrape it

The application listens on loopback, so a Prometheus on another host scrapes
through your reverse proxy. Allow `/api/v1/metrics` there from the monitoring
segment only, if your policy wants a second fence besides the token.

```yaml
# prometheus.yml
scrape_configs:
  - job_name: tasksense
    scheme: https
    metrics_path: /api/v1/metrics
    authorization:
      type: Bearer
      credentials_file: /etc/prometheus/secrets/tasksense-metrics-token
    tls_config:
      ca_file: /etc/prometheus/corp-ca.pem
    static_configs:
      - targets: ["tasksense.corp.internal"]
```

Expected: the target is `UP` on Prometheus's *Targets* page within a minute.

Only the **API** processes export metrics. The workers — Jira sync,
automation, import — answer health checks on their own port and export no
metrics; watch them through those checks, their restarts and their logs
([below](#the-workers)).

**Several API processes:** every process exports its own counters, so each one
must be scraped on its own — a scrape through a load balancer reaches a
different process each time, and `rate()` over counters from interleaved
processes is meaningless.

- **Kubernetes:** the ServiceMonitor already targets every API pod behind the
  Service; nothing to change.
- **Compose, `replicas` profile:** the replicas publish no port. Run Prometheus
  (or an agent that forwards to it) attached to the stack's network
  (`tasksense_default` — `docker network ls`), and let it find the replicas
  through Docker's DNS:

  ```yaml
  scrape_configs:
    - job_name: tasksense
      metrics_path: /api/v1/metrics
      authorization:
        type: Bearer
        credentials_file: /etc/prometheus/secrets/tasksense-metrics-token
      dns_sd_configs:
        - names: [app]          # the compose service: one A record per replica
          type: A
          port: 3000
  ```

  Scraping through the reverse proxy still works for the gauges and the
  health probes; it is the counters and histograms that need every process.

### What is exposed

| Metric | Type | |
| --- | --- | --- |
| `tasksense_http_requests_total{method,route,status}` | counter | `route` is the pattern (`/api/v1/tasks/:id`), never the concrete URL — labelling by URL would mint a series per task. A client that went away before the answer counts as `499` |
| `tasksense_http_request_duration_seconds{method,route}` | histogram | Buckets 5 ms – 10 s. The live-update streams are not counted, so latency queries need not exclude them |
| `tasksense_postgres_up` | gauge | 1 when PostgreSQL answered the scrape's queries |
| `tasksense_pg_connections_in_use` | gauge | Connections of this process's pool checked out now |
| `tasksense_pg_connections_idle` | gauge | Idle connections in the pool |
| `tasksense_pg_connections_max` | gauge | The pool's ceiling (`DB_MAX_CONNS`) |
| `tasksense_pg_connections_created_total` | counter | Connections opened. Rising fast means connections keep being dropped — a network path or a pooler closing them |
| `tasksense_pg_pool_acquires_total` | counter | Connection checkouts |
| `tasksense_pg_pool_acquires_waited_total` | counter | Checkouts that had to wait for a free connection |
| `tasksense_pg_pool_acquires_canceled_total` | counter | Checkouts given up before a connection was free — the request's deadline passed while the pool was exhausted |
| `tasksense_pg_pool_acquire_wait_seconds_total` | counter | Time spent acquiring connections |
| `tasksense_process_rss_bytes`, `tasksense_process_heap_used_bytes` | gauge | Memory of the API process — compare with the container limit and `GOMEMLIMIT` (`APP_HEAP_MB` / `heapMb`) |
| `tasksense_go_goroutines` | gauge | Goroutines of the process. Steady growth under steady load points at requests or streams that do not finish |
| `tasksense_agent_runs_total{outcome}` | counter | Announced; agent runs are counted where they run. Only meaningful with the AI features on |
| `tasksense_users`, `tasksense_workspaces` | gauge | |
| `tasksense_seats_limit` | gauge | Licensed seats; 0 when unlimited |
| `tasksense_seats_used` | gauge | Suspended accounts excluded |
| `tasksense_seats_over_limit` | gauge | Seats beyond the licence; **nothing is blocked when it rises** |
| `tasksense_license_valid`, `…_expired`, `…_invalid`, `…_perpetual` | gauge | The licence state, one 0/1 gauge each |
| `tasksense_license_expires_in_days` | gauge | −1 when there is no date to count to; the gauges above say why |

There are no MongoDB, Redis or Node.js metrics, and none for an event loop: a
Go process serves requests in parallel, so one slow request does not hold up
the others. Queries and dashboards built on the previous version's names
(Node.js + MongoDB: `tasksense_mongo_*`, `tasksense_redis_up`,
`tasksense_event_loop_lag_*`, `tasksense_cluster_*`, `tasksense_singleton_job_*`)
need the names above.

Not exported by TaskSense, and used by the alert file: readiness (from the
health endpoint, through blackbox_exporter — below) and backup age (from your
backup job — below).

### PostgreSQL itself

TaskSense reports only its own side of the connection. For the server — its
connections against `max_connections`, locks, replication lag, slow queries,
disk — run an exporter your DBAs already trust, such as
[postgres_exporter](https://github.com/prometheus-community/postgres_exporter),
against the TaskSense database. With the bundled PostgreSQL, attach it to the
stack's network and point it at `postgres:5432` with its own read-only
account; the bundled container publishes no port.

Every TaskSense process names itself in `application_name`, so the server
can tell them apart:

```sql
SELECT application_name, state, count(*)
FROM pg_stat_activity
WHERE datname = 'tasksense'
GROUP BY 1, 2
ORDER BY 1, 2;
```

Expected: a handful of rows per process — mostly `idle` connections kept in
the pool, long-lived connections listening for notifications (up to three per
API process, one per automation worker) and the scheduler's lock, and a few
`active` ones under load. The total is what the
connection budget in
[16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md#the-connection-budget) plans
for. `pg_stat_statements`, if your DBAs enable it, shows which statements take
the time; TaskSense does not need it.

---

## Health endpoints

| Path | Answers | Use for |
| --- | --- | --- |
| `/api/v1/health/live` | The process is running. Never touches PostgreSQL | Kubernetes `livenessProbe` |
| `/api/v1/health/ready` | It can serve: PostgreSQL answers and the schema is not left half-migrated (503 if not). Also reports the schema version | `readinessProbe`, uptime checks, load balancers |
| `/api/v1/health` | Same as `ready` | Compose healthcheck, scripts |
| `/api/v1/version` | Version, commit, build date | Confirming what is deployed |

A healthy answer:

```json
{"status":"ok","service":"tasksense-api","timestamp":"…","database":"up","schema":{"state":"ok","version":<n>}}
```

`<n>` is the number of the last migration the installed release brought.

| Field | Values | Meaning |
| --- | --- | --- |
| `database` | `up` | PostgreSQL answered within 3 seconds. When it does not, the answer is a **503** instead |
| `schema.state` | `ok` · `unknown` | `ok`, with the applied migration `version` (the number `tasksense-migrate version` prints). `unknown`: the version could not be read; the probe still passes. A migration that failed half-way (**dirty**) makes the answer a **503** — the database must be put right before anything serves ([10-TROUBLESHOOTING](10-TROUBLESHOOTING.md#the-migration-failed-half-way-dirty)) |

There is no `indexes` field and no `redis` field: indexes are built by
the migrations, before the application starts, and Redis is not used.

> Point a Kubernetes `livenessProbe` at `/health/live`, never at `/health` or
> `/health/ready`: those fail while PostgreSQL fails over, and a liveness
> failure restarts the pod — the one moment when that makes the outage longer.

### The workers

The sync worker (on by default, see
[15-SCALING-AND-HA](15-SCALING-AND-HA.md#the-jira-sync-worker)), the
automation worker and the import worker serve no users. Each answers two
paths on its own port, and only inside the compose network or the cluster:

| Worker | Port |
| --- | --- |
| Jira sync (`WORKER_ROLE=sync`) | `SYNC_WORKER_PORT`, 3100 |
| Automation (`WORKER_ROLE=automation`) | `AUTOMATION_WORKER_PORT`, 3200 |
| Import (`WORKER_ROLE=worker`) | 3200 |

| Path | Answers | Use for |
| --- | --- | --- |
| `/live` | `{"status":"ok"}` — the process is running | `livenessProbe` |
| `/ready` | `{"status":"ok","database":"up"}`, or a **503** with `{"status":"error","database":"down"}` — PostgreSQL answers | `readinessProbe`, the Compose healthcheck |

Their work is in PostgreSQL: a worker that stops leaves what it had not done
in the queue, and it is taken up again when a worker is back. A worker that is
not ready for long is worth an alert — on Kubernetes through
kube-state-metrics (`kube_pod_container_status_ready`), on Compose through the
container's health status.

### Readiness, through blackbox_exporter

The readiness answer is not a metric. Probe it with
[blackbox_exporter](https://github.com/prometheus/blackbox_exporter):

```yaml
# blackbox.yml
modules:
  tasksense_ready:
    prober: http
    timeout: 5s
    http:
      valid_status_codes: [200]
      fail_if_body_not_matches_regexp: ['"status":"ok"']
      tls_config:
        ca_file: /etc/blackbox/corp-ca.pem
```

```yaml
# prometheus.yml — the job name matches examples/prometheus-alerts.yaml
scrape_configs:
  - job_name: tasksense-health
    metrics_path: /probe
    params: { module: [tasksense_ready] }
    static_configs:
      - targets: ["https://tasksense.corp.internal/api/v1/health/ready"]
    relabel_configs:
      - { source_labels: [__address__], target_label: __param_target }
      - { source_labels: [__param_target], target_label: instance }
      - { target_label: __address__, replacement: "blackbox-exporter:9115" }
```

Expected: `probe_success{job="tasksense-health"} 1` on a healthy installation.

### Backup age

TaskSense does not know when you last backed it up. Let the backup job say so.

**Compose**, with node_exporter's textfile collector
(`--collector.textfile.directory=/var/lib/node_exporter/textfile`): the cron
line in [07-BACKUP-DR](07-BACKUP-DR.md#2-schedule-it-off-the-host) writes, after
every **successful** run,

```
tasksense_backup_last_success_timestamp_seconds 1760580000
```

**Kubernetes:** kube-state-metrics already exports
`kube_cronjob_status_last_successful_time` for the chart's backup CronJob.

Both feed the `TaskSenseBackupTooOld` / `TaskSenseBackupCronJobTooOld` alerts
(26 hours: the 24-hour RPO plus one slow night). With your own PostgreSQL and
WAL archiving, alert on your archiving tool's own freshness metric as well.

---

## Alerts

`examples/prometheus-alerts.yaml` is a `PrometheusRule` for the Prometheus
Operator; on plain Prometheus, copy its `groups:` into a rules file. The ones
that matter most:

| Alert | Fires when | Works on |
| --- | --- | --- |
| **TaskSenseDown** | The metrics scrape fails for 2 min — with one API process the whole service; with several, the process named by `instance` | both |
| **TaskSensePostgresDown** | `tasksense_postgres_up == 0` | both |
| **TaskSenseHealthProbeFailing** | Readiness fails for 5 min — PostgreSQL unreachable, or a migration left dirty | both (blackbox) |
| **TaskSenseErrorRate** | More than 5 % of requests are 5xx | both |
| **TaskSenseSlowRequests** | p95 above 1 s, imports, exports and attachments excluded | both |
| **TaskSensePgPoolExhausted** | Requests gave up waiting for a database connection | both |
| **TaskSensePgPoolSaturated** | A process's pool is more than 90 % in use for 10 min | both |
| **TaskSenseBackupTooOld** / **…CronJobTooOld** | No successful backup for 26 h | Compose / Kubernetes |
| **TaskSenseLicenceExpiring** / **Expired** / **Invalid** | 30 days out; lapsed; unverifiable | both |
| **TaskSenseSeatsOverLimit** | Informational — nobody is turned away on-premise | both |
| **TaskSenseRestarting**, **TaskSenseDataVolumeFilling** | Kubernetes only (kube-state-metrics, kubelet) | Kubernetes |

On Compose, watch the data volume's disk with your node exporter
(`node_filesystem_avail_bytes` for Docker's data root — the bundled
PostgreSQL's volume is there too), and container restarts with cAdvisor if you
run it — Docker itself does not restart a container whose healthcheck fails,
so alert on **TaskSenseDown**.

The thresholds are deliberately loose. Tighten them once you know what normal
looks like on your hardware.

Validate the rules before loading them:

```bash
promtool check rules tasksense-rules.yaml
```

Expected: `SUCCESS: 16 rules found`.

---

## Logs

`LOG_FORMAT=json` (the on-premise default) writes one JSON object per line to
stdout. A request:

```json
{"time":"2026-10-16T10:20:32.019Z","level":"INFO","msg":"http","requestId":"3f2a…","method":"GET","path":"/api/v1/tasks","status":200,"bytes":5120,"durationMs":14}
```

| Field | |
| --- | --- |
| `time`, `level`, `msg` | Timestamp, severity (`DEBUG`, `INFO`, `WARN`, `ERROR`), message |
| `requestId` | Also returned as the `X-Request-Id` response header, and in the body of every error answer. A sane `X-Request-Id` sent by the proxy is kept: `examples/nginx.conf` sends its own request id upstream, so the proxy's access log and the application log share it |
| `method`, `path`, `status`, `bytes`, `durationMs` | The request line of the `http` entry. `path` never carries the query string |
| `err` | On `ERROR` entries, the cause |

A request answered 5xx is logged at `ERROR` as `request failed`, with the
cause in `err`; one refused with a 4xx at `WARN` as `request refused`. Probes
of `/api/v1/health/live` are not logged. `LOG_LEVEL` accepts `debug`, `info`,
`warn` and `error` (the previous version's `verbose`, `log` and `fatal` are
read as `debug`,
`info` and `error`).

**Shipping them.** Compose writes container logs with Docker's `json-file`
driver, rotated at 50 MB × 5 per container. Collect them with whatever already
reads container logs on your hosts — Fluent Bit, Vector, Filebeat, a Splunk
forwarder — from `/var/lib/docker/containers/*/*-json.log`. On Kubernetes, your
cluster's log agent picks up stdout. Nothing to configure on our side.

### What is never logged

Passwords, session tokens, API keys, personal access tokens, request bodies,
or complete model prompts. Query strings are left out of the request log, so
the short-lived `?ticket=` the live-update streams and video playback use
never reaches it. The database connection string is logged with its password
replaced by `xxxxx`.

Configure your **reverse proxy** the same way: `examples/nginx.conf` logs the
path without the query string and masks the path tokens of the inbound-mail,
invite and automation-hook routes.

### Audit

Every change to a task, document, epic, sprint, release, user, setting and the
other administered objects is recorded — actor, object, field, old value, new
value, time — in the audit history in PostgreSQL, readable in
Admin → Audit log. Administrative actions are included: role changes,
suspensions, the security policy, sign-in settings, sessions revoked, tokens
revoked.

Audit records are **not** written to the log stream. To get them into a SIEM,
register an outgoing webhook (Admin → Webhooks): every audit event is POSTed,
HMAC-SHA256-signed, to a receiver you run.

Not recorded today: successful and failed sign-ins, sign-outs, and the client
IP address or user agent of a change. Correlate with the application's request
log (`POST /api/v1/auth/login` → 401) and your proxy's access log —
[06-SECURITY](06-SECURITY.md).

---

## What to watch, in order

1. **`tasksense_postgres_up`** and readiness — nothing works without the
   database.
2. **Backup age** — the failure that is silent until the day you need it.
3. **`tasksense_license_expires_in_days`** — silent until it is not.
4. **p95 request duration and the pool** — `tasksense_pg_pool_acquires_waited_total`
   rising with latency is the first sign that the database, not TaskSense, is
   the bottleneck ([11-SIZING](11-SIZING.md#postgresql)).
5. **Disk on the data volume and under PostgreSQL** — attachments grow, and so
   does the database.
6. **Restarts** — steady restarts are usually memory; the log line before each
   one, or the container's OOM status, says so.
7. **The server's connections** against `max_connections` — every process,
   API and workers, holds its own pool
   ([16-EXTERNAL-DATABASES](16-EXTERNAL-DATABASES.md#the-connection-budget)).
