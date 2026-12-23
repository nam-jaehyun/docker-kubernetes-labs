#!/bin/bash
# usage: triage.sh POD [NS]
# Pod 하나의 phase와 conditions, Container의 state·lastState·restartCount, 대기 메시지,
# 그 Pod의 마지막 Event 3줄을 한 화면에 찍는다
P=$1; NS=${2:-short}
kubectl -n $NS get pod $P -o json | jq -r '
  "phase=\(.status.phase) " + ([.status.conditions[]? | select(.type != "PodReadyToStartContainers")
    | "\(.type)=\(.status)"] | join(" ")),
  (.status.containerStatuses[]? |
    ("\(.name): restarts=\(.restartCount) ready=\(.ready) state=\(.state | keys[0]) \(.state[].reason // "")"
      | rtrimstr(" ")),
    (.state.waiting.message // empty | "  message: " +
      (if length > 80 then .[:38] + " ... " + .[-38:] else . end)),
    (.lastState.terminated // empty | "  last: terminated \(.reason) exitCode=\(.exitCode)"))'
kubectl -n $NS events --for pod/$P -o json | jq -r '.items[-3:][] |
  "event \(.type) \(.reason) x\(.count // 1): \(.message)"' | cut -c1-90
