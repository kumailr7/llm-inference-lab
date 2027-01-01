#!/usr/bin/env bash
# What does this lab actually have? Read-only apart from one short-lived curl pod.
set -u
echo "context: $(kubectl config current-context)"
kubectl version 2>/dev/null | grep -i server
echo "cluster-admin: $(kubectl auth can-i '*' '*' --all-namespaces)"
echo; echo "node | GPUs | GPU model | GPU MiB | driver | cpu | memory | disk | taints"
kubectl get nodes -o json | python3 -c '
import json,sys
for n in json.load(sys.stdin)["items"]:
    a,l=n["status"]["allocatable"],n["metadata"].get("labels",{})
    print(" | ".join([n["metadata"]["name"],a.get("nvidia.com/gpu","0"),l.get("nvidia.com/gpu.product","?"),l.get("nvidia.com/gpu.memory","?"),
      l.get("nvidia.com/cuda.driver-version.full","?"),a["cpu"],a["memory"],a.get("ephemeral-storage","?"),
      ",".join(t["key"]+":"+t["effect"] for t in n["spec"].get("taints",[])) or "-"]))'
echo; echo "outbound access (any HTTP code is fine, 000 means blocked):"
kubectl run preflight-net --rm -i -q --restart=Never --image=curlimages/curl --command -- sh -c \
  'for u in https://huggingface.co https://registry-1.docker.io/v2/ https://registry.k8s.io https://cr.agentgateway.dev https://openrouter.ai; do echo "$u $(curl -so /dev/null -m 10 -w "%{http_code}" $u)"; done'
