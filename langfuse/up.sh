#!/usr/bin/env bash
# Langfuse (traces) + LiteLLM (gateway to the four teams). Run after the teams are up. Safe to run again.
#   LANGFUSE_URL=...  the address your browser will use for Langfuse, if not http://localhost:3001
set -euo pipefail
cd "$(dirname "$0")"

if [ "${YES:-}" != 1 ]; then
  read -rp "Install into context '$(kubectl config current-context)'? [y/N] " a; [ "$a" = y ] || exit 1
fi
kubectl get storageclass -o jsonpath='{range .items[*]}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' | grep -qx true ||
  { echo "No default StorageClass, so Langfuse's databases would stay Pending. See 'Langfuse' in teams/README.md"; exit 1; }

# Skip only a cert-manager that someone else installed; our own release is re-run so a failed install gets fixed.
if ! kubectl get crd certificates.cert-manager.io >/dev/null 2>&1 || helm status cert-manager -n cert-manager >/dev/null 2>&1; then
  helm upgrade -i cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.20.2 \
    -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 10m
fi
helm upgrade -i clickhouse-operator oci://ghcr.io/clickhouse/clickhouse-operator-helm --version 0.0.9 \
    -n clickhouse-operator --create-namespace --wait --timeout 10m

kubectl get ns langfuse >/dev/null 2>&1 || kubectl create ns langfuse
# Random keys, created once and kept only in the cluster.
kubectl -n langfuse get secret lab-keys >/dev/null 2>&1 || kubectl -n langfuse create secret generic lab-keys \
  --from-literal=public-key="pk-lf-$(openssl rand -hex 16)" \
  --from-literal=secret-key="sk-lf-$(openssl rand -hex 16)" \
  --from-literal=admin-password="$(openssl rand -hex 12)" \
  --from-literal=litellm-key="sk-$(openssl rand -hex 24)"

helm upgrade -i langfuse langfuse --repo https://langfuse.github.io/langfuse-k8s --version 2.4.3 \
  -n langfuse -f values.yaml --set langfuse.nextauth.url="${LANGFUSE_URL:-http://localhost:3001}" --wait --timeout 20m
kubectl apply -f litellm.yaml
kubectl -n langfuse rollout status deploy/litellm --timeout 10m

echo "Langfuse: kubectl -n langfuse port-forward --address 0.0.0.0 svc/langfuse-web 3001:3000"
echo "Login:    admin@lab.local / kubectl -n langfuse get secret lab-keys -o jsonpath='{.data.admin-password}' | base64 -d; echo"
