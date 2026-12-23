#!/bin/bash
# 사용법: logq.sh 'LogQL' [기간(기본 15m)] [줄 수(기본 20)]
# Log Query는 찾은 줄을 오래된 것부터, 지표 Query(count_over_time 등)는 "Label  값"을 찍는다
Q=$1; SINCE=${2:-15m}; LIMIT=${3:-20}
if [[ "$Q" == *_over_time* || "$Q" == sum* || "$Q" == rate* ]]; then
  curl -s -G localhost:3100/loki/api/v1/query --data-urlencode "query=$Q" | jq -r '
    .data.result[] | "\(.metric | to_entries | map("\(.key)=\(.value)") | join(","))  \(.value[1])"' | sed 's/^  //'
else
  curl -s -G localhost:3100/loki/api/v1/query_range --data-urlencode "query=$Q" \
    --data-urlencode "since=$SINCE" --data-urlencode "limit=$LIMIT" | jq -r '
    [.data.result[] | .values[]] | sort_by(.[0]) | .[] | .[1]'
fi
