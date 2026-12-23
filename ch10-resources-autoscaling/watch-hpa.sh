# HPA api를 N초마다 M번 보고, 시작부터 지난 시간, 평균 CPU 사용률, 지금 Pod 수와 HPA가 정한 Pod 수를 한 줄씩 적는다
# 사용법: sh ch10/watch-hpa.sh 15 12   (15초마다 12번)
every=${1:-15}; times=${2:-12}; start=$(date +%s)
J='{.status.currentMetrics[0].resource.current.averageUtilization} {.status.currentReplicas} {.status.desiredReplicas}'
for i in $(seq "$times"); do
  sleep "$every"
  kubectl -n short get hpa api -o jsonpath="$J" \
    | awk -v t=$(( $(date +%s) - start )) '{printf "%4ds  cpu=%s%%  replicas=%s -> %s\n", t, $1, $2, $3}'
done
