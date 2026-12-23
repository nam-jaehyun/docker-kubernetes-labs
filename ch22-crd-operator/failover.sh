#!/bin/bash
# primary Pod를 갑자기 끝낸 뒤(grace period 1초) 0.5초마다 Redirect(조회 + 클릭 수 UPDATE)를 보내, 응답 코드가 바뀐 시각만 찍는다
# 실패한 뒤 연속 10번 302가 나오면 끝내고, 새 primary를 찍는다
# 사용: bash failover.sh http://short.example.com:30081/a1b2c3
U=$1; N=short
P=$(kubectl -n $N get cluster db -o jsonpath='{.status.currentPrimary}')
echo "primary before: $P"
kubectl -n $N delete pod $P --grace-period=1 --wait=false > /dev/null
t0=$(date +%s%N); last=; failed=0; ok=0
for i in $(seq 240); do
    c=$(curl -s -o /dev/null -m 2 -w '%{http_code}' $U)
    ms=$(( ($(date +%s%N) - t0) / 1000000 ))
    [ "$c" != "$last" ] && printf '%3d.%ds  %s\n' $((ms / 1000)) $((ms % 1000 / 100)) $c
    last=$c
    if [ "$c" = 302 ]; then [ $failed = 1 ] && ok=$((ok + 1)); else failed=1; ok=0; fi
    [ $ok -ge 10 ] && break
    sleep 0.5
done
echo "primary after: $(kubectl -n $N get cluster db -o jsonpath='{.status.currentPrimary}')"
