# 18강 NetworkPolicy와 Zero Trust

18강 "따라 해 보기"의 실행 순서다. Namespace `short`에 보안 버전 db, api, web과 입구(Gateway, HTTPRoute)를 띄우고, 정책이 없을 때 열려 있는 연결부터 확인한다. 이어 NetworkPolicy를 하나씩 더해 db를 격리하고, 기본 차단과 DNS 허용, 입구에서 오는 요청(Selector의 AND와 OR), api와 web의 짝 정책으로 통신 지도의 연결만 남긴다. 마지막으로 calicoctl로 Calico GlobalNetworkPolicy(명시적 Deny, Cluster 전체의 기본 차단)를 걸고, 연결 검증 표로 확인한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0 Manifest 설치, iptables 방식). Calico는 NetworkPolicy를 지원하므로 따로 설치할 것이 없다 |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS), 각 Node의 hosts.toml(https, 실습 CA) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/) 2단계: Gateway API v1.6.3 표준 CRD(`kubectl apply --server-side -f .../standard-install.yaml`), `kubectl apply -f ch13-ingress-gateway/traefik.yaml`(Traefik v3.7.17, NodePort 30081) |
| Manifest | db, api, web은 [ch17](../ch17-workload-supply-chain/)의 보안 버전(`db.yaml`, `api.yaml`, `web.yaml`, `web/default.conf`), 첫 화면은 ch13의 `web/html/index.html` |
| 도구 (이 강의에서 설치) | cp-1: [calicoctl](https://github.com/projectcalico/calico) v3.33.0(`calico/install-calicoctl.sh`, Cluster의 Calico와 같은 버전) |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `api-config-v1.yaml` | 준비 | StorageClass 둘과 api의 ConfigMap |
| `gateway.yaml`, `route.yaml` | 준비 | Gateway `short-gw`(ns traefik, http listener 8000)와 HTTPRoute `short`(`/links` → api, 나머지 → web) |
| `conn.sh` | 1~6 | 출발지 Pod 안에서 TCP 연결을 3초 동안 새로 시도해 open/blocked를 찍는다 |
| `db-from-api.yaml` | 2 | db는 api에서 오는 TCP 5432만 받는다 |
| `default-deny.yaml`, `allow-dns.yaml` | 3 | short의 모든 Pod를 두 방향 모두 격리, CoreDNS(UDP·TCP 53)만 허용 |
| `from-traefik-or.yaml`, `from-traefik.yaml` | 4 | 입구 허용 정책의 잘못 적은 버전(OR)과 바른 버전(AND, Pod 포트 8080·8000) |
| `api-to-db.yaml`, `web-api.yaml` | 5 | api → db(Egress), web → api(web-to-api Egress + api-from-web Ingress) |
| `allow-dev.yaml` | 6 | 앱 팀의 실수를 흉내 낸 정책(short-dev → api 8000 허용) |
| `calico/install-calicoctl.sh` | 6 | calicoctl v3.33.0 설치(sha256 확인) |
| `calico/deny-dev-to-prod.yaml` | 6 | GlobalNetworkPolicy, order 100, short-dev → short Ingress Deny |
| `calico/default-deny.yaml` | 6 | GlobalNetworkPolicy, order 2000, kube-system·traefik을 뺀 모든 Namespace의 기본 차단 + DNS 송신(UDP 53만) |
| `check.sh` | 7 | 연결 검증 표(열려야 할 연결 4줄, 막혀야 할 연결 6줄) |

## 실행 순서

### 준비: Cluster와 Namespace short [cp-1]

```bash
# 전용 실습 환경의 새 Bash에서 한 단계씩 실행한다. Python 3이 필요하다.
# 같은 이름의 기존 자원이나 ~/ch18이 있거나 오류가 발생하면 중단한다.
# 비밀번호 생성 함수의 파이프라인은 나누어 실행하거나 로그에 남기지 않는다.
set -o pipefail
kubectl config current-context
kubectl get nodes
L=docker-kubernetes-labs; S=$L/ch17-workload-supply-chain
cp -r $L/ch18-networkpolicy ~/ch18
kubectl apply -f ch18/storageclass.yaml && kubectl create namespace short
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

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, 입구(Gateway API CRD, Traefik)는 [ch13](../ch13-ingress-gateway/) 2단계대로 먼저 만든다. db, api, web은 ch17의 보안 버전 Manifest를 그대로 쓴다.

### 준비: web, api와 입구 [cp-1]

```bash
kubectl -n short create configmap web-nginx --from-file=$S/web/default.conf
kubectl -n short create configmap web-html \
    --from-file=$L/ch13-ingress-gateway/web/html/index.html
kubectl apply -f ch18/api-config-v1.yaml -f $S/api.yaml -f $S/web.yaml
kubectl apply -f ch18/gateway.yaml -f ch18/route.yaml
for d in api web; do kubectl -n short rollout status deploy/$d \
    --timeout 180s > /dev/null; done; sleep 5
# 먼저 아래 조회를 실행한다. 실습 노드 주소가 맞을 때만 이어서 진행한다.
getent hosts short.example.com
F='%{http_code}\n'; H=http://short.example.com:30081
curl -s -o /dev/null -w "$F" -X POST -H 'Content-Type: application/json' \
    -d '{"code":"a1b2c3","url":"https://www.example.com/docs/start"}' $H/links
curl -s -o /dev/null -w "$F" $H/a1b2c3
```

주소 조회 결과가 없으면 전용 실습 VM에서만 기존 /etc/hosts 항목과 worker-1 주소를 확인한 뒤 누락된 매핑을 추가한다. 예시는 10.0.1.31 short.example.com이다. 다른 매핑이 있으면 변경하지 말고 중단한다. 다시 조회해 확인한 뒤 요청을 보낸다.

web은 ch17의 `web/default.conf`(포트 8080)와 ch13의 첫 화면을 쓴다. `short.example.com`은 cp-1의 `/etc/hosts`에서 worker-1(10.0.1.31)로 둔다. Traefik의 NodePort 30081은 아무 Node로 보내도 된다.

### 1단계: 정책이 없을 때 열린 연결 [cp-1]

```bash
kubectl create namespace short-dev
for n in short short-dev traefik; do kubectl -n $n run client \
    --image=busybox:1.37.0 -- sleep 1d; done
for n in short short-dev traefik; do kubectl -n $n wait \
    --for=condition=Ready pod/client --timeout 60s > /dev/null; done
kubectl get networkpolicy -A
C="bash ch18/conn.sh"
$C short deploy/web db 5432
$C short-dev client api.short 8000
$C short-dev client db.short 5432
$C short deploy/api www.example.com 443
```

`conn.sh NS POD HOST PORT`는 NS의 POD 안에서 HOST:PORT로 TCP 연결을 3초 동안 새로 시도하고 `open` 또는 `blocked`만 찍는다. bash가 있는 Image(api, web)는 `/dev/tcp`를, busybox와 Traefik은 `nc -z`를 쓴다. api에서 `www.example.com`으로의 시험에는 VM의 인터넷 연결이 필요하다.

### 2단계: db-from-api 하나로 db 격리 [cp-1]

```bash
kubectl apply -f ch18/db-from-api.yaml && sleep 3
$C short deploy/web db 5432
$C short deploy/api db 5432
$C short-dev client db.short 5432
kubectl -n short describe networkpolicy db-from-api \
    | sed -n '/PodSelector/,$p'
```

### 3단계: 기본 차단을 먼저 걸면 [cp-1]

```bash
kubectl apply -f ch18/default-deny.yaml && sleep 3
$C short deploy/api db 5432
kubectl -n short exec client -- \
    nslookup db.short.svc.cluster.local 2>&1 | head -1
kubectl -n short rollout restart deploy/web && sleep 30
kubectl -n short get pods -l app=web
P=$(kubectl -n short get pods -l app=web \
    --sort-by=.metadata.creationTimestamp -o name | tail -1)
kubectl -n short logs $P --previous | grep emerg
```

운영 중인 Namespace에서는 허용 정책을 먼저 두고 기본 차단을 마지막에 건다. 이 단계는 무엇이 깨지는지 보려고 일부러 순서를 바꿨다. web Rollout은 새 Pod가 Ready가 되지 않아 멈춰 있다(예시에서 이전 Pod 두 개는 계속 Running 상태다).

### 3단계 확인: DNS 허용 뒤의 입구 [cp-1]

```bash
kubectl apply -f ch18/allow-dns.yaml && sleep 3
kubectl -n short exec client -- \
    nslookup db.short.svc.cluster.local | grep -A1 '^Name'
kubectl -n short rollout status deploy/web --timeout 180s | tail -1
sleep 5
kubectl -n short get pods -l app=web
curl -sS -m 5 -o /dev/null -w "$F" $H/
```

이 실습의 Calico에서는 기존 연결이 유지될 수 있다. 새 web Pod로 연결이 바뀐 뒤 다시 시험한다. curl의 `000`은 HTTP 응답 코드를 받지 못했다는 뜻이다. 시간 초과 여부는 직후의 종료 코드와 오류 메시지를 확인해 판단한다.

### 4단계: 하이픈 하나 차이(OR) [cp-1]

```bash
kubectl apply -f ch18/from-traefik-or.yaml && sleep 3
$C traefik client web.short 80
curl -sS -m 5 -o /dev/null -w "$F" $H/
kubectl -n short describe networkpolicy from-traefik \
    | sed -n '/Allowing ingress/,/Not affecting/p'
```

`from-traefik-or.yaml`은 일부러 잘못 적은 버전이다. 바로 다음 단계에서 같은 이름의 바른 버전으로 덮어쓴다.

### 4단계 확인: 한 항목의 두 Selector(AND) [cp-1]

```bash
kubectl apply -f ch18/from-traefik.yaml && sleep 3
$C traefik client web.short 80
$C traefik deploy/traefik web.short 80
kubectl -n short describe networkpolicy from-traefik \
    | sed -n '/Allowing ingress/,/Not affecting/p'
curl -sS -m 5 -o /dev/null -w "$F" $H/
```

### 5단계: api에서 db로 가는 길 [cp-1]

```bash
kubectl apply -f ch18/api-to-db.yaml && sleep 3
$C short deploy/api db 5432
kubectl -n short rollout restart deploy/api
kubectl -n short rollout status deploy/api --timeout 120s | tail -1
sleep 5
curl -sS -m 5 -w "$F" $H/links/a1b2c3
curl -sS -m 5 -o /dev/null -w "$F" $H/a1b2c3
```

정책을 걸기 전의 db 연결(연결 풀)이 남지 않도록 api를 다시 시작해 새 연결로 확인한다.

### 5단계 확인: web과 api의 짝 정책 [cp-1]

```bash
kubectl apply -f ch18/web-api.yaml && sleep 3
curl -sS -m 5 -o /dev/null -w "$F" $H/a1b2c3
kubectl -n short get networkpolicy
```

### 6단계: calicoctl과 명시적 Deny [cp-1]

전용 실습 Cluster에서만 진행한다. 기존 calicoctl을 덮어쓰지 않는다. 설치 예시는 Linux amd64용이다. 같은 버전이 있으면 설치를 건너뛴다. 정책 적용 전 기존 표준 정책과 전역 정책을 확인하고 이름이 겹치면 중단한다.

```bash
bash ch18/calico/install-calicoctl.sh
calicoctl get tier
kubectl apply -f ch18/allow-dev.yaml && sleep 3
$C short-dev client api.short 8000
calicoctl apply -f ch18/calico/deny-dev-to-prod.yaml && sleep 3
$C short-dev client api.short 8000
```

`calico/install-calicoctl.sh`는 calicoctl v3.33.0을 GitHub Release에서 받아 `SHA256SUMS`로 확인한 뒤 `/usr/local/bin`에 둔다. calicoctl은 kubeconfig(`~/.kube/config`)로 Cluster의 Calico Resource에 접근한다. `allow-dev.yaml`은 앱 팀의 실수를 흉내 낸 정책이다.

### 6단계 확인: Cluster 전체의 기본 차단 [cp-1]

전용 실습 Cluster에서만 진행한다. 적용 전에 전체 Namespace와 기존 전역 정책을 확인한다. 다른 작업이 실행 중이거나 같은 이름의 전역 정책이 있으면 적용을 중단한다.

```bash
$C short-dev client www.example.com 443
calicoctl apply -f ch18/calico/default-deny.yaml && sleep 3
$C short-dev client www.example.com 443
kubectl create namespace short-test && kubectl -n short-test run client \
    --image=busybox:1.37.0 -- sleep 1d
kubectl -n short-test wait --for=condition=Ready pod/client --timeout 60s > /dev/null
$C short-test client www.example.com 443
curl -sS -m 5 -o /dev/null -w "$F" $H/a1b2c3
calicoctl get globalnetworkpolicy -o wide
```

`calico/default-deny.yaml`은 kube-system과 traefik을 뺀 모든 Namespace에 걸린다. 새로 만드는 Namespace도 선택 조건에 맞으면 정책이 적용된다. 이 정책의 허용 규칙은 DNS 송신에 UDP 53만 연다. 앞서 적용한 allow-dns는 TCP 53도 허용한다. 최종 결과는 먼저 적용되는 정책에 따라 달라진다.

### 7단계: 연결 검증 표 [cp-1]

이 표는 HTTP 응답 코드가 아니라 TCP 연결 결과를 비교한다. open은 연결 성공, blocked는 시험 실패다. blocked가 예상과 일치해도 정책 차단으로 단정하지 않는다. Pod 실행 상태, 이름 조회, 서비스 포트, 시험 도구와 명령 실행 권한을 점검하고 정책 적용 전후 결과를 비교한다.

```bash
bash ch18/check.sh
```

`check.sh`의 표(아래쪽 heredoc)에 줄을 더해 시험할 연결을 늘린다.

### 정리: 정책과 Namespace [cp-1, docker-1]

```bash
# cp-1에서 실습 전후 목록을 비교한다. 아래 명령은 조회만 한다.
kubectl config current-context
kubectl get networkpolicy -A
calicoctl get globalnetworkpolicy
kubectl get ns short short-dev short-test
kubectl -n traefik get pod/client gateway/short-gw
kubectl get pvc -A
kubectl get pv,storageclass
grep -F short.example.com /etc/hosts
ls -ld ch18
ls -ld /srv/nfs/short    # docker-1
```

정책과 자원의 소유자, 공유 여부, PVC와 PV 연결, 회수 정책과 백업을 확인한다. 불분명하면 중단한다. 이번 실습에서만 만든 자원과 파일, 이번에 추가한 hosts 항목만 개별 정리한다. 기존 Namespace, 공유 PV와 NFS 경로, 다른 작업의 파일과 기존 정책을 보존한다.

GlobalNetworkPolicy는 Namespace를 삭제해도 남는다. default-deny와 deny-dev-to-prod 중 이번 실습에서 추가한 정책만 별도로 정리한다. 기존 정책이 변경됐다면 백업과 대조해 원래 상태로 복원한다. 실습 전 목록과 다시 비교해 실습 정책만 사라졌는지 확인한다. calicoctl, Traefik, Registry와 NFS 서버는 유지한다.

## 자주 만나는 오류

| 증상 | 가능한 원인 | 해결 |
|---|---|---|
| `nginx: [emerg] host not found in upstream "api"` | Egress를 막아 새 web Pod가 이름을 조회하지 못한다 | `allow-dns.yaml`을 기본 차단과 함께 둔다 |
| 정책을 걸었는데 요청이 계속 200 | Calico는 정책 전에 맺은 연결(keep-alive, 연결 풀)을 유지할 수 있다 | `conn.sh`처럼 새 연결로 시험하거나 Pod를 다시 시작한다 |
| `/a1b2c3`만 `000`(HTTP 응답 없음), `/`와 `/links`는 200 | web에서 api로 가는 연결이 차단됐을 수 있다 | `web-api.yaml`(출발지 Egress와 도착지 Ingress 짝) |
| traefik Namespace의 다른 Pod도 web에 연결된다 | `from` 아래 항목이 둘로 나뉘어 OR가 되었다 | 한 항목에 `namespaceSelector`와 `podSelector`를 함께 적는다 |
| 포트를 80으로 적으니 입구가 막힌다 | Service 포트(80)를 적었다. 정책은 Pod 포트로 검사한다 | web은 Pod 포트 8080 |
| `resource type 'kubernetesnetworkpolicy' is not supported` | calicoctl은 표준 NetworkPolicy를 다루지 않는다 | 표준 정책은 `kubectl get networkpolicy`, Calico 정책은 `calicoctl get globalnetworkpolicy` |

## 출처

- The Kubernetes Authors. Network Policies, Declare Network Policy, Cluster Networking, DNS for Services and Pods. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Tigera. Calico Documentation: Kubernetes network policy, Calico network policy, Global network policy, Default deny, Policy tiers, calicoctl. https://docs.tigera.io/calico/latest/ (Apache-2.0)
- Rose, S., Borchert, O., Mitchell, S., & Connelly, S. (2020). Zero Trust Architecture (NIST SP 800-207). https://doi.org/10.6028/NIST.SP.800-207
