#!/bin/sh
# usage: sh count.sh APP
# Label app=APP인 Pod를 놓인 Node와 상태(phase)별로 센다. 아직 배치되지 않은 Pod의 Node가 <none>이다. 배치 후에도 시작 전에는 Pending일 수 있다.
kubectl -n short get pods -l app=$1 --no-headers \
  -o custom-columns=NODE:.spec.nodeName,STATUS:.status.phase | sort | uniq -c
