# 19강 관측성: Metrics·Log·Trace

19강 "따라 해 보기"의 실행 순서다. api를 지표·Log·Trace를 내보내는 1.2.0으로 바꿔 Namespace `short`에 띄우고, Namespace `monitoring`에 kube-prometheus-stack(Prometheus, Alertmanager, kube-state-metrics, node-exporter), Loki, Fluent Bit, OpenTelemetry Collector, Jaeger를 설치한다. ServiceMonitor로 api를 수집 대상에 넣고, 부하를 걸어 PromQL로 읽은 뒤, Table 이름을 바꾸고 db를 멈춰 알림(pending, firing, 억제)을 본다. 이어 Node의 Log 파일과 LogQL, Trace를 확인하고, 느린 요청의 Log에서 trace_id로 Trace를 찾아 세 신호를 잇는다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0). Worker는 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS), 각 Node의 hosts.toml(https, 실습 CA) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/) 2단계: Gateway API v1.6.3 표준 CRD, `kubectl apply -f ch13-ingress-gateway/traefik.yaml`(Traefik v3.7.17, NodePort 30081) |
| 도구 | cp-1의 helm v4.3.1([ch14-helm-kustomize](../ch14-helm-kustomize/)의 준비 단계), jq(Ubuntu 기본) |
| 앱 | 이 폴더에 고정한 [`app/`](app/) 1.2.0(Prometheus 지표, JSON Log, OpenTelemetry). db와 web은 ch17의 보안 버전 |
| 관측 도구 (이 강의에서 설치, 끝에 지운다) | kube-prometheus-stack Helm Chart 92.18.0(Prometheus Operator v0.94.2), Loki 3.7.9(단일 Binary), fluent-bit Helm Chart 0.58.3(Fluent Bit 5.1.3), OpenTelemetry Collector 0.164.0(core), Jaeger 2.22.0(all-in-one, 메모리 저장) |
| Image | `10.0.1.10:5000/short/api:1.2.0`, `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0`, `grafana/loki:3.7.9`, `jaegertracing/jaeger:2.22.0`, `otel/opentelemetry-collector:0.164.0` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `app/` | 준비 | api 1.2.0 Source(이 버전으로 고정). ch20·ch21과 1.2.1 Build의 바탕도 이 버전이다 |
| `storageclass.yaml`, `api-config-v1.yaml`, `gateway.yaml`, `route.yaml` | 준비 | StorageClass, api ConfigMap, Gateway(http listener)와 HTTPRoute |
| `api.yaml` | 준비 | ch17 보안 버전 api에서 Image 1.2.0, Service Label `app: api`, 포트 이름 `http` |
| `kps-values.yaml` | 2, 4 | kube-prometheus-stack 값: 이름 `kps-*`, Grafana·기본 규칙 끔, 127.0.0.1에만 열린 구성 요소 제외, 보관 1일, 자원, Alertmanager 경로와 억제 규칙 |
| `loki.yaml`, `fluent-bit-values.yaml` | 2, 5 | Loki 단일 Binary(emptyDir, 24시간), Fluent Bit(tail cri → kubernetes Filter → Loki, Label namespace·pod·container·app) |
| `otel-collector.yaml`, `jaeger.yaml` | 2, 6 | Collector(OTLP 4317·4318 → batch → Jaeger), Jaeger all-in-one(OTLP, UI 16686) |
| `servicemonitor.yaml` | 2 | Service `app: api`의 포트 `http`를 15초마다, Label `release: kps` |
| `pf.sh`, `promq.sh`, `logq.sh`, `trace.sh`, `alerts.sh` | 2~6 | port-forward 네 개, Prometheus·Loki·Jaeger·Alertmanager HTTP API를 curl과 jq로 부르는 Script |
| `load.yaml` | 3 | `/a1b2c3`에 계속 요청하는 부하 발생기(THREADS 2, CPU 250m) |
| `rules.yaml` | 4 | PrometheusRule: ShortApiHighErrorRatio(Redirect 5xx 1% 초과), ShortApiUnavailable, ShortDbDown(창·for 1분) |
| `traefik-tracing.json` | 6 | Traefik에 OTLP tracing 인자를 더하는 JSON Patch |

## 실행 순서

### 준비: api 1.2.0 Image와 Namespace short [docker-1, cp-1]

```bash
# docker-1 전용 실습 환경에서 로컬과 Registry에 같은 태그가 있으면 중단한다.
cd docker-kubernetes-labs    # docker-1
docker build -q -t 10.0.1.10:5000/short/api:1.2.0 ch19-observability/app    # docker-1
docker push -q 10.0.1.10:5000/short/api:1.2.0    # docker-1
docker inspect 10.0.1.10:5000/short/api:1.2.0 --format '{{.Config.User}}'    # docker-1
```

cp-1의 새 Bash에서 진행한다. Python 3이 필요하다. 복원 가능한 시험 데이터만 사용한다. 실습 전 Traefik 설정과 자원 목록을 보관한다. 기존 ~/ch19 폴더, 같은 이름의 자원, 공유 저장소와 충돌하거나 오류가 발생하면 중단한다. 비밀번호 생성 함수의 파이프라인은 나누어 실행하거나 출력하지 않는다.

```bash
set -o pipefail
kubectl config current-context
kubectl get ns
kubectl get pv,storageclass
kubectl get crd
helm list -A
L=docker-kubernetes-labs; S=$L/ch17-workload-supply-chain
cp -r $L/ch19-observability ~/ch19
kubectl apply -f ch19/storageclass.yaml && kubectl create namespace short
kubectl label namespace short gw=short
set +x
create_db_secret() {
    python3 -c '
import json, secrets
password = secrets.token_hex(12)
data = {"POSTGRES_PASSWORD": password,
        "SHORT_DB_URL": "postgresql://short:" + password + "@db:5432/short"}
print(json.dumps({"apiVersion":"v1", "kind":"Secret",
                  "metadata":{"name":"db-secret"}, "stringData":data}))
' | kubectl -n "$1" create -f -
}
create_db_secret short &&
kubectl apply -f $S/db.yaml
kubectl -n short rollout status sts/db --timeout 180s > /dev/null
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, 입구(Gateway API CRD, Traefik)는 [ch13](../ch13-ingress-gateway/) 2단계, helm은 [ch14](../ch14-helm-kustomize/)의 준비 단계대로 먼저 만든다. Image는 이 폴더에 고정한 [`app/`](app/)(1.2.0)을 docker-1에서 Build한다. db와 web은 ch17의 보안 버전을 그대로 쓴다.

### 준비: api, web과 입구 [cp-1]

```bash
kubectl -n short create configmap web-nginx --from-file=$S/web/default.conf
kubectl -n short create configmap web-html \
    --from-file=$L/ch13-ingress-gateway/web/html/index.html
kubectl apply -f ch19/api-config-v1.yaml -f ch19/api.yaml -f $S/web.yaml
kubectl apply -f ch19/gateway.yaml -f ch19/route.yaml
for d in api web; do kubectl -n short rollout status deploy/$d \
    --timeout 180s > /dev/null; done; sleep 5
getent hosts short.example.com
```

주소가 실습 노드로 해석되는지 확인한다. 매핑이 없으면 전용 실습 VM의 /etc/hosts에서 기존 항목과 worker-1의 IP를 확인하고 누락된 항목만 추가한다. 예시는 10.0.1.31 short.example.com이다. 다른 매핑이 있으면 변경하지 말고 중단한다. 주소를 다시 조회한 뒤 다음 요청을 보낸다.

```bash
F='%{http_code}\n'; H=http://short.example.com:30081
curl -s -o /dev/null -w "$F" -X POST -H 'Content-Type: application/json' \
    -d '{"code":"a1b2c3","url":"https://www.example.com/docs/start"}' $H/links
curl -s -o /dev/null -w "$F" $H/a1b2c3
kubectl -n short get pods -l app=api
```

`api.yaml`은 ch17의 보안 버전에서 Image 버전(1.2.0)과 Service의 Label(`app: api`), 포트 이름(`http`)만 바꿨다. `short.example.com`은 cp-1의 `/etc/hosts`에서 worker-1(10.0.1.31)로 둔다. 처음 뜬 api Pod가 db를 기다리며 한 번 다시 시작할 수 있다.

### 1단계: api가 내보내는 지표 [cp-1]

```bash
kubectl -n short run client --image=busybox:1.37.0 -- sleep 1d
kubectl -n short wait --for=condition=Ready pod/client --timeout 60s > /dev/null
for i in $(seq 10); do curl -s -o /dev/null $H/a1b2c3; done
M="kubectl -n short exec client -- wget -qO- api:8000/metrics"
$M | grep -E '^# (HELP|TYPE) short_http_requests|code="302"'
$M | grep -E '^# TYPE short_http_request_d|_(bucket|count|sum)\{.*code\}' \
    | grep -Ev 'le="(0.0[01]|0.1|0.2|0.5|1.0|2.5|5.0)'
```

각 조회는 api Pod 하나의 /metrics만 보여 준다. 두 번 모두 같은 Pod가 응답할 수도 있다. 302 응답 수와 전체 응답 시간 관측 건수는 기준이 다르므로 두 값을 합쳐 전체 요청 수로 해석하지 않는다.

### 2단계: 관측 도구 설치 [cp-1]

```bash
C=oci://ghcr.io/prometheus-community/charts
helm install kps $C/kube-prometheus-stack --version 92.18.0 \
    -n monitoring --create-namespace -f ch19/kps-values.yaml --wait --timeout 5m | grep STATUS
kubectl apply -f ch19/loki.yaml -f ch19/jaeger.yaml -f ch19/otel-collector.yaml
helm install fluent-bit fluent-bit --version 0.58.3 \
    --repo https://fluent.github.io/helm-charts -n monitoring \
    -f ch19/fluent-bit-values.yaml --wait | grep STATUS
for d in loki jaeger otel-collector; do kubectl -n monitoring rollout status \
    deploy/$d --timeout 180s > /dev/null; done
```

`kps-values.yaml`은 Grafana와 기본 규칙 묶음을 끄고, kubeadm이 127.0.0.1에만 여는 etcd, scheduler, controller-manager, kube-proxy의 수집을 뺀다. Prometheus는 하루치를 emptyDir에 둔다. Loki, Jaeger, Collector도 실습용 구성(파일 시스템·메모리 저장, 복제본 하나)이다. Worker 두 대에서 이 도구들은 모두 합쳐 메모리 약 500MiB를 쓴다.

### 2단계 확인: 설치된 구성 요소 [cp-1]

```bash
kubectl -n monitoring get pods
```

### 2단계 확인: ServiceMonitor와 수집 대상 [cp-1]

먼저 네 포트가 모두 비어 있는지 확인한다. 사용 중이면 다른 프로세스를 중단하지 말고 충돌을 해결한 뒤 진행한다. 종료할 때는 출력된 PID와 현재 명령을 대조해 본인이 시작한 포트 전달만 종료한다.

```bash
kubectl apply -f ch19/servicemonitor.yaml
bash ch19/pf.sh
sleep 90
Q="bash ch19/promq.sh"
$Q 'count by (job) (up)'
```

`pf.sh`는 Prometheus(9090), Alertmanager(9093), Loki(3100), Jaeger(16686)를 cp-1의 localhost로 연다(Background `kubectl port-forward`). 브라우저로 보려면 자기 PC에서 `ssh -L 9090:localhost:9090 -L 16686:localhost:16686 ubuntu@10.0.1.21`로 접속한다. `promq.sh`는 Prometheus HTTP API에 묻는 짧은 Script다. 설정 반영과 첫 수집이 끝났는지 확인한다. 대기 시간은 예시다. count는 up 값이 0인 대상도 포함한다. 성공한 대상 수는 sum by (job) (up)으로 확인한다.

### 2단계 확인: 고르는 Label과 늘어난 Pod [cp-1]

```bash
kubectl -n monitoring get prometheus kps-prometheus \
    -o jsonpath='{.spec.serviceMonitorSelector}{"\n"}'
$Q 'max by (instance, namespace) (up{job="api"})'
$Q 'sum by (pod) (up{job="api"})'
kubectl -n short scale deploy/api --replicas 3
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null; sleep 40
$Q 'sum by (pod) (up{job="api"})'
```

### 3단계: 누적 값, rate, sum [cp-1]

```bash
kubectl apply -f ch19/load.yaml
kubectl -n short rollout status deploy/load --timeout 120s > /dev/null; sleep 90
kubectl -n short logs deploy/load --tail 1
$Q 'sum by (pod) (short_http_requests_total{code="302"})'
$Q 'sum by (pod) (rate(short_http_requests_total{code="302"}[1m]))'
$Q 'sum(rate(short_http_requests_total{code="302"}[1m]))'
$Q 'sum by (code) (rate(short_http_requests_total[1m]))'
```

`load.yaml`은 ch10의 부하 발생기에서 경로(`/a1b2c3`)와 성공 코드(302)만 바꿨다. 결과를 빨리 보려고 질의의 창은 `[1m]`이다.

### 3단계 확인: 지연, 포화, 시계열 수 [cp-1]

```bash
B='short_http_request_duration_seconds_bucket{route="/{code}"}'
$Q "histogram_quantile(0.95, sum by (le) (rate($B[1m])))"
$Q "histogram_quantile(0.5, sum by (le) (rate($B[1m])))"
$Q 'max by (pod) (container_memory_working_set_bytes{container="api"}) / 2^20'
$Q 'count by (__name__) ({__name__=~"short_http_.*"})'
```

### 4단계: 알림 규칙과 pending, firing [cp-1]

복원 가능한 백업이 있는 전용 실습 DB에서만 진행한다. 현재 연결 대상과 links 테이블을 확인한다. links_old가 이미 있으면 중단한다. 아래 대기 시간은 예시다.

```bash
kubectl apply -f ch19/rules.yaml
sleep 60
bash ch19/alerts.sh
```

세 규칙이 모두 로드되어 inactive인지 확인한다. 이름 변경 후 중단되면 이번에 바꾼 links_old만 아래 복원문으로 즉시 links로 되돌리고 정상 응답을 확인한다.

```bash
D="kubectl -n short exec db-0 -- psql -q -U short -d short -c"
$D 'ALTER TABLE links RENAME TO links_old'
sleep 50
bash ch19/alerts.sh
```

`rules.yaml`의 세 규칙은 모두 `for`가 1분이다. 오류 비율은 최근 1분을 기준으로 계산한다. Table 이름을 바꾸면 Redirect는 500이 되지만 `/readyz`(SELECT 1)는 그대로 성공하므로 api Pod는 Ready로 남는다. 규칙을 적용한 직후에는 Prometheus가 아직 규칙을 읽지 않아 `alerts.sh`가 아무것도 찍지 않을 수 있다(반영과 평가 주기 30초).

### 4단계 확인: firing과 Alertmanager [cp-1]

```bash
sleep 70
bash ch19/alerts.sh
$Q 'sum by (code) (rate(short_http_requests_total{route="/{code}"}[1m]))'
kubectl -n short logs deploy/load --tail 1
$D 'ALTER TABLE links_old RENAME TO links'
sleep 90
bash ch19/alerts.sh
```

### 4단계 확인: db 장애와 억제 [cp-1]

전용 실습 환경에서 links 복원과 db 복제본 1개의 정상 동작을 먼저 확인한다. 원래 설정이 다르면 중단한다. 관찰이 끝나거나 도중에 중단되면 즉시 db를 1개로 복원하고 db와 api가 정상인지 확인한다. active는 외부 발송을 보장하지 않는다. 이 실습에서는 외부로 통지하지 않는다.

```bash
kubectl -n short scale sts db --replicas 0
sleep 150
bash ch19/alerts.sh
kubectl -n short get pods -l app=api
kubectl -n short scale sts db --replicas 1
kubectl -n short rollout status sts/db --timeout 180s > /dev/null; sleep 20
kubectl -n short scale deploy/load --replicas 0
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null
```

억제 규칙은 `kps-values.yaml`의 `alertmanager.config.inhibit_rules`에 있다(ShortDbDown이 울리는 동안 같은 Namespace의 `ShortApi.*`를 보내지 않는다). db가 멈추면 api Pod가 Ready에서 빠져 요청이 api에 닿지 않으므로, 분모가 0이 되거나 시계열이 없어져 오류 비율 조건이 성립하지 않을 수 있다.

### 5단계: Node에 남는 Log 파일 [cp-1, worker-1]

```bash
kubectl get --raw /api/v1/nodes/worker-1/proxy/configz \
    | jq -c '.kubeletconfig | {containerLogMaxSize, containerLogMaxFiles}'
ls /var/log/containers | grep short_api | head -1 | cut -c1-90    # worker-1
sudo tail -1 /var/log/containers/$(ls /var/log/containers \
    | grep short_api | head -1) | cut -c1-92    # worker-1
kubectl -n short logs deploy/api | grep -m1 '"status": 500'
```

`/var/log/containers`의 파일은 `/var/log/pods/<ns>_<pod>_<uid>/<container>/<재시작 번호>.log`를 가리키는 링크다. api Pod가 worker-1에 없으면 worker-2에서 같은 명령을 실행한다.

### 5단계 확인: LogQL로 세기와 지운 Pod의 Log [cp-1]

```bash
G='{namespace="short", app="api"} | json'
K="bash ch19/logq.sh"
$K "sum by (status) (count_over_time($G | msg=\"request\" [30m]))"
A=$(kubectl -n short get pods -l app=api -o name | head -1 | cut -d/ -f2)
echo "$A"
```

전용 실습 환경에서 api 복제본 3개가 준비되어 있고 선택한 Pod가 이 실습에서 생성한 api Deployment 소속인지 확인한다. 이름이 비었거나 소유자가 불분명하면 중단한다.

```bash
kubectl -n short delete pod "$A"
kubectl -n short logs $A
$K "sum(count_over_time({namespace=\"short\",pod=\"$A\"}[30m]))"
```

`logq.sh`는 Loki HTTP API에 묻는다. Log Query는 찾은 줄을, `count_over_time`·`sum` 같은 지표 Query는 값을 찍는다.

### 6단계: Trace 켜기 [cp-1]

전용 환경에서 설정을 백업한 뒤 Traefik의 첫 컨테이너와 인자를 확인한다. 기존 추적 설정이 있다면 패치를 중복 적용하지 않는다. api와 Traefik 배포가 모두 완료된 뒤 요청을 보낸다. 목록 첫 항목의 ID가 요청 로그와 다르면 로그의 trace_id로 조회한다.

```bash
kubectl -n short set env deploy/api \
    OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.monitoring:4318 OTEL_SERVICE_NAME=api
kubectl -n traefik patch deploy traefik --type json \
    --patch-file ch19/traefik-tracing.json
for n in short/api traefik/traefik; do kubectl -n ${n%/*} rollout status \
    deploy/${n#*/} --timeout 180s > /dev/null; done; sleep 10
curl -s -o /dev/null -w "$F" $H/a1b2c3
sleep 10
bash ch19/trace.sh
T=$(bash ch19/trace.sh | head -1 | cut -d' ' -f1); bash ch19/trace.sh $T
```

api 1.2.0은 `OTEL_EXPORTER_OTLP_ENDPOINT`가 있을 때만 Trace를 켠다. `traefik-tracing.json`은 Traefik에 `--tracing.otlp.http.endpoint` 인자를 더하는 JSON Patch다. Traefik Log의 `Unable to build K8s resource attributes`는 Pod 정보를 읽을 권한이 없다는 경고이며, Span은 그대로 보낸다. `trace.sh`는 Jaeger의 HTTP API v3를 쓴다.

### 6단계 확인: 느린 요청 만들기 [cp-1]

다른 작업이 없는 전용 실습 DB에서만 진행한다. 잠금 획득 시점과 수집 지연에 따라 측정값은 달라질 수 있다.

```bash
$D 'BEGIN; LOCK TABLE links; SELECT pg_sleep(2); COMMIT;' > /dev/null &
sleep 0.5; curl -s -o /dev/null -w '%{http_code} %{time_total}\n' $H/a1b2c3
sleep 10
R=$($K "$G | duration_ms > 1000" 10m 1); echo "$R"
```

`LOCK TABLE`은 Transaction이 끝날 때까지 다른 Session의 SELECT와 UPDATE를 기다리게 한다. 뒤의 `&`로 잠금을 Background에 두고, 0.5초 뒤 요청을 보낸다.

### 6단계 확인: Log에서 Trace로 [cp-1]

저장한 줄의 시각과 경로가 요청과 일치하고 trace_id가 유효한지 확인한다. 비었거나 다른 요청이면 해당 로그를 다시 찾는다. SELECT 시간에는 잠금 대기와 쿼리 실행 시간이 모두 포함된다.

```bash
T=$(jq -r .trace_id <<< "$R")
echo $T
bash ch19/trace.sh $T
```

Node마다 시계가 수십 ms씩 다를 수 있어 `trace.sh`는 시작 시각 대신 걸린 시간과 부모·자식 관계만 찍는다.

### 정리: 관측 도구와 Namespace [cp-1, docker-1]

```bash
# cp-1에서 실습 전후의 자원과 설정을 비교한다.
kubectl config current-context
helm list -n monitoring
kubectl get crd | grep -F monitoring.coreos.com
kubectl -n kube-system get service kps-kubelet
kubectl get ns monitoring short
kubectl -n traefik get gateway short-gw
kubectl get pvc -A
kubectl get pv,storageclass
grep -F short.example.com /etc/hosts
ls -ld ch19
ls -ld /srv/nfs/short    # docker-1에서 확인
```

1. 이번 실습에서 시작한 포트 전달만 원래 터미널에서 종료한다. Traefik 설정은 실습 전 백업과 대조해 복원한다.
2. 실습 전용으로 설치한 kps와 fluent-bit 릴리스, Loki, Jaeger, Collector만 개별 정리한다. helm uninstall 뒤에도 CRD와 kps-kubelet이 남을 수 있다. 기존 자원과 다른 작업에서 사용하는 자원은 보존한다. 종속 자원이나 소유자가 불분명하면 중단한다.
3. Namespace와 Gateway의 사용처, PVC와 PV 연결, 회수 정책 및 백업을 확인한다. 공유 PV, NFS 파일과 기존 Helm 설정은 유지한다. 이번 실습에서만 만든 자원과 추가한 hosts 항목만 개별 정리한다.
4. 실습 전 목록과 다시 비교한다. 기존 CRD와 서비스가 유지되어야 한다. api 1.2.0 Image는 Registry에 남긴다.

## 자주 만나는 오류

| 증상 | 가능한 원인 | 해결 |
|---|---|---|
| Jaeger `GET /api/traces` 404 | Jaeger 2.x(2.22.0)에는 옛 내부 API가 없다 | HTTP API v3 `/api/v3/traces`(`trace.sh`) |
| 설치 직후 Loki에 api Log가 없다 | Fluent Bit은 파일의 새 줄부터 읽고, api는 Probe와 /metrics 요청을 Log에 남기지 않는다 | 요청을 보낸 뒤 확인한다 |
| db를 멈춘 동안 오류 비율 알림이 사라진다 | api Pod가 Ready에서 빠져 요청이 닿지 않으므로 요청 수가 0이면 오류 비율이 0/0(NaN)이 될 수 있다 | 가용성 알림(ShortApiUnavailable)을 함께 두고, 원인 알림으로 억제한다 |
| 규칙을 적용한 직후 `alerts.sh`가 비어 있다 | Operator가 규칙을 Prometheus에 반영하고 평가(30초 간격)할 때까지 걸린다 | 1~2분 기다린다 |
| Trace에서 자식 Span이 부모보다 먼저 시작한다 | Node마다 시계가 수십 ms 다르다 | 걸린 시간과 부모·자식 관계로 읽는다 |
| Traefik Log `Unable to build K8s resource attributes ... cannot get resource "pods"` | Traefik ServiceAccount에 Pod 읽기 권한이 없다 | Jaeger에서 Span 수신 여부를 확인한다 |
| 같은 Tag로 다시 Build한 Image가 반영되지 않는다 | Node에 같은 Tag가 이미 있으면 받지 않는다(IfNotPresent) | 새 Tag를 사용하고 배포 설정도 함께 바꾼다 |
| 정리 뒤에도 `kube-system/kps-kubelet`과 CRD가 남는다 | `helm uninstall`은 CRD와 Operator가 만든 Service를 지우지 않는다 | 소유자와 사용처를 확인하고 실습 전용일 때만 정리한다 |

## 출처

- Prometheus Authors. Prometheus Documentation: Overview, Exposition formats, Metric types, Querying, HTTP API, Alerting rules, Alertmanager. https://prometheus.io/docs/
- Prometheus Community. kube-prometheus-stack Helm chart (92.18.0). https://github.com/prometheus-community/helm-charts (Apache-2.0)
- Prometheus Operator Authors. API reference: ServiceMonitor, PrometheusRule. https://prometheus-operator.dev/ (Apache-2.0)
- Grafana Labs. Grafana Loki documentation: LogQL, HTTP API. https://grafana.com/docs/loki/latest/ (AGPL-3.0)
- Fluent Bit Authors. Fluent Bit Documentation. https://docs.fluentbit.io/manual/ (Apache-2.0)
- OpenTelemetry Authors. OpenTelemetry Documentation: Traces, Context propagation, Collector. https://opentelemetry.io/docs/ (CC BY 4.0)
- Jaeger Authors. Jaeger Documentation: APIs. https://www.jaegertracing.io/docs/latest/ (Apache-2.0)
- W3C (2021). Trace Context. https://www.w3.org/TR/trace-context/
- The Kubernetes Authors. Logging Architecture, Metrics For Kubernetes System Components. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
