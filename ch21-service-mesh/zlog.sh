#!/bin/bash
# usage: bash zlog.sh SRC [N]
# 모든 Node의 ztunnel 접근 기록에서 출발지 Workload 이름이 SRC로 시작하는 들어오는 연결을 골라
# 최근 N개(기본 1)의 핵심 Field(출발지·목적지 신원, 오류)만 한 줄에 하나씩 찍는다
kubectl -n istio-system logs -l app=ztunnel --prefix=false --tail 300 --since 2m \
  | grep "src.workload=\"$1" | grep 'direction="inbound"' | sort | tail -"${2:-1}" \
  | while read -r l; do
      echo "$l" | grep -oE '(src\.identity|dst\.identity|error)=("[^"]*"|[^ ]*)'
    done
