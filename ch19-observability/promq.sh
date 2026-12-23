#!/bin/bash
# 사용법: promq.sh 'PromQL 식'
# Prometheus HTTP API(/api/v1/query)에 묻고, 결과 시계열마다 '이름{Label} 값'을 한 줄씩 찍는다
# 값은 소수 셋째 자리까지 반올림한다
curl -s localhost:9090/api/v1/query --data-urlencode "query=$1" | jq -r '
  if .status != "success" then .error else
  .data.result[] |
  "\(.metric.__name__ // "")\(.metric | del(.__name__) | to_entries |
     if length > 0 then "{" + (map("\(.key)=\"\(.value)\"") | join(",")) + "}" else "" end) \(
     .value[1] | (tonumber? // .) | if type == "number" then (. * 1000 | round / 1000) else . end)"
  end' | sed 's/^ //'
