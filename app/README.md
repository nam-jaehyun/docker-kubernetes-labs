# short.example.com api

가상의 URL 단축 서비스 short.example.com의 `api`와 `worker` 구성 요소다. ch02에서 Image로 만들고, ch03에서 PostgreSQL 저장소, Redis Cache(cache-aside), 클릭 수를 합산하는 worker를 더했다. ch19(1.2.0)에서 Prometheus 지표, JSON Log, OpenTelemetry Trace를, ch22(1.3.0)에서 링크 삭제(`DELETE /links/{code}`)를 더했다. 같은 코드를 Kubernetes 위에서 키워 간다.

앞 버전은 강의 폴더에 고정해 두었다: 1.0.0은 [`ch02-image-build/app/`](../ch02-image-build/app/), 1.1.0은 [`ch03-network-volume-compose/app/`](../ch03-network-volume-compose/app/), 1.2.0은 [`ch19-observability/app/`](../ch19-observability/app/).

## 구성

```
app/
├── Dockerfile          # 최종 Image (Multi-Stage, USER 10001: 숫자 UID로 실행)
├── .dockerignore
├── requirements.txt    # Library 버전 고정
├── smoke.sh            # Image 확인: 생성, 302, 삭제 204, 삭제 뒤 404
└── short/
    ├── __init__.py     # 버전 (__version__)
    ├── main.py         # FastAPI 앱: 링크 생성, Redirect, 삭제, 상태 확인, Metrics
    ├── telemetry.py    # 지표(prometheus-client), JSON Log, OpenTelemetry Trace 설정
    ├── storage.py      # 링크 저장소: memory, postgres, Redis Cache(SHORT_CACHE_URL)
    └── worker.py       # 클릭 수 집계: Redis Queue short:clicks에서 꺼내 PostgreSQL에 합산
```

## API

| Method와 경로 | 하는 일 | 응답 |
|---|---|---|
| `POST /links` | 단축 코드를 만든다. 본문 `{"url": "...", "code": "a1b2c3"}`, `code`는 생략할 수 있다 | 201, 같은 코드가 있으면 409, 주소가 틀리면 422 |
| `GET /{code}` | 원래 주소로 보낸다. Cache를 쓰면 `X-Cache: hit` 또는 `miss` Header를 붙인다 | 302, 없는 코드는 404 |
| `GET /links/{code}` | 링크와 클릭 수 | 200 `{"code":..., "url":..., "clicks":3}`, 없으면 404 |
| `DELETE /links/{code}` | 링크를 지운다. Cache를 쓰면 Cache의 `link:{code}`도 지운다 | 204, 없는 코드는 404 |
| `GET /healthz` | Process가 살아 있는지 | 200 `{"status":"ok"}` |
| `GET /readyz` | 저장소(와 Cache)에 요청을 보낼 수 있는지 | 200 `{"status":"ready"}`, 아니면 503 |
| `GET /metrics` | Prometheus Text 형식(HELP·TYPE 포함): 요청 수 `short_http_requests_total{route,code}`, 처리 시간 Histogram `short_http_request_duration_seconds{route}`, 생성·Redirect·Cache hit·miss Counter, Process 지표 | 200 |

## 설정 (환경 변수)

| 이름 | 기본값 | 뜻 |
|---|---|---|
| `SHORT_STORE` | `memory` | 저장소 종류. `memory`는 Container를 다시 시작하면 내용이 사라진다. `postgres`는 `SHORT_DB_URL`이 필요하다 |
| `SHORT_DB_URL` | 없음 | PostgreSQL 접속 주소. 예: `postgresql://short:change-me@db:5432/short`. 시작할 때 `links` Table을 만든다 |
| `SHORT_CACHE_URL` | 없음 | 주면 조회 앞에 Redis Cache를 두고(TTL 3600초), 클릭은 Queue에 넣는다. 예: `redis://cache:6379/0` |
| `SHORT_BASE_URL` | `https://short.example.com` | 응답의 `short_url` 앞부분 |
| `SHORT_LOG_FORMAT` | `json` | `json`이면 요청마다 JSON 한 줄(`method`, `path`, `route`, `status`, `duration_ms`, `trace_id`)을 stdout에 쓴다. `/healthz`·`/readyz`·`/metrics`는 남기지 않는다. `text`면 uvicorn의 접속 Log(1.1.0과 같음) |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | 없음 | 주면 Trace를 켜고 OTLP/HTTP로 보낸다(예: `http://otel-collector:4318`). 주지 않으면 SDK를 올리지 않으므로 Collector 없이도 동작한다. FastAPI, psycopg, redis 호출을 계측한다 |
| `OTEL_SERVICE_NAME` | `api` | Trace의 서비스 이름. 그 밖의 `OTEL_*` 표준 환경 변수(`OTEL_SDK_DISABLED` 등)도 따른다 |

## 실행

```bash
docker build -t short-api:1.3.0 .
./smoke.sh short-api:1.3.0
docker run -d --name api -p 8000:8000 short-api:1.3.0
curl -s -X POST localhost:8000/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}'
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' localhost:8000/a1b2c3
```

worker는 같은 Image에서 `python -m short.worker`로 실행한다(`SHORT_DB_URL`, `SHORT_CACHE_URL` 필요). Compose 구성은 [`ch03-network-volume-compose`](../ch03-network-volume-compose/)에 있다.

기준 버전: Python 3.13.18, FastAPI 0.162.0, uvicorn 0.54.0, pydantic 2.14.2, psycopg 3.3.7, psycopg-pool 3.3.3, redis 8.1.0, prometheus-client 0.26.0, OpenTelemetry SDK 1.45.2와 계측 0.66b2 (나머지는 `requirements.txt`). 버전 1.3.0.

## 바뀐 점

- 1.3.0 (ch22): `DELETE /links/{code}`를 더했다(204, 없으면 404). Cache를 쓰면 Cache 항목도 지운다. Image 확인 Script `smoke.sh`. 다른 Endpoint, 지표, Log, Trace는 1.2.0과 같다.
- 1.2.0 (ch19): `/metrics`를 prometheus-client로 바꿔 HELP·TYPE 줄과 요청 수·처리 시간 지표를 더했다(기존 Counter 이름은 그대로). JSON Log와 `trace_id`, 환경 변수로 켜는 OpenTelemetry Trace를 더했다. Dockerfile의 `USER`를 이름(`app`)에서 숫자(`10001`)로 바꿔, `runAsNonRoot`만 둔 Pod도 Image를 비루트로 확인할 수 있다(ch17). Endpoint와 응답은 1.1.0과 같다.
- 1.1.0 (ch03): PostgreSQL 저장소, Redis Cache, worker.
