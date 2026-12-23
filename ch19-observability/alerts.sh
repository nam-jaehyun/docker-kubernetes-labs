#!/bin/bash
# 알림의 상태를 두 곳에서 읽어 한 줄씩 찍는다
#   prometheus   : 알림 규칙마다 평가 결과. inactive(조건이 맞지 않음), pending(조건은 맞았지만 for가 아직 지나지 않음), firing(Alertmanager로 보냄)
#   alertmanager : 받은 알림. active(활성 상태, 외부 발송 여부는 별도), suppressed(억제·침묵으로 보내지 않음, by 뒤는 원인 알림)
curl -s localhost:9090/api/v1/rules | jq -r '[.data.groups[].rules[] | select(.type == "alerting")] |
  sort_by(.name) | .[] | "prometheus    \(.name)  \(.state)"'
curl -s localhost:9093/api/v2/alerts | jq -r '(map({key: .fingerprint, value: .labels.alertname}) | from_entries) as $fp |
  sort_by(.labels.alertname) | .[] |
  "alertmanager  \(.labels.alertname)  \(.status.state)\(if (.status.inhibitedBy | length) > 0
     then " by " + (.status.inhibitedBy | map($fp[.] // .) | join(",")) else "" end)"'
