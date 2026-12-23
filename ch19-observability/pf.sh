#!/bin/bash
# 관측 도구의 HTTP 포트를 이 컴퓨터의 localhost로 연다(kubectl port-forward를 Background로 띄운다)
# 9090 Prometheus, 9093 Alertmanager, 3100 Loki, 16686 Jaeger. 종료 전 PID와 명령을 대조해 본인이 시작한 프로세스만 종료한다.
for s in kps-prometheus:9090 kps-alertmanager:9093 loki:3100 jaeger:16686; do
  setsid nohup kubectl port-forward -n monitoring svc/${s%%:*} ${s##*:} > /dev/null 2>&1 < /dev/null &
  echo "$s PID=$!" >&2
done
sleep 3
for p in 9090/-/ready 9093/-/ready 3100/ready 16686/; do     # 포트마다 HTTP 응답 코드(200이면 열림)
  printf '%s=%s ' ${p%%/*} "$(curl -s -o /dev/null -w '%{http_code}' localhost:$p)"
done
echo
