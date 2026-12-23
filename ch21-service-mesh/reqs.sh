#!/bin/bash
# usage: bash reqs.sh
# waypoint의 istio_requests_total을 출발지, 목적지, 응답 코드, 응답 Flag별 누적 요청 수로 줄여 찍는다
kubectl -n short exec deploy/waypoint -- pilot-agent request GET stats/prometheus 2> /dev/null \
  | grep '^istio_requests_total' \
  | sed -E 's/.*source_workload="([^"]*)".*destination_workload="([^"]*)".*response_code="([^"]*)".*response_flags="([^"]*)".*\} ([0-9]+)$/\1 \2 \3 \4 \5/' \
  | sort -k2,2 -k3,3 | (echo "SOURCE DESTINATION CODE FLAGS COUNT"; cat) | column -t
