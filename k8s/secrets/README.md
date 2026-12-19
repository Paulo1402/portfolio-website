# Application Sealed Secrets

The shared Sealed Secrets controller is managed by `k8s-infra`. This application
owns two encrypted resources in `k8s/manifests`:

| SealedSecret / generated Secret | Required key | Consumers |
| --- | --- | --- |
| `portfolio-postgres` | `POSTGRES_PASSWORD` | PostgreSQL, migration Job, Django |
| `portfolio-django` | `DJANGO_SECRET_KEY` | Migration Job, Django |

Both are sealed with strict scope for namespace `portfolio`. Their outer
metadata has Argo CD sync wave `-2`, after namespace creation and before the
PostgreSQL wave. Argo CD uses the controller's `Synced` condition to assess
SealedSecret health before advancing. Neither application workloads nor Argo CD
need the controller's private key.

## Prepare local inputs

Keep plaintext in `.local/kubernetes/postgres.env` and
`.local/kubernetes/django.env`. Git ignores `.local/`, and Docker excludes it
from the image build context. Protect the directory with mode `700` and the env
files with mode `600`. Keep a secure backup of credentials outside this checkout.

For a new empty Kubernetes database, generate fresh credentials once:

```bash
python3 - <<'PY'
import os
from pathlib import Path
import secrets

os.umask(0o077)
root = Path('.local/kubernetes')
root.mkdir(parents=True, exist_ok=True, mode=0o700)
root.chmod(0o700)
for filename, key, size in (
    ('postgres.env', 'POSTGRES_PASSWORD', 48),
    ('django.env', 'DJANGO_SECRET_KEY', 64),
):
    path = root / filename
    if path.exists():
        print(f'Kept existing {path}')
        continue
    with path.open('x') as output:
        output.write(f'{key}={secrets.token_urlsafe(size)}\n')
    print(f'Created {path}; value not displayed')
PY
```

The generation command preserves existing files. It does not read the VPS or
local development `.env`. Do not generate new database credentials for a volume
that already contains an initialized database; preserve its actual credentials.

Env files use literal `KEY=value` syntax. Do not add shell quotes, `export`, or
inline comments to values. Optional `GITHUB_TOKEN` and SMTP credentials can be
added to `django.env` before sealing. The first setup includes only the two
required keys; GitHub and email integrations need their own configuration.

## Seal and validate

From the repository root, with the Kubernetes tunnel active:

```bash
bash scripts/seal-k8s-secrets.sh k3s-vps
```

The script requires `kubectl`, `kubeseal`, and Python 3. It reads existing env
files, fetches the controller's public certificate, encrypts locally, and checks
decryption using `kubeseal --validate`. It then writes:

- `k8s/manifests/postgres-sealed-secret.yaml`
- `k8s/manifests/django-sealed-secret.yaml`

It never applies resources, creates a Kubernetes Secret, runs migrations, or
prints credential values. Plain Secret descriptions travel through a local
pipe, and temporary encrypted files are removed on exit. Both resources must
validate before their output files are updated.

Commit only the encrypted resources, script, examples, and documentation. Review
the resulting YAML and preserve its outer `sync-wave: "-2"` annotation. The
annotations in `spec.template.metadata` describe the generated Secret and are
different from the SealedSecret's own annotations. Changing the sealed name or
namespace requires resealing for that exact identity.

Sealing is randomized: rerunning it changes ciphertext even if the values did
not change. Run it when preparing or updating credentials, rather than on every
build. Existing encrypted resources continue to work while their controller key
is retained. Back up all controller sealing keys off-cluster using the
`k8s-infra` backup instructions, including after key renewal.

## First sync and later changes

Push the encrypted resources to the revision watched by the portfolio Argo CD
Application. Review the full application diff before syncing. The order is:

```text
namespace (-3) -> ConfigMap and SealedSecrets (-2) -> PostgreSQL (-1)
              -> migrations (0) -> Django and media storage (1)
```

The controller creates ordinary Secrets after Argo CD applies the SealedSecrets;
do not create competing plain Secrets manually. If ordinary Secrets already
exist, decide how to adopt them before syncing these resources. The controller
will not automatically take ownership of arbitrary existing Secrets.

After an authorized sync, inspect status without reading credential values:

```bash
kubectl --context k3s-vps -n portfolio get sealedsecrets
kubectl --context k3s-vps -n portfolio wait --for=condition=Synced \
  sealedsecret/portfolio-postgres sealedsecret/portfolio-django --timeout=120s
```

Changes to Secrets consumed as environment variables require Pod replacement.
Updating `POSTGRES_PASSWORD` in a Secret does not change an initialized
PostgreSQL role's actual password. Coordinate database-level rotation and Pod
restarts instead of generating a new password and expecting it to take effect.
Changing the Django key can invalidate signed sessions and tokens.

Reference: https://github.com/bitnami/sealed-secrets
