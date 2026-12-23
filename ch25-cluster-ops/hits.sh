#!/bin/bash
# hit.sh가 남긴 파일을 요약한다: 요청 수, 앱과 apiserver의 응답 코드별 수,
# 실패가 이어진 구간마다 시작 시각, 끝 시각, 실패 수
# 사용: ch25/hits.sh hits.txt
f=${1:-hits.txt}
echo "requests $(wc -l < "$f")"
awk '{a[$2]++} END {for (c in a) printf "app %s %d\n", c, a[c]}' "$f" | sort
awk '{k[$3]++} END {for (c in k) printf "apiserver %s %d\n", c, k[c]}' "$f" | sort
for col in 2:302:app 3:200:apiserver; do
  IFS=: read -r n ok name <<< "$col"
  awk -v n="$n" -v ok="$ok" -v name="$name" '
    $n != ok { if (!c) s = $1; e = $1; c++; next }
    c { printf "%s failed %s ~ %s (%d)\n", name, s, e, c; c = 0 }
    END { if (c) printf "%s failed %s ~ %s (%d)\n", name, s, e, c }' "$f"
done
