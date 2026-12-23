#!/bin/sh
# usage: sh pending-reason.sh APP
# Label app=APP인 Pending Pod 하나를 골라, Scheduler가 남긴 Event 메시지(Node마다 빠진 이유)를 보여 준다
pod=$(kubectl -n short get pods -l app=$1 --field-selector status.phase=Pending -o name | head -1)
kubectl -n short get events --field-selector involvedObject.name=${pod#pod/} \
  -o custom-columns=MESSAGE:.message --no-headers
