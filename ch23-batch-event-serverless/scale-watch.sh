#!/bin/bash
# usage: scale-watch.sh MAX_SECONDS [until]
# 1초마다 Queue 길이와 worker 복제본 수(원하는 수/준비된 수)를 보고, worker 칸이 바뀌거나 Queue가 처음 비었을 때만 한 줄 찍는다
# until = empty(Queue가 비면 멈춤), zero(worker가 0개가 되면 멈춤). 없으면 MAX_SECONDS까지
T=$1; U=$2; R="kubectl -n short exec deploy/cache -- redis-cli"
t0=$(date +%s); last=""; emptied=""
while :; do
  t=$(( $(date +%s) - t0 ))
  q=$($R LLEN short:clicks)
  s=$(kubectl -n short get deploy worker -o jsonpath='{.spec.replicas}')
  r=$(kubectl -n short get deploy worker -o jsonpath='{.status.readyReplicas}')
  w="${s:-0}/${r:-0}"
  if [ "$w" != "$last" ] || { [ "$q" = 0 ] && [ -z "$emptied" ]; }; then
    printf "%4ds  queue=%-7s worker=%s\n" "$t" "$q" "$w"; last=$w
  fi
  [ "$q" = 0 ] && emptied=1
  [ "$U" = empty ] && [ "$q" = 0 ] && break
  [ "$U" = zero ] && [ "${s:-0}" = 0 ] && [ "${r:-0}" = 0 ] && break
  [ "$t" -ge "$T" ] && break
  sleep 1
done
