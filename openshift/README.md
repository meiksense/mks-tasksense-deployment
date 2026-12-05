# OpenShift

There are no separate OpenShift manifests: OpenShift uses the Helm chart in
[`../helm/tasksense`](../helm/tasksense) with its overlay
[`values-openshift.yaml`](../helm/tasksense/values-openshift.yaml) placed
**before** your own values file, so yours wins:

```bash
oc new-project tasksense
oc create secret docker-registry meiksense-registry -n tasksense \
  --docker-server=registry.meiksense.com --docker-username='robot$example-corp' \
  --docker-password="$TASKSENSE_REGISTRY_TOKEN"     # your robot account, in single quotes
oc create secret generic tasksense-secrets -n tasksense \
  --from-env-file=tasksense-secrets.env          # DATABASE_URL, STORAGE_SECRET, …

helm install tasksense oci://registry.meiksense.com/tasksense/charts/tasksense --version 1.1.0 \
  -n tasksense \
  -f ../helm/tasksense/values-openshift.yaml \
  -f my-values.yaml \
  --wait --timeout 30m
```

- Runs under **`restricted-v2` unmodified** — no SCC, no ClusterRole, no uid
  pinned (the chart detects OpenShift; the overlay forces it for offline
  rendering). The image is distroless, uid 1001 in group 0, with a read-only
  root filesystem and no shell.
- **PostgreSQL 17** is yours — usually from an operator your platform team
  runs. Connect directly or through a pooler in `session` mode only.
- One **Route** on `appUrl`'s host, edge TLS, 24h router timeout for the
  live-update streams and large uploads.
- **NetworkPolicy** (opt-in) knows the router, `openshift-dns` and user-workload
  monitoring; PostgreSQL in another project goes in `networkPolicy.extraEgress`.
- More than one API pod needs **ReadWriteMany** storage (ODF CephFS, NFS) or
  attachments in an object store — no Redis.

Upgrading a release of the previous version (Node.js + MongoDB):
[docs/08-UPGRADE.md](../docs/08-UPGRADE.md#a-in-place-on-kubernetes-and-openshift).

The full guide — steps with expected output, SCC checks, Routes with your own
certificate, the cluster CA bundle, mirrors, monitoring, troubleshooting — is
[docs/03-INSTALL-OPENSHIFT.md](../docs/03-INSTALL-OPENSHIFT.md). The wizard
(`./tasksense` → OpenShift) writes the values file and prints these commands.
