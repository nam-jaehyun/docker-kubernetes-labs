#!/bin/bash
# usage: bash sniff.sh   (Worker에서 실행, sudo 필요)
# Node 사이 Pod Traffic(Calico IPIP의 tunl0)을 6초 동안 잡는 동안 short.example.com에 10번 요청하고,
# 평문으로 보인 요청 줄 수와 목적지 포트별 패킷 수를 센다
sudo timeout 6 tcpdump -i tunl0 -nn -A -l 'tcp port 8080 or tcp port 8000 or tcp port 15008' \
  > /tmp/cap.txt 2> /dev/null &
sleep 1
for i in $(seq 10); do
  curl -s -o /dev/null -H 'Host: short.example.com' http://10.0.1.32:30081/a1b2c3
done
wait
echo "plaintext 'GET /a1b2c3': $(grep -c 'HTTP: GET /a1b2c3' /tmp/cap.txt)"
for p in 8080 8000 15008; do
  echo "packets to :$p: $(grep -cE "> [0-9.]+\.$p: " /tmp/cap.txt)"
done
