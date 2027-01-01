# Four teams, one T4: Qwen3-0.6B on vLLM with time-slicing and Grafana

**Status: not yet run on a GPU.**

Run everything in the **KodeKloud lab terminal**, from the repo folder. Lines starting with `#` are explanations.

## 0. Check where you are

```bash
git clone https://github.com/kumailr7/llm-inference-lab.git   # get the files into the lab
cd llm-inference-lab

kubectl config current-context    # must be the lab cluster, never a work cluster
./preflight.sh                    # GPUs, node memory, disk, driver, internet access
```

## 1. Look at time-slicing

```bash
# One physical T4, but Kubernetes should count 4 GPUs. That is time-slicing.
kubectl get nodes -o custom-columns='NODE:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu'

# The setting that does it: replicas: 4
kubectl -n nvidia-device-plugin get cm nvidia-device-plugin-configs -o jsonpath='{.data.config}'; echo

# All 4 slices must be free. Delete the demo pods from timeslicing.md if you ran it.
kubectl delete deploy slice-demo --ignore-not-found
kubectl delete pod hog-1 hog-2 --ignore-not-found
```

If the GPU count is not 4, stop and see [timeslicing.md](../timeslicing.md).

## 2. Install Prometheus and Grafana

```bash
# Prometheus collects numbers, Grafana draws them.
# The two "NilUsesHelmValues=false" flags let Prometheus find our own monitors.
helm upgrade -i kube-prometheus-stack kube-prometheus-stack \
  --repo https://prometheus-community.github.io/helm-charts \
  -n monitoring --create-namespace --wait --timeout 10m \
  --set alertmanager.enabled=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --set grafana.sidecar.dashboards.searchNamespace=ALL
```

## 3. Install the GPU exporter (DCGM)

```bash
# Some clusters need the "nvidia" RuntimeClass for a pod to see the GPU. Use it only if it exists.
rc=""; kubectl get runtimeclass nvidia >/dev/null 2>&1 && rc=nvidia

# The exporter reads the whole card. It does not request a GPU, so all 4 slices stay for the teams.
helm upgrade -i dcgm-exporter dcgm-exporter \
  --repo https://nvidia.github.io/dcgm-exporter/helm-charts --version 4.10.0 \
  -n monitoring -f teams/dcgm-values.yaml --set runtimeClassName="$rc" --wait --timeout 10m

# PodMonitor (scrape the 4 teams) and the dashboard
kubectl apply -f teams/monitoring.yaml
```

## 4. Start the teams, one at a time

```bash
# team.yaml is a template: sed replaces TEAM with the team name.
# Read it first; the comments explain the vLLM settings.
cat teams/team.yaml

# Start team-a alone. The first start is slow: large image plus model download.
sed 's/TEAM/team-a/g' teams/team.yaml | kubectl apply -f -
kubectl -n team-a rollout status deploy/qwen --timeout 20m
kubectl -n team-a logs deploy/qwen | grep -iE 'kv cache|memory'   # how much memory vLLM took

# Then the others, waiting for each. Parallel starts confuse vLLM's free-memory check.
for t in team-b team-c team-d; do
  sed "s/TEAM/$t/g" teams/team.yaml | kubectl apply -f -
  kubectl -n $t rollout status deploy/qwen --timeout 20m
done

kubectl get pods -A -l app=qwen    # 4 pods Running on 1 physical GPU
```

## 5. Ask a team's model something

```bash
kubectl -n team-a port-forward svc/qwen 8000 &    # & = keep running in the background
sleep 3
curl -s localhost:8000/v1/chat/completions -H 'content-type: application/json' \
  -d '{"model":"qwen3-0.6b","max_tokens":100,"messages":[{"role":"user","content":"What is a pod? /no_think"}]}'; echo
kill %1                                           # stop the port-forward
```

## 6. Open Grafana

```bash
# Password for user "admin"
kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo

# Leave this running, then open http://PUBLIC-IP:3000 in your browser (PUBLIC IPV4 on the KodeKloud box page).
# 0.0.0.0 makes it reachable from outside. The box firewall must allow your IP.
kubectl -n monitoring port-forward --address 0.0.0.0 svc/kube-prometheus-stack-grafana 3000:80
```

In Grafana: **Dashboards > Teams on one GPU**.

## 7. Watch the GPU work

Open a second terminal.

```bash
# One team alone for 3 minutes. Note its tokens/s and time to first token.
./teams/load.sh team-a
kubectl logs -f loadgen          # prints "done" at the end; Ctrl+C to stop watching

# All four at once. Compare with the run above.
./teams/load.sh team-a team-b team-c team-d

# Heavier load: 16 parallel requests per team for 5 minutes
PARALLEL=16 SECONDS_TO_RUN=300 ./teams/load.sh team-a team-b team-c team-d
```

What to notice:

- **GPU busy** is for the whole card. Time-slicing cannot tell you which team used it.
- **Tokens/s per team** should drop when all four run, because they take turns.
- **GPU memory used** stays high even when idle: vLLM reserves its memory at startup.
- One shared vLLM server would be more efficient. Four servers are here to learn time-slicing.

## 8. Add Langfuse: see each prompt and answer

Grafana shows numbers. Langfuse shows the **requests**: prompt, answer, tokens and time, per team.
Calls go through LiteLLM, which forwards to the team's vLLM and sends the trace to Langfuse.
Calls sent straight to vLLM (steps 5 and 7) are **not** traced.

```bash
# Langfuse adds Postgres, ClickHouse, Keeper, Valkey, object storage, web and worker.
# Memory requested with everything on: 4 teams 8Gi, ClickHouse 2Gi, web + worker 1.25Gi, LiteLLM 1Gi,
# the rest about 0.6Gi. That is about 13Gi BEFORE Prometheus, Grafana, Postgres and Valkey.
# The KodeKloud T4 box has 16GB RAM and 4 vCPU, so it will very likely not fit it all: run two teams.
kubectl describe node | grep -A8 'Allocated resources'

# Short on memory? Run two teams only (saves 4Gi of requests), and use TEAMS="team-a team-b" with ask.sh below.
kubectl -n team-c scale deploy/qwen --replicas=0
kubectl -n team-d scale deploy/qwen --replicas=0

# Its databases need disks. One StorageClass must say "(default)".
kubectl get storageclass
```

No default StorageClass? On a lab cluster this adds a simple local-disk one:

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.31/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
```

```bash
# Installs cert-manager, the ClickHouse operator, Langfuse and LiteLLM. Read the script first.
cat langfuse/up.sh
```

Then run **one** of these. On the KodeKloud box use the second, with its PUBLIC IPV4, otherwise login fails.
Use the same one every time you rerun it. The public IP can change when the box restarts.

```bash
./langfuse/up.sh
```

```bash
LANGFUSE_URL="http://PUBLIC-IP:3001" ./langfuse/up.sh
```

```bash
# Login is admin@lab.local; this prints the password
kubectl -n langfuse get secret lab-keys -o jsonpath='{.data.admin-password}' | base64 -d; echo

# Leave running, then open http://PUBLIC-IP:3001
kubectl -n langfuse port-forward --address 0.0.0.0 svc/langfuse-web 3001:3000

# In another terminal: 3 questions per team through the gateway
./langfuse/ask.sh
```

In Langfuse open **Tracing**. Each trace has the question and answer; **Users** groups them by team.
Traces can take a minute to appear. Prompts are stored in full, so do not type secrets.

## If something fails

```bash
kubectl -n team-a describe pod -l app=qwen       # Pending = not enough GPU slices or node memory
kubectl -n team-a logs deploy/qwen --previous    # why it crashed
kubectl -n monitoring get pods                   # is dcgm-exporter Running?
kubectl -n monitoring logs ds/dcgm-exporter      # no GPU panels? look here
```

- `CUDA out of memory` or a memory profiling error: delete that team's pod and let it start alone.
- Pending for memory on the node: run fewer teams.

## Clean up

```bash
# Langfuse first (skip if you did not do step 8)
kubectl delete -f langfuse/litellm.yaml
helm -n langfuse uninstall langfuse
kubectl delete ns langfuse                      # also deletes the stored traces and keys
# Only if step 8 installed these two (skip if they were there before)
helm -n clickhouse-operator uninstall clickhouse-operator
helm -n cert-manager uninstall cert-manager
kubectl delete ns team-a team-b team-c team-d
kubectl delete pod loadgen --ignore-not-found
kubectl delete -f teams/monitoring.yaml
helm -n monitoring uninstall dcgm-exporter kube-prometheus-stack
```

`./teams/up.sh` does steps 2 to 4 in one go, for when the lab resets.
