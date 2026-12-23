#!/bin/bash
# usage: conn.sh NS POD HOST PORT
# NS의 POD(예: deploy/web, client) 안에서 HOST:PORT로 TCP 연결을 3초 동안 시도하고 open/blocked만 찍는다
# bash가 있는 Image(api, web)는 /dev/tcp를, busybox는 nc를 쓴다
NS=$1; POD=$2; H=$3; P=$4
if kubectl -n $NS exec $POD -- sh -c 'command -v bash' > /dev/null 2>&1; then
  T="timeout 3 bash -c '</dev/tcp/$H/$P'"
else
  T="nc -z -w 3 $H $P"
fi
if kubectl -n $NS exec $POD -- sh -c "$T" > /dev/null 2>&1; then r=open; else r=blocked; fi
printf '%-22s -> %-28s %s\n' "$NS/$POD" "$H:$P" "$r"
