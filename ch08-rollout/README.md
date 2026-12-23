# 8강 Rollout 전략과 무중단 배포

8강 "따라 해 보기"의 실행 순서다. api 4개에 요청을 계속 보내면서 Image를 1.1.0에서 1.1.3까지 네 번 바꾸고, 방식(RollingUpdate, Recreate, Blue-Green, Canary)마다 응답한 버전과 실패한 요청 수를 센다. 설정은 버전 이름을 붙인 immutable ConfigMap으로 바꾸고, 오타가 든 설정으로 잘못된 Rollout을 만들어 minReadySeconds, progressDeadlineSeconds, `rollout undo`를 확인한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0) |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| Image | `10.0.1.10:5000/short/api:1.1.0`~`1.1.3`(준비 단계에서 Build), `postgres:18.6`, `busybox:1.37.0` |
| 저장소 | worker-1의 디렉터리 `/srv/short/db` (local PV, 2Gi) |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `Dockerfile.version` | 준비 | 1.1.0 Image에서 버전 문자열만 바꾼 Image(`--build-arg VERSION=1.1.2`). 앱 코드는 1.1.0과 같다. 1.1.1은 ch05의 `Dockerfile.1.1.1`과 같은 결과다 |
| `client-pod.yaml`, `db-pv.yaml`, `db-pvc.yaml`, `db.yaml` | 준비 | ch07과 같은 파일(요청용 busybox Pod, local PV, PVC, db) |
| `api-config-v1.yaml` | 준비 | immutable ConfigMap `api-config-v1` (SHORT_STORE=postgres, SHORT_BASE_URL=https://short.example.com) |
| `api.yaml` | 준비 | api Deployment(replicas 4, maxSurge 1, maxUnavailable 0, progressDeadlineSeconds 60, revisionHistoryLimit 5, Label `app: api`, `track: stable`)와 Service `api`(selector `app: api`, 포트 8000) |
| `hit.sh` | 전체 | client Pod 안에서 요청을 N번 0.1초 간격으로 보내고, 응답한 api 버전(`/openapi.json`의 `info.version`) 또는 `ERR`를 한 줄씩 적는다. 둘째 인자로 Service 이름을 준다(기본 `api`) |
| `strategy-recreate.yaml`, `strategy-rolling.yaml` | 2 | strategy를 바꾸는 merge patch |
| `api-config-v2.yaml` | 3 | `api-config-v2` (SHORT_BASE_URL=https://s.example.com) |
| `use-config-v2.yaml`, `use-config-v3.yaml` | 3, 4 | api가 읽는 ConfigMap 이름을 바꾸는 patch |
| `api-config-v3-bad.yaml` | 4 | 오류 확인용: SHORT_STORE의 오타(`postgress`) |
| `min-ready.yaml` | 4 | `minReadySeconds: 10` |
| `rs-columns.txt` | 4 | ReplicaSet마다 revision, Image, ConfigMap 이름, Pod 수를 보는 `custom-columns-file` |
| `api-green.yaml` | 5 | Blue-Green의 green: Deployment `api-green`(1.1.3 × 4, Label `app: api-green`)과 확인용 Service `api-green` |
| `api-canary.yaml` | 6 | Canary: Deployment `api-canary`(1.1.3 × 1, Label `app: api`, `track: canary`) |

## 실행 순서

### 준비: Image 세 버전 [cp-1, docker-1]

```bash
kubectl get nodes
# 실습용 Registry에서 1.1.1~1.1.3 태그가 이미 있으면 덮어쓰지 말고 사용처를 확인한다.
cp -r docker-kubernetes-labs/ch08-rollout ~/ch08                  # docker-1
for v in 1.1.1 1.1.2 1.1.3; do docker build -q --build-arg VERSION=$v \
    -t 10.0.1.10:5000/short/api:$v -f ch08/Dockerfile.version ch08 > /dev/null && docker push -q 10.0.1.10:5000/short/api:$v; done   # docker-1
curl -s 10.0.1.10:5000/v2/short/api/tags/list                     # docker-1, 1.1.0~1.1.3
```

### 준비: db와 client Pod [cp-1, worker-1]

현재 Cluster를 확인한다. 기존 short Namespace, db-pv 또는 worker-1의 /srv/short/db가 있으면 중단하고 사용처부터 확인한다. 실습 전용 환경에서만 진행한다.

```bash
cp -r docker-kubernetes-labs/ch08-rollout ~/ch08
kubectl config current-context
kubectl create namespace short
P=$(openssl rand -hex 12)
kubectl -n short create secret generic db-secret \
    --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short
unset P
sudo mkdir -p /srv/short/db                                       # worker-1
kubectl apply -f ch08/db-pv.yaml -f ch08/db-pvc.yaml -f ch08/db.yaml \
    -f ch08/client-pod.yaml
kubectl -n short rollout status deploy/db --timeout=180s > /dev/null
until kubectl -n short exec deploy/db -- pg_isready -q -U short -d short; \
    do sleep 2; done
kubectl -n short wait --for=condition=Ready pod/client --timeout=120s
```

### 준비: api 1.1.0 × 4 [cp-1]

```bash
kubectl apply -f ch08/api-config-v1.yaml -f ch08/api.yaml
kubectl -n short rollout status deploy/api --timeout=180s
sleep 5
kubectl -n short get pods -l app=api -L track
kubectl -n short exec -i client -- sh -s 20 < ch08/hit.sh | sort | uniq -c   # 20 1.1.0
```

### 1단계: RollingUpdate로 1.1.1 [cp-1]

```bash
kubectl -n short exec -i client -- sh -s 400 < ch08/hit.sh > rolling.log &
sleep 5; kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.1
kubectl -n short rollout status deploy/api > /dev/null; wait
kubectl -n short get events --field-selector involvedObject.name=api \
    -o custom-columns=MESSAGE:.message | grep Scaled
sort rolling.log | uniq -c
uniq -c rolling.log | head -12
kubectl -n short get rs -l app=api
```

Event에서 새 ReplicaSet의 Scaled up과 옛 ReplicaSet의 Scaled down이 번갈아 나온다. 같은 Deployment의 비슷한 Event가 짧은 시간에 10개를 넘으면 Event가 하나로 합쳐져(`combined from similar events`) 일부 줄이 보이지 않는다. 그래서 이 단계를 Recreate보다 먼저 한다.

api에 준비 확인(Probe)이 없으므로, 교체하는 동안 포트를 열기 전의 새 Pod나 종료 중인 옛 Pod로 간 요청 몇 건이 `ERR`가 된다.

### 2단계: Recreate로 1.1.2 [cp-1]

```bash
kubectl -n short patch deploy api --type merge --patch-file ch08/strategy-recreate.yaml
kubectl -n short exec -i client -- sh -s 300 < ch08/hit.sh > recreate.log &
sleep 5; kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.2
kubectl -n short rollout status deploy/api > /dev/null; wait
uniq -c recreate.log                                              # ERR가 한 구간에 몰린다
kubectl -n short patch deploy api --type merge --patch-file ch08/strategy-rolling.yaml
```

빈 시간의 길이는 Image를 받는 시간과 앱의 시작 시간에 따라 다르다.

### 3단계: 불변 배포 [cp-1, docker-1]

```bash
kubectl -n short get pods -l app=api \
    -o jsonpath='{.items[0].status.containerStatuses[0].imageID}'; echo
curl -sI -H 'Accept: application/vnd.oci.image.index.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
    10.0.1.10:5000/v2/short/api/manifests/1.1.2 | grep -i digest  # docker-1, imageID와 같은 종류의 Digest일 때만 비교
kubectl apply -f ch08/api-config-v2.yaml
kubectl -n short patch configmap api-config-v1 --type merge \
    -p '{"data":{"SHORT_BASE_URL":"https://s.example.com"}}'       # field is immutable
kubectl -n short patch deploy api --patch-file ch08/use-config-v2.yaml
kubectl -n short rollout status deploy/api > /dev/null
sleep 5
kubectl -n short exec client -- wget -qO- --header=Content-Type:application/json \
    --post-data='{"url":"https://www.example.com/docs/start","code":"a1b2c3"}' \
    api:8000/links; echo                                          # short_url이 https://s.example.com/a1b2c3
```

### 4단계: 잘못된 버전 [cp-1]

```bash
kubectl apply -f ch08/api-config-v3-bad.yaml
kubectl -n short patch deploy api --patch-file ch08/use-config-v3.yaml
kubectl -n short rollout status deploy/api --timeout=120s | tail -1   # successfully rolled out
sleep 20; kubectl -n short get pods -l app=api                        # Error, CrashLoopBackOff
kubectl -n short exec -i client -- sh -s 20 < ch08/hit.sh | sort | uniq -c   # 20 ERR
kubectl -n short logs deploy/api --tail=1                             # unknown SHORT_STORE: postgress

kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api > /dev/null
sleep 5
kubectl -n short exec -i client -- sh -s 20 < ch08/hit.sh | sort | uniq -c   # 20 1.1.2
kubectl -n short patch deploy api --patch-file ch08/min-ready.yaml
kubectl -n short patch deploy api --patch-file ch08/use-config-v3.yaml
kubectl -n short rollout status deploy/api --timeout=300s | tail -1   # exceeded its progress deadline
kubectl -n short get pods -l app=api

kubectl -n short get deploy api \
    -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}'; echo   # ProgressDeadlineExceeded
kubectl -n short exec -i client -- sh -s 20 < ch08/hit.sh | sort | uniq -c
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api > /dev/null
kubectl -n short get rs -l app=api \
    --sort-by="{.metadata.annotations.deployment\.kubernetes\.io/revision}" \
    -o custom-columns-file=ch08/rs-columns.txt
```

준비 확인이 없고 minReadySeconds가 0이면 잠깐 Ready가 되는 것만으로도 배포 성공이 표시될 수 있다. 이 예에서 minReadySeconds를 10으로 바꾸자 Ready를 10초간 유지하지 못한 새 Pod는 가용 수에 포함되지 않아 옛 Pod가 남았다. Ready인 Pod 수가 잠깐 늘어도 진행으로 집계한다. 마지막 진행 이후 60초간 진전이 없으면 기한을 넘긴다. `--timeout`은 명령의 대기 한도다. 출력이 다르면 Pod 상태와 로그를 확인한다.

`rollout undo`는 last-applied-configuration 경고를 낸다. 이 Deployment를 다시 `kubectl apply`로 관리하려면 파일도 같은 내용으로 고친다.

### 5단계: Blue-Green [cp-1]

```bash
kubectl apply -f ch08/api-green.yaml
kubectl -n short rollout status deploy/api-green > /dev/null
sleep 5
kubectl -n short get deploy
kubectl -n short exec -i client -- sh -s 20 api-green < ch08/hit.sh | sort | uniq -c   # green만: 1.1.3
kubectl -n short exec -i client -- sh -s 20 < ch08/hit.sh | sort | uniq -c             # 사용자 요청: 1.1.2
kubectl -n short exec -i client -- sh -s 300 < ch08/hit.sh > bluegreen.log &
sleep 8; kubectl -n short patch service api -p '{"spec":{"selector":{"app":"api-green"}}}'
sleep 10; kubectl -n short patch service api -p '{"spec":{"selector":{"app":"api"}}}'
wait; uniq -c bluegreen.log                                       # 1.1.2 → 1.1.3 → 1.1.2, ERR 없음
# blue 복귀와 기존 연결 종료를 확인한 뒤 진행한다.
kubectl -n short delete -f ch08/api-green.yaml
```

### 6단계: Canary [cp-1]

```bash
kubectl -n short scale deploy/api --replicas=3
kubectl apply -f ch08/api-canary.yaml
kubectl -n short rollout status deploy/api-canary > /dev/null
sleep 5
kubectl -n short get pods -l app=api -L track
kubectl -n short exec -i client -- sh -s 200 < ch08/hit.sh | sort | uniq -c   # 약 4분의 1이 1.1.3
kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.3
kubectl -n short scale deploy/api --replicas=4
kubectl -n short rollout status deploy/api > /dev/null
# stable 4개가 준비됐는지 확인한 뒤 진행한다.
kubectl -n short delete -f ch08/api-canary.yaml
sleep 15
kubectl -n short get pods -l app=api -L track
kubectl -n short exec -i client -- sh -s 20 < ch08/hit.sh | sort | uniq -c   # 20 1.1.3
```

### 정리 [cp-1, worker-1, docker-1]

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl get pv db-pv -o wide
```

위 목록에는 일부 리소스만 표시된다. short를 지우면 내부 리소스가 모두 삭제된다. 현재 Cluster에서 short 전체와 db-pv가 이번 실습 전용인지 확인하고 필요한 데이터를 백업한 뒤 진행한다.

```bash
kubectl delete namespace short
kubectl get pv db-pv
```

이번 실습의 db-pv가 Released 상태이며 회수 정책이 Retain인지 확인한다. PV 객체를 정리할 때만 다음 단계를 진행한다.

```bash
kubectl delete pv db-pv
sudo du -sh /srv/short/db                                         # worker-1
curl -s 10.0.1.10:5000/v2/short/api/tags/list                     # docker-1
```

Retain 정책으로 데이터는 남는다. 재사용할 데이터는 보존한다. 백업을 확인하고 폐기로 결정한 경우에만 실습 전용 하위 경로 `/srv/short/db`를 정리한다. 상위 디렉터리는 삭제하지 않는다. Cluster와 docker-1의 Registry는 다음 실습에서도 쓴다.

## 자주 만나는 오류

| 증상 (일부) | 원인 | 해결 |
|---|---|---|
| RollingUpdate 중 `ERR` 몇 건 | 준비 확인(Probe)과 종료 처리가 없다 | Health Check를 다루는 강의에서 준비 확인을 더한다 |
| 시작하자마자 종료되는 버전이 `successfully rolled out` | 재시작 직후의 잠깐의 Ready를 준비로 센다 | `minReadySeconds` |
| `exceeded its progress deadline`이 늦게 나온다 | Ready인 Pod 수 증가도 진행으로 집계한다 | 재시작 원인을 확인한다 |
| `field is immutable when immutable is set` | immutable ConfigMap을 수정 | 새 이름(`-v2`)으로 만들고 참조를 바꾼다 |
| undo 뒤 last-applied-configuration 경고 | `kubectl apply`로 만든 Object를 undo | 파일도 고친다 |
| Event에 `combined from similar events` | 비슷한 Event가 짧은 시간에 10개를 넘음 | 순서를 보려면 ReplicaSet의 Pod 수를 본다 |

## 출처

- Kubernetes 공식 문서(kubernetes.io, CC BY 4.0): Deployments, ReplicaSet, kubectl rollout, Managing Workloads(canary deployments의 track Label 방식), Service, ConfigMaps, Images, Pod Lifecycle, EndpointSlices
- Open Container Initiative (2024). OCI Distribution Specification v1.1.
- Fowler, M. (2010). BlueGreenDeployment. https://martinfowler.com/bliki/BlueGreenDeployment.html
- Sato, D. (2014). CanaryRelease. https://martinfowler.com/bliki/CanaryRelease.html
- FastAPI (2026). Metadata and Docs URLs. https://fastapi.tiangolo.com/tutorial/metadata/
