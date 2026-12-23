#!/bin/bash
# usage: drain.sh N
# Queue에 클릭 N건을 넣고, worker가 Queue를 비울 때까지 걸린 시간과 초당 처리 건수를 찍는다
N=$1; R="kubectl -n short exec deploy/cache -- redis-cli"
t0=$(date +%s.%N)
"$(dirname "$0")/clicks.sh" "$N" > /dev/null
while [ "$($R LLEN short:clicks)" -gt 0 ]; do sleep 0.2; done
t1=$(date +%s.%N)
awk -v n="$N" -v a="$t0" -v b="$t1" 'BEGIN { printf "%d clicks in %.1f s: %.0f clicks/s\n", n, b - a, n / (b - a) }'
