#!/bin/bash
# 방금 Build한 Image를 띄워 /healthz, 링크 생성, 302 Redirect를 확인한다
set -e
IMG=$1
C=$(docker run -d --rm -p 127.0.0.1:18000:8000 -e SHORT_STORE=memory $IMG)
trap "docker stop $C > /dev/null" EXIT
for i in $(seq 30); do curl -sf localhost:18000/healthz > /dev/null && break; sleep 0.5; done
curl -sf -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' localhost:18000/links > /dev/null
code=$(curl -so /dev/null -w '%{http_code}' localhost:18000/a1b2c3)
echo "test: GET /a1b2c3 -> $code (want 302)"
test "$code" = 302
