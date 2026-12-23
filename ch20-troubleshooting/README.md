# 20강 Troubleshooting

20강 "따라 해 보기"의 실행 순서다. Namespace `short`(Pod Security restricted)에 db, api 1.2.0, web, 시험용 client를 정상 버전으로 띄운 뒤, 고장을 하나씩 일부러 만들고 관문마다 남는 기록으로 원인을 찾는다. 고장은 cpu 요청 3(Pending), 없는 Tag(ImagePullBackOff), ConfigMap에 없는 Key(CreateContainerConfigError), db 주소 오타(CrashLoopBackOff), liveness 경로 오타, Service Selector 오타, DNS 차단, web → api 정책 누락이다. `kubectl debug`로 Ephemeral Container, Pod 복사본, Node Debugging Pod를 써 본다. 이 강의는 add-on을 새로 설치하지 않는다.

실습 시작 전 전용 환경에서 자원 목록과 hosts 파일을 백업한다. 같은 이름의 기존 자원이나 ch20 작업 폴더가 있으면 중단한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0). Worker는 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS), 각 Node의 hosts.toml(https, 실습 CA). Image `short/api:1.2.0`은 [ch19-observability](../ch19-observability/)의 준비 단계에서 올린다 |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/) 2단계: Gateway API v1.6.3 표준 CRD, `kubectl apply -f ch13-ingress-gateway/traefik.yaml`(Traefik v3.7.17, NodePort 30081) |
| 도구 | cp-1의 jq(Ubuntu 기본), Node의 crictl(ch04 README) |
| 앱 | [`ch19-observability/app/`](../ch19-observability/app/) 1.2.0. db와 web은 ch17의 보안 버전, NetworkPolicy는 [ch18-networkpolicy](../ch18-networkpolicy/)의 파일 |
| Image | `10.0.1.10:5000/short/api:1.2.0`, `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `api-config-v1.yaml`, `gateway.yaml`, `route.yaml` | 준비 | StorageClass, api ConfigMap, Gateway(http listener)와 HTTPRoute |
| `api.yaml` | 준비 | 정상 버전 api 1.2.0(ch17 보안 버전, SA api, UID 10001, Probe, requests cpu 250m·memory 192Mi) |
| `client.yaml` | 준비 | busybox 1.37.0 시험용 Pod(UID 65534, restricted 통과) |
| `triage.sh` | 1~4 | Pod 하나의 phase, conditions, Container 상태, 대기 메시지, 마지막 Event를 한 화면에 |
| `cache-key.yaml` | 3 | 고장 버전 Patch: ConfigMap에 없는 Key `SHORT_CACHE_URL`을 읽는 env |
| `db-host.yaml` | 4, 5 | 고장 버전 Patch: `SHORT_DB_URL`을 Host `db-x`인 값으로(secretKeyRef 제거) |
| `liveness-path.yaml` | 4 | 고장 버전 Patch: liveness 경로를 앱에 없는 `/livez`로 |
| `node-check.sh` | 5 | 교재 예시의 배경 자료. 실습에서는 제공된 기록만 읽는다 |
| `eps.jsonpath` | 5, 6 | EndpointSlice의 주소마다 Pod 이름과 ready |

## 실행 순서

### 준비: Namespace short와 db [cp-1]

```bash
cd "$HOME" || exit 1
kubectl config current-context
kubectl get nodes
kubectl get ns
kubectl get pv,storageclass
kubectl -n traefik get gateway
```

cp-1의 새 Bash와 Python 3을 사용한다. 기존 자원과 충돌하거나 준비 중 오류가 발생하면 중단한다. 비밀번호 생성 함수의 파이프라인을 분리하거나 출력을 따로 저장하지 않는다.

```bash
L=docker-kubernetes-labs; S=$L/ch17-workload-supply-chain
N=$L/ch18-networkpolicy
cp -r $L/ch20-troubleshooting ~/ch20
kubectl apply -f ch20/storageclass.yaml && kubectl create namespace short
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
kubectl apply -f $S/db.yaml
kubectl -n short rollout status sts/db --timeout 180s > /dev/null
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, 입구(Gateway API CRD, Traefik)는 [ch13](../ch13-ingress-gateway/) 2단계대로 먼저 만든다. api Image `10.0.1.10:5000/short/api:1.2.0`은 [ch19](../ch19-observability/)의 준비 단계에서 Registry에 올린 것을 쓴다(로컬과 Registry 양쪽에 해당 태그가 없을 때만 docker-1에서 `docker build -t 10.0.1.10:5000/short/api:1.2.0 ch19-observability/app` 뒤 push). db와 web은 ch17의 보안 버전, 정책은 [ch18](../ch18-networkpolicy/)의 파일을 그대로 쓴다. Namespace에 restricted 수준을 걸어 뒤의 `kubectl debug`도 같은 조건에서 시험한다.

### 준비: api, web, client와 입구 [cp-1]

```bash
kubectl -n short create configmap web-nginx --from-file=$S/web/default.conf
kubectl -n short create configmap web-html \
    --from-file=$L/ch13-ingress-gateway/web/html/index.html
kubectl apply -f ch20/api-config-v1.yaml -f ch20/api.yaml -f $S/web.yaml \
    -f ch20/client.yaml
kubectl apply -f ch20/gateway.yaml -f ch20/route.yaml
for d in api web; do kubectl -n short rollout status deploy/$d \
    --timeout 180s > /dev/null; done; sleep 5
kubectl -n short wait --for=condition=Ready pod/client --timeout 60s > /dev/null
getent hosts short.example.com
```

배포가 완료되고 주소가 실습 노드로 해석되는지 확인한다. 매핑이 없으면 전용 실습 VM에서 기존 /etc/hosts와 worker-1 주소를 확인하고 누락된 매핑만 추가한다. 예시는 10.0.1.31 short.example.com이다. 충돌하면 중단한다. 다시 조회해 주소를 확인한 뒤 링크를 생성한다.

```bash
F='%{http_code} %{time_total}\n'; H=http://short.example.com:30081
curl -s -o /dev/null -w "$F" -X POST -H 'Content-Type: application/json' \
    -d '{"code":"a1b2c3","url":"https://www.example.com/docs/start"}' $H/links
curl -s -o /dev/null -w "$F" $H/a1b2c3
```

`client.yaml`은 busybox를 UID 65534로 실행하고 권한 상승 차단, 모든 capability 제거, 기본 seccomp 프로필 등 restricted 요건을 적용한 시험용 Pod다. 처음 뜬 api Pod가 db를 기다리며 한두 번 다시 시작할 수 있다(1단계에서 그 기록을 읽는다). 링크는 6단계에서 정책을 걸기 전에 만들어 둔다.

### 1단계: 정상인 Pod의 상태 Field [cp-1]

```bash
kubectl -n short get pods -l 'app in (api,db)'
B="kubectl -n short get pods -l app=api --no-headers"
A=$($B | awk 'NR==1{print $1}')
bash ch20/triage.sh $A
```

`triage.sh POD [NS]`는 `kubectl get pod -o json`과 `kubectl events --for pod/POD -o json`을 jq로 줄여 phase, conditions, Container의 state·lastState·restartCount, 대기 메시지, 마지막 Event 3줄(각 줄은 앞 90자까지)을 찍는다. `$B`는 뒤 단계에서도 api Pod 목록을 볼 때 쓴다.

### 1단계 확인: Event Object와 보존 기간 [cp-1]

```bash
kubectl -n short get events --field-selector \
    involvedObject.name=$A,reason=Scheduled -o json \
    | jq -c '.items[0] | {reason, count, source, reportingComponent}'
kubectl -n short get events --field-selector involvedObject.name=$A \
    -o custom-columns=REASON:.reason,COUNT:.count,FROM:.source.component
sudo grep -c event-ttl /etc/kubernetes/manifests/kube-apiserver.yaml
```

kube-apiserver의 `--event-ttl`을 별도로 지정하지 않으면 기본 보존 기간은 1시간이다. 오래전 장애의 Event는 남아 있지 않을 수 있다.

### 2단계: Node를 받지 못한 Pod [cp-1]

이후 각 단계는 직전 버전이 정상이고 다른 변경이 없을 때만 진행한다. 대기 시간은 예시다. X를 사용할 때는 READY가 0/1인 Pod가 하나이며 방금 변경한 버전인지 확인한다. 후보가 없거나 여러 개면 중단한다. 되돌린 뒤에는 복원 완료와 정상 응답을 확인하고 다음으로 넘어간다.

```bash
kubectl -n short set resources deploy/api -c api --requests=cpu=3
sleep 10
kubectl -n short get pods -l app=api
X=$($B | awk '$2=="0/1"{print $1}')
bash ch20/triage.sh $X
kubectl -n short get pod $X -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}'; echo
```

Deployment의 `maxUnavailable: 0` 때문에 새 Pod가 Ready가 되기 전에는 옛 Pod를 줄이지 않는다.

### 2단계 확인: Node의 자리와 옛 Pod [cp-1]

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,\
CPU:.status.allocatable.cpu,TAINT:.spec.taints[0].effect
curl -s -o /dev/null -w "$F" $H/a1b2c3
kubectl -n short rollout status deploy/api --timeout 90s 2>&1 | tail -1
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null; sleep 15
```

배포에 진전이 없는 상태로 `progressDeadlineSeconds: 60`을 넘기면 `rollout status`가 `exceeded its progress deadline`으로 끝난다. `rollout undo`의 경고는 last-applied annotation을 고치지 않는다는 안내이며, 이 실습에서는 다음 apply가 없어 문제가 없다.

### 3단계: Registry에 없는 Tag [cp-1, worker-1]

태그 1.9.9가 실습용 Registry와 노드 캐시에 없음을 확인한다. 해당 태그가 이미 있으면 진행하지 않는다. Pod 배정 후 실제 노드 이름을 확인한다. worker-1은 예시다.

```bash
kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.9.9
sleep 20
X=$($B | awk '$2=="0/1"{print $1}')
bash ch20/triage.sh $X
sudo crictl pull 10.0.1.10:5000/short/api:1.9.9 2>&1 \
    | grep -o 'resolve image: .*' | tail -1    # worker-1
sudo crictl pull 10.0.1.10:5000/short/api:1.2.0 > /dev/null && echo pulled    # worker-1
```

노드마다 네트워크나 인증 설정이 다를 수 있으므로 해당 Pod가 배정된 노드에서 두 태그를 비교한다. Registry 이름이나 주소가 틀리면 `no such host`, `i/o timeout`처럼 다른 문구가 나온다.

### 3단계 확인: ConfigMap에 없는 Key [cp-1]

```bash
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null; sleep 15
kubectl -n short patch deploy/api --patch-file ch20/cache-key.yaml
sleep 10
X=$($B | awk '$2=="0/1"{print $1}')
bash ch20/triage.sh $X
kubectl -n short logs $X
```

**되돌리기는 `rollout undo`로 한다.** `kubectl patch`로 더한 env는 last-applied annotation에 없으므로 `kubectl apply -f ch20/api.yaml`을 다시 해도 지워지지 않는다.

### 4단계: 시작하자마자 종료되는 api [cp-1]

db-x가 실제 서버로 해석되지 않는 전용 환경에서만 진행한다. 예시 주소에는 비밀번호를 넣지 않는다.

```bash
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null; sleep 15
kubectl -n short patch deploy/api --patch-file ch20/db-host.yaml
sleep 45
X=$($B | awk '$2=="0/1"{print $1}')
bash ch20/triage.sh $X
```

`db-host.yaml`은 `valueFrom: null`로 원래의 secretKeyRef를 지우고 값을 넣는다. 교재의 5단계 기록에서 재시작 대기는 10초에서 20초로 늘었다.

### 4단계 확인: 직전 실행의 Log와 종료 기록 [cp-1]

```bash
kubectl -n short logs $X --previous | tail -2
kubectl -n short get pod $X \
    -o jsonpath='{.status.containerStatuses[0].lastState.terminated}' \
    | jq -c '{exitCode, reason, startedAt, finishedAt}'
grep -q '@db-x:5432/' ch20/db-host.yaml && echo db-x
kubectl -n short rollout undo deploy/api
```

이 예에서는 직전 로그의 이름 조회 오류와 실습 파일의 db-x가 일치한다. 환경 변수 전체는 출력하지 않는다. 복원은 한 번만 실행하고 아래에서 완료 여부를 확인한다.

### 4단계 확인: liveness가 내린 재시작 [cp-1]

```bash
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null; sleep 15
kubectl -n short patch deploy/api --patch-file ch20/liveness-path.yaml
sleep 60
$B
# 새 버전에서 재시작한 Pod의 이름을 확인한 뒤 아래 한 줄만 따로 실행한다.
read -r -p 'Pod: ' X
```

선택한 Pod가 이번 /livez 변경 대상인지 확인한다. 종료 코드만으로 원인을 단정하지 않고 Killing 메시지를 대조한다.

```bash
bash ch20/triage.sh $X
kubectl -n short logs $X --previous | tail -4 | jq -c '{msg, path, status}'
```

api 1.2.0은 `/healthz`, `/readyz`, `/metrics` 요청만 Log에서 빼므로 `/livez` Probe 요청은 404 JSON 줄로 남는다.

### 5단계: exec의 한계와 기본 Profile [cp-1]

```bash
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null; sleep 20
A=$($B | awk 'NR==1{print $1}')
kubectl -n short exec $A -- ps 2>&1 | grep -o 'exec: .*'
kubectl -n short debug $A --image=busybox:1.37.0 --target=api -c dbg \
    -- sh -c 'id; ps; wget -qO- localhost:8000/healthz'
```

kubectl 1.37의 `kubectl debug` 기본 Profile(`general`)은 Ephemeral Container에 SYS_PTRACE를 더한다. Namespace short는 restricted라 거절된다.

### 5단계 확인: restricted Profile의 Ephemeral Container [cp-1]

```bash
kubectl -n short debug $A --image=busybox:1.37.0 --target=api -c dbg \
    --profile=restricted -- sh -c 'id; ps; wget -qO- localhost:8000/healthz'
sleep 8
kubectl -n short logs $A -c dbg; echo
kubectl -n short get pod $A \
    -o jsonpath='{.spec.ephemeralContainers[*].name}{"\n"}'
```

`--profile=restricted`는 allowPrivilegeEscalation false, capability drop ALL, seccomp RuntimeDefault, runAsNonRoot를 넣는다. 사용자는 Pod 수준 `runAsUser: 10001`을 물려받는다. Ephemeral Container는 Pod를 지울 때까지 spec에서 빠지지 않는다.

### 5단계 확인: 재시작되는 Pod의 복사본 [cp-1]

short에 기존 api-debug가 있으면 중단한다. 실습 전용 Pod만 복사하고 대상에 민감한 데이터나 공유 볼륨이 없는지 확인한다.

```bash
kubectl -n short patch deploy/api --patch-file ch20/db-host.yaml
sleep 20
X=$($B | awk '$2=="0/1"{print $1}')
kubectl -n short debug $X --copy-to=api-debug --container=api \
    --profile=restricted -- sleep 1h
kubectl -n short wait --for=condition=Ready pod/api-debug --timeout 60s > /dev/null
kubectl -n short get pod api-debug --show-labels
kubectl -n short exec api-debug -- sh -c 'getent hosts db db-x; echo rc=$?'
kubectl -n short get endpointslices -l kubernetes.io/service-name=api \
    -o jsonpath-file=ch20/eps.jsonpath
```

`--copy-to`는 Label을 복사하지 않으므로(`--keep-labels`의 기본값 false) Service와 ReplicaSet이 복사본을 세지 않는다. 복사본에도 restricted가 적용되어 `--profile=restricted`가 필요하다.

### 5단계 확인: Node Debugging Pod 기록 해석 [cp-1]

```bash
kubectl -n short get pod "$X" -o jsonpath='{.spec.nodeName}'; echo
```

교재의 worker-2 예시를 읽는다. 컨테이너 상태는 Exited, attempt는 2이며 kubelet에 기록된 재시작 대기는 10초에서 20초로 증가했다. 이 단계는 제공된 기록으로 진행한다.

실습 전에는 없던 api-debug가 이번에 생성한 복사본인지 확인한다. 이름이나 소유자가 불분명하면 중단한다. 다른 변경이 없고 직전 버전이 정상일 때만 복원한다.

```bash
kubectl -n short delete pod api-debug
kubectl -n short rollout undo deploy/api
kubectl -n short rollout status deploy/api --timeout 120s
```

### 6단계: Service 뒤에 Pod가 없을 때 [cp-1]

전용 실습 환경에서만 진행한다. short에 다른 작업이 없는지 확인하고 기존 서비스 설정과 정책 목록을 보관한다. 기존 정책과 충돌하면 중단한다. 아래 대기 시간은 예시다. 단계마다 변경 결과와 응답을 확인한다. 도중에 중단하면 이번에 추가한 정책만 정리하고 변경한 설정을 실습 전 상태로 복원한다.

```bash
kubectl -n short patch service api -p '{"spec":{"selector":{"app":"apl"}}}'
sleep 3
kubectl -n short get endpointslices -l kubernetes.io/service-name=api
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz 2>&1 | head -1
kubectl apply -f ch20/api.yaml > /dev/null && sleep 3
kubectl -n short get endpointslices -l kubernetes.io/service-name=api \
    -o jsonpath-file=ch20/eps.jsonpath
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz; echo
```

Selector는 Manifest에 적힌 Field라 `apply`로 돌아온다. 같은 방법으로 `targetPort`를 바꾸면 파일에 없던 기본값이라 `apply`로 돌아오지 않는다(되돌리려면 patch). `eps.jsonpath`는 EndpointSlice의 주소마다 Pod 이름과 ready를 찍는다.

### 6단계 확인: DNS가 막혔을 때 [cp-1]

```bash
kubectl -n short exec client -- head -2 /etc/resolv.conf | cut -d' ' -f1-4
kubectl apply -f $N/default-deny.yaml > /dev/null && sleep 3
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz 2>&1 | head -1
kubectl -n short exec client -- nslookup api.short.svc.cluster.local | head -1
kubectl apply -f $N/allow-dns.yaml > /dev/null && sleep 3
kubectl -n short exec client -- nslookup api.short.svc.cluster.local | sed 1,4d
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz 2>&1 | head -1
```

resolv.conf의 search 줄은 앞의 네 칸만 보인다(Node 환경의 Domain이 뒤에 붙을 수 있다).

### 6단계 확인: 모든 Pod가 Running인데 시간 초과 [cp-1]

```bash
kubectl apply -f $N/from-traefik.yaml -f $N/db-from-api.yaml \
    -f $N/api-to-db.yaml > /dev/null && sleep 3
curl -s -o /dev/null -w "$F" -m 5 $H/a1b2c3
kubectl -n short get pods --no-headers | awk '{print $3}' | sort | uniq -c
bash $N/conn.sh short deploy/web api 8000
kubectl apply -f $N/web-api.yaml > /dev/null && sleep 3
bash $N/conn.sh short deploy/web api 8000
curl -s -o /dev/null -w "$F" -m 5 $H/a1b2c3
```

`conn.sh`는 ch18의 연결 시험 Script다. blocked는 시험 실패를 뜻하며 원인이 정책인지 판단하려면 DNS와 도구 실행 결과도 확인한다. curl의 `-m 5`는 최대 요청 시간을 5초로 제한한다. 이 예에서 000은 HTTP 응답 코드를 받지 못했다는 표시다. web-api 적용 후 새 연결과 302 응답을 확인한다.

### 정리: Namespace와 저장소 [cp-1, docker-1]

실습 전 기록한 목록과 비교한다. 현재 대상과 소유자가 확실한 실습 전용 자원만 개별 정리한다. 공유 중이거나 소유자가 불분명하면 중단한다.

```bash
kubectl config current-context
kubectl get ns short
kubectl -n short get all,pvc,networkpolicy
kubectl -n traefik get gateway short-gw
kubectl get pv,storageclass
kubectl get pvc -A
grep -F short.example.com /etc/hosts
ls -ld ch20
ls -ld /srv/nfs/short    # docker-1
```

1. Namespace를 정리하면 그 안의 PVC도 사라진다. 먼저 PVC와 PV의 연결, 백업과 실제 PV의 회수 정책을 확인한다. short-nfs는 Retain이고 short-nfs-tmp는 기본값 Delete라서 저장 데이터까지 삭제될 수 있다.
2. short 안의 모든 자원이 실습용인지 확인한다. 위 조회는 일부 유형만 보여 준다. short-gw와 두 StorageClass도 다른 사용자가 없는 경우에만 정리한다. Retain으로 남은 볼륨과 NFS 하위 경로는 보존이 필요한지 먼저 확인한다.
3. hosts 변경은 백업과 비교해 이번에 추가한 매핑만 원복한다. 기존 폴더와 공유 데이터, Registry 이미지, NFS 서버, CSI Driver와 Gateway API CRD는 보존한다. 마지막으로 전체 Pod 목록과 실습 전 기록을 대조한다.

## 자주 만나는 오류

| 증상 | 가능한 원인 | 해결 |
|---|---|---|
| `kubectl apply -f ch20/api.yaml` 뒤에도 patch로 더한 env가 남는다 | apply는 last-applied annotation에 있던 Field만 지운다. patch로 더한 Field는 그 밖에 있다 | 변경 이력에서 직전 버전이 정상인지 확인하고 해당 Deployment를 복원한다 |
| Service의 `targetPort`를 patch로 바꾼 뒤 apply해도 돌아오지 않는다 | 파일에 `targetPort`가 없어(기본값) apply가 관리하지 않는 Field다 | patch로 직접 되돌린다 |
| `kubectl debug`가 `violates PodSecurity "restricted:latest"`로 거절된다 | 기본 Profile `general`이 SYS_PTRACE를 더한다(`--copy-to`도 같다) | `--profile=restricted` |
| `exec: "ps": executable file not found in $PATH`(종료 코드 127) | api Image에 진단 도구가 없다 | Ephemeral Container(busybox)로 본다 |
| `kubectl logs`가 `is waiting to start: CreateContainerConfigError`(BadRequest) | Container가 아직 만들어지지 않았다 | `triage.sh`의 대기 메시지와 Event를 본다 |
| 처음 뜬 api Pod의 RESTARTS가 1~2 | db가 처음 초기화를 마치고 다시 시작하는 동안 접속이 거절된다 | lastState와 `logs --previous`로 확인한다(곧 Running) |
| default-deny 뒤 `POST /links`가 30초 뒤 504 | Traefik → api 연결을 허용하기 전이다 | 링크는 정책을 걸기 전에 만들고, 정책은 from-traefik부터 건다 |

## 출처

- The Kubernetes Authors. Debug Pods, Debug Running Pods, Determine the Reason for Pod Failure, Debug Services, Debugging DNS Resolution, Debugging Kubernetes Nodes With Kubectl, Ephemeral Containers, kubectl debug, kubectl events, Event (core/v1). Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- The Kubernetes Authors. Debugging Kubernetes nodes with crictl. Kubernetes Documentation. https://kubernetes.io/docs/tasks/debug/debug-cluster/crictl/ (CC BY 4.0)
- The Linux man-pages project. signal(7). https://man7.org/linux/man-pages/man7/signal.7.html
