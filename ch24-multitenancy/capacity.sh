#!/bin/bash
# Worker Node마다 할당 가능한 CPU와, 그 Node에 뜬 Pod의 requests.cpu 합을 Namespace별로 보인다(밀리코어)
# 끝난 Pod(Succeeded, Failed)는 세지 않는다. 사용법: bash ch24/capacity.sh
set -eo pipefail
req=$(mktemp)
trap 'rm -f -- "$req"' EXIT
kubectl get pods -A -o json | jq -r '
  def m: if . == null then 0 elif endswith("m") then (.[:-1] | tonumber)
         else (tonumber * 1000) end;
  .items[] | select(.spec.nodeName != null and .status.phase != "Succeeded" and .status.phase != "Failed")
  | [.spec.nodeName, .metadata.namespace,
     ([.spec.containers[].resources.requests.cpu | m] | add)] | @tsv' > "$req"
printf "%-10s %-12s %8s\n" NODE NAMESPACE CPU
nodes=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name | cut -d/ -f2)
for n in $nodes; do
  a=$(kubectl get node $n -o jsonpath='{.status.allocatable.cpu}')
  printf "%-10s %-12s %8s\n" $n allocatable $( [[ $a == *m ]] && echo $a || echo $((a * 1000))m )
  awk -F'\t' -v n=$n '$1 == n { s[$2] += $3 } END { for (k in s) printf "%-10s %-12s %7dm\n", n, k, s[k] }' "$req" | sort -k2
done
