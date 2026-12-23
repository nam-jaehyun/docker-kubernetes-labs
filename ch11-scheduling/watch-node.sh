#!/bin/sh
# usage: sh watch-node.sh NODE INTERVAL COUNT
# N초마다 Node의 Ready 조건과 Taint(Key:효과), Node별 api Pod 수(종료 중인 Pod는 따로)를 한 줄씩 적는다
node=$1; iv=$2; n=$3; t0=$(date +%s); i=0
printf '%5s  %-8s %-34s %s\n' TIME READY TAINTS 'API PODS'
while [ $i -lt $n ]; do
  ready=$(kubectl get node $node -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
  taints=$(kubectl get node $node -o jsonpath='{range .spec.taints[*]}{.key} {.effect}{"\n"}{end}' \
    | sed 's#node.kubernetes.io/##' \
    | awk '$1!=k {if (k) printf "%s:%s ", k, e; k=$1; e=$2; next} {e=e","$2} END {if (k) printf "%s:%s", k, e}')
  pods=$(kubectl -n short get pods -l app=api --no-headers \
    -o custom-columns=NODE:.spec.nodeName,DEL:.metadata.deletionTimestamp \
    | awk '{k=$1; if ($2!="<none>") k=k"(Terminating)"; print k}' | sort | uniq -c \
    | awk '{printf "%s=%s ", $2, $1}')
  printf '%4ss  %-8s %-34s %s\n' $(( $(date +%s) - t0 )) "$ready" "${taints:-<none>}" "$pods"
  i=$((i+1)); if [ $i -lt $n ]; then sleep $iv; fi
done
