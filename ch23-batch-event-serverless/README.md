# 23강 Batch·Event·Serverless

23강 "따라 해 보기"의 실행 순서다. Namespace `short`(Pod Security restricted)에 db, web, api 1.3.0과 함께 cache(Redis 8)와 worker를 띄워, Redirect의 클릭이 Redis Queue `short:clicks`를 거쳐 db에 더해지게 한다. db 백업을 Job으로 돌려 재시도와 `podFailurePolicy`를 보고, 링크 표를 Indexed Job으로 네 조각으로 세고, CronJob으로 시각마다 백업하며 `concurrencyPolicy: Forbid`를 확인한다. 이어서 worker 수에 따른 Queue 비우는 속도를 재고, KEDA 2.21.0을 설치해 Queue 길이로 worker를 0개에서 6개 사이로 바꾸게 한다(0 → 1, 1 → 6, 다시 0). Knative는 이론만 다룬다. 실습이 끝나면 KEDA를 CRD까지 지운다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0). Worker는 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/) 2단계: Gateway API v1.6.3 표준 CRD, `kubectl apply -f ch13-ingress-gateway/traefik.yaml`(Traefik v3.7.17, NodePort 30081) |
| 앱 | 저장소 최상위 [`app/`](../app/) 1.3.0(api와 worker가 같은 Image). db와 web은 ch17의 보안 버전 |
| Event 기반 확장 (이 강의에서 설치, 끝에 지운다) | KEDA 2.21.0(공식 release Manifest, Namespace keda, CRD 6개). KEDA 2.21은 Kubernetes 1.34~1.36에서 시험된 버전이며 1.37은 시험 범위 밖 |
| 도구 | crictl(ch04 README), column(Ubuntu 기본) |
| Image | `10.0.1.10:5000/short/api:1.3.0`, `postgres:18.6`, `nginx:1.29.8`, `redis:8.10.3`, `ghcr.io/kedacore/keda:2.21.0`, `ghcr.io/kedacore/keda-metrics-apiserver:2.21.0`, `ghcr.io/kedacore/keda-admission-webhooks:2.21.0` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `gateway.yaml`, `route.yaml` | 준비 | StorageClass, Gateway(http listener)와 HTTPRoute |
| `api-config-v2.yaml`, `api.yaml` | 준비 | api ConfigMap 둘째 버전(SHORT_CACHE_URL 추가)과 이를 쓰는 api 1.3.0 보안 버전 |
| `cache.yaml` | 준비 | cache: Redis 8.10.3 Deployment(UID 999, 디스크 저장 끔)와 Service 6379 |
| `links.sql` | 준비 | 실습용 링크 2만 개(u00001~u20000) |
| `worker.yaml` | 준비 | worker: api Image의 `python -m short.worker`, db와 다른 Node(podAntiAffinity), restricted |
| `backup.sh` | 1~3 | pg_dump 백업 Script(종료 코드 0·1·2, 실습용 HOLD). ConfigMap `db-backup`으로 넣는다 |
| `backup-pvc.yaml` | 1 | 백업 파일을 둘 PVC `backup`(short-nfs, RWX 1Gi) |
| `db-backup-once.yaml`, `db-backup-retry.yaml`, `db-backup-badhost.yaml` | 1 | 백업 Job(backoffLimit 3, activeDeadlineSeconds, ttlSecondsAfterFinished, podFailurePolicy). retry는 포트 5433, badhost는 Host db-x |
| `link-count.yaml` | 2 | Indexed Job: completions 4, parallelism 2, backoffLimitPerIndex 1 |
| `db-backup-cron.yaml` | 3 | CronJob `db-backup`: 매일 03:00 Asia/Seoul, Forbid, startingDeadlineSeconds 600 |
| `clicks.sh`, `drain.sh`, `scale-watch.sh` | 4~6 | Queue에 클릭 N건 넣기, Queue를 비우는 속도 재기, Queue 길이와 worker 수 지켜보기 |
| `scaledobject.yaml` | 5~6 | KEDA ScaledObject `worker`: 0~6개, redis Trigger(listLength 1000, activation 10), 실습용 pollingInterval 5·cooldownPeriod 60 |

## 실행 순서

### 준비: Namespace short와 cache [cp-1]

격리된 실습 환경에서 홈 디렉터리를 기준으로 한 단계씩 실행한다. Python 3과 실습 대상, 기존 자원 및 백업을 먼저 확인한다. short, ~/ch23, short-nfs, short-nfs-tmp, short-gw, KEDA 또는 공유 저장소와 충돌하면 중단한다. 새 실습 전용 DB와 cache만 사용한다. 아래 함수는 비밀번호를 생성해 표준 입력으로 전달한다. 명령이 실패하면 다음 단계로 넘어가지 않는다.

```bash
kubectl config current-context
kubectl get ns
kubectl get storageclass
kubectl get pv
kubectl get gateway -A
kubectl get crd
ls -la "$HOME"
```

```bash
kubectl get nodes
L=docker-kubernetes-labs; S=$L/ch17-workload-supply-chain
cp -r $L/ch23-batch-event-serverless ~/ch23
kubectl apply -f ch23/storageclass.yaml && kubectl create namespace short
kubectl label namespace short gw=short \
    pod-security.kubernetes.io/enforce=restricted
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
kubectl apply -f $S/db.yaml && kubectl -n short rollout status sts/db --timeout 180s
kubectl -n short create configmap web-nginx --from-file=$S/web/default.conf
kubectl -n short create configmap web-html \
    --from-file=$L/ch13-ingress-gateway/web/html/index.html
kubectl apply -f ch23/cache.yaml
kubectl apply -f ch23/api-config-v2.yaml -f ch23/api.yaml -f $S/web.yaml
kubectl apply -f ch23/gateway.yaml -f ch23/route.yaml
for d in cache api web; do kubectl -n short rollout status deploy/$d \
    --timeout 180s || break; done
getent hosts short.example.com
```

배포가 완료되고 주소가 실습 노드로 해석되는지 확인한다. 매핑이 없으면 전용 실습 VM에서 기존 /etc/hosts와 worker-1 주소를 확인하고 누락된 매핑만 추가한다. 예시는 10.0.1.31 short.example.com이다. 충돌하면 중단한다. 다시 조회해 주소를 확인한 뒤 링크를 생성한다.

```bash
F='%{http_code}\n'; H=http://short.example.com:30081
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, 입구(Gateway API CRD, Traefik)는 [ch13](../ch13-ingress-gateway/) 2단계대로 먼저 만든다. api Image `10.0.1.10:5000/short/api:1.3.0`이 Registry에 없고 로컬의 같은 태그도 비어 있을 때만 docker-1에서 `docker build -t 10.0.1.10:5000/short/api:1.3.0 app && docker push 10.0.1.10:5000/short/api:1.3.0`(저장소 최상위 [`app/`](../app/))으로 올린다. db와 web은 ch17의 보안 버전, api는 `api-config-v2`(SHORT_CACHE_URL 추가)를 쓰는 1.3.0 보안 버전이다. 처음 뜬 api Pod가 db를 기다리며 한두 번 다시 시작할 수 있다.

### 준비: 링크 2만 개와 worker [cp-1]

실습 대상과 주소, 세 Deployment의 준비 상태를 확인한다. 아래 조회 결과가 0이어야 한다. 기존 데이터가 있거나 요청 결과가 201, INSERT 0 20000과 다르면 중단한다.

```bash
kubectl -n short exec db-0 -- psql -U short -d short -c 'SELECT count(*) FROM links;'
```

```bash
curl -s -o /dev/null -w "$F" -X POST -H 'Content-Type: application/json' \
    -d '{"code":"a1b2c3","url":"https://www.example.com/docs/start"}' $H/links
kubectl -n short exec -i db-0 -- psql -v ON_ERROR_STOP=1 -U short -d short < ch23/links.sql
kubectl apply -f ch23/worker.yaml
kubectl -n short rollout status deploy/worker --timeout 120s > /dev/null
for i in 1 2 3; do curl -s -o /dev/null -D - $H/a1b2c3 | grep X-Cache; done
sleep 2
kubectl -n short logs deploy/worker
curl -s $H/links/a1b2c3; echo
kubectl -n short get pods
```

`links.sql`은 실습용 링크 `u00001`~`u20000`을 만든다(4단계 이후의 클릭이 여기에 고르게 나뉜다). worker는 api와 같은 Image를 `python -m short.worker`로 실행하고, db와 같은 Node에는 두지 않는다(podAntiAffinity). 이 예에서 첫 조회는 `X-Cache: miss`, 이후는 `hit`이고, 클릭은 Redis List `short:clicks`를 거쳐 db에 더해진다.

### 1단계: 한 번 도는 db 백업 Job [cp-1]

```bash
kubectl -n short create configmap db-backup --from-file=ch23/backup.sh
kubectl apply -f ch23/backup-pvc.yaml -f ch23/db-backup-once.yaml
kubectl -n short wait --for=condition=Complete job/db-backup-once \
    --timeout 120s
kubectl -n short get job db-backup-once
kubectl -n short get pods -l job-name=db-backup-once
kubectl -n short logs job/db-backup-once
kubectl -n short get job db-backup-once \
    -o jsonpath='{range .status.conditions[*]}{.type} {.reason}{"\n"}{end}'
```

`backup.sh`는 `getent hosts`로 db 이름을 확인한 뒤 `pg_dump`로 `/backup/short-<시각>.sql`을 쓴다. 이름을 찾지 못하면 종료 코드 2(설정 오류), pg_dump가 실패하면 1로 끝난다. 백업 PVC는 short-nfs(Retain)다. 종료된 Pod가 정리되기 전에 로그를 확인한다. 실제 복원은 별도로 격리된 환경에서 검증한다. db-x는 실습 환경에서 해석되지 않는 이름인지 확인한 뒤 실패 예제를 진행한다.

### 1단계 확인: 다시 시도하는 실패 [cp-1]

```bash
kubectl apply -f ch23/db-backup-retry.yaml
kubectl -n short wait --for=condition=Failed job/db-backup-retry \
    --timeout 300s
kubectl -n short logs job/db-backup-retry
kubectl -n short get pods -l job-name=db-backup-retry \
    --sort-by=.status.startTime -o custom-columns=\
POD:.metadata.name,START:.status.startTime,\
'EXIT:.status.containerStatuses[0].state.terminated.exitCode'
kubectl -n short get job db-backup-retry \
    -o jsonpath='{range .status.conditions[*]}{.type} {.reason}{"\n"}{end}'
```

포트 5433에는 아무도 없으므로 pg_dump가 종료 코드 1로 끝난다. Job Controller는 Pod를 10초, 20초, 40초 간격으로 다시 만들고, `backoffLimit: 3`을 넘으면 `BackoffLimitExceeded`로 끝낸다(약 75초).

### 1단계 확인: 바로 포기하는 실패 [cp-1]

```bash
kubectl apply -f ch23/db-backup-badhost.yaml
kubectl -n short wait --for=condition=Failed job/db-backup-badhost \
    --timeout 60s
kubectl -n short get pods -l job-name=db-backup-badhost
kubectl -n short logs job/db-backup-badhost
kubectl -n short get job db-backup-badhost \
    -o jsonpath='{.status.conditions[?(@.type=="Failed")].message}{"\n"}'
```

종료 코드 2는 `podFailurePolicy`의 `FailJob` 규칙에 걸려 다시 시도하지 않는다. podFailurePolicy는 `restartPolicy: Never`에서만 쓸 수 있다(OnFailure면 Invalid).

### 2단계: 네 조각으로 나눈 Indexed Job [cp-1]

```bash
kubectl apply -f ch23/link-count.yaml
kubectl -n short wait --for=condition=Complete job/link-count --timeout 120s
kubectl -n short get job link-count
kubectl -n short get pods -l job-name=link-count --sort-by=.status.startTime \
    -o custom-columns=POD:.metadata.name,START:.status.startTime
kubectl -n short logs -l job-name=link-count | sort
kubectl -n short exec db-0 -- psql -U short -d short -tAc \
    'SELECT count(*), sum(clicks) FROM links'
```

`completionMode: Indexed`인 Pod는 번호를 Label `batch.kubernetes.io/job-completion-index`와 환경 변수 `JOB_COMPLETION_INDEX`로 받는다. abs(hashtext(code)::bigint) % 4로 나눈 네 조각에서 번호별 성공 결과를 한 번씩만 합산한다. 이 예의 합계는 링크 20,001개와 클릭 3건이다.

### 3단계: CronJob db-backup [cp-1]

```bash
kubectl -n short get jobs,cronjobs
```

앞 단계의 Job은 보존한다. db-backup과 db-backup-now가 이미 있거나 예약 실행과 수동 실행이 겹칠 수 있으면 진행하지 않는다. 수동 Job이 완료된 뒤에만 일정을 변경한다.

```bash
kubectl apply -f ch23/db-backup-cron.yaml
kubectl -n short get cronjob db-backup
kubectl -n short create job db-backup-now --from=cronjob/db-backup
kubectl -n short wait --for=condition=Complete job/db-backup-now \
    --timeout 120s
kubectl -n short logs job/db-backup-now
kubectl -n short get job db-backup-now \
    -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}{"\n"}'
```

`timeZone: Asia/Seoul`이므로 매일 서울 시각 03:00에 Job을 만든다. `create job --from=cronjob/...`으로 만든 Job도 주인이 CronJob이다(CronJob Event에 `UnexpectedJob` 경고가 남는데, Controller가 직접 만들지 않은 Job이라는 뜻일 뿐이다).

### 3단계 확인: 시각마다 생기는 Job [cp-1]

```bash
kubectl -n short patch cronjob db-backup \
    -p '{"spec":{"schedule":"*/1 * * * *"}}'
sleep 75
kubectl -n short get jobs
```

이번 db-backup의 소유 관계와 완료 상태를 확인한다. 아래 N은 예시다. 새로 예약 실행된 db-backup-숫자에서 숫자 부분만 직접 옮긴다. 해당 Job이 없다면 계속하기 전에 일정과 이벤트를 확인한다.

```bash
N=29897028; echo "$N"
date -u -d @$((N * 60))
kubectl -n short get cronjob db-backup -o jsonpath='{.status}'; echo
```

1분마다로 바꾸면 다음 정각 분에 `db-backup-<숫자>` Job이 생긴다. 숫자는 예정 시각을 1970년부터 분 단위로 센 값이다. 예시의 lastScheduleTime은 예정 시각 19:48:00 UTC, lastSuccessfulTime은 마지막 성공 시각 19:48:03 UTC다. 두 값이 항상 같은 Job을 가리키지는 않는다. 기록은 성공 3개, 실패 1개까지 남는다.

### 3단계 확인: Forbid와 겹친 회차 [cp-1]

```bash
kubectl -n short set env cronjob/db-backup HOLD=150
sleep 135
kubectl -n short get cronjob db-backup
kubectl -n short get jobs
kubectl -n short get events --field-selector reason=JobAlreadyActive \
    -o custom-columns=REASON:.reason,MESSAGE:.message
kubectl -n short patch cronjob db-backup -p '{"spec":{"suspend":true}}'
```

`HOLD`는 오래 걸리는 백업을 흉내 내려고 `backup.sh`에 둔 실습용 변수다(pg_dump 뒤에 그만큼 sleep). 앞 Job이 끝나지 않은 동안의 회차는 `JobAlreadyActive` Event를 남기고 건너뛴다. 관찰 후 즉시 suspend를 true로 바꿔 추가 실행을 막는다. 이미 시작된 Job은 중단되지 않는다. 완료 상태를 확인한 뒤 다음 단계로 진행한다.

### 4단계: worker 수와 Queue를 비우는 속도 [cp-1]

격리된 실습 환경에서만 진행한다. 시작 전 실습 링크 2만 개의 클릭 합과 Queue 길이가 모두 0인지 확인한다. worker가 목표 개수만큼 준비되고 이전 묶음이 반영된 뒤 각 측정을 한 번씩 진행한다. 입력이나 조회 오류, 시간 초과가 발생하면 중단하고 원인을 확인한다. 같은 명령을 반복하면 클릭 수가 누적된다.

```bash
kubectl -n short get deploy worker
ch23/drain.sh 30000
kubectl -n short scale deploy/worker --replicas 3
kubectl -n short rollout status deploy/worker --timeout 120s > /dev/null
ch23/drain.sh 60000
kubectl -n short scale deploy/worker --replicas 6
kubectl -n short rollout status deploy/worker --timeout 120s > /dev/null
ch23/drain.sh 90000
```

`clicks.sh N`은 Redis의 Lua Script로 클릭 N건을 Queue에 한꺼번에 넣고, `drain.sh N`은 클릭을 넣기 직전부터 Queue가 빈 것을 확인할 때까지의 시간을 잰다. 처리율은 반올림 전 시간으로 계산한다. 마지막 묶음의 DB 반영 시점은 다를 수 있다. worker 하나는 묶음 100건마다 링크별 UPDATE를 db에 보내므로, db까지의 왕복 시간이 처리 속도를 정한다(환경에 따라 다르다).

### 5단계: KEDA 설치 [cp-1]

공식 배포본과 지원 환경을 확인한다. 기존 KEDA, 외부 지표 API 또는 worker용 HPA와 충돌하면 중단한다.

```bash
V=2.21.0; U=https://github.com/kedacore/keda/releases/download/v$V
kubectl apply --server-side -f "$U/keda-$V.yaml"
kubectl -n keda rollout status deploy --timeout 180s > /dev/null
kubectl wait --for=condition=Available apiservice/v1beta1.external.metrics.k8s.io \
    --timeout 180s > /dev/null
kubectl -n keda get pods
kubectl get crd -o name | grep '\.keda\.sh$'
kubectl get apiservices | grep -v Local
```

KEDA 2.21.0 공식 release Manifest(CRD가 커서 `--server-side`)로 설치한다. Namespace keda에 keda-operator, keda-metrics-apiserver, keda-admission이 뜨고, APIService `v1beta1.external.metrics.k8s.io`가 등록된다. KEDA 2.21은 Kubernetes 1.34~1.36에서 시험된 버전이며 1.37은 시험 범위 밖이다. keda-operator가 인증서를 기다리며 처음에 한 번 다시 시작할 수 있다.

### 5단계 확인: ScaledObject와 HPA [cp-1]

```bash
kubectl apply -f ch23/scaledobject.yaml
sleep 15
kubectl -n short get scaledobject worker \
    | awk '{print $1, $4, $5, $6, $7}' | column -t
kubectl -n short get hpa
kubectl -n short get deploy worker
```

KEDA는 ScaledObject마다 HPA `keda-hpa-<이름>`을 만든다(최소 1). 비활성 상태가 지속되면 KEDA가 worker를 0개로 내린다. 15초는 예시다. 실제 복제본 수가 0인지 확인한 후 다음 단계로 진행한다. 실습 파일은 기다림을 줄이려고 `pollingInterval: 5`, `cooldownPeriod: 60`으로 둔다(기본 30초, 300초).

### 5단계 확인: 0개에서 깨우기 [cp-1]

```bash
ch23/clicks.sh 500
ch23/scale-watch.sh 90 empty
kubectl -n short get events --field-selector involvedObject.name=worker \
    --sort-by=.lastTimestamp -o custom-columns=KIND:.involvedObject.kind,\
REASON:.reason,MESSAGE:.message | tail -2
```

`scale-watch.sh`는 첫 조회 결과를 출력한 뒤 1초씩 쉬면서 관찰하고 worker 수(목표/준비)가 바뀌거나 Queue가 처음 빌 때만 다시 출력한다. 0 → 1은 KEDA가 직접 바꾼다(ScaledObject의 `KEDAScaleTargetActivated` Event).

### 6단계: 클릭 30만 건과 worker 늘리기 [cp-1]

```bash
ch23/clicks.sh 300000
ch23/scale-watch.sh 180 empty
kubectl -n short get events \
    --field-selector involvedObject.name=keda-hpa-worker \
    --sort-by=.lastTimestamp -o custom-columns=REASON:.reason,MESSAGE:.message | tail -3
```

30만 / 1,000 = 300이므로 계산상 목표를 상한인 6개로 제한한다. 관찰 시점과 실제 대기 건수에 따라 결과는 달라진다. HPA는 15초마다 계산하고, 한 번에 늘리는 폭에는 기본 제한이 있어(4개 또는 100%) 1 → 4 → 6처럼 오른다.

### 6단계 확인: 다시 0개로, 잃은 클릭은 없는가 [cp-1]

```bash
ch23/scale-watch.sh 180 zero
kubectl -n short exec db-0 -- psql -U short -d short -tAc \
    "SELECT sum(clicks) FROM links WHERE code LIKE 'u%'"
```

마지막으로 대기 건수가 10건을 초과한 것을 확인한 때부터 60초 동안 비활성 상태가 이어지면 0개로 줄어들 수 있다. 교재의 54초는 두 번째 관찰을 시작한 뒤의 경과 시간이다. 종료 중인 Pod의 마지막 묶음까지 반영된 뒤 합계를 확인한다. 초기 클릭 합이 0이고 예시를 한 번씩 진행했다면 예상 합계는 30,000 + 60,000 + 90,000 + 500 + 300,000 = 480,500건이다. 합계만으로 누락과 중복이 서로 상쇄됐을 가능성까지 배제할 수는 없다.

### 정리: Namespace와 KEDA [cp-1]

실습 전 목록과 비교한다. 소유자나 사용 범위가 불확실하거나 백업 복원을 검증하지 못했다면 정리를 중단한다.

```bash
kubectl config current-context
kubectl get scaledobjects.keda.sh -A
kubectl get scaledjobs.keda.sh -A
kubectl get hpa -A
kubectl get pvc -A
kubectl get pv
kubectl get crd
kubectl get apiservices
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations
```

회수 정책에 따라 PVC를 삭제하면 원본 데이터도 사라질 수 있다. 대기 중인 작업이 끝나고 백업을 별도로 보관했는지 확인한다. 이번 실습에서 만든 ScaledObject worker만 정리한 뒤 연결된 HPA가 사라졌는지 확인한다. 공유 중인 Namespace와 KEDA, CRD는 보존한다. 모든 Namespace의 사용 여부와 설치 이력을 확인하고 실습 전용 자원만 개별 정리한다. CRD 38개는 교재 환경의 예시로, 이름과 설정도 대조한다.

### 정리: Namespace 밖의 Object와 Image [cp-1, docker-1, worker-1, worker-2]

```bash
kubectl -n traefik get gateway short-gw
kubectl get storageclass
grep -F short.example.com /etc/hosts
ls -ld ch23
ls -ld /srv/nfs/short    # docker-1
sudo crictl images | grep -E "kedacore|library/redis"    # worker-1, worker-2
kubectl get pods -A    # cp-1
```

Gateway와 StorageClass의 사용 여부를 확인하고 hosts는 이번에 추가한 항목만 원상 복구한다. PV 전체나 공유 디렉터리의 내용을 일괄 삭제하지 않는다. 다른 작업에서 쓰는 Image와 Registry의 api 1.3.0은 유지한다. 실습 전부터 있던 서비스가 정상인지 확인한다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| worker를 6개로 늘렸는데 1개일 때보다 느리다 | 클릭이 적은 수의 링크(예: 200개)에 몰려, worker들이 같은 행을 UPDATE하며 Lock을 기다린다 | 늘리기 전에 db 같은 뒷단의 한계를 본다. 처리 속도는 실제와 비슷한 클릭 분포로 잰다 |
| 링크 하나로만 잰 처리 속도가 실제보다 10배쯤 크다 | 묶음 100건이 모두 같은 코드라 UPDATE 한 번으로 줄어든다 | `clicks.sh`처럼 여러 링크에 나눈 클릭으로 잰다 |
| worker 수가 같아도 Pod가 뜬 Node에 따라 Queue를 비우는 속도가 다르다 | worker는 링크마다 UPDATE를 보내므로 db까지의 왕복 시간이 속도를 정한다(db와 같은 Node의 worker가 빠르다) | `worker.yaml`의 podAntiAffinity로 db와 다른 Node에 둬, 운영과 같은 조건으로 잰다 |
| KEDA 설치 직후 `get apiservices`의 `v1beta1.external.metrics.k8s.io`가 `False (FailedDiscoveryCheck)` | keda-metrics-apiserver가 아직 준비되지 않았을 수 있다 | `kubectl wait --for=condition=Available apiservice/v1beta1.external.metrics.k8s.io --timeout=120s` 후에도 실패하면 상태와 로그를 확인한다 |
| `podFailurePolicy`를 단 Job이 `Invalid value: "OnFailure"`로 거절된다 | podFailurePolicy는 `restartPolicy: Never`에서만 쓸 수 있다 | Pod Template의 restartPolicy를 Never로 |
| `create job --from=cronjob/db-backup` 뒤 CronJob Event에 `UnexpectedJob` 경고 | CronJob Controller가 직접 만들지 않은 Job이 주인 CronJob을 가리킨다 | 이름과 생성 시각, 소유자를 대조해 직접 만든 Job인지 확인한다 |
| Redirect를 curl로 반복해서는 worker가 0 → 1로 바뀌는 순간을 보기 어렵다 | curl 반복이 느려 Queue가 조금씩 쌓이고, 깨어난 worker가 바로 비운다 | `clicks.sh`로 한꺼번에 넣은 뒤 `scale-watch.sh`로 본다 |

## 출처

- The Kubernetes Authors. Jobs, CronJob, Automatic Cleanup for Finished Jobs, Handling retriable and non-retriable pod failures with Pod failure policy, Indexed Job for Parallel Processing with Static Work Assignment, Horizontal Pod Autoscaling, Kubernetes API Aggregation Layer. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- KEDA Authors. Deploying KEDA, Scaling Deployments, Redis Lists scaler, Cluster (Kubernetes Compatibility). KEDA Documentation. https://keda.sh/docs/ (Apache-2.0)
- The PostgreSQL Global Development Group. pg_dump. PostgreSQL 18 Documentation. https://www.postgresql.org/docs/18/app-pgdump.html
- Redis Ltd. Redis lists. Redis Documentation. https://redis.io/docs/latest/develop/data-types/lists/
