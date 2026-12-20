# Preview ingress behind the existing VPS Nginx

Prepared for review only. No DNS, certificate, proxy, or cluster changes have
been applied. The proposed hostname is `preview.paulobenatto.dev.br`; confirm it
before activation. The existing production domains continue to use Compose.

## Request path and ownership

```text
Browser: https://preview.paulobenatto.dev.br
  -> VPS Docker Nginx :443 (Let's Encrypt TLS termination)
  -> http://172.19.0.1:30663 (Docker gateway -> Traefik NodePort)
  -> portfolio-preview Ingress (host rule on the web entrypoint)
  -> django Service :8000 -> Nginx sidecar :8080
       /static/ -> shared collected static files
       /media/  -> read-only Kubernetes media PVC
       /        -> Gunicorn on 127.0.0.1:8000
```

The VPS proxy already owns public ports 80/443. Traefik remains a NodePort
Service and does not compete for those ports. Nginx-to-Traefik traffic is HTTP
over the VPS's local networking; browser-to-Nginx traffic is HTTPS. This is
edge TLS termination, not end-to-end TLS inside Kubernetes. `spec.tls` is
intentionally absent from the application Ingress.

Live inspection found the Docker gateway `172.19.0.1`, proxy subnet
`172.19.0.0/16`, Traefik HTTP NodePort `30663`, and HTTPS NodePort `32010`.
A request from the running Nginx container to the gateway's HTTP NodePort
returned Traefik's 404, confirming connectivity before a host rule exists.
Recheck these addresses if Docker networking is recreated.

| Configuration | Intended owner | Prepared file |
| --- | --- | --- |
| App host rule and Django settings | This repository | `../manifests/ingress.yaml`, `../manifests/configmap.yaml` |
| Static/media web server and Pod | This repository | `../manifests/web-configmap.yaml`, `../manifests/django.yaml` |
| Shared Traefik settings | `k8s-infra` / `traefik-config` Argo Application | `traefik-helmchartconfig.yaml.example` |
| Public preview virtual host and certificate | `nginx-proxy` / VPS | `nginx-bootstrap.conf.example`, `nginx-preview.conf.example` |

Files ending in `.example` are review copies, outside the directory Argo CD
watches. Move approved shared changes into their owning repositories rather
than managing shared infrastructure through the portfolio Application.

## TLS and forwarded headers

Certbot issues a separate preview certificate on the VPS. Keep its private key
there; the application needs no Kubernetes TLS Secret or copy of the certificate.
The existing `certbot renew` job can renew this additional certificate because
it uses the same certificate directory and ACME webroot. Verify that the
scheduled renewal job is active and still reloads/restarts Nginx successfully.
SealedSecrets continue to manage database and Django credentials.

Nginx overwrites incoming forwarding headers and sends
`X-Forwarded-Proto: https`. Traefik must preserve that header only from the
trusted Docker proxy network; otherwise it replaces the scheme with HTTP and
Django redirects back to the same HTTPS URL repeatedly. The sidecar preserves
Traefik's scheme and Django already trusts that header in production.

The shared example sets `service.spec.externalTrafficPolicy: Local` to avoid
kube-proxy source NAT. Docker bridge masquerading still rewrites Nginx's
connection: a live SYN capture observed source `10.42.0.1` at Traefik rather
than the container's `172.19.0.3`. The trust list therefore includes both the
Docker proxy subnet and the observed `10.42.0.1/32` address. Do not trust the
entire Pod subnet or enable `forwardedHeaders.insecure=true`. The trusted host
address also covers other traffic masqueraded to that address, so keep
NodePorts inaccessible publicly and overwrite forwarding headers at the edge.

The active HelmChartConfig is now managed through the `traefik-config` Argo
Application in `k8s-infra`. Follow its current runbook for changes; do not copy
this example into K3s's skipped custom file or reactivate that old management
path. These ownership instructions supersede the original file-based activation
steps below.

`Local` requires Traefik to be ready on the node receiving Nginx traffic. This
fits the current single-node cluster, but must be revisited before adding nodes.
It is a shared Service change and affects both existing Traefik NodePorts.
The prepared values preserve both current port numbers.

Keep NodePorts inaccessible from public networks; verify the provider firewall
and host forwarding rules, including Kubernetes/Docker chains. A normal UFW
INPUT rule alone may not cover forwarded NodePort traffic. The browser needs
only public ports 80/443. No firewall changes have been made in this preparation.

References: [Traefik forwarded headers](https://doc.traefik.io/traefik/reference/install-configuration/entrypoints/#forwarded-headers),
[Kubernetes source IP preservation](https://kubernetes.io/docs/tutorials/services/source-ip/),
[K3s HelmChartConfig management](https://docs.k3s.io/networking/networking-services#traefik-ingress-controller).

## Static files and uploaded media

The existing application image is reused. Before each Django Pod starts, an
init container using that exact image runs `collectstatic` into an `emptyDir`.
The Nginx sidecar mounts it read-only. Keep the Django, collectstatic, and
migration image references identical on every release.

The sidecar also mounts `django-media` read-only; Django retains write access.
Sharing inside one Pod avoids adding another Pod that could compete for the
ReadWriteOnce volume. The existing one-replica `Recreate` strategy remains.
Static files are rebuilt when the Pod is replaced; media persists in its PVC.
The sidecar runs as UID/GID 101 with a read-only root filesystem and a writable
temporary volume. It receives no application secrets.

The Service's external port remains 8000, but its target changes to the sidecar's
8080, so both ingress and Service port-forwarding include assets and media.
Plain HTTP port-forwarding still redirects application pages to HTTPS; it does
not acquire TLS merely because an Ingress exists. `/health/` remains exempt.

The preview's media comes from its own PVC, not the production Docker volume.
The edge preview virtual host proxies all paths and has no Compose static/media
aliases. Public uploads are served without authentication; private uploads must
use an authorized download path instead. Missing files return 404 and directory
listing is disabled. Upload size is capped at 10 MiB at both Nginx layers.

The web ConfigMap is mounted using `subPath`. Later edits require a Django Pod
replacement to load the new Nginx configuration. Changing environment settings
also requires Pod replacement. Do not assume a ConfigMap-only sync reloads it.

## Activation sequence after explicit approval

These are future steps, not actions performed during preparation:

1. Confirm the preview hostname and point its DNS A record to the VPS. Add an
   AAAA record only if IPv6 routing is configured and tested. Keep production
   DNS and the production Nginx virtual host unchanged.
2. Review firewall access to NodePorts. Follow `k8s-infra`'s Argo handover
   runbook if needed, then publish the shared values and manually sync the
   `traefik-config` Application. Keep the old K3s custom file skipped. Do not
   edit the generated Deployment or packaged `traefik.yaml`. Verify the Service
   policy, actual connection source, and `web.forwardedHeaders.trustedIPs`.
3. Commit/push the application changes to the watched Git revision, review the
   Argo diff, and manually sync the whole portfolio Application. This runs the
   migration hook and replaces the Pod with its init container and sidecar.
4. Put the HTTP-only bootstrap block into a separate `nginx/preview.conf` in
   `nginx-proxy`. Validate with `nginx -t`, then reload Nginx. Verify a test file
   in the shared ACME webroot is reachable through the preview hostname before
   requesting its certificate.
5. From the VPS `nginx-proxy` directory, issue the separate certificate using
   the existing Certbot service and mounted volumes:

   ```bash
   docker compose run --rm certbot certbot certonly --webroot -w /var/www/certbot \
     --cert-name preview.paulobenatto.dev.br \
     --email paulobenatto02@gmail.com --agree-tos --non-interactive \
     -d preview.paulobenatto.dev.br
   ```

   This explicitly overrides the service's production-only issuance command.
   Do not install the HTTPS block before the certificate exists: Nginx would
   reject its configuration and could fail its next restart.
6. Replace only the preview bootstrap file with the prepared HTTPS virtual
   host. Validate the complete configuration with `nginx -t`, then reload it.
7. Verify certificate hostname/expiry, a single HTTP-to-HTTPS redirect, a 200
   health response, homepage/static assets, media uploads, and an admin login
   to exercise CSRF/cookies. No production data is copied by these steps.

Useful checks after activation:

```bash
kubectl --context k3s-vps -n portfolio get pods,ingress,services
kubectl --context k3s-vps -n portfolio logs deployment/django -c collectstatic
kubectl --context k3s-vps -n portfolio logs deployment/django -c web
kubectl --context k3s-vps -n portfolio logs deployment/django -c django
curl --fail https://preview.paulobenatto.dev.br/health/
curl --fail -I https://preview.paulobenatto.dev.br/static/global/css/style.css
curl --fail -I https://preview.paulobenatto.dev.br/pt-br/
```

Once the Pod has two containers, select `-c django` or `-c web` explicitly when
reading application logs. Create a preview superuser separately if needed;
the Kubernetes database was initialized independently from production.

## Rollback

Remove/disable only the preview virtual host, run `nginx -t`, and reload Nginx.
The production default virtual host keeps forwarding to Compose. Revert the
application changes through Git and a full manual Argo sync if needed; do not
delete the namespace, PVCs, or database. Retain the preview certificate unless
you explicitly intend to remove its renewal configuration.

If reverting shared Traefik settings, restore the prior HelmChartConfig (NodePort
30663/32010, Cluster traffic policy, no added forwarded-header trust) through
the same K3s workflow. Inspect other consumers before reverting shared settings.
