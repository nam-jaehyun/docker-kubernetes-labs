#!/bin/bash
# usage: bash count.sh N [Header]
# api.short.example.com에 N번 요청해, 응답한 api의 판(/openapi.json의 info.version)을 센다
U=https://api.short.example.com:30443/openapi.json
for i in $(seq "$1"); do
  if [ -n "$2" ]; then curl -s --cacert short.crt -H "$2" $U; else curl -s --cacert short.crt $U; fi \
    | grep -o '"version":"[^"]*"' | cut -d'"' -f4
done | sort | uniq -c
