#!/usr/bin/env bash
# Send load from inside the cluster.  ./load.sh team-a   or   ./load.sh team-a team-b team-c team-d
# SECONDS_TO_RUN (default 180) and PARALLEL requests per team (default 8).
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: $0 team-a [team-b ...]"; exit 1; }
body='{"model":"qwen3-0.6b","prompt":"Explain Kubernetes.","max_tokens":400,"ignore_eos":true}'
kubectl delete pod loadgen --ignore-not-found
kubectl run loadgen --restart=Never --image=curlimages/curl --command -- sh -c "
end=\$((\$(date +%s)+${SECONDS_TO_RUN:-180}))
for t in $*; do for i in \$(seq ${PARALLEL:-8}); do
  (while [ \$(date +%s) -lt \$end ]; do
     curl -sf -o /dev/null http://qwen.\$t:8000/v1/completions -H 'content-type: application/json' -d '$body' || { echo fail \$t; sleep 2; }
   done) &
done; done; wait; echo done"
echo "Running. Watch Grafana, or: kubectl logs -f loadgen"
