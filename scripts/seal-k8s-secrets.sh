#!/usr/bin/env bash

# Encrypt existing local env files; this script never applies cluster resources.
set -euo pipefail
umask 077

if (( $# > 1 )) || [[ "${1:-}" == "--help" ]]; then
  echo "Usage: $0 [kube-context]" >&2
  exit 2
fi

kube_context="${1:-k3s-vps}"
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
input_dir="$repo_root/.local/kubernetes"
output_dir="$repo_root/k8s/manifests"

for command in kubectl kubeseal python3; do
  command -v "$command" >/dev/null || {
    echo "Required command not found: $command" >&2
    exit 1
  }
done

# Check required values without displaying credentials or generating new ones.
python3 - "$input_dir" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
for filename, key in (
    ("postgres.env", "POSTGRES_PASSWORD"),
    ("django.env", "DJANGO_SECRET_KEY"),
):
    path = root / filename
    if not path.is_file():
        raise SystemExit(f"Missing credential file: {path}")
    entries = {}
    for line in path.read_text().splitlines():
        if line.strip() and not line.lstrip().startswith("#"):
            name, separator, value = line.partition("=")
            if separator:
                entries[name] = value
    value = entries.get(key, "")
    if not value or value.startswith("replace-with-"):
        raise SystemExit(f"Set a real {key} in {path} before sealing")
PY

work_dir="$(mktemp -d "$input_dir/sealing.XXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

kubeseal --context "$kube_context" \
  --controller-namespace kube-system \
  --controller-name sealed-secrets-controller \
  --fetch-cert > "$work_dir/controller-public.pem"

for component in postgres django; do
  kubectl --context "$kube_context" -n portfolio create secret generic "portfolio-$component" \
    --from-env-file="$input_dir/$component.env" --dry-run=client -o json \
    | kubeseal --cert "$work_dir/controller-public.pem" --scope strict --format yaml \
    | kubectl annotate --local --overwrite -f - \
        argocd.argoproj.io/sync-wave=-2 -o yaml \
    > "$work_dir/$component-sealed-secret.yaml"

  # Validate decryption with the existing controller, without creating a Secret.
  kubeseal --context "$kube_context" \
    --controller-namespace kube-system \
    --controller-name sealed-secrets-controller \
    --validate < "$work_dir/$component-sealed-secret.yaml"
done

# Publish only after both resources have passed validation.
for component in postgres django; do
  install -m 644 "$work_dir/$component-sealed-secret.yaml" \
    "$output_dir/$component-sealed-secret.yaml"
done
install -m 644 "$work_dir/controller-public.pem" "$input_dir/sealed-secrets-public.pem"

echo "Wrote and validated both SealedSecrets for namespace portfolio (sync wave -2)."
echo "No resources were applied. Review the encrypted YAML before committing."
