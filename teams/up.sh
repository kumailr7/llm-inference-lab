#!/usr/bin/env bash
# Four teams, one T4: a Qwen3-0.6B vLLM server per team on its own time slice, plus Grafana. Safe to run again.
set -euo pipefail
cd "$(dirname "$0")"

if [ "${YES:-}" != 1 ]; then
  read -rp "Install into context '$(kubectl config current-context)'? [y/N] " a; [ "$a" = y ] || exit 1
fi
G=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}')
[ "$G" -ge 4 ] || { echo "Need 4 nvidia.com/gpu (time-slicing), found $G. See ../timeslicing.md"; exit 1; }

helm upgrade -i kube-prometheus-stack kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  -n monitoring --create-namespace --wait --timeout 10m --set alertmanager.enabled=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --set grafana.sidecar.dashboards.searchNamespace=ALL

# DCGM exporter reads the whole card. It requests no nvidia.com/gpu, so it does not take a team's slice.
rc=""; kubectl get runtimeclass nvidia >/dev/null 2>&1 && rc=nvidia
helm upgrade -i dcgm-exporter dcgm-exporter --repo https://nvidia.github.io/dcgm-exporter/helm-charts --version 4.10.0 \
  -n monitoring -f dcgm-values.yaml --set runtimeClassName="$rc" --wait --timeout 10m

kubectl apply -f monitoring.yaml

# One team at a time: vLLM measures free GPU memory at startup, and parallel starts confuse it.
for t in team-a team-b team-c team-d; do
  sed "s/TEAM/$t/g" team.yaml | kubectl apply -f -
  kubectl -n "$t" rollout status deploy/qwen --timeout 20m
done

echo "Grafana:  kubectl -n monitoring port-forward --address 0.0.0.0 svc/kube-prometheus-stack-grafana 3000:80"
echo "Password: kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo"
