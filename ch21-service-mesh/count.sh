#!/bin/bash
# usage: bash count.sh N
# short.example.com/openapi.json에 N번 요청해, 응답한 api의 판(info.version)을 센다
# 경로는 Traefik → web(nginx) → api:8000이므로, web → api 구간의 규칙이 적용된다
U=http://short.example.com:30081/openapi.json
for i in $(seq "$1"); do
  curl -s $U | grep -o '"version":"[^"]*"' | cut -d'"' -f4
done | sort | uniq -c
