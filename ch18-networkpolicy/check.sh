#!/bin/bash
# 연결 검증 표: 열려야 할 연결과 막혀야 할 연결을 출발지 Pod에서 하나씩 새로 시험한다
# 열: Namespace, 출발지 Pod, 도착지, 포트, 기대 결과(open/blocked)
C="bash $(dirname "$0")/conn.sh"
while read -r ns pod host port want; do
  got=$($C "$ns" "$pod" "$host" "$port" | awk '{print $NF}')
  [ "$got" = "$want" ] && m=ok || m="FAIL($got)"
  printf '%-44s %-8s %s\n' "$ns/$pod -> $host:$port" "$want" "$m"
done <<'T'
traefik deploy/traefik web.short 80 open
traefik deploy/traefik api.short 8000 open
short deploy/web api 8000 open
short deploy/api db 5432 open
short deploy/web db 5432 blocked
short client api 8000 blocked
short-dev client api.short 8000 blocked
traefik client web.short 80 blocked
short deploy/api www.example.com 443 blocked
short-dev client www.example.com 443 blocked
T
