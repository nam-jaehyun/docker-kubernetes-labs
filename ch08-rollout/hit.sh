# client Pod 안에서 실행한다: kubectl -n short exec -i client -- sh -s 400 < ch08/hit.sh
# api에 요청을 N번(기본 400) 0.1초 간격으로 보내고, 응답한 api의 버전 또는 ERR를 한 줄씩 적는다.
# 버전은 FastAPI가 만드는 /openapi.json의 info.version이다.
n=${1:-400}
for i in $(seq "$n"); do
  v=$(wget -qO- -T 1 "http://${2:-api}:8000/openapi.json" 2> /dev/null \
      | grep -o '"version":"[^"]*"' | cut -d'"' -f4)
  echo "${v:-ERR}"
  sleep 0.1
done
