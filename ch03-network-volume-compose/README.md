# 3강 Container 네트워크·Volume과 Compose: 다섯 Container로 나누기

3강 "따라 해 보기"의 실행 순서다. api에 PostgreSQL(db)과 Redis(cache)를 붙인다. 먼저 `docker run`으로 db와 api를 손으로 이어 보며 네트워크, 포트 공개, Volume, Bind Mount, 백업을 확인하고, 같은 구성을 `compose.yaml` 하나로 옮겨 web, api, worker, db, cache 다섯 서비스를 함께 실행한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| 서버 | docker-1 (10.0.1.10), Ubuntu 24.04 LTS, 2 vCPU, 메모리 4GB, 디스크 20GB |
| Docker | Docker Engine 29.9.3, Docker Compose 5.7.0 (`docker-compose-plugin`) |
| Image | `postgres:18.6`, `redis:8.10.3`, `nginx:1.29.8`, `alpine:3.22`, api Build용 `python:3.13.18`, `python:3.13.18-slim` |
| 앱 | 이 폴더의 [`app/`](app/) 1.1.0 (psycopg 3.3.7, psycopg-pool 3.3.3, redis 8.1.0 추가, 고정 버전은 `app/requirements.txt`) |

Image를 받는 데 약 1.5GB의 디스크가 필요하다. 이 저장소를 docker-1의 홈 디렉터리에 `docker-kubernetes-labs`라는 이름으로 받아 둔다.

```bash
git clone https://github.com/nam-jaehyun/docker-kubernetes-labs ~/docker-kubernetes-labs
```

## 이 폴더의 파일

| 파일 | 쓰는 단계 | 내용 |
|---|---|---|
| `app/` | 1~13 | api 1.1.0 Source(이 버전으로 고정). 1단계에서 `~/app`으로 복사하고, `compose.yaml`의 `build: ./app`과 `compose.dev.yaml`의 `./app/short`가 가리킨다 |
| `compose.yaml` | 9~13 | web(Nginx) → api → db(PostgreSQL), cache(Redis), worker. Project 이름 `short`, Volume `db-data`, healthcheck와 `depends_on` 조건 |
| `.env.example` | 9 | `.env`로 복사해 쓴다. `DB_PASSWORD` 하나만 들어 있다 |
| `compose.dev.yaml` | 12 | 개발용 덮어쓰기: `./app/short`를 api에 읽기 전용으로 Mount하고 `--reload`로 실행 |
| `compose.nocond.yaml` | 10 | 실험용: api의 `depends_on`에서 healthcheck 조건을 뺀다 |
| `web/default.conf` | 9~13 | Nginx 설정. `/`는 정적 파일, 나머지(`/links`, `/{code}`)는 `http://api:8000`으로 넘긴다 |
| `web/html/index.html` | 9~13 | 단축 링크 입력 화면 |

## 실행 순서

작업 디렉터리는 `~/short`다. 실습 폴더와 앱을 복사해 와서 그 안에서 실행한다. 2~8단계는 Shell 변수 `$PG`, `$API`를 쓰므로 같은 Terminal에서 이어서 실행한다.

### 1단계: 준비

```bash
cp -r docker-kubernetes-labs/ch03-network-volume-compose ~/short
cp -r ~/short/app ~/app
cd ~/short; ls -A
docker build -q -t localhost:5000/short/api:1.1.0 ~/app
docker images localhost:5000/short/api
for i in postgres:18.6 redis:8.10.3 nginx:1.29.8 alpine:3.22; do docker pull -q $i > /dev/null; done
PG="-e POSTGRES_USER=short -e POSTGRES_DB=short \
    -e POSTGRES_PASSWORD=change-me"
API="-e SHORT_STORE=postgres \
    -e SHORT_DB_URL=postgresql://short:change-me@db/short"
```

확인: api Image의 CONTENT SIZE는 약 60MB다. api 1.1.0은 `SHORT_STORE`를 주지 않으면 ch02와 같이 메모리 저장소를 쓴다.

### 2단계: 기본 bridge에서 db 찾기

```bash
docker run -d --name db $PG postgres:18.6 > /dev/null
docker run -d --name api $API localhost:5000/short/api:1.1.0 > /dev/null
sleep 5; docker ps -a --format 'table {{.Names}}\t{{.Status}}'
docker logs api 2>&1 | tail -1
docker run --rm alpine:3.22 ping -c 1 -W 1 db
docker run --rm alpine:3.22 ping -c 1 -W 1 $(docker inspect db --format '{{.NetworkSettings.Networks.bridge.IPAddress}}') | grep received
```

확인: api는 `Exited (1)`이고 Log 마지막 줄은 `failed to resolve host 'db'`다. 이름으로 보낸 ping은 `bad address 'db'`, IP로 보낸 ping은 1개를 받는다.

### 3단계: 사용자 정의 네트워크

```bash
docker rm -f db api > /dev/null; docker network create short-net
docker run -d --name db --network short-net $PG postgres:18.6 > /dev/null
sleep 5
docker run -d --name api --network short-net $API localhost:5000/short/api:1.1.0 > /dev/null
sleep 3; docker logs api 2>&1 | tail -1
docker exec api getent hosts db
docker exec api grep nameserver /etc/resolv.conf
docker network inspect short-net --format '{{range .IPAM.Config}}{{.Subnet}} gateway {{.Gateway}}{{end}}'
docker network inspect short-net --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{println}}{{end}}'
ip -br link show type bridge
ip -br link show master br-$(docker network inspect short-net --format '{{.Id}}' | cut -c1-12)
```

확인: api가 `Uvicorn running on ...`으로 시작하고, `db`는 172.18.0.x로 해석된다. DNS 서버는 `127.0.0.11`이다. bridge `br-<네트워크 ID 앞 12자리>`에 veth가 두 개 붙어 있다.

### 4단계: 포트 공개와 Bind 주소

```bash
docker rm -f api > /dev/null
docker run -d --name api --network short-net $API \
    -p 127.0.0.1:8000:8000 -p 8001:8000 localhost:5000/short/api:1.1.0 > /dev/null
sleep 3; docker port api
sudo ss -ltnp | grep -E ':800[01]' | awk '{print $4, $6}'
curl -s localhost:8000/healthz; echo
curl -s -m 3 10.0.1.10:8000/healthz; echo "exit $?"     # 10.0.1.10은 docker-1의 주소
curl -s -m 3 10.0.1.10:8001/healthz; echo
sudo iptables -t nat -S DOCKER | grep DNAT
```

확인: 8000번은 `127.0.0.1`에만, 8001번은 `0.0.0.0`과 `[::]`에 열린다. `10.0.1.10:8000`은 연결이 거부되어 curl 종료 코드 7이 나온다.

### 5단계: Volume 없이 db 다시 만들기

```bash
curl -s -X POST localhost:8000/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}'; echo
docker exec db psql -U short -d short -c 'SELECT code, url FROM links'
docker rm -f db
docker run -d --name db --network short-net $PG postgres:18.6 > /dev/null
sleep 5; docker restart api; sleep 3
curl -s -o /dev/null -w '%{http_code}\n' localhost:8000/a1b2c3
docker volume ls
```

확인: 다시 만든 db에는 a1b2c3이 없어 404가 나온다. postgres Image가 `/var/lib/postgresql`을 VOLUME으로 선언하므로, 지금까지 만든 db마다 이름 없는 Volume이 하나씩 남아 있다.

### 6단계: Named Volume

```bash
docker rm -f db > /dev/null; docker volume prune -af | tail -1
docker volume create short-db
docker run -d --name db --network short-net $PG -v short-db:/var/lib/postgresql postgres:18.6 > /dev/null
sleep 5; docker restart api > /dev/null; sleep 3
curl -s -X POST localhost:8000/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}'; echo
docker rm -f db
docker run -d --name db --network short-net $PG -v short-db:/var/lib/postgresql postgres:18.6 > /dev/null
sleep 5; docker logs db 2>&1 | grep -i skipping
docker restart api > /dev/null; sleep 3
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' localhost:8000/a1b2c3
docker volume inspect short-db --format '{{.Driver}} {{.Mountpoint}}'
```

확인: 두 번째 db는 `Skipping initialization`을 출력하고, a1b2c3은 `302 https://www.example.com/docs/start`로 Redirect된다.

### 7단계: Bind Mount로 코드 고치기

```bash
docker run -d --name api-dev --network short-net $API \
    -p 127.0.0.1:8002:8000 -v ~/app/short:/app/short:ro \
    localhost:5000/short/api:1.1.0 --host 0.0.0.0 --port 8000 --reload > /dev/null
sleep 4; curl -s localhost:8002/healthz; echo
sed -i 's/"status": "ok"}/"status": "ok", "build": "dev"}/' ~/app/short/main.py
sleep 3; curl -s localhost:8002/healthz; echo
docker logs api-dev 2>&1 | grep -E 'StatReload'
docker exec api-dev touch /app/short/x                    # Read-only file system
sed -i 's/, "build": "dev"//' ~/app/short/main.py         # 고친 줄을 되돌린다
```

확인: 코드를 고친 뒤 `/healthz` 응답에 `"build":"dev"`가 붙고, Log에 `StatReload detected changes`가 나온다.

### 8단계: Volume 백업과 복구

```bash
docker rm -f api-dev > /dev/null; docker stop db
docker run --rm -v short-db:/data:ro -v ~/short/backup:/backup \
    alpine:3.22 tar czf /backup/short-db.tgz -C /data .
ls -l backup
docker start db
docker volume create short-db-copy
docker run --rm -v short-db-copy:/data -v ~/short/backup:/backup:ro \
    alpine:3.22 tar xzf /backup/short-db.tgz -C /data
docker run -d --name db-copy -v short-db-copy:/var/lib/postgresql postgres:18.6 > /dev/null; sleep 5
docker exec db-copy psql -U short -d short -c 'SELECT code, url FROM links'
docker exec db pg_dump -U short -d short -t links | grep -A1 '^COPY'
```

확인: 복구한 Volume의 db-copy에도 a1b2c3이 있다. 백업 파일은 root 소유다.

### 9단계: 손으로 만든 자원 정리와 .env

```bash
docker rm -f api db db-copy > /dev/null
docker network rm short-net; docker volume rm short-db short-db-copy
cp .env.example .env; cat .env
docker compose config --services
```

### 10단계: docker compose up -d와 시작 순서

```bash
docker compose up -d
docker compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'
docker compose logs worker
docker compose exec api getent hosts db cache
```

확인: cache와 db가 `Healthy`가 된 뒤에 api가, api가 `Healthy`가 된 뒤에 web과 worker가 시작된다. 바깥에 공개된 포트는 web의 8080번뿐이다.

문제 해결 (healthcheck 조건 없이 시작하기):

```bash
docker compose down -v > /dev/null 2>&1
docker compose -f compose.yaml -f compose.nocond.yaml up -d db cache api 2>&1 | tail -1
sleep 3; docker compose ps -a --format 'table {{.Service}}\t{{.Status}}'
docker compose logs api | tail -2
docker compose down -v > /dev/null 2>&1
```

확인: 빈 Volume에서 db가 첫 초기화를 하는 동안 api가 접속해 `Connection refused`로 종료된다.

### 11단계: web을 거쳐 링크 만들기

```bash
docker compose up -d > /dev/null 2>&1; sleep 1
curl -s localhost:8080/ | grep '<title>'
curl -s -X POST localhost:8080/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}'; echo
for i in 1 2 3; do curl -s -o /dev/null -D - localhost:8080/a1b2c3 \
    | grep -iE '^(HTTP|x-cache)' | tr -d '\r' | paste -sd ' '; done
curl -s localhost:8080/metrics
docker compose exec cache redis-cli get link:a1b2c3
docker compose logs worker
curl -s localhost:8080/links/a1b2c3; echo
```

확인: 첫 요청은 `x-cache: miss`, 다음 두 요청은 `hit`이다. worker가 클릭 3개를 더해 `"clicks":3`이 된다.

### 12단계: 개발용 덮어쓰기 파일

```bash
docker compose -f compose.yaml -f compose.dev.yaml up -d 2>&1 | grep -E 'api|Recreat'
docker compose exec api sh -c "tr '\0' ' ' < /proc/1/cmdline; echo"
docker compose logs api | grep -E 'reloader'
```

확인: api만 다시 만들어지고, 실행 명령 끝에 `--reload`가 붙는다.

### 13단계: down과 down -v

```bash
docker compose down 2>&1 | tail -1
docker volume ls
docker compose up -d > /dev/null 2>&1; sleep 1
curl -s localhost:8080/links/a1b2c3; echo
docker compose down -v 2>&1 | grep -i volume
docker volume ls
```

확인: `down` 뒤에는 Volume `short_db-data`가 남아 링크와 clicks 3이 그대로다. `down -v`는 Volume까지 지운다.

### 14단계: 정리

```bash
sudo rm -rf backup                      # Container의 root가 만든 폴더라 sudo가 필요하다
docker image prune -af | tail -1
docker builder prune -af | tail -1
docker system df
```

`~/short`와 `~/app`은 남겨 둔다.

## 자주 만나는 오류

| 메시지 (일부) | 원인 | 해결 |
|---|---|---|
| `failed to resolve host 'db'` | 기본 bridge에서는 이름을 해석하지 않는다 | 사용자 정의 네트워크에 연결한다 |
| `Connection refused` (5432) | db가 초기화하는 동안 api가 접속했다 | `depends_on`에 `condition: service_healthy` |
| curl 종료 코드 7 (`10.0.1.10:8000`) | `127.0.0.1`에만 공개했다 | `-p`의 Bind 주소를 확인한다 |
| `Read-only file system` | `:ro` Bind Mount에 썼다 | Host에서 고친다 |
| `in 18+, these Docker images are configured to store database data in a ...` | postgres 18 Image에 `/var/lib/postgresql/data`를 Mount했다 | `/var/lib/postgresql`에 Mount한다 |
| `Database is uninitialized and superuser password is not specified` | `.env`가 없어 `DB_PASSWORD`가 빈 문자열이 됐다 | `cp .env.example .env` |
| `failed to resolve reference "localhost:5000/short/api:1.1.0"` | api Image가 없어 Compose가 먼저 받으려 했다 (이후 build로 넘어간다) | 1단계의 `docker build`나 `docker compose build`를 먼저 한다 |
| `rm: cannot remove 'backup/short-db.tgz': Permission denied` | 백업 폴더를 Container의 root가 만들었다 | `sudo rm -rf backup` |

## 주의

- `.env`는 저장소에 올리지 않는다. `change-me`는 실습용 값이다.
- `compose.yaml`은 web의 8080번만 `0.0.0.0`에 공개한다. Docker가 넣은 포트 규칙은 ufw 규칙을 거치지 않으므로, 실습 VM은 외부에서 접속할 수 없는 네트워크에 둔다.
- 실행 중인 db의 Volume을 tar로 묶지 않는다. db를 멈추거나 `pg_dump`를 쓴다.
