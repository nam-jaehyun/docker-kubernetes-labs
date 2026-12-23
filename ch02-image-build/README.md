# 2강 Image와 Dockerfile: api Image 만들기

2강 "따라 해 보기"의 실행 순서다. Docker Engine을 설치한 docker-1에서, short.example.com의 api(Python 3.13 + FastAPI + uvicorn)를 Image로 만든다. 처음 쓴 Dockerfile에서 시작해 Context, Build Cache, Base Image, Multi-Stage, 실행 사용자를 차례로 고치고, Local Registry에 올려 Tag와 Digest로 받아 본다.

## 필요한 것

| 항목 | 값 |
|---|---|
| 서버 | docker-1 (10.0.1.10), Ubuntu 24.04 LTS, 2 vCPU, 메모리 4GB, 디스크 20GB |
| Docker | 설치한 Docker Engine 29.9.2, docker-buildx-plugin 0.38.1 |
| Image | `python:3.13`, `python:3.13-slim`, `python:3.13-alpine`, `python:3.13.18`, `python:3.13.18-slim`, `golang:1.27`, `registry:3` |
| 앱 | 이 폴더의 [`app/`](app/): 이 강의 시점의 예제 앱 1.0.0 (FastAPI 0.162.0, uvicorn 0.54.0, 고정 버전은 `app/requirements.txt`). 저장소 최상위 `app/`은 계속 바뀌는 최신 버전이다 |

Image를 받는 데 약 2GB의 디스크가 필요하다. 이 저장소를 docker-1의 홈 디렉터리에 `docker-kubernetes-labs`라는 이름으로 받아 둔다.

```bash
git clone https://github.com/nam-jaehyun/docker-kubernetes-labs ~/docker-kubernetes-labs
```

## 이 폴더의 파일

| 파일 | 쓰는 단계 | 내용 |
|---|---|---|
| `Dockerfile.naive` | 2 | 처음 쓴 버전. `COPY . .` 뒤에 `pip install`, shell 형식 CMD |
| `dockerignore` | 3 | `.dockerignore`로 복사해 쓴다 |
| `Dockerfile.cache` | 4 | `requirements.txt`를 먼저 복사해 설치 단계를 Cache로 남긴다 |
| `Dockerfile.slim` | 5 | Base를 `python:3.13-slim`으로 바꾼다 |
| `Dockerfile.multistage` | 6 | `python:3.13.18`에서 `/opt/venv`를 만들고 `-slim`으로 복사한다 |
| `Dockerfile` | 7 | 최종 버전. Multi-Stage + root가 아닌 사용자(UID 10001) + exec 형식 ENTRYPOINT/CMD. `app/Dockerfile`과 같다 |
| `static-go/` | 6 | 비교용: 단축 코드 하나만 Redirect하는 Go 서버를 `scratch` Image로 만든다 |

## 실행 순서

작업 디렉터리는 `~/api`다. 앱을 복사해 와서 그 안에서 Dockerfile을 한 단계씩 바꾼다. Shell 변수 `$L`과 `$D`를 쓰므로 같은 Terminal에서 이어서 실행한다.

### 1단계: 앱 준비와 Host에서 실행

```bash
L=~/docker-kubernetes-labs/ch02-image-build   # 이 강의의 앱과 단계별 Dockerfile이 있는 폴더
mkdir ~/api && cp -r $L/app/short $L/app/requirements.txt ~/api/
cd ~/api
find . -type f | sort
python3 --version
sudo apt install -y python3.12-venv
python3 -m venv .venv && .venv/bin/pip install -q -r requirements.txt
.venv/bin/uvicorn short.main:app --port 8000 > /tmp/uv.log 2>&1 &
sleep 3
curl -s -X POST localhost:8000/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}'; echo
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' localhost:8000/a1b2c3
kill %1
```

확인: Host의 Python은 3.12.3이다. Redirect 응답은 `302 https://www.example.com/docs/start`다. `python3.12-venv`가 없으면 `ensurepip is not available` 오류가 난다.

### 2단계: 처음 쓴 Dockerfile로 Build

```bash
cp $L/Dockerfile.naive Dockerfile
docker build -t short-api:naive .
docker images short-api
docker history short-api:naive --format '{{.Size}}\t{{.CreatedBy}}' | cut -c1-60
docker run --rm short-api:naive ls -a /app
```

확인: Build Log의 `transferring context`가 약 30MB이고, `JSONArgsRecommended` 경고가 하나 나온다. `/app`에 `.venv`가 들어 있다.

### 3단계: .dockerignore

```bash
cp $L/dockerignore .dockerignore
docker builder prune -af > /dev/null
docker build -t short-api:naive . 2>&1 | grep "transferring context"
docker run --rm short-api:naive ls -a /app
```

확인: Context가 수십 kB로 줄고, `/app`에는 `requirements.txt`와 `short`만 남는다. `builder prune`은 이전 Build가 보낸 파일 기록을 지워, Context 크기를 처음부터 다시 재게 한다.

### 4단계: Build Cache와 지시어 순서

```bash
sed -i 's/1.0.0/1.0.1/' short/__init__.py
time (docker build -t short-api:naive . 2>&1 | grep -E "^#[0-9]+ (\[[2-9]|CACHED|DONE)")
cp $L/Dockerfile.cache Dockerfile
docker build -t short-api:cache . > /dev/null 2>&1
sed -i 's/1.0.1/1.0.2/' short/__init__.py
time (docker build -t short-api:cache . 2>&1 | grep -E "^#[0-9]+ (\[[2-9]|CACHED|DONE)")
sed -i 's/1.0.2/1.0.0/' short/__init__.py
```

확인: 순서를 바꾸기 전에는 `RUN pip install`이 다시 실행되고, 바꾼 뒤에는 `CACHED`로 나온다.

### 5단계: slim Base

```bash
cp $L/Dockerfile.slim Dockerfile
docker build -t short-api:slim . > /dev/null 2>&1
docker pull -q python:3.13; docker pull -q python:3.13-slim; docker pull -q python:3.13-alpine
docker images python
docker run --rm python:3.13 gcc --version | head -1
docker run --rm python:3.13-slim gcc --version
docker run --rm python:3.13-alpine ldd 2>&1 | head -1
```

### 6단계: Multi-Stage와 정적 Binary 비교

```bash
cp $L/Dockerfile.multistage Dockerfile
docker build -t short-api:multi .
docker images short-api
docker run --rm short-api:slim du -sh /root/.cache/pip
cd $L/static-go && docker build -q -t short-redirect:go . && cd ~/api
docker images short-redirect
```

### 7단계: root가 아닌 사용자, ENTRYPOINT와 CMD, 종료 Signal

```bash
cp $L/Dockerfile Dockerfile
docker build -t short-api:1.0.0 .
docker run -d --name api -p 8000:8000 short-api:1.0.0
docker exec api id
docker exec api touch /app/x
docker run --rm short-api:1.0.0 --version
docker run --rm --entrypoint id short-api:1.0.0
docker run --rm short-api:1.0.0 id
docker run -d --name api-naive short-api:naive
docker exec api-naive sh -c "tr '\0' ' ' < /proc/1/cmdline; echo"
time docker stop api-naive
docker exec api sh -c "tr '\0' ' ' < /proc/1/cmdline; echo"
time docker stop api
docker start api
```

확인: shell 형식(api-naive)은 PID 1이 `/bin/sh -c`이고 `docker stop`에 약 10초가 걸리며 종료 코드가 137이다. exec 형식(api)은 1초 안에 끝나고 종료 코드가 0이다.

### 8단계: API 호출

```bash
curl -s localhost:8000/healthz; echo
curl -s localhost:8000/readyz; echo
curl -s -X POST localhost:8000/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}'; echo
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' localhost:8000/a1b2c3
curl -s localhost:8000/metrics
docker restart api; sleep 2; curl -s -o /dev/null -w '%{http_code}\n' localhost:8000/a1b2c3
```

확인: 다시 시작하면 메모리 저장소(`SHORT_STORE=memory`)의 링크가 사라져 404가 나온다.

### 9~10단계: Tag, Local Registry, Digest

```bash
docker tag short-api:1.0.0 localhost:5000/short/api:1.0.0
docker tag short-api:1.0.0 localhost:5000/short/api:1.0
docker run -d --name registry -p 5000:5000 registry:3
until curl -s -o /dev/null localhost:5000/v2/; do sleep 1; done
docker push localhost:5000/short/api:1.0.0
docker push localhost:5000/short/api:1.0
curl -s localhost:5000/v2/short/api/tags/list; echo
sed -i 's/1.0.0/1.0.1/' short/__init__.py
docker build -q -t localhost:5000/short/api:1.0.1 .
docker tag localhost:5000/short/api:1.0.1 localhost:5000/short/api:1.0
docker push localhost:5000/short/api:1.0.1
docker push -q localhost:5000/short/api:1.0
for t in 1.0.0 1.0 1.0.1; do
  echo "$t $(docker buildx imagetools inspect localhost:5000/short/api:$t --format '{{.Manifest.Digest}}')"
done
D=$(docker buildx imagetools inspect localhost:5000/short/api:1.0.0 --format '{{.Manifest.Digest}}')
docker rm -f api
docker rmi localhost:5000/short/api:1.0.0 localhost:5000/short/api:1.0 localhost:5000/short/api:1.0.1 short-api:1.0.0
docker pull localhost:5000/short/api@$D
docker run -d --name api -p 8000:8000 localhost:5000/short/api@$D
sleep 2; curl -s localhost:8000/openapi.json | grep -o '"version":"[0-9.]*"'
sed -i 's/1.0.1/1.0.0/' short/__init__.py
```

확인: `1.0`은 `1.0.1`과 같은 Digest로 옮겨지고, Digest로 받은 Image는 여전히 버전 1.0.0이다. `localhost`가 아닌 이름(`docker-1:5000`)으로 push하면 HTTPS를 요구해 실패한다. 실습 Registry는 TLS 없이 `localhost`에서만 쓴다.

### 11단계: 정리

```bash
docker rm -f $(docker ps -aq)
docker volume ls
docker volume prune -af
docker image prune -af
docker builder prune -af
docker system df
```

`registry:3`은 저장 디렉터리를 이름 없는 Volume으로 만들기 때문에, Container를 지워도 Volume이 남는다. `docker volume prune -af`로 지운다.

## 자주 만나는 오류

| 메시지 (일부) | 원인 | 해결 |
|---|---|---|
| `ensurepip is not available` | Host에 `python3.12-venv`가 없음 | `sudo apt install -y python3.12-venv` |
| `JSONArgsRecommended` | CMD를 shell 형식으로 씀 | exec 형식(JSON 배열)으로 쓴다 |
| `touch: cannot touch '/app/x': Permission denied` | app 사용자는 root 소유 파일을 고칠 수 없음 | 쓰기가 필요한 경로는 Volume으로 둔다 |
| `Error: Got unexpected extra argument (id)` | ENTRYPOINT가 있어 인자가 uvicorn으로 감 | `--entrypoint id`를 쓴다 |
| `connection reset by peer` (push) | registry가 아직 준비되지 않음 | `/v2/`가 응답할 때까지 기다린다 |
| `server gave HTTP response to HTTPS client` | localhost가 아닌 주소는 HTTPS가 기본 | 실습은 `localhost:5000`을 쓴다 |
| `push access denied` | Registry 주소 없이 push해 docker.io로 감 | 이름 앞에 Registry 주소를 붙인다 |
