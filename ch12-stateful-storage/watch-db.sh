#!/bin/sh
# usage: sh watch-db.sh NODE INTERVAL COUNT
# N초마다 Node의 Ready 조건과 db-0 Pod의 Node, Ready 조건, 상태(종료 중이면 Terminating)를 한 줄씩 적는다
node=$1; iv=$2; n=$3; t0=$(date +%s); i=0
printf '%5s  %-9s %-10s %-9s %s\n' TIME NODE-READY DB-0-NODE POD-READY STATUS
while [ $i -lt $n ]; do
  ready=$(kubectl get node $node -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
  pod=$(kubectl -n short get pod db-0 --ignore-not-found -o jsonpath='{.spec.nodeName} {.status.conditions[?(@.type=="Ready")].status} {.status.phase} {.metadata.deletionTimestamp}')
  set -- $pod
  if [ -n "$4" ]; then st=Terminating; else st=${3:-<none>}; fi
  printf '%4ss  %-9s %-10s %-9s %s\n' $(( $(date +%s) - t0 )) "$ready" "${1:-<none>}" "${2:-<none>}" "$st"
  i=$((i+1)); if [ $i -lt $n ]; then sleep $iv; fi
done
