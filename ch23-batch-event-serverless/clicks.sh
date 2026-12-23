#!/bin/bash
# usage: clicks.sh N
# 행사 때 몰린 클릭을 흉내 낸다. Queue short:clicks에 클릭 N건을 한꺼번에 넣고 Queue 길이를 찍는다
# 클릭은 준비 단계에서 만든 링크 u00001~u20000에 차례로 고르게 나눈다
kubectl -n short exec deploy/cache -- redis-cli EVAL \
  "for i = 1, tonumber(ARGV[1]) do
     redis.call('LPUSH', KEYS[1], string.format('u%05d', (i - 1) % 20000 + 1))
   end
   return redis.call('LLEN', KEYS[1])" 1 short:clicks "$1"
