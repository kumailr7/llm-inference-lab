#!/usr/bin/env bash
# Send a few questions through LiteLLM as each team, so traces show up in Langfuse.  ./ask.sh [count]   TEAMS="team-a team-b" to ask only some
set -euo pipefail
key=$(kubectl -n langfuse get secret lab-keys -o jsonpath='{.data.litellm-key}' | base64 -d)
kubectl -n langfuse port-forward svc/litellm 4000 >/dev/null & pf=$!
trap 'kill $pf' EXIT
sleep 3
for i in $(seq "${1:-3}"); do
  for t in ${TEAMS:-team-a team-b team-c team-d}; do
    out=$(curl -sS --fail-with-body localhost:4000/v1/chat/completions -H "Authorization: Bearer $key" -H 'content-type: application/json' \
      -d "{\"model\":\"$t\",\"max_tokens\":200,\"metadata\":{\"trace_user_id\":\"$t\"},\"messages\":[{\"role\":\"user\",\"content\":\"Question $i: what is a Kubernetes pod? /no_think\"}]}" 2>&1) &&
      echo "$t $i ok" || echo "$t $i FAILED: $out"
  done
done
