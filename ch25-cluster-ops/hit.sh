#!/bin/bash
# 두 요청 뒤 0.5초 대기한다. api(앱)와 kube-apiserver(/readyz)에 요청을 하나씩 보내고, 시각과 두 응답 코드를 한 줄씩 적는다.
# 사용(cp-1): bash ch25/hit.sh "${C:?}/a1b2c3" > hits.txt
# 앱은 302(Redirect), apiserver는 200(준비됨)이 정상이다. 응답이 없으면 000이다.
A=${1:?}
K=${2:-https://10.0.1.21:6443/readyz}
while true; do
  a=$(curl -s -o /dev/null -m 1 -w '%{http_code}' "$A")
  k=$(curl -s --cacert /etc/kubernetes/pki/ca.crt -o /dev/null -m 1 -w '%{http_code}' "$K")
  echo "$(date +%T) $a $k"
  sleep 0.5
done
