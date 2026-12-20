# Kubernetes: Django and PostgreSQL

This first stage runs PostgreSQL 17 and Django privately in the `portfolio`
namespace using plain Kubernetes YAML. Argo CD watches `k8s/manifests`; Helm
is not required. The CV generator is outside this setup.

This is a foundation for onboarding, not a public-site cutover. A preview Ingress
is prepared for `preview.paulobenatto.dev.br`, with public TLS at the existing
VPS Nginx and static/media serving inside the Django Pod. It requires the staged
proxy and Traefik changes in [preview/README.md](preview/README.md) before browser
access works. The production domains, Compose deployment, and workflow continue
to operate independently. Do not sync the prepared preview changes until those
prerequisites and the hostname have been reviewed.

## Resources and startup order

| Wave | Resources | Purpose |
| --- | --- | --- |
| -3 | Namespace | Isolate the application |
| -2 | Application/web ConfigMaps and two SealedSecrets | Supply settings, web-server configuration, and application Secrets |
| -1 | PostgreSQL Service and StatefulSet | Start one database replica with a 5 GiB volume |
| 0 | Django migration Job (Sync hook) | Apply migrations after PostgreSQL is healthy |
| 1 | Media PVC, Django Service and Deployment | Collect static assets, then start Django and its Nginx sidecar with a 1 GiB media volume |
| 2 | Preview Ingress | Route the preview hostname from Traefik to the Django Service |

The migration uses a **Sync** hook so the database and configuration can be
created before it runs, including on the first sync. A failed migration blocks
the new Django rollout. Argo CD deletes successful Jobs and replaces the named
Job on the next sync; failed Jobs remain available for inspection. Use a full
application sync: selective resource sync skips hooks. See the
[Argo CD sync documentation](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/).

Django readiness uses the database-backed `/health/` endpoint with a `localhost`
Host header accepted by `ALLOWED_HOSTS`. Startup and liveness use TCP port 8000
so an unavailable database does not restart Django. TCP probes only establish
that the port accepts connections, not that a worker can serve requests.

Django uses `Recreate` and one replica to avoid overlapping Pods using the
media volume. Releases cause brief downtime. Migrations on later syncs run
while the previous Django version is still running, so schema changes must be
compatible with that version. An application rollback does not undo migrations.

## Before the first sync

1. Select and verify the intended cluster explicitly:

   ```bash
   export PORTFOLIO_KUBE_CONTEXT=k3s-vps
   kubectl --context "$PORTFOLIO_KUBE_CONTEXT" get nodes
   kubectl --context "$PORTFOLIO_KUBE_CONTEXT" get storageclasses
   ```

   Both claims use the cluster's default StorageClass. If there is no default,
   set `storageClassName` in `postgres.yaml` under the volume claim template and
   in `django.yaml` under the media PVC. Choose the class and capacities before
   creating the claims: these fields cannot be freely changed afterward.
   Node-local storage ties the data to its node and does not provide failover.

2. Choose a published application image and set the **same immutable Git SHA
   tag** for Django and the collectstatic init container in `manifests/django.yaml`
   and the migration container in `manifests/migrate.yaml`.

   The initial tag is the repository's current main commit,
   `85894db64aebc0102e8061e5f10b27002df2a98a`. This image was verified to exist
   in GHCR for `linux/amd64`; both Django workloads select Linux AMD64 nodes.
   If the cluster uses ARM, publish a matching or multi-platform image and
   update the image references and node selectors before syncing.
   The existing build publishes SHA tags, but Argo CD does not automatically
   discover new image tags: later releases must update all three image references
   in these two manifests in Git.

   Public GHCR images need no pull credentials. For private images, create a
   registry Secret in `portfolio` and reference it with `imagePullSecrets` in
   **both** the Deployment and migration Job Pod specs. Argo CD Git credentials
   and Kubernetes image-pull credentials are separate.

3. Prepare the application SealedSecrets using [the secret workflow](secrets/README.md).
   The shared controller must already be healthy in `kube-system`, managed by
   `k8s-infra`. Keep local plaintext in the ignored `.local/kubernetes` directory,
   then seal and validate it:

   ```bash
   bash scripts/seal-k8s-secrets.sh "$PORTFOLIO_KUBE_CONTEXT"
   ```

   The generated encrypted resources belong in `k8s/manifests` and can be
   committed. During the first full sync, Argo CD creates the namespace at wave
   `-3`, then applies the SealedSecrets at wave `-2` and waits for their health
   before advancing to PostgreSQL. Do not separately create plain Secrets with
   these names. Never commit plaintext credentials or controller private keys.

   The database password is shared by PostgreSQL and Django. PostgreSQL's
   initialization variables only initialize an empty data directory: changing
   the Secret later does not change an existing database role's password.
   Coordinate SQL password rotation, the Secret update, and Pod restarts.
   Retained volumes must be reused with matching database credentials.

4. Review `manifests/configmap.yaml`. It includes the proposed preview hostname
   and `localhost` for smoke checks. Confirm the hostname before configuring DNS,
   the preview certificate, Nginx, and the Ingress. Django requires HTTPS in
   production; the trusted proxy chain preserves the original HTTPS scheme.

5. Commit and push these files to the revision Argo CD will watch. The example
   Application watches `main`; change `targetRevision` if onboarding from a
   branch. Confirm Argo CD can access the repository, and adjust its namespace,
   project, and destination if your installation uses different values.

   ```bash
   kubectl --context "$PORTFOLIO_KUBE_CONTEXT" apply -f k8s/argocd/application.yaml
   ```

   Review the diff in Argo CD and manually sync the whole `portfolio`
   Application. Automatic sync is not enabled. Apply only the Application to
   start an Argo CD deployment; `kubectl apply -f k8s/manifests` does not enforce
   Argo CD sync waves or hook ordering.

## Verify the first deployment

```bash
kubectl --context "$PORTFOLIO_KUBE_CONTEXT" -n portfolio get pods,pvc,services
kubectl --context "$PORTFOLIO_KUBE_CONTEXT" -n portfolio rollout status statefulset/postgres
kubectl --context "$PORTFOLIO_KUBE_CONTEXT" -n portfolio rollout status deployment/django
kubectl --context "$PORTFOLIO_KUBE_CONTEXT" -n portfolio logs deployment/django
kubectl --context "$PORTFOLIO_KUBE_CONTEXT" -n portfolio port-forward service/django 8000:8000
```

In another terminal, run `curl --fail http://localhost:8000/health/`. Expect
`{"status": "ok", "database": "available"}`. Other HTTP routes redirect to
HTTPS in production; port forwarding alone does not provide TLS. The database
is not published outside the cluster, but a ClusterIP/headless Service does not
restrict which cluster Pods can connect. Add enforced NetworkPolicies when
configuring access restrictions.

If migration fails, inspect `kubectl -n portfolio logs job/django-migrate`
using the same explicit context before syncing again. If Pods are Pending,
inspect Pod/PVC events and check storage provisioning and resource capacity.

## Data and the production cutover

Use the [production cutover runbook](cutover.md) to rehearse the restore and
media copy, switch traffic, and choose a rollback path.

The first database is **empty**; this setup does not copy the VPS database or
existing media. Before a cutover, arrange a tested PostgreSQL backup/restore,
copy uploads, configure scheduled off-cluster backups, and configure domain,
TLS and email. The preview uses an init container to collect static files into
an ephemeral shared volume and a read-only Nginx sidecar to serve static files
and public uploads. It does not read the Compose deployment's volumes. Disable
the old SSH deployment workflow when switching ownership of
production deployments to Argo CD.

Namespace, PostgreSQL StatefulSet, and media PVC have `Prune=false,Delete=false`
so Argo CD will not automatically remove them through pruning or Application
deletion. PostgreSQL's generated PVC is retained on scale-down and StatefulSet
deletion. These controls preserve resources during normal Argo CD operations;
they are not backups and do not prevent manual namespace/PVC deletion or node
loss. Review your StorageClass reclaim policy too. See the
[StatefulSet storage documentation](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/).

## Scheduled production backups

[`portfolio-backup`](manifests/backup.yaml) is staged as a suspended CronJob.
Its schedule is daily at 03:00 America/Sao_Paulo. A run dumps `portfolio_live`
in PostgreSQL custom format, archives the read-only `django-media-live` claim,
and saves a timestamped bundle to the dedicated `portfolio-backups` PVC.
Each bundle has the same dump, media tar, and checksum files used by the
[cutover restore](cutover.md#3-restore-and-verify-before-routing-public-traffic).
The job publishes the archive after it passes a gzip integrity check. After
a successful save it expires completed bundles that are at least 30 days old.

The job takes an online database snapshot and checks media file checksums
before and after capture. If media changes, the job fails and Kubernetes can
retry it once. For a guaranteed matched database and media pair, freeze
writers as described in the cutover runbook.

The backup PVC requests 5 GiB from K3s `local-path`. It is backed by the same
VPS disk as production, so a VPS or disk loss can take both the app data and
its backups. Monitor host disk usage because the local-path storage request
does not impose a filesystem quota. The backup volume binds when its first
Job is scheduled.

Before enabling the schedule, sync the suspended manifest. Once the
CronJob exists, run one backup Job. The PVC stays Pending until that Job
is scheduled, so the initial Argo CD sync can still be in progress when
you start the Job.

```bash
backup_job="portfolio-backup-test-$(date -u +%Y%m%d%H%M%S)"
kubectl --context k3s-vps -n portfolio create job "$backup_job" --from=cronjob/portfolio-backup
kubectl --context k3s-vps -n portfolio wait --for=condition=complete "job/$backup_job" --timeout=30m
kubectl --context k3s-vps -n portfolio logs "job/$backup_job" -c backup
```

The Job log prints the bundle name under `/backups/portfolio-live/`. To
locate the directory on the VPS, look up the bound volume and its host
directory:

```bash
backup_pv=$(kubectl --context k3s-vps -n portfolio get pvc portfolio-backups \
  -o jsonpath='{.spec.volumeName}')
kubectl --context k3s-vps get pv "$backup_pv" \
  -o jsonpath='{.spec.hostPath.path}{.spec.local.path}{"\n"}'
```

Copy the bundle from the `portfolio-live/` subdirectory of that host
directory to a private restore workspace. Unpack it, verify `SHA256SUMS`,
and restore into an isolated PostgreSQL instance and a fresh media directory.
Compare restored file hashes to `media-files.sha256` and verify representative
Django records and uploads. After the test passes, set `suspend: false` in Git
and sync the reviewed change.

Monitor the last successful Job and archive timestamp. If no bundle arrives
for a full schedule interval, inspect the Job logs. The VPS `backup-db.sh`
cron job covers the legacy Compose database. Keep its existing backups for the
rollback window.
