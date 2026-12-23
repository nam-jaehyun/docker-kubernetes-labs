# 7강 구성·비밀과 Storage 기초

7강 "따라 해 보기"의 실행 순서다. api의 설정은 ConfigMap, db 비밀번호와 접속 주소는 Secret, db 데이터는 worker-1의 local PersistentVolume에 두고, web(nginx)을 ConfigMap의 설정 파일로 api에 잇는다. api는 memory가 아니라 postgres 저장소를 쓰므로 api 여러 개가 같은 링크를 본다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0) |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0` |
| 저장소 | worker-1의 디렉터리 `/srv/short/db` (local PV, 2Gi) |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `client-pod.yaml` | 준비 | 요청을 보내 볼 busybox Pod |
| `api-config.yaml` | 1 | ConfigMap `api-config` (SHORT_STORE=postgres, SHORT_BASE_URL) |
| `web/default.conf`, `web/html/index.html` | 1 | ch03의 nginx 설정과 첫 화면 (그대로 복사). ConfigMap `web-nginx`, `web-html`로 만든다 |
| `db-pv.yaml` | 3 | PersistentVolume `db-pv` (local, worker-1, Retain, storageClassName local-manual) |
| `db-pvc.yaml` | 3 | PersistentVolumeClaim `db-data` (1Gi) |
| `db.yaml` | 4 | db Deployment(replicas 1, Recreate, postgres:18.6)와 Service `db` |
| `api.yaml` | 5 | api Deployment(replicas 3, envFrom api-config, SHORT_DB_URL은 Secret)와 Service `api`(포트 8000) |
| `web.yaml` | 6 | web Deployment(nginx, ConfigMap Mount)와 NodePort Service `web`(30080) |
| `api-badref.yaml`, `db-pvc-bad.yaml` | 8 | 오류 확인용: Secret에 없는 Key, 맞는 PV·StorageClass가 없는 PVC |

Secret은 파일로 두지 않는다. 비밀번호를 Cluster에서 만들어 명령으로 넣는다(2단계). 저장소의 `.gitignore`는 `secret*.yaml`을 막아 둔다.

## 실행 순서

### 준비 [cp-1, docker-1]

격리된 실습 환경에서 진행한다. 현재 Cluster를 확인한다. 기존 short Namespace나 db-pv, worker-1의 기존 데이터 경로가 있으면 중단하고 사용처를 확인한다.

```bash
kubectl config current-context
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list                     # docker-1
cp -r docker-kubernetes-labs/ch07-config-storage ~/ch07
kubectl create namespace short
kubectl apply -f ch07/client-pod.yaml
```

### 1단계: ConfigMap [cp-1]

```bash
kubectl apply -f ch07/api-config.yaml
kubectl -n short get configmap api-config -o yaml | sed -n '/^data:/,/^kind/p'
kubectl -n short create configmap web-nginx --from-file=ch07/web/default.conf
kubectl -n short create configmap web-html --from-file=ch07/web/html/index.html
kubectl -n short get configmaps
```

### 2단계: Secret [cp-1]

```bash
P=$(openssl rand -hex 12)
kubectl -n short create secret generic db-secret \
    --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short
kubectl -n short get secret db-secret
kubectl -n short get secret db-secret -o jsonpath='{.data.SHORT_DB_URL}' | wc -c
kubectl -n short get secret db-secret -o jsonpath='{.data.SHORT_DB_URL}' \
    | base64 -d | wc -c
unset P
```

위 예시에서 인코딩된 값은 76바이트, 디코딩한 값은 57바이트다. 값은 출력하지 않는다. base64는 암호화가 아니다. Secret을 읽을 수 있는 사람은 비밀번호도 읽는다.

### 3단계: PV와 PVC [worker-1, cp-1]

```bash
sudo mkdir -p /srv/short/db; sudo ls -ld /srv/short/db           # worker-1
kubectl apply -f ch07/db-pv.yaml
kubectl get pv                                                    # Available
kubectl apply -f ch07/db-pvc.yaml
kubectl -n short get pvc                                          # Bound, db-pv, 2Gi
kubectl get pv db-pv -o jsonpath='{.status.phase} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}'
```

local PV의 디렉터리는 PV를 만들기 전에 그 Node에 있어야 한다. Node 이름이 다르면 `db-pv.yaml`의 `values`를 바꾼다.

### 4단계: db [cp-1, worker-1]

```bash
kubectl apply -f ch07/db.yaml
kubectl -n short rollout status deploy/db --timeout=180s > /dev/null
until kubectl -n short exec deploy/db -- pg_isready -q -U short -d short; do sleep 2; done
kubectl -n short get pods -l app=db -o custom-columns=NAME:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName
sudo ls /srv/short/db /srv/short/db/18/docker | head -8          # worker-1
```

postgres가 처음 데이터 디렉터리를 만드는 동안 `pg_isready`가 몇 번 실패할 수 있다(`exit code 2`).

### 5단계: api [cp-1]

```bash
kubectl apply -f ch07/api.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
until kubectl -n short exec client -- wget -qO- -T 2 api:8000/readyz \
    > /dev/null 2>&1; do sleep 2; done
kubectl -n short exec deploy/api -- env | grep '^SHORT_' | sed 's/^SHORT_DB_URL=.*/SHORT_DB_URL=****/' | sort
kubectl -n short exec client -- wget -qO- api:8000/readyz; echo

kubectl -n short exec client -- wget -qO- --header=Content-Type:application/json \
    --post-data='{"url":"https://www.example.com/docs/start","code":"a1b2c3"}' api:8000/links; echo
kubectl -n short exec client -- sh -c 'for i in 1 2 3 4 5 6; do wget -q -O /dev/null api:8000/links/a1b2c3 2> /dev/null && echo OK || echo FAIL; done' | sort | uniq -c
kubectl -n short exec deploy/db -- psql -U short -d short -c 'SELECT code, url, clicks FROM links'
```

OK와 FAIL은 요청의 성공과 실패를 나타낸다. 이 결과만으로 HTTP 상태 코드나 응답한 Pod는 알 수 없다. api에는 준비 상태 설정이 없어 시작 직후에는 `Connection refused`가 날 수 있다. db가 준비되기 전에 api를 띄우면 api가 db에 접속하지 못하고 다시 시작된다.

### 6단계: 데이터 유지와 web [cp-1, docker-1]

```bash
kubectl config current-context
kubectl -n short get pods -l app=db -o wide
```

데이터를 백업하고 실습용 db Pod가 하나인지 확인한다. 수동 삭제 시에는 Recreate의 종료 순서를 보장할 수 없다. 아래 예시 이름을 실제 이름으로 바꾼다.

```bash
kubectl -n short delete pod db-dbfc479b9-zmvbk
kubectl -n short rollout status deploy/db --timeout=180s > /dev/null
until kubectl -n short exec deploy/db -- pg_isready -q -U short -d short; do sleep 2; done
kubectl -n short get pods -l app=db -o custom-columns=NAME:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName
kubectl -n short exec client -- wget -qO- api:8000/links/a1b2c3; echo     # 링크가 남아 있다

kubectl apply -f ch07/web.yaml
kubectl -n short rollout status deploy/web --timeout=180s > /dev/null
kubectl -n short exec deploy/web -- ls /etc/nginx/conf.d /usr/share/nginx/html
curl -s 10.0.1.31:30080/ | grep -o "<title>.*</title>"                    # docker-1
curl -s -X POST 10.0.1.31:30080/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/faq", "code": "b2c3d4"}'; echo
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' 10.0.1.32:30080/b2c3d4
```

### 7단계: ConfigMap을 고치면 [cp-1, docker-1]

```bash
kubectl -n short patch configmap api-config --type merge \
    -p '{"data":{"SHORT_BASE_URL":"https://s.example.com"}}'
kubectl -n short exec deploy/api -- printenv SHORT_BASE_URL              # 옛 값
kubectl -n short rollout restart deploy/api
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
kubectl -n short exec deploy/api -- printenv SHORT_BASE_URL              # 새 값
curl -s -X POST 10.0.1.31:30080/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/api"}' | grep -o '"short_url":"[^"]*"'   # docker-1
```

### 8단계: 문제 해결 [cp-1]

```bash
kubectl apply -f ch07/api-badref.yaml
sleep 10; kubectl -n short get pod api-badref                     # CreateContainerConfigError
kubectl -n short get events --field-selector involvedObject.name=api-badref \
    -o custom-columns=REASON:.reason,MESSAGE:.message | grep Failed
kubectl apply -f ch07/db-pvc-bad.yaml
sleep 5; kubectl -n short get pvc db-data-bad                     # Pending
kubectl -n short describe pvc db-data-bad | sed -n '/^Events:/,$p'
```

### 9단계: 정리 [cp-1, worker-1]

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl get pv db-pv -o wide
```

short를 삭제하면 그 안의 모든 리소스가 삭제된다. 위 목록에는 일부만 표시된다. 현재 Cluster에서 short 전체가 이번 실습 전용이고 db-pv가 short/db-data에 연결됐는지 확인한다. 필요한 데이터를 백업한 뒤에만 진행한다.

```bash
kubectl delete namespace short
kubectl get pv db-pv
```

db-pv가 이번 실습의 PV이고 상태가 Released, 회수 정책이 Retain인지 확인한 뒤 PV 객체를 정리할 때만 다음 단계를 진행한다.

```bash
kubectl delete pv db-pv
sudo du -sh /srv/short/db                                         # worker-1
```

PV는 Retain이므로 PVC를 지워도 데이터가 남는다. 재사용할 데이터는 그대로 보존한다. 백업을 확인하고 폐기하기로 한 경우에만 worker-1의 실습 전용 하위 경로 `/srv/short/db`를 정리한다. 상위 디렉터리는 삭제하지 않는다.

## 자주 만나는 오류

| 증상 (일부) | 원인 | 해결 |
|---|---|---|
| `CreateContainerConfigError`, `couldn't find key DB_URL in Secret` | Secret·ConfigMap에 없는 Key를 참조 | Key 이름 확인 (`kubectl -n short describe secret db-secret`) |
| PVC `Pending`, `storageclass ... not found` | storageClassName이 맞는 PV도 StorageClass도 없음 | PV와 PVC의 storageClassName을 맞춘다 |
| `/readyz`가 `Connection refused` | api가 아직 포트를 열기 전일 수 있음 | api 상태와 수신 포트를 확인한다. 연결된 뒤 준비 실패 응답이 오면 db 연결도 확인한다 |
| 바꾼 설정이 반영되지 않음 | 환경 변수는 Container 시작 때 한 번 읽힌다 | `kubectl rollout restart` |
| PV `Released` | Retain 정책, PVC를 지운 뒤 | 데이터 보존 여부를 먼저 결정한다 |

## 출처

- Kubernetes 공식 문서(kubernetes.io, CC BY 4.0): ConfigMaps, Configure a Pod to Use a ConfigMap, Secrets, Good practices for Kubernetes Secrets, Encrypting Confidential Data at Rest, Volumes, Ephemeral Volumes, Persistent Volumes, Storage Classes, Dynamic Volume Provisioning
- Docker Hub: postgres, nginx (Docker Official Images)
- Wiggins, A. (2011). The Twelve-Factor App: III. Config. https://12factor.net/config
