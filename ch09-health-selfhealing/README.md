# 9강 Health Check와 자가 치유

9강 "따라 해 보기"의 실행 순서다. api 4개에 요청을 계속 보내면서 Probe와 preStop을 하나씩 더해 교체 중 실패한 요청 수를 비교하고, 오타가 든 설정, db 정지, 잘못 건 liveness, 멈춘 Process로 readiness와 liveness의 차이를 본다. 끝으로 restartPolicy와 재시작 대기 시간, Pod가 종료되는 순서, PodDisruptionBudget을 둔 drain을 확인한다.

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
| `Dockerfile.version` | 준비 | 1.1.0 Image에서 버전 문자열만 바꾼 Image(`--build-arg VERSION=1.1.2`). 앱 코드는 1.1.0과 같다 |
| `db-pv.yaml`, `db-pvc.yaml` | 준비 | worker-1의 local PV와 PVC (ch07, ch08과 같다) |
| `db.yaml` | 준비 | db Deployment에 `pg_isready`로 startupProbe(2초 × 30번)와 readinessProbe(5초 간격)를 단 버전, Service `db` |
| `client-pod.yaml` | 준비 | 요청을 보낼 busybox Pod. 10단계에서 worker-2를 비우므로 `nodeSelector`로 worker-1에 둔다 |
| `api-config-v1.yaml` | 1 | immutable ConfigMap `api-config-v1` (SHORT_STORE=postgres) |
| `api.yaml` | 1 | 출발점: Probe가 없는 api Deployment(replicas 4, maxSurge 1, maxUnavailable 0, progressDeadlineSeconds 60)와 Service `api` |
| `hit.sh` | 전체 | client Pod 안에서 요청을 N번 0.1초 간격으로 보내고, 응답한 api 버전(`/openapi.json`의 `info.version`) 또는 `ERR`를 한 줄씩 적는다 |
| `probes.yaml` | 2 | api에 startupProbe(`/healthz`, 1초 × 30번), readinessProbe(`/readyz`, 5초 간격, 응답 3초, 2번 실패), livenessProbe(`/healthz`, 5초 간격, 응답 1초, 3번 실패)를 더하는 patch |
| `prestop.yaml` | 3 | `lifecycle.preStop.sleep.seconds: 5`와 `terminationGracePeriodSeconds: 30`을 더하는 patch |
| `api-config-v3-bad.yaml`, `use-config-v3.yaml` | 4 | 오류 확인용: SHORT_STORE의 오타(`postgress`)와, api가 그 ConfigMap을 읽게 하는 patch |
| `liveness-readyz.yaml` | 6 | 잘못된 예: liveness를 db까지 확인하는 `/readyz`로 바꾸는 patch. 확인한 뒤 `rollout undo`로 되돌린다 |
| `restart-policy.yaml` | 8 | 종료 코드(0, 3)와 restartPolicy(Always, OnFailure, Never)의 여섯 조합 Pod. Container는 api Image의 python으로 2초 뒤 끝난다 |
| `endpoints.jsonpath` | 5, 9 | EndpointSlice의 Endpoint마다 Pod 이름과 conditions(ready, serving, terminating)를 한 줄씩 보는 `-o jsonpath-file` |
| `pdb.yaml` | 10 | PodDisruptionBudget `api` (maxUnavailable 1, selector `app: api`) |

## 실행 순서

### 준비: Image 세 버전 [cp-1, docker-1]

```bash
kubectl get nodes
cp -r docker-kubernetes-labs/ch09-health-selfhealing ~/ch09       # docker-1
curl -fsS 10.0.1.10:5000/v2/short/api/tags/list                  # docker-1
```

조회 실패 시 중단한다. 1.1.0을 확인하고 기존 태그를 덮어쓰지 않는다. 아래 예시는 1.1.1~1.1.3이 모두 없을 때만 쓴다. 일부만 없으면 누락된 버전만 반복문에 넣는다.

```bash
for v in 1.1.1 1.1.2 1.1.3; do docker build -q --build-arg VERSION=$v \
    -t 10.0.1.10:5000/short/api:$v -f ch09/Dockerfile.version ch09 > /dev/null \
    && docker push -q 10.0.1.10:5000/short/api:$v; done           # docker-1
curl -s 10.0.1.10:5000/v2/short/api/tags/list                     # docker-1, 1.1.0~1.1.3
```

### 준비: Probe를 단 db와 client Pod [cp-1, worker-1]

```bash
cp -r docker-kubernetes-labs/ch09-health-selfhealing ~/ch09
kubectl config current-context
```

실습 전용 Cluster에서만 진행한다. short, db-pv 또는 worker-1의 /srv/short/db가 이미 있으면 중단하고 사용처를 확인한다.

```bash
kubectl create namespace short
P=$(openssl rand -hex 12)
kubectl -n short create secret generic db-secret \
    --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short
unset P
sudo mkdir -p /srv/short/db                                       # worker-1
kubectl apply -f ch09/db-pv.yaml -f ch09/db-pvc.yaml -f ch09/db.yaml \
    -f ch09/client-pod.yaml
kubectl -n short rollout status deploy/db --timeout=180s          # db가 Ready가 되면 끝난다
kubectl -n short wait --for=condition=Ready pod/client --timeout=120s
kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl -n short describe deploy db | grep -E 'Startup|Readiness'
```

db에 readinessProbe가 있으므로 `rollout status`는 `pg_isready`가 성공한 뒤에 끝난다.

### 1단계: Probe 없는 api로 기준 재기 [cp-1]

```bash
kubectl -n short apply -f ch09/api-config-v1.yaml -f ch09/api.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 5                                                           # Probe가 없어 Ready가 너무 빠르다
kubectl -n short exec -i client -- sh -s 400 < ch09/hit.sh > noprobe.log &
sleep 5; kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.1
kubectl -n short rollout status deploy/api > /dev/null; wait
sort noprobe.log | uniq -c                                        # ERR 몇 건
```

### 2단계: Probe를 더하고 1.1.2로 [cp-1]

```bash
kubectl -n short patch deploy api --patch-file ch09/probes.yaml
kubectl -n short rollout status deploy/api > /dev/null
kubectl -n short exec -i client -- sh -s 400 < ch09/hit.sh > probes.log &
sleep 5; kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.2
kubectl -n short rollout status deploy/api > /dev/null; wait
sort probes.log | uniq -c
kubectl -n short describe deploy api | grep -E 'Liveness|Readiness|Startup'
kubectl -n short get pods -l app=api -o custom-columns=NAME:.metadata.name,\
STARTED:.status.startTime,READY:'.status.conditions[?(@.type=="Ready")].lastTransitionTime'
```

`probes.yaml`을 적용한 첫 교체에서는 옛 Pod에 Probe가 없으므로, 요청은 Probe를 가진 Pod끼리 바꾸는 둘째 교체(1.1.2)에서 센다. 각 단계에서 400건을 보냈다. 예시의 ERR는 각각 10건, 7건, 0건이다. ERR는 버전 값을 얻지 못했다는 뜻이다. 이 기록만으로 7건의 원인을 옛 Pod의 종료로 단정할 수 없다.

### 3단계: preStop을 더하고 1.1.3으로 [cp-1]

```bash
kubectl -n short patch deploy api --patch-file ch09/prestop.yaml
kubectl -n short rollout status deploy/api > /dev/null
kubectl -n short exec -i client -- sh -s 400 < ch09/hit.sh > prestop.log &
sleep 5; kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.3
kubectl -n short rollout status deploy/api > /dev/null; wait
sort prestop.log | uniq -c
for f in noprobe probes prestop; do echo "$f ERR=$(grep -c ERR $f.log)"; done
```

preStop도 그 설정을 가진 Pod가 종료될 때만 동작한다. `prestop.yaml`을 적용하는 교체의 옛 Pod에는 preStop이 없으므로, 그 교체에서는 `ERR`가 남을 수 있다.

### 4단계: 오타가 든 설정 v3 [cp-1]

```bash
kubectl -n short apply -f ch09/api-config-v3-bad.yaml
kubectl -n short patch deploy api --patch-file ch09/use-config-v3.yaml
kubectl -n short rollout status deploy/api --timeout=300s         # exceeded its progress deadline
kubectl -n short get pods -l app=api                              # 옛 Pod 4개 1/1, 새 Pod 1개 0/1
kubectl -n short get deploy api \
    -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}'; echo
kubectl -n short exec -i client -- sh -s 20 < ch09/hit.sh | sort | uniq -c   # 20 1.1.3
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api > /dev/null
kubectl -n short get pods -l app=api
```

### 5단계: db를 멈추면 [cp-1]

```bash
kubectl -n short scale deploy/db --replicas=0
sleep 20; kubectl -n short get pods -l app=api                    # READY 0/1, RESTARTS 0
kubectl -n short get endpointslice -l kubernetes.io/service-name=api \
    -o jsonpath-file=ch09/endpoints.jsonpath                      # 모두 "ready":false
kubectl -n short exec -i client -- sh -s 5 < ch09/hit.sh | sort | uniq -c    # 5 ERR
kubectl -n short scale deploy/db --replicas=1
kubectl -n short rollout status deploy/db > /dev/null
sleep 15; kubectl -n short get pods -l app=api                    # 다시 1/1, RESTARTS 0
kubectl -n short exec -i client -- sh -s 20 < ch09/hit.sh | sort | uniq -c
```

### 6단계: liveness를 /readyz에 걸면 (잘못된 예) [cp-1]

```bash
kubectl -n short patch deploy api --patch-file ch09/liveness-readyz.yaml
kubectl -n short rollout status deploy/api > /dev/null
kubectl -n short scale deploy/db --replicas=0
sleep 90; kubectl -n short get pods -l app=api                    # CrashLoopBackOff
kubectl -n short get events --field-selector reason=Killing \
    -o custom-columns=MESSAGE:.message | grep liveness | uniq -c
kubectl -n short scale deploy/db --replicas=1
kubectl -n short rollout status deploy/db > /dev/null
sleep 10; kubectl -n short get pods -l app=api                    # db가 돌아와도 아직 0/1
kubectl -n short rollout undo deploy/api                          # liveness를 /healthz로
kubectl -n short rollout status deploy/api > /dev/null
kubectl -n short get pods -l app=api
kubectl -n short exec -i client -- sh -s 20 < ch09/hit.sh | sort | uniq -c
```

api의 postgres 저장소는 시작할 때 db에 접속하지 못하면 Process가 끝난다. 그래서 liveness 때문에 재시작한 Container는 db가 없는 동안 바로 종료되고, CrashLoopBackOff의 대기 시간이 쌓인다.

### 7단계: 응답하지 않는 Process의 기록 읽기 [cp-1]

강의 36쪽의 기록을 읽는다. 호스트의 PID를 골라 신호를 보내지 않는다. 이 사례에서는 SIGSTOP으로 멈춘 api가 `/healthz`의 1초 제한을 세 번 연속 넘겼다. 60초 후 Pod 이름은 같고 RESTARTS는 1이었다. 현재 실습에서는 설정만 확인하므로 같은 이벤트가 없어도 된다.

```bash
kubectl config current-context
kubectl -n short get pods -l app=api -o wide
kubectl -n short get deploy api -o yaml
```

### 8단계: 종료 코드와 restartPolicy [cp-1, worker-1]

```bash
kubectl -n short apply -f ch09/restart-policy.yaml
sleep 40; kubectl -n short get pods -l demo=restart
sleep 360; kubectl -n short get pods -l demo=restart
sudo journalctl -u kubelet --since '-10 min' | grep -o \
    'back-off [0-9ms]* restarting failed container=c pod=exit3-always' | uniq -c   # worker-1
kubectl -n short delete -f ch09/restart-policy.yaml --wait=false
```

RESTARTS가 바뀌는 시각은 kubelet이 Pod를 다시 확인하는 주기에 따라 대기 시간보다 늦을 수 있다. 대기 시간 자체는 kubelet Log의 `back-off 10s`, `20s`, `40s`, `1m20s`, `2m40s`, `5m0s`로 본다.

### 9단계: Pod가 종료되는 순서 [cp-1]

```bash
# short의 api 4개가 모두 Ready인지 확인하고 이번 실습 대상만 선택한다.
POD=$(kubectl -n short get pods -l app=api -o name | head -1)
kubectl -n short logs -f $POD --timestamps > term.log &
date -u +%T.%N | cut -c1-12; kubectl -n short delete $POD --wait=false
sleep 2; kubectl -n short get endpointslice -l kubernetes.io/service-name=api \
    -o jsonpath-file=ch09/endpoints.jsonpath
wait; tail -4 term.log | cut -c12-23,31-                          # SIGTERM은 preStop 5초 뒤
```

2초 대기 뒤 조회한 예에서 삭제 중인 Pod는 EndpointSlice에 `ready:false`, `serving:true`, `terminating:true`로 남는다. `Shutting down`은 종료 시작 로그다. 신호 수신 시각과 정확히 같다고 볼 수 없다.

### 10단계: PDB를 두고 worker-2 비우기 [cp-1]

```bash
kubectl get nodes
kubectl get pods -A --field-selector spec.nodeName=worker-2
kubectl describe node worker-1
```

drain은 short 밖에도 영향을 준다. 실습 전용 환경에서 worker-2에 다른 작업이나 기존 배치 제한이 없고 worker-1에 충분한 여유가 있을 때만 진행한다. 실패하면 원인을 확인하고 이번에 차단한 노드만 복구한다.

```bash
kubectl -n short apply -f ch09/pdb.yaml
kubectl -n short get pdb api                                      # ALLOWED DISRUPTIONS 1
kubectl -n short get pods -l app=api \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl -n short exec -i client -- sh -s 600 < ch09/hit.sh > drain.log &
sleep 3; kubectl drain worker-2 --ignore-daemonsets 2>&1 \
    | grep -E 'evicting pod short|violate|drained'
wait; sort drain.log | uniq -c                                    # ERR 0
kubectl -n short get pods -l app=api \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl uncordon worker-2
kubectl get nodes
```

drain은 Pod마다 Eviction API로 축출을 요청한다. PDB를 넘는 요청은 `Cannot evict pod as it would violate the pod's disruption budget`으로 거부되고, drain이 5초 뒤 다시 요청한다. uncordon한 뒤에도 이미 옮겨 간 Pod는 worker-2로 돌아가지 않는다.

### 정리 [cp-1, worker-1, docker-1]

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl get pv db-pv -o wide
```

목록에는 일부 리소스만 보인다. short를 지우면 내부 리소스가 모두 삭제된다. short 전체와 db-pv가 이번 실습 전용인지 확인하고 필요한 데이터를 백업한다.

```bash
kubectl delete namespace short
kubectl get pv db-pv
```

회수 정책이 Retain이고 상태가 Released인 실습용 db-pv만 정리한다. 데이터와 상위 폴더는 그대로 보존한다.

```bash
kubectl delete pv db-pv
sudo du -sh /srv/short/db                                         # worker-1
curl -s 10.0.1.10:5000/v2/short/api/tags/list                     # docker-1
```

## 자주 만나는 오류

| 증상 (일부) | 원인 | 해결 |
|---|---|---|
| preStop을 더했는데 그 교체에서 `ERR` | 그 교체에서 내려간 옛 Pod에는 preStop이 없다 | 설정을 가진 Pod끼리 바꾸는 다음 교체부터 효과가 있다 |
| `Startup probe failed: ... connection refused` Event | 앱이 포트를 열기 전의 실패도 Event로 남는다 | 한도(periodSeconds × failureThreshold) 안에 성공하면 정상이다 |
| db가 돌아왔는데 api가 `0/1`, `CrashLoopBackOff` | liveness가 db까지 확인하는 `/readyz`를 본다 | liveness는 `/healthz`처럼 Process 자신만 보게 한다 |
| RESTARTS가 바뀌는 간격이 대기 시간과 다르다 | kubelet이 Pod를 다시 확인하는 주기 때문에 시작이 늦어진다 | 대기 시간은 kubelet Log의 `back-off` 값으로 본다 |
| `Cannot evict pod as it would violate the pod's disruption budget` | PDB가 허락한 수를 넘는 축출 | 대체 Pod가 Ready가 되면 drain이 다시 요청한다. ALLOWED DISRUPTIONS가 계속 0이면 replicas를 늘린다 |

## 출처

- The Kubernetes Authors. Configure Liveness, Readiness and Startup Probes; Pod Lifecycle; Container Lifecycle Hooks; Disruptions; Specifying a Disruption Budget for your Application; Safely Drain a Node. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- The PostgreSQL Global Development Group. pg_isready. https://www.postgresql.org/docs/current/app-pg-isready.html
- Uvicorn. Deployment. https://www.uvicorn.org/deployment/
