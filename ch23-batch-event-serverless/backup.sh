#!/bin/sh
# db 백업: pg_dump로 데이터베이스 short를 /backup 아래 파일 하나로 남긴다
# 접속 정보는 환경 변수 PGHOST, PGPORT, PGUSER, PGDATABASE, PGPASSWORD로 받는다
# 종료 코드: 0 성공, 1 pg_dump 실패(다시 해 볼 만함), 2 설정 오류(db 이름을 찾을 수 없음)
getent hosts "$PGHOST" > /dev/null || { echo "backup: unknown host $PGHOST"; exit 2; }
F=/backup/short-$(date +%Y%m%d-%H%M%S).sql
pg_dump > "$F" || { echo "backup: pg_dump failed"; rm -f "$F"; exit 1; }
echo "backup: $(wc -c < "$F") bytes -> $F"
# 실습용: HOLD(초)를 주면 오래 걸리는 백업을 흉내 낸다
[ -z "$HOLD" ] || sleep "$HOLD"
