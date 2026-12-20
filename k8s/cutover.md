# Production cutover from Compose to Kubernetes

Working runbook for a future maintenance window. The rehearsal and cutover have
not been run. Review the target names, storage capacity, and acceptable downtime
before executing any commands.

Keep VPS Nginx, its production certificates, and its ACME renewal in place for
this cutover. Public DNS stays as it is. At the switch, VPS Nginx will send both
production hostnames to the existing Traefik NodePort. The Pod's Nginx sidecar
will serve application static files and uploaded media. Retiring VPS Nginx and
moving public TLS to Traefik are separate changes.

| Source | Cutover destination |
| --- | --- |
| Compose container `postgres_portfolio_app` | Fresh database `portfolio_live` in Kubernetes PostgreSQL (`portfolio/postgres-0`) |
| Docker volume `portfolio_app_media_data` | Fresh PVC `django-media-live` mounted at `/app/media` in Django and read-only at `/srv/media` in its sidecar |
| Compose static files | Rebuilt by the Django Pod's `collectstatic` init container |
| VPS Nginx production upstream `django:8000` | `172.19.0.1:30663` with Traefik routing both production hosts to `portfolio/django` |

Use the existing Kubernetes database role and sealed credentials. Set
`POSTGRES_DB` to the new database in the cutover Git revision. Changing this
environment variable does not create a database on an initialized PostgreSQL
volume. Provision it explicitly during restore. Keep the existing preview
database and claim intact. Disable the preview vhost before the cutover sync and
remove the preview hostname from the production Ingress and Django configuration
so the preview URL cannot expose restored production data.

## 1. Rehearse and prepare

- Use disposable PostgreSQL and a fresh rehearsal media claim, separate from
  Compose and the live preview. Test through a private tunnel or restricted host.
  Use a sanitized fixture for public tests. If using a production dump, restrict
  access and keep outbound integrations such as SMTP disabled during rehearsal.
- Confirm source and target PostgreSQL versions and required extensions. Both
  checked-in stacks use PostgreSQL 17. Check live versions before relying on that.
  Use the same application release for both sides of the switch. Record the
  running Compose image digest and verify that the pinned Kubernetes image has
  compatible schema and assets. Defer unrelated releases and schema changes.
- Measure the source database and media sizes. The existing Kubernetes database
  volume is requested at 5 GiB and already contains preview data. Check actual
  node, volume, and backup workspace free space, including room for restore WAL,
  indexes, and temporary files. Choose the new PVC size from the media measurement.
- Rehearse the backup, restore, file comparison, Django startup, browser checks,
  and reverse restore. Record sizes, timings, and results. A live rehearsal dump
  is consistent at the database level, but media can change independently.
  Validate DB/file pairs using a cold snapshot or a known matched backup.
- Stage a portfolio Git change that adds the new PVC (retain both claims),
  references it in the Django Deployment, sets `POSTGRES_DB`, adds both
  production hosts and HTTPS CSRF origins, and adds both Ingress host rules on
  Traefik's `web` entrypoint. Keep `localhost` for probes and use the same
  published image for Django, collectstatic, and the migration Job. Ensure
  the Deployment rolls out to pick up the new environment and mount.
- Provision the fresh PVC independently before the app sync, using the same
  manifest planned for Git, so it can be populated before Django mounts it.
  Prepare a temporary Pod named `cutover-media` with one container that has
  `sh`, `tar`, `find`, and `sha256sum`, mounts the new claim read/write at
  `/media`, and disables service account token mounting. Pin the helper image
  used in rehearsal. Wait for the Pod and claim to be ready. Remove the helper
  after verification and before the app sync.
- Confirm production Django settings and secrets, including mail, GitHub token,
  and the intended signing key. A key change may invalidate existing sessions
  or signed links. Verify the Traefik redirect fix, public certificate, and
  firewall before scheduling the switch.
- Save the active Nginx production and preview vhosts outside the loaded config
  directory. Stage a maintenance vhost and the final proxy vhost. Rehearse their
  syntax checks and reloads. Preserve Compose containers, image, env files and
  volumes for rollback. Keep an independently stored, access-restricted backup
  and test retrieval.

## 2. Freeze writes and capture the final pair

Before merging a cutover change, pause the Compose deployment workflow and any
in-flight deploys. It can deploy on pushes to `main` or manual runs. Confirm
Argo remains on manual sync. Pause other database/media writers and scheduled
tasks on both sides. Record the start time and an agreed deadline for going
live. If the deadline or a validation gate fails, stay in maintenance or roll
back before reopening.

1. Put both production hostnames into maintenance on VPS Nginx. Return HTTP
   `503` on HTTPS, including media, static, and admin paths. Preserve HTTP ACME
   handling and the production certificate. Disable preview access. Run
   `docker compose exec nginx nginx -t`, then
   `docker compose exec nginx nginx -s reload` from the proxy checkout. Verify the
   maintenance response from outside and allow old workers to drain.
2. Stop the Compose Django service from its app checkout with
   `docker compose --env-file .env.cicd stop django`. Leave PostgreSQL running.
   Confirm the container has stopped and no other clients can write. Keep the
   freeze in place until the traffic decision. A rejected write during this
   window is expected. Accepting writes on both deployments is not safe.
3. Capture database and media together on the VPS. Run the commands in Bash with
   Docker access. The existing backup script produces compressed plain SQL.
   This runbook uses a new custom-format archive for `pg_restore`.

```bash
set -euo pipefail
umask 077
bundle=$(mktemp -d /var/tmp/portfolio-cutover.XXXXXX)
docker volume inspect portfolio_app_media_data >/dev/null
docker exec postgres_portfolio_app sh -ec '
  exec pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"
' > "$bundle/portfolio.dump"
docker exec -i postgres_portfolio_app pg_restore --list \
  < "$bundle/portfolio.dump" > "$bundle/portfolio.toc"

# Use the pre-pulled, rehearsed helper image. This mount is read-only.
docker run --rm --network none \
  --mount type=volume,source=portfolio_app_media_data,target=/media,readonly \
  postgres:17-alpine sh -ec '
    test -z "$(find /media -type l -print)"
    tar -C /media -cf - .
  ' > "$bundle/media.tar"
docker run --rm --network none \
  --mount type=volume,source=portfolio_app_media_data,target=/media,readonly \
  postgres:17-alpine sh -ec '
    set -o pipefail
    cd /media
    find . -type f -exec sha256sum {} + | LC_ALL=C sort
  ' > "$bundle/media-files.sha256"
(cd "$bundle" && sha256sum portfolio.dump portfolio.toc media.tar media-files.sha256 > SHA256SUMS)
printf 'Final bundle: %s\n' "$bundle"
```

Confirm the volume name with Docker inspection before running the helper, since
Docker may create a missing named volume. Check the dump listing and media file
counts against expectations. Stop on dump, tar, or checksum errors. Copy the
bundle over SSH to a restricted directory on the machine running `kubectl`, or
use authorized Kubernetes access directly on the VPS. Retain the verified pair
outside the VPS as well. PostgreSQL custom archives and restore options are
documented under [pg_dump](https://www.postgresql.org/docs/17/app-pgdump.html)
and [pg_restore](https://www.postgresql.org/docs/17/app-pgrestore.html).

## 3. Restore and verify before routing public traffic

Use the same restore flow in rehearsal, substituting the rehearsed context,
namespace, PostgreSQL Pod, helper Pod and database name. For production, run
these commands in Bash from the copied bundle directory. Confirm the context
and Pod identity first. The database creation deliberately fails if the name
already exists. For a retry, choose a fresh destination and update the cutover
revision to match. Do not clean or restore over the preview or Compose database.

```bash
set -euo pipefail
umask 077
sha256sum --check SHA256SUMS
k=(kubectl --context k3s-vps -n portfolio)

"${k[@]}" exec postgres-0 -c postgres -- sh -ec '
  exec createdb -U "$POSTGRES_USER" --template=template0 portfolio_live
'
"${k[@]}" exec -i postgres-0 -c postgres -- sh -ec '
  exec pg_restore -U "$POSTGRES_USER" --dbname=portfolio_live \
    --no-owner --no-acl --single-transaction --exit-on-error
' < portfolio.dump

"${k[@]}" exec -i cutover-media -- sh -ec '
  test -z "$(ls -A /media)"
  exec tar -C /media -xf -
' < media.tar
"${k[@]}" exec cutover-media -- sh -ec '
  set -o pipefail
  cd /media
  find . -type f -exec sha256sum {} + | LC_ALL=C sort
' > restored-media.sha256
diff -u media-files.sha256 restored-media.sha256
```

- Compare source and restored row counts for the key tables (users, profiles,
  projects, and project images) using the same queries. Check migration history,
  representative upload paths, and permissions. Check that the sidecar UID
  101 can traverse and read restored files and Django can write new uploads.
  Verify a new row and upload in rehearsal, then repeat persistence checks
  after replacing the test Pods.
- Remove the copy helper and confirm termination. With public traffic still on
  maintenance, manually sync the full portfolio Application from the reviewed
  cutover revision so the migration hook runs. Verify the hook succeeded,
  Django is `2/2 Ready`, and both production Ingress rules exist. Verify the
  Deployment references the new database setting and the new PVC.
- Test through the VPS Nginx container to exercise the same Traefik trust path
  without lifting public maintenance. Run this on the VPS and supply the URL
  path of a known restored upload.

```bash
set -euo pipefail
read -r -p 'Known restored media URL path (starting with /media/): ' media_path
[[ "$media_path" == /media/?* ]]
for host in paulobenatto.dev.br www.paulobenatto.dev.br; do
  for path in /health/ /pt-br/ /en/ /static/global/css/style.css "$media_path"; do
    code=$(docker exec nginx_reverse_proxy curl --fail --silent --show-error \
      --output /dev/null --write-out '%{http_code}' \
      -H "Host: $host" -H 'X-Forwarded-Proto: https' \
      "http://172.19.0.1:30663$path")
    test "$code" = 200
  done
done
```

Keep pre-switch checks read-only. Public GET checks must return success, with
real restored content and media. Admin login and uploads are write tests
because they may create sessions or other records. Run them against rehearsal
data first, then treat any production write as the start of the post-write
rollback procedure.

## 4. Switch public traffic

Replace the maintenance HTTPS block for both production hosts with the
reviewed Traefik proxy block. Use the preview config in the Nginx repository as
the proxy template. Preserve the original production server names, certificate
paths, and port-80 ACME and redirect behavior. Proxy **all** paths to
`http://172.19.0.1:30663`, including static and media. Remove the old Compose
aliases from these vhosts. Preserve `Host`, overwrite forwarded headers at
the edge, and send `X-Forwarded-Proto: https`. Omit the preview `noindex` policy
from production.

Run `docker compose exec nginx nginx -t`, then reload if it succeeds. Verify
both hosts externally: certificate, one HTTP-to-HTTPS redirect, database
health, homepage and localized pages, CSS/JS, and known restored media. Check
admin login and an approved write, then monitor application, proxy, and DB logs.
Assume production writes are possible as soon as public traffic opens and
record when it did. Retain Compose and its original data during the rollback
window. Confirm scheduled Kubernetes database and media backups can be
restored before retiring the Compose fallback.

## 5. Roll back using the applicable path

| State | Response |
| --- | --- |
| Import or validation failed before traffic opened, with no accepted target writes | Keep maintenance. Restart the pinned Compose Django container against its original DB and media. Verify it privately, then restore the saved production vhost, validate and reload. |
| Traffic opened or any target writes may have occurred | Put both hosts back into maintenance immediately. Freeze Kubernetes writes, preserve both datasets, and reverse the migration before reopening Compose. |
| Reverse restore fails or the old image cannot use the new schema | Keep maintenance and preserve the new data. Fix forward or select a compatible rollback release. Reopening stale Compose requires an explicit decision about which writes will be lost. |

For the first path, `docker compose --env-file .env.cicd start django` starts
the preserved container with its original app image. Verify its health before
restoring Nginx. Leave the newer dataset available for diagnosis.

For the post-write path:

1. Drain edge requests, stop all Kubernetes Django and background writers, and
   pause any sync that could recreate them. Keep Kubernetes PostgreSQL running.
2. Dump the current `portfolio_live` with `pg_dump -Fc` and archive the current
   `django-media-live` PVC using the copy helper after Django releases it.
   Validate the dump and media checksums and save the pair securely.
3. Restore into a **new Compose database and media volume**, using the Compose
   PostgreSQL role and `pg_restore --no-owner --no-acl --single-transaction
   --exit-on-error`. Compare rows and file checksums. Preserve the old Compose
   database and media volume. Use the rehearsed Compose override to point Django
   to the restored database and to mount the new media volume. Update the VPS
   Nginx media volume mount to match if serving media through its Compose
   aliases. Validate the effective Compose mounts and configuration before
   recreating either container.
4. Verify schema compatibility, Django health, restored records including a
   post-switch write, and uploaded media while maintenance is still active.
   Reopen Compose only after those checks pass. Keep Kubernetes writers stopped
   and record the authoritative dataset. Re-enable the Compose deployment
   workflow only if Compose will remain the production owner.

Keep the evidence from rehearsal and cutover with timestamps, revisions, backup
locations, checksums, and the selected rollback path. Keep credentials and
production backups outside Git.
