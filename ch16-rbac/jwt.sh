#!/bin/sh
# 표준 입력으로 받은 JWT의 payload만 풀어 몇 항목을 찍는다. 서명과 Token 자체는 찍지 않는다
python3 -c '
import sys, json, base64
p = sys.stdin.read().strip().split(".")[1]
c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
k = c.get("kubernetes.io", {})
print("sub:", c["sub"])
print("lifetime:", c["exp"] - c["iat"], "s")
if "warnafter" in k:
    print("warnafter:", k["warnafter"] - c["iat"], "s")
if "pod" in k:
    print("pod:", k["pod"]["name"])
'
