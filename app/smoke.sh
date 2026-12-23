#!/bin/bash
# Build한 Image를 memory 저장소로 띄워 생성, 302, 삭제(204), 삭제 뒤 404를 확인한다
# 사용: ./smoke.sh Image (예: ./smoke.sh short-api:1.3.0)
set -e
IMG=$1
C=$(docker run -d --rm -p 127.0.0.1:18000:8000 -e SHORT_STORE=memory $IMG)
trap "docker stop $C > /dev/null" EXIT
U=localhost:18000
for i in $(seq 30); do curl -sf $U/healthz > /dev/null && break; sleep 0.5; done
check() {   # 설명, 기대 코드, curl 인자...
    local want=$2 name=$1; shift 2
    local got=$(curl -so /dev/null -w '%{http_code}' "$@")
    echo "test: $name -> $got (want $want)"
    test "$got" = "$want"
}
check "POST /links" 201 -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' $U/links
check "GET /a1b2c3" 302 $U/a1b2c3
check "DELETE /links/a1b2c3" 204 -X DELETE $U/links/a1b2c3
check "GET /a1b2c3 after delete" 404 $U/a1b2c3
check "DELETE /links/a1b2c3 again" 404 -X DELETE $U/links/a1b2c3
