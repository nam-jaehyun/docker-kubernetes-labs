#!/bin/bash
# usage: gitea-secret.sh NAME FILE
# 파일 내용을 저장소 short/api의 Actions secret NAME으로 올린다. 값은 화면에 찍지 않고 응답 코드만 찍는다
G=http://10.0.1.10:3000/api/v1/repos/short/api/actions/secrets/$1
jq -Rs '{data: .}' $2 | curl -s -o /dev/null -w "$1 %{http_code}\n" -X PUT \
    -H "Authorization: token $(cat ~/.gitea-token)" -H 'Content-Type: application/json' -d @- $G
