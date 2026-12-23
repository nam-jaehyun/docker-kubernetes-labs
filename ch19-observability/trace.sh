#!/bin/bash
# 사용법: trace.sh            → 최근 15분 동안 서비스 api가 든 Trace 5개(trace_id, 맨 위 Span의 시간과 이름)
#         trace.sh TRACE_ID   → 그 Trace의 Span을 부모 아래 자식 순서로(걸린 ms, 서비스, Span 이름)
#                               Span 이름 앞의 들여쓰기가 부모와 자식 관계다. Node마다 시계가 조금씩 달라
#                               시작 시각은 찍지 않는다
# Jaeger의 HTTP API v3(16686)를 쓴다
J=localhost:16686/api/v3/traces
SPANS='[.result.resourceSpans[]? |
  (.resource.attributes[] | select(.key == "service.name") | .value.stringValue) as $svc |
  .scopeSpans[].spans[] | {t: .traceId, id: .spanId, p: (.parentSpanId // ""), svc: $svc, name,
    s: (.startTimeUnixNano | tonumber), e: (.endTimeUnixNano | tonumber)}]'
if [ -z "$1" ]; then
  curl -s -G $J --data-urlencode query.service_name=api --data-urlencode query.num_traces=5 \
    --data-urlencode query.start_time_min=$(date -u -d '-15 min' +%FT%TZ) \
    --data-urlencode query.start_time_max=$(date -u +%FT%TZ) | jq -r "$SPANS"' |
    group_by(.t) | sort_by(map(.s) | min) | reverse | .[] |
    ((map(select(.p == "")) | first) // min_by(.s)) as $r |
    "\($r.t)  \(($r.e - $r.s) / 1e6 | floor)ms  \($r.svc) \($r.name)"'
else
  { echo -e "dur_ms\tservice\tspan"
    curl -s $J/$1 | jq -r "$SPANS"' | . as $all | (map({key: .id, value: .}) | from_entries) as $by |
      def kids($i): [$all[] | select(.p == $i)] | sort_by(.s);
      def tree($sp; $d): "\(($sp.e - $sp.s) / 1e6 | floor)\t\($sp.svc)\t\("  " * $d)\($sp.name)",
                         (kids($sp.id)[] | tree(.; $d + 1));
      [$all[] | select(.p as $q | $q == "" or ($by | has($q) | not))] | sort_by(.s) | .[] | tree(.; 0)'
  } | column -t -s $'\t'
fi
