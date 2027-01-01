#!/usr/bin/env bash
# Rebuilds the whole stack. Safe to run again after a lab reset.
#   MONITORING=1  also install Prometheus + Grafana
set -euo pipefail
cd "$(dirname "$0")"
UPSTREAM=https://github.com/shkatara/kubernetes-llm-inference
COMMIT=4a9b99e57fad78761c936c2f13f29cd09c5e88eb

if [ "${YES:-}" != 1 ]; then
  read -rp "Install into context '$(kubectl config current-context)'? [y/N] " a; [ "$a" = y ] || exit 1
fi

[ -d upstream ] || git clone -q "$UPSTREAM" upstream
git -C upstream checkout -q "$COMMIT"
k=upstream/k8s

gpus() { kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}'; }
if [ "$(gpus)" = 0 ] && [ "${SKIP_GPU_CHECK:-}" != 1 ]; then
  helm upgrade -i gpu-operator gpu-operator --repo https://helm.ngc.nvidia.com/nvidia -n gpu-operator --create-namespace --wait --timeout 20m
  for _ in $(seq 40); do [ "$(gpus)" = 0 ] || break; sleep 15; done
fi
G=$(gpus); echo "GPUs: $G"

kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.4.0/standard-install.yaml
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.4.0/manifests.yaml

mon=false
if [ "${MONITORING:-}" = 1 ]; then
  mon=true
  helm upgrade -i kube-prometheus-stack kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
    -n monitoring --create-namespace --wait --timeout 10m --set alertmanager.enabled=false \
    --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
    --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
    --set grafana.sidecar.dashboards.searchNamespace=ALL
fi

helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds -n agentgateway-system --create-namespace --version v1.7.0
helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway -n agentgateway-system --version v1.7.0 \
  --set inferenceExtension.enabled=true --set monitoring.enabled=$mon --set monitoring.proxy.namespaceSelector.any=true --wait --timeout 10m

# The key goes straight into a Secret, never into a file. Enter = no fallback (it will answer 401).
if ! kubectl get secret openrouter-secret >/dev/null 2>&1; then
  key=${OPENROUTER_API_KEY:-}
  [ -n "$key" ] || [ "${YES:-}" = 1 ] || { read -rsp "OpenRouter key (Enter to skip): " key; echo; }
  kubectl create secret generic openrouter-secret --from-literal=Authorization="${key:-unset}"
fi

for f in deployment-vllm-qwen-3b deployment-vllm-smollm2-1-7b configmap-epp-plugins rbac-epp \
  deployment-epp-qwen-3b service-epp-qwen-3b deployment-epp-smollm2-1-7b service-epp-smollm2-1-7b \
  inferencepool-qwen-3b inferencepool-smollm2-1-7b gateway-inference agentgatewaypolicy-extract-model \
  agentgatewaybackend-qwen-3b agentgatewaybackend-smollm2-1-7b httproute-models \
  agentgatewaypolicy-failover-health agentgatewaypolicy-failover-retry; do
  kubectl apply -f "$k/$f.yaml"
done

if [ "$mon" = true ]; then
  for f in podmonitor-vllm servicemonitor-epp configmap-grafana-dashboard-llm; do kubectl apply -f "$k/$f.yaml"; done
fi

# One GPU per model pod. Qwen needs two for the routing lesson; SmolLM only runs with a third.
qwen=2; smol=0
[ "$G" -ge 3 ] && smol=1
if [ "$G" = 1 ]; then qwen=1; echo "WARNING: only 1 GPU. Lessons 1, 2 and 4 work; prefix-cache routing needs 2 Qwen pods."; fi
kubectl scale deploy qwen2.5-3b-instruct --replicas=$qwen
kubectl scale deploy smollm2-1.7b-instruct --replicas=$smol
echo "Applied. First start downloads the image and model: watch with  kubectl get pods -w"
