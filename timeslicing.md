# GPU time-slicing on a T4

The device plugin advertises one physical GPU as several `nvidia.com/gpu`. Pods take turns on the GPU.
Memory is **shared with no limit per pod**, and a crash in one can affect the others. It does not make the GPU faster.

**Status: not yet run on a GPU.**

## On the KodeKloud lab: it is already on

Seen 2027-01-01: one node, one T4 (15360 MiB), no GPU Operator, device plugin installed with Helm and already set to 4 slices.
**Skip steps 1 and 4.** Read the setting instead:

    kubectl -n nvidia-device-plugin get cm nvidia-device-plugin-configs -o jsonpath='{.data.config}'; echo

Do not run `setup.sh` on this lab yet: it would see "4 GPUs" and start two Qwen pods that do not fit on one card.

## 0. Look first

    kubectl get pods -A | grep -E 'gpu-operator|device-plugin'
    kubectl get clusterpolicies.nvidia.com          # exists = GPU Operator; the steps below need it
    kubectl get nodes -o custom-columns='NODE:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu'

Write down the GPU count per node. Make sure no GPU pods are running before you change anything.

## 1. Turn it on (4 slices per GPU)

    NS=$(kubectl get pods -A --no-headers | awk '/gpu-operator/ {print $1; exit}')
    kubectl apply -n $NS -f - <<'YAML'
    apiVersion: v1
    kind: ConfigMap
    metadata:
      name: time-slicing
    data:
      any: |-
        version: v1
        sharing:
          timeSlicing:
            resources:
            - name: nvidia.com/gpu
              replicas: 4
    YAML
    kubectl get clusterpolicies.nvidia.com cluster-policy -o jsonpath='{.spec.devicePlugin.config}'; echo   # note the old value
    kubectl patch clusterpolicies.nvidia.com cluster-policy --type merge \
      -p '{"spec":{"devicePlugin":{"config":{"name":"time-slicing","default":"any"}}}}'

Wait a minute, then repeat the node command from step 0. The count should be 4 times higher.

    kubectl get nodes -o json | grep -E 'nvidia.com/gpu\.(replicas|product)'

Notice: `replicas: 4`, and the product name gains `-SHARED`.

## 2. Four pods, one card

    kubectl apply -f - <<'YAML'
    apiVersion: apps/v1
    kind: Deployment
    metadata: {name: slice-demo}
    spec:
      replicas: 4
      selector: {matchLabels: {app: slice-demo}}
      template:
        metadata: {labels: {app: slice-demo}}
        spec:
          containers:
          - name: c
            image: nvidia/cuda:12.4.1-base-ubuntu22.04
            command: ["sh", "-c", "nvidia-smi -L; sleep 3600"]
            resources: {limits: {nvidia.com/gpu: 1}}
    YAML
    kubectl rollout status deploy/slice-demo
    for p in $(kubectl get pods -l app=slice-demo -o name); do echo "$p $(kubectl logs $p)"; done

Pods on the same node print the **same GPU UUID**. With 2 GPU nodes the pods may be split between them.

    kubectl delete deploy slice-demo

## 3. See that memory is not isolated

Two pods on the same node, each asking for 10 GiB of a 16 GiB card:

    NODE=$(kubectl get nodes -l nvidia.com/gpu.present=true -o jsonpath='{.items[0].metadata.name}')
    for n in 1 2; do kubectl apply -f - <<YAML
    apiVersion: v1
    kind: Pod
    metadata: {name: hog-$n}
    spec:
      restartPolicy: Never
      nodeSelector: {kubernetes.io/hostname: $NODE}
      containers:
      - name: c
        image: vllm/vllm-openai:v0.11.1
        command: ["python3", "-c", "import torch,time; x=torch.ones(10*1024**3,dtype=torch.uint8,device='cuda'); print('got 10 GiB',flush=True); time.sleep(600)"]
        resources: {limits: {nvidia.com/gpu: 1}}
    YAML
    kubectl wait --for=condition=Ready pod/hog-$n --timeout=15m; sleep 30; done
    kubectl logs hog-1; kubectl logs hog-2

Expect `hog-1` to succeed and `hog-2` to fail with `CUDA out of memory`, although Kubernetes scheduled both.
The image is several GB, so the first pull is slow.

    kubectl delete pod hog-1 hog-2

## 4. Turn it off

    kubectl patch clusterpolicies.nvidia.com cluster-policy --type merge \
      -p '{"spec":{"devicePlugin":{"config":{"name":"","default":""}}}}'

If step 1 showed an old value, put that back instead. Do this before the routing lesson in the README.

## Check yourself

1. Why did Kubernetes schedule `hog-2` when the memory was not there?
2. When is time-slicing fine, and when would you need MIG or a GPU per pod?

## If it goes wrong

- GPU count unchanged: `kubectl get pods -n $NS` and check the `nvidia-device-plugin` pods restarted and their logs.
- `nvidia-smi: not found` in a pod: add `runtimeClassName: nvidia` to the pod spec.

## 5. Four teams share one card (vLLM + Grafana)

Each team gets a namespace with its own Qwen3-0.6B server on one slice. Step 3 pods must be gone, so all 4 slices are free.

    ./preflight.sh                      # note node memory: four vLLM servers plus Prometheus need room
    ./teams/up.sh                       # Prometheus, Grafana, GPU exporter, then the teams one by one

`up.sh` prints how to open Grafana. Open the dashboard **Teams on one GPU**, then:

    ./teams/load.sh team-a                          # one team alone
    ./teams/load.sh team-a team-b team-c team-d     # everyone at once

Compare: the card is busy both times, but with four teams each gets fewer tokens/s.

- GPU panels show the **whole card**. Time-slicing gives no per-team GPU percentage; the per-team panels come from vLLM.
- `--gpu-memory-utilization` is a promise each server keeps, not isolation.
- One vLLM server shared by all teams would be more efficient for one model. Four servers are here to learn time-slicing.

Clean up:

    kubectl delete ns team-a team-b team-c team-d
    kubectl delete pod loadgen --ignore-not-found
    kubectl delete -f teams/monitoring.yaml
    helm -n monitoring uninstall dcgm-exporter kube-prometheus-stack
