# 21강 Service Mesh

21강 "따라 해 보기"의 실행 순서다. Namespace `short`(Pod Security restricted)에 db, api 1.2.0, web(전용 ServiceAccount), 시험용 client를 띄우고, Istio 1.31.3을 Ambient Mode(istiod, istio-cni, ztunnel)로 설치한다. short와 traefik Namespace를 Mesh에 넣기 전후로 Node 사이 패킷을 비교하고, 인증서의 신원, PeerAuthentication STRICT, AuthorizationPolicy(L4), waypoint와 L7 허용 규칙, Service에 붙인 HTTPRoute(90:10, 1초 Timeout), waypoint의 지표를 차례로 확인한다. Sidecar 방식은 이론에서만 다룬다. 복구 가능한 전용 환경만 사용한다. 실습 전에 기존 Istio 설치 여부와 자원 목록, traefik 레이블, 노드 설정, 도구 경로와 hosts 파일을 기록하고 데이터를 백업한다. 기존 설치나 공유 자원과 충돌하면 중단한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0 IPIP). Worker는 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS). Image `short/api:1.2.0`은 [ch19-observability](../ch19-observability/)의 준비 단계에서 올린다 |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/) 2단계: Gateway API v1.6.3 표준 CRD, `kubectl apply -f ch13-ingress-gateway/traefik.yaml`(Traefik v3.7.17, NodePort 30081) |
| 지표 | [ch10-resources-autoscaling](../ch10-resources-autoscaling/) 준비 단계의 metrics-server(`kubectl top`, 설치 확인에서만 쓴다) |
| 도구 | cp-1의 istioctl 1.31.3(설치 단계에서 받는다), jq(Ubuntu 기본), Worker의 tcpdump(Ubuntu 기본), crictl(ch04 README) |
| Image | `10.0.1.10:5000/short/api:1.2.0`, `1.2.1`(5단계에서 Build), `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0`, `docker.io/istio/{pilot,proxyv2,ztunnel,install-cni}:1.31.3-distroless` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `api-config-v1.yaml`, `gateway.yaml`, `route.yaml` | 준비 | StorageClass, api ConfigMap, Gateway(http listener)와 HTTPRoute |
| `api.yaml` | 준비 | api 1.2.0 보안 버전(SA api, UID 10001, Probe) |
| `web.yaml` | 준비 | ch17 보안 버전 web + 전용 ServiceAccount `web` |
| `client.yaml` | 준비 | busybox 1.37.0 시험용 Pod(UID 65534, SA default) |
| `istio-ambient.yaml` | 설치 | IstioOperator: ambient Profile, istiod·ztunnel 요청 값, waypoint seccompProfile |
| `sniff.sh` | 1 | Worker에서 tunl0을 잡으며 요청 10번, 평문 요청 줄과 포트별 패킷 수 |
| `zlog.sh` | 1~4 | ztunnel 접근 기록에서 들어오는 연결의 출발지·목적지 신원과 오류 |
| `peer-strict.yaml` | 2 | PeerAuthentication `default`(short, STRICT) |
| `api-allow.yaml` | 3 | AuthorizationPolicy(selector app: api): web과 Traefik의 신원만, 포트 8000 |
| `api-allow-waypoint.yaml` | 4 | waypoint 뒤의 규칙: ztunnel은 waypoint와 Traefik만, waypoint(targetRefs Service api)는 web만 |
| `Dockerfile.version`, `api-canary.yaml` | 5 | 버전 문자열만 바꾼 api 1.2.1과 Deployment·Service `api-canary` |
| `route-split.yaml`, `route.jsonpath` | 5 | HTTPRoute(parentRefs Service api): api 90, api-canary 10, timeouts.request 1s / 상태 출력 |
| `count.sh` | 5 | `/openapi.json`을 N번 요청해 응답한 버전을 센다 |
| `reqs.sh` | 6 | waypoint의 `istio_requests_total`을 출발지·목적지·코드·Flag별로 |

## 실행 순서

### 준비: Namespace short와 db [cp-1]

홈 디렉터리에서 시작한다. Python 3과 대상 클러스터를 확인한다. 기존 short, ~/ch21 또는 같은 이름의 StorageClass가 있으면 중단한다. 명령은 한 단계씩 실행하고 오류가 나면 다음 단계로 넘어가지 않는다. 비밀번호는 명령행 인자에 넣지 않고 아래 함수에서 만들어 표준 입력으로 전달한다.

```bash
kubectl config current-context
kubectl get ns
kubectl get storageclass
ls -la "$HOME"
kubectl get nodes
L=docker-kubernetes-labs; S=$L/ch17-workload-supply-chain
cp -r $L/ch21-service-mesh ~/ch21
kubectl apply -f ch21/storageclass.yaml && kubectl create namespace short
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
kubectl -n short create configmap web-nginx --from-file=$S/web/default.conf
kubectl -n short create configmap web-html \
    --from-file=$L/ch13-ingress-gateway/web/html/index.html
kubectl apply -f ch21/api-config-v1.yaml -f ch21/api.yaml -f ch21/web.yaml \
    -f ch21/client.yaml
kubectl apply -f ch21/gateway.yaml -f ch21/route.yaml
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, 입구(Gateway API CRD, Traefik)는 [ch13](../ch13-ingress-gateway/) 2단계대로 먼저 만든다. api Image `10.0.1.10:5000/short/api:1.2.0`은 [ch19](../ch19-observability/)의 준비 단계에서 올린 것을 쓴다(없으면 docker-1에서 `docker build -t 10.0.1.10:5000/short/api:1.2.0 ch19-observability/app` 뒤 push). db는 ch17의 보안 버전을 그대로 쓰고, web은 전용 ServiceAccount `web`을 더한 이 폴더의 `web.yaml`을 쓴다.

### 준비: api, web, client와 입구 [cp-1]

```bash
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
kubectl -n short get pods -o custom-columns=POD:.metadata.name,\
SA:.spec.serviceAccountName,NODE:.spec.nodeName
```

Mesh는 Pod의 ServiceAccount로 신원을 만든다. client와 db는 `default` SA라 신원이 같고, api와 web만 전용 SA가 있다. 처음 뜬 api Pod가 db를 기다리며 한두 번 다시 시작할 수 있다.

### 설치: istioctl과 ambient Profile [cp-1]

Linux amd64 실습 환경에서 홈 디렉터리의 istioctl과 압축 파일, 체크섬 파일, /usr/local/bin/istioctl 및 기존 설치가 없는지 확인한다. 충돌 시 덮어쓰지 않는다. 공식 배포처에서 한 단계씩 받아 체크섬이 OK인지 확인한다. 한 단계라도 실패하면 즉시 중단한다. 설치 전 대상 클러스터와 변경 내용을 확인하고 동의할 때만 진행한다.

```bash
V=1.31.3; U=https://github.com/istio/istio/releases/download/$V
curl -fsSLO $U/istioctl-$V-linux-amd64.tar.gz
curl -fsSLO $U/istioctl-$V-linux-amd64.tar.gz.sha256
sha256sum -c istioctl-$V-linux-amd64.tar.gz.sha256
tar xzf istioctl-$V-linux-amd64.tar.gz && sudo install istioctl /usr/local/bin/
istioctl version --remote=false
istioctl install -f ch21/istio-ambient.yaml
istioctl version
kubectl get crd | grep -c istio.io
```

`istio-ambient.yaml`은 ambient Profile에서 istiod의 요청 값(기본 cpu 500m, memory 2Gi)과 ztunnel의 요청 값을 줄이고, waypoint Pod에 `seccompProfile: RuntimeDefault`를 넣는다. 이 값이 없으면 restricted Namespace에서 waypoint Pod가 만들어지지 않는다. Istio 1.31은 Kubernetes 1.32~1.37을 지원한다.

### 설치 확인: Node마다 하나씩 뜬 구성 요소 [cp-1]

```bash
kubectl -n istio-system rollout status ds/ztunnel --timeout 120s
kubectl -n istio-system wait --for=condition=Ready pod --all --timeout=180s
kubectl -n istio-system get pods -o custom-columns=\
NAME:.metadata.name,NODE:.spec.nodeName,STATUS:.status.phase
kubectl get gatewayclass
sleep 60
kubectl -n istio-system top pods
```

istiod는 GatewayClass `istio`, `istio-remote`, `istio-waypoint`를 만든다. 이 셋은 설치 Manifest에 없어 `istioctl uninstall`로 지워지지 않는다(정리 단계에서 기존 목록과 사용 여부를 대조한다). `kubectl top`은 [ch10](../ch10-resources-autoscaling/) 준비 단계의 metrics-server가 있어야 한다.

### 1단계: Mesh에 넣기 전의 평문 [worker-1, cp-1]

전용 실습 트래픽만 측정한다. 편입 전과 후에 cp-1에서 아래 두 출력을 각각 기록해 같은 Pod의 UID와 재시작 횟수를 비교한다. READY만으로는 재시작 여부를 알 수 없다.

```bash
kubectl -n short get pods -o custom-columns=NAME:.metadata.name,UID:.metadata.uid
kubectl -n short get pods
```

```bash
bash docker-kubernetes-labs/ch21-service-mesh/sniff.sh    # worker-1
kubectl label namespace short istio.io/dataplane-mode=ambient
kubectl label namespace traefik istio.io/dataplane-mode=ambient
sleep 5
kubectl -n short get pods
```

`sniff.sh`는 worker-1에서 실행한다. tunl0(Calico IPIP)을 6초 동안 잡으며 worker-2의 NodePort로 요청 10번을 보내고, 평문으로 보인 `GET /a1b2c3` 줄과 목적지 포트(8080, 8000, 15008)별 패킷을 센다. Traefik Namespace도 Mesh에 넣어야 뒤의 STRICT에서 입구가 끊기지 않는다.

### 1단계 확인: HBONE으로 바뀐 연결 [worker-1, cp-1]

```bash
bash docker-kubernetes-labs/ch21-service-mesh/sniff.sh    # worker-1
istioctl ztunnel-config workloads | grep -E '^(short|traefik) ' \
    | awk '{print $1, $2, $4, $6}' | column -t
curl -s -o /dev/null -w "$F" $H/a1b2c3
sleep 2
bash ch21/zlog.sh web
```

`zlog.sh SRC [N]`은 모든 ztunnel의 접근 기록에서 출발지 Workload가 SRC로 시작하는 들어오는 연결을 골라 출발지·목적지 신원과 오류만 찍는다.

### 2단계: 인증서의 신원과 Mesh 밖의 Pod [cp-1]

default가 Mesh 밖인지 확인한다. 기존 outside Pod가 있거나 정책이 생성을 막으면 진행을 중단한다.

```bash
istioctl ztunnel-config certificates --node worker-1 -o json | jq -r \
    '.[] | [.identity, (.certChain[0] | .validFrom, .expirationTime)] | @tsv'
kubectl -n default run outside --image=busybox:1.37.0 --restart=Never -- sleep 1d
kubectl -n default wait --for=condition=Ready pod/outside --timeout 60s > /dev/null
kubectl -n default exec outside -- wget -qO- -T 3 api.short:8000/healthz; echo
```

ztunnel은 자기 Node에 있는 Pod 몫의 인증서만 들고 있다. 기본 수명은 24시간이다. 교재 예시에서 유효 기간 시작과 만료 시각의 차이는 24시간 2분이다. `outside`는 Mesh에 넣지 않은 default Namespace의 Pod다.

### 2단계 확인: STRICT가 거절한 평문 [cp-1]

```bash
kubectl apply -f ch21/peer-strict.yaml && sleep 3
kubectl -n default exec outside -- wget -qO- -T 3 api.short:8000/healthz 2>&1 | head -1
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz; echo
curl -s -o /dev/null -w "$F" $H/a1b2c3
sleep 2
bash ch21/zlog.sh outside
```

kubelet의 Probe는 STRICT에서도 통과한다(Ambient가 Probe 요청을 따로 처리한다).

### 3단계: 신원으로 허용한 api [cp-1]

```bash
kubectl apply -f ch21/api-allow.yaml && sleep 3
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz 2>&1 | head -1
kubectl -n short exec deploy/web -- curl -s -m 3 api:8000/healthz; echo
curl -s -o /dev/null -w "$F" $H/a1b2c3
curl -s -o /dev/null -w "$F" $H/links/a1b2c3
sleep 2
bash ch21/zlog.sh client
```

`/links/a1b2c3`는 Traefik이 api Pod로 바로 보내는 경로(HTTPRoute의 `/links`)다. ztunnel의 L4 거절은 HTTP 응답 없이 연결을 끊는다.

### 4단계: waypoint를 붙이자 생긴 503 [cp-1]

```bash
istioctl waypoint apply -n short --enroll-namespace --wait
kubectl -n short get gateway waypoint
sleep 5
curl -s -o /dev/null -w "$F" $H/a1b2c3
sleep 2
bash ch21/zlog.sh waypoint
```

`--enroll-namespace`는 Namespace에 `istio.io/use-waypoint=waypoint` Label을 붙인다. Service로 가는 요청이 waypoint를 거치면 api의 ztunnel이 보는 출발지는 waypoint의 신원이다.

### 4단계 확인: L4와 L7로 나눈 허용 규칙 [cp-1]

```bash
kubectl apply -f ch21/api-allow-waypoint.yaml && sleep 3
curl -s -o /dev/null -w "$F" $H/a1b2c3
curl -s -o /dev/null -w "$F" $H/links/a1b2c3
kubectl -n short exec client -- wget -qO- -T 3 api:8000/healthz 2>&1 | head -1
I=$(kubectl -n short get pod -l app=api -o jsonpath='{.items[0].status.podIP}')
kubectl -n short exec client -- wget -qO- -T 3 $I:8000/healthz 2>&1 | head -1
```

`api-allow-waypoint.yaml`은 `api-allow`를 waypoint와 Traefik만 허용하도록 바꾸고, waypoint에 붙는 `api-via-waypoint`(targetRefs Service api)로 web만 허용한다. Traefik은 Pod 주소로 바로 연결하므로 waypoint를 거치지 않는다.

### 5단계: 서비스 사이 요청의 10%를 새 버전으로 [docker-1, cp-1]

빌드 전에 로컬과 실습 Registry에서 short/api:1.2.1의 사용 여부를 확인한다. 어느 한쪽에 이미 있거나 조회할 수 없으면 중단한다. 기존 태그를 덮어쓰지 않는다.

```bash
cd docker-kubernetes-labs/ch21-service-mesh    # docker-1
docker build -q --build-arg VERSION=1.2.1 \
    -t 10.0.1.10:5000/short/api:1.2.1 -f Dockerfile.version .    # docker-1
docker push -q 10.0.1.10:5000/short/api:1.2.1    # docker-1
kubectl apply -f ch21/api-canary.yaml
kubectl -n short rollout status deploy/api-canary --timeout 120s > /dev/null
bash ch21/count.sh 100
kubectl apply -f ch21/route-split.yaml && sleep 5
kubectl -n short get httproute api-split -o jsonpath-file=ch21/route.jsonpath
bash ch21/count.sh 200
```

`Dockerfile.version`은 1.2.0 Image에서 버전 문자열만 1.2.1로 바꾼다. `count.sh`는 Traefik → web → api 경로로 `/openapi.json`을 요청해 버전을 센다. 가중치가 10%여도 실제 비율은 달라질 수 있다. 교재 예시에서는 200건 중 17건으로 8.5%다.

### 5단계 확인: 1초 Timeout과 입구의 경로 [cp-1]

다른 작업이 없는 전용 실습 DB와 별도의 셸에서만 진행한다. 실습 전 백업과 대기 중인 작업이 없는지 확인한다.

```bash
D="kubectl -n short exec db-0 -- psql -q -U short -d short -c"
$D 'BEGIN; LOCK TABLE links; SELECT pg_sleep(3); COMMIT;' > /dev/null &
sleep 0.5; curl -s -w ' %{http_code} %{time_total}\n' $H/a1b2c3
wait; curl -s -o /dev/null -w "$F" $H/a1b2c3
$D 'BEGIN; LOCK TABLE links; SELECT pg_sleep(3); COMMIT;' > /dev/null &
sleep 0.5; curl -s -o /dev/null -w "$F" $H/links/a1b2c3; wait
```

`LOCK TABLE`은 Transaction이 끝날 때까지 다른 Session의 SELECT와 UPDATE를 기다리게 한다. HTTPRoute의 Timeout은 waypoint가 처리하는 Service 경로(web → api)에만 걸린다.

### 6단계: waypoint가 센 요청 [cp-1]

```bash
bash ch21/reqs.sh
```

`reqs.sh`는 waypoint의 `/stats/prometheus`에서 `istio_requests_total`만 골라 출발지, 목적지, 응답 코드, 응답 Flag별 값을 찍는다. UC는 업스트림 연결 끊김, UT는 업스트림 시간 초과다. 원인은 api와 Proxy의 기록을 함께 확인해 판단한다.

### 정리: Istio와 Node의 흔적 [cp-1]

실습 전의 목록과 다음 조회 결과를 비교한다. 이름이 같아도 소유자가 다를 수 있다. 공유 자원이나 다른 설치가 있거나 의존 관계가 불분명하면 정리를 중단한다.

```bash
kubectl config current-context
kubectl get ns short traefik istio-system --show-labels
kubectl get pods -A
kubectl get gatewayclass
kubectl get gateway -A
kubectl get crd | grep -F istio.io
kubectl get pvc -A
kubectl get pv
```

1. short를 정리하기 전에 PVC와 PV의 연결, 실제 회수 정책, 백업 및 복원 가능 여부를 확인한다. 기존 데이터와 공유 NFS 경로는 그대로 둔다.
2. 이번에 만든 실습용 워크로드와 정책, 라우트와 Gateway만 개별 정리한다. outside의 네임스페이스와 소유자를 확인한다. traefik의 레이블은 변경 전 값으로 복원한다.
3. 실습 전용 Istio 설치만 해당 버전의 제거 절차에 따라 정리한다. 다른 설치가 사용하는 CRD, GatewayClass, 네임스페이스는 보존한다. 노드별 CNI 설정과 네트워크 규칙을 백업과 비교한다. 검색 결과가 0건이어도 기존 서비스의 연결 상태를 별도로 확인한다.

### 정리: Namespace 밖의 Object와 Image [cp-1, docker-1, Worker]

```bash
kubectl -n traefik get gateway short-gw
kubectl get storageclass
grep -F short.example.com /etc/hosts
command -v istioctl
ls -ld ch21
ls -ld /srv/nfs/short    # docker-1
sudo crictl images | grep -F istio/    # 각 Worker
```

실습에서 추가한 hosts 매핑만 원복한다. 기존 도구, 공유 파일, 사용 중인 이미지와 Registry의 api 1.2.1은 유지한다. 전용 PV와 StorageClass도 다른 작업이 사용하지 않는지 확인한 후 개별 정리한다. 실습 전 목록과 대조해 기존 자원과 서비스가 정상인지 확인한다.

## 자주 만나는 오류

| 증상 | 가능한 원인 | 해결 |
|---|---|---|
| waypoint Deployment가 0/1이고 Event에 `violates PodSecurity "restricted:latest": seccompProfile` | waypoint Pod Template에 seccompProfile이 없다 | 설치 파일에 `values.gateways.seccompProfile: {type: RuntimeDefault}`를 넣고 `istioctl install`, `rollout restart deploy/waypoint` |
| `istioctl waypoint apply --wait`가 `timed out while waiting for waypoint` | 위와 같은 원인. 이때 `--enroll-namespace`의 Label도 붙지 않는다 | 위처럼 고친 뒤 `kubectl label ns short istio.io/use-waypoint=waypoint` |
| waypoint를 붙인 뒤 Redirect가 503(UC) | api의 ztunnel이 보는 출발지가 waypoint로 바뀌어 selector 규칙이 거절한다 | `api-allow-waypoint.yaml`처럼 L4(waypoint 허용)와 L7(web 허용) 규칙으로 나눈다 |
| client와 db를 신원으로 구별할 수 없다 | 둘 다 SA `default` | 서비스마다 전용 ServiceAccount |
| Traefik → api(`/links`)에는 HTTPRoute Timeout이 걸리지 않는다 | Traefik은 Pod 주소로 바로 연결해 waypoint를 거치지 않는다 | Service 경로(web → api)로 시험한다 |
| istiod Pod가 Pending(메모리 부족) | ambient Profile의 istiod 기본 요청이 memory 2Gi | `istio-ambient.yaml`의 pilot 요청 값 |
| uninstall 뒤 GatewayClass `istio*` 셋이 남는다 | istiod가 실행 중에 만든 Object라 설치 Manifest 밖이다 | 기존 목록과 Gateway 참조를 확인하고 이번에 만든 미사용 항목만 개별 정리한다 |

## 출처

- Istio Authors. Install ambient mode with istioctl, Ambient mode overview, Ztunnel traffic redirection, HBONE, Configure waypoint proxies, Use Layer 4 security policy, Use Layer 7 features, PeerAuthentication, Authorization Policy, Request Timeouts, Traffic Shifting, Istio Standard Metrics, Install Istio with Pod Security Admission, Supported Releases. Istio Documentation. https://istio.io/latest/docs/ (Apache-2.0)
- Kubernetes SIG Network. The GAMMA Initiative, HTTP timeouts. Gateway API. https://gateway-api.sigs.k8s.io/ (Apache-2.0)
- The Kubernetes Authors. Service Accounts, Pod Security Admission. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
