# LLM inference lab

My hands-on notes for [How to Build an LLM Traffic-Aware AI Inference Platform on Kubernetes](https://www.freecodecamp.org/news/how-to-build-an-llm-traffic-aware-ai-inference-platform-on-kubernetes-with-prefix-cache-aware-routing-and-openrouter-fallback/)
by Shubham Katara, on a KodeKloud GPU Kubernetes lab instead of three GCP projects.
Manifests are the author's ([shkatara/kubernetes-llm-inference](https://github.com/shkatara/kubernetes-llm-inference)), fetched at a pinned commit.

**Status: install and failover path dry-run on a local cluster without GPUs. Not yet run on a GPU.**

Want to learn GPU sharing first? See [timeslicing.md](timeslicing.md).
Four teams on one GPU with a Grafana dashboard: [step 5](timeslicing.md#5-four-teams-share-one-card-vllm--grafana) (`./teams/up.sh`).
Prompt and answer traces with Langfuse: [step 8](teams/README.md#8-add-langfuse-see-each-prompt-and-answer) (`./langfuse/up.sh`).

## Start

    ./preflight.sh          # what the lab has: GPUs, memory, disk, outbound access
    ./setup.sh              # MONITORING=1 ./setup.sh adds Prometheus + Grafana
    kubectl get pods -w

| GPUs | Qwen pods | SmolLM pods |
|---|---|---|
| 1 | 1 | 0 |
| 2 | 2 | 0 |
| 3+ | 2 | 1 |

Use a throwaway OpenRouter key with a low spend limit, and revoke it afterwards.

## 1. One model server, no gateway

    kubectl port-forward deploy/qwen2.5-3b-instruct 8000 &
    curl -s localhost:8000/v1/chat/completions -H 'content-type: application/json' \
      -d '{"model":"qwen2.5-3b-instruct","messages":[{"role":"user","content":"hello"}]}'
    curl -s localhost:8000/metrics | grep -E '^vllm:(prefix_cache|kv_cache|num_requests)'

Notice: these counters are what the router reads to pick a pod.

## 2. Through the gateway

    kubectl get gateway,httproute,inferencepool,agentgatewaybackend
    kubectl port-forward svc/inference-gateway 8080:80 &
    ask() { curl -s localhost:8080/v1/chat/completions -H 'content-type: application/json' \
      -d "{\"model\":\"qwen2.5-3b-instruct\",\"max_tokens\":50,\"messages\":[{\"role\":\"user\",\"content\":\"$1\"}]}"; echo; }
    ask hello

Path: Gateway (reads `model` from the body) -> HTTPRoute -> InferencePool -> EPP picks the pod.

## 3. Prefix-cache aware routing (needs 2 Qwen pods)

    long=$(printf 'You are a helpful Kubernetes tutor. %.0s' {1..150})
    for i in 1 2 3 4 5 6; do ask "$long Question $i: what is a pod?" >/dev/null; done
    hits() { for p in $(kubectl get pods -l app=qwen2.5-3b-instruct -o name); do p=${p#pod/}; echo "== $p"
      kubectl get --raw "/api/v1/namespaces/default/pods/$p:8000/proxy/metrics" | grep -E '^vllm:prefix_cache_(hits|queries)_total'; done; }
    hits
    kubectl logs deploy/epp-qwen2-5-3b-instruct --tail=300 | grep -i score

Expect one pod to take most of the shared-prefix requests. The EPP adds three scores, each weighted:
`queue` 2, `kv-cache-utilization` 2, `prefix-cache` 3.

Experiment: set the `prefix-cache-scorer` weight to 0, restart, repeat and compare.

    kubectl edit configmap epp-config
    kubectl rollout restart deploy/epp-qwen2-5-3b-instruct

## 4. Fallback to OpenRouter

    kubectl scale deploy qwen2.5-3b-instruct --replicas=0
    ask hello        # "model" in the reply should now be meta-llama/llama-3.2-3b-instruct
    kubectl scale deploy qwen2.5-3b-instruct --replicas=2

Two policies do it: `pool-failover-health` evicts the local group on 5xx/429, `pool-failover-retry` replays the request.
In a dry run with no model pods, the first request still returned 503 and the next one reached OpenRouter.
Prompts sent during the fallback leave the cluster.

## 5. Optional

- Grafana (`MONITORING=1`): `kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80`;
  password is in secret `kube-prometheus-stack-grafana`, key `admin-password`.
- Two models, routed by name, with only 2 GPUs: scale Qwen to 1 and SmolLM to 1, then send `"model":"smollm2-1.7b-instruct"`.
