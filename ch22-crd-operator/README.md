# 22강 CRD와 Operator

22강 "따라 해 보기"의 실행 순서다. Namespace `short`(Pod Security restricted)에 db, api 1.3.0(링크 삭제 `DELETE /links/{code}` 추가), web, 입구를 띄운다. 새 종류 ShortLink(`short.example.com/v1alpha1`)를 CRD로 등록해 Schema와 CEL 규칙의 거절을 보고, kubernetes Python 클라이언트로 쓴 Controller link-controller가 ShortLink를 api의 링크로 맞추는 모습(status, generation, 재시작, Finalizer)을 확인한다. 이어서 CloudNativePG 1.30.1 Operator를 설치해 db를 Instance 두 개짜리 Cluster로 바꾸고, primary Pod를 갑자기 끝내 장애 조치와 재합류를 본다. 복구 가능한 전용 환경에서만 진행한다. 실습 전 기존 자원과 설치 내역을 기록하고 데이터를 백업한다. 이름 충돌이나 다른 작업과의 공유가 확인되면 중단한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0). Worker는 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/) 2단계: Gateway API v1.6.3 표준 CRD, `kubectl apply -f ch13-ingress-gateway/traefik.yaml`(Traefik v3.7.17, NodePort 30081) |
| 지표 | [ch10-resources-autoscaling](../ch10-resources-autoscaling/) 준비 단계의 metrics-server(1단계의 APIService 확인) |
| 앱 | 저장소 최상위 [`app/`](../app/) 1.3.0. db와 web은 ch17의 보안 버전 |
| Operator (실습 전 기존 설치 여부 확인) | CloudNativePG 1.30.1(공식 release Manifest, Namespace cnpg-system, CRD 11개). 1.30은 Kubernetes 1.34~1.36 지원, 1.37은 시험만 된 버전 |
| 도구 | jq(Ubuntu 기본), crictl(ch04 README) |
| Image | `10.0.1.10:5000/short/api:1.3.0`, `10.0.1.10:5000/short/link-controller:0.1.0`(3단계에서 Build), `postgres:18.6`, `nginx:1.29.8`, `ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1`, `ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `api-config-v1.yaml`, `gateway.yaml`, `route.yaml` | 준비 | StorageClass, api ConfigMap, Gateway(http listener)와 HTTPRoute |
| `api.yaml` | 준비 | api 1.3.0 보안 버전(SA api, UID 10001, Probe) |
| `shortlink-crd.yaml` | 2 | CRD `shortlinks.short.example.com`: v1alpha1, status 하위 Resource, 출력 칸, Schema(code pattern, required)와 CEL 규칙(target은 https://) |
| `bad-code.yaml`, `bad-target.yaml` | 2 | Schema와 CEL 규칙에 걸리는 ShortLink |
| `docs-start.yaml`, `docs-guide.yaml` | 2~4 | ShortLink a1b2c3 → /docs/start, g7h8i9 → /docs/guide |
| `controller/` | 3 | link-controller: `controller.py`(list·watch, Cache, 작업 Queue, reconcile, finalizer), `Dockerfile`(python 3.13.18-slim, USER 10001), `requirements.txt`(kubernetes 37.0.1 등 고정) |
| `link-controller.yaml` | 3 | ServiceAccount, Role(shortlinks, shortlinks/status), RoleBinding, Deployment(replicas 1, Recreate, restricted) |
| `db-cluster.yaml` | 5 | CloudNativePG Cluster `db`: instances 2, short-nfs 1Gi, initdb(database short, owner short), 자원 |
| `api-db-rw.yaml` | 5 | api의 `SHORT_DB_URL`을 Secret `db-app`의 `uri`(Host db-rw)로 바꾸는 Patch |
| `failover.sh` | 6 | primary Pod를 grace period 1초로 지우고, Redirect를 반복해 응답 코드가 바뀐 시각을 찍는다 |

## 실행 순서

### 준비: api 1.3.0 Image와 Namespace short [docker-1, cp-1]

전용 환경에서만 진행한다. 먼저 로컬과 실습 Registry에 short/api:1.3.0과 short/link-controller:0.1.0 태그가 없는지 확인한다. 기존 태그가 있거나 조회에 실패하면 덮어쓰지 않고 중단한다. cp-1에서는 홈 디렉터리에서 시작한다. Python 3과 대상 클러스터를 확인하고 기존 short, ~/ch22, 동일한 StorageClass, ShortLink CRD, CloudNativePG 설치와 충돌하면 중단한다. 한 단계씩 확인하며 진행한다. 아래 함수는 DB 비밀번호를 명령행 인자 대신 표준 입력으로 전달한다.

```bash
kubectl config current-context
kubectl get ns
kubectl get storageclass
kubectl get crd
ls -la "$HOME"
```

```bash
cd docker-kubernetes-labs    # docker-1
docker build -q -t 10.0.1.10:5000/short/api:1.3.0 app    # docker-1
docker push -q 10.0.1.10:5000/short/api:1.3.0    # docker-1
kubectl get nodes
L=docker-kubernetes-labs; S=$L/ch17-workload-supply-chain
cp -r $L/ch22-crd-operator ~/ch22
kubectl apply -f ch22/storageclass.yaml && kubectl create namespace short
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

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, 입구(Gateway API CRD, Traefik)는 [ch13](../ch13-ingress-gateway/) 2단계대로 먼저 만든다. api 1.3.0은 저장소 최상위 [`app/`](../app/)을 docker-1에서 Build한다(1.2.0에 `DELETE /links/{code}`만 더한 버전). db와 web은 ch17의 보안 버전을 그대로 쓴다(db는 5단계에서 CloudNativePG로 바꾼다).

### 준비: 입구와 링크 삭제 확인 [cp-1]

```bash
kubectl -n short create configmap web-nginx --from-file=$S/web/default.conf
kubectl -n short create configmap web-html \
    --from-file=$L/ch13-ingress-gateway/web/html/index.html
kubectl apply -f ch22/api-config-v1.yaml -f ch22/api.yaml -f $S/web.yaml
kubectl apply -f ch22/gateway.yaml -f ch22/route.yaml
for d in api web; do kubectl -n short rollout status deploy/$d \
    --timeout 180s > /dev/null; done; sleep 5
getent hosts short.example.com
```

배포가 완료되고 주소가 실습 노드로 해석되는지 확인한다. 매핑이 없으면 전용 실습 VM에서 기존 /etc/hosts와 worker-1 주소를 확인하고 누락된 매핑만 추가한다. 예시는 10.0.1.31 short.example.com이다. 충돌하면 중단한다. 다시 조회해 주소를 확인한 뒤 링크를 생성한다.

```bash
F='%{http_code}\n'; H=http://short.example.com:30081
curl -sS -o /dev/null -w "$F" "$H/links/z9y8x7"
```

정상 작동하는 전용 실습 API에서 위 조회가 404이고 z9y8x7이 미사용일 때만 생성한다. 단계별로 응답을 확인한다.

```bash
curl -s -o /dev/null -w "$F" -X POST -H 'Content-Type: application/json' \
    -d '{"code":"z9y8x7","url":"https://www.example.com/tmp"}' $H/links
```

방금 생성한 요청이 201이고 이 실습에서 만든 링크임이 확인될 때만 삭제한다. 409 또는 다른 오류가 발생하면 삭제하지 않고 중단한다.

```bash
curl -s -o /dev/null -w "$F" -X DELETE $H/links/z9y8x7
curl -s -o /dev/null -w "$F" $H/z9y8x7
kubectl -n short get pods
```

임시 링크 `z9y8x7`을 만들고 지워 1.3.0의 `DELETE /links/{code}`(204, 지운 뒤 404)를 확인한다. 처음 뜬 api Pod가 db를 기다리며 한두 번 다시 시작할 수 있다.

### 1단계: Cluster에 이미 있는 확장 [cp-1]

```bash
kubectl get crd | tail -n +2 | wc -l
kubectl get crd -o custom-columns=GROUP:.spec.group --no-headers \
    | sort | uniq -c
kubectl api-resources --api-group=gateway.networking.k8s.io | cut -c1-70
kubectl get apiservices | grep -v Local
```

CRD는 add-on(Calico, Gateway API, external-snapshotter, VPA)이 더한 것이다. metrics.k8s.io는 CRD가 아니라 APIService로 metrics-server에 넘어간다([ch10](../ch10-resources-autoscaling/) 준비 단계).

### 2단계: ShortLink CRD 등록과 값 검사 [cp-1]

```bash
kubectl apply -f ch22/shortlink-crd.yaml
kubectl wait --for=condition=Established crd/shortlinks.short.example.com --timeout=60s
kubectl api-resources --api-group=short.example.com
kubectl get --raw /apis/short.example.com/v1alpha1 | jq -r '.resources[].name'
kubectl apply -f ch22/bad-code.yaml
kubectl apply -f ch22/bad-target.yaml
```

`bad-code.yaml`은 Schema의 `pattern`, `bad-target.yaml`은 CEL 규칙(`x-kubernetes-validations`)에 걸려 저장되지 않는다. CRD는 Cluster 범위 Object라 관리자 권한으로 등록한다.

### 2단계 확인: 저장만 된 ShortLink [cp-1]

실습 전용 DB에서만 진행한다. 실습 Controller는 삭제 시 소유자를 확인하지 않고 현재 spec.code로 링크 삭제를 요청한다. 기존 링크와 대상이 달라 Conflict가 표시돼도 삭제는 막지 않는다. 다른 작업이 같은 코드를 사용하지 않는지 확인하고 실습 중에는 code를 바꾸지 않는다.

```bash
kubectl -n short get sl
curl -sS -o /dev/null -w "$F" "$H/links/a1b2c3"
curl -sS -o /dev/null -w "$F" "$H/links/g7h8i9"
```

두 코드가 모두 미사용이고 정상 동작하는 실습 API에서 두 조회가 각각 404를 반환할 때만 계속한다. 기존 ShortLink나 링크가 있거나 응답이 불확실하면 중단한다.

```bash
kubectl apply -f ch22/docs-start.yaml
kubectl -n short get sl
curl -s -o /dev/null -w "$F" $H/a1b2c3
kubectl get --raw \
    /apis/short.example.com/v1alpha1/namespaces/short/shortlinks \
    | jq -c '.items[] | .spec, .status'
```

CRD의 `additionalPrinterColumns`가 `kubectl get`의 CODE, PHASE, CLICKS 칸을 만든다. Controller가 없으므로 status는 비어 있고 링크도 없다.

### 3단계: link-controller 배포 [docker-1, cp-1]

```bash
docker build -q -t 10.0.1.10:5000/short/link-controller:0.1.0 \
    ~/docker-kubernetes-labs/ch22-crd-operator/controller    # docker-1
docker push -q 10.0.1.10:5000/short/link-controller:0.1.0    # docker-1
kubectl apply -f ch22/link-controller.yaml
kubectl -n short rollout status deploy/link-controller --timeout 120s > /dev/null
sleep 3
kubectl -n short get sl
kubectl -n short logs deploy/link-controller
curl -s -o /dev/null -w "$F" $H/a1b2c3
```

Controller 코드는 [`controller/controller.py`](controller/controller.py)다(kubernetes Python 클라이언트 37.0.1, list·watch, Cache, 작업 Queue, reconcile). Role은 이 Namespace의 `shortlinks`(get, list, watch, patch)와 `shortlinks/status`(patch)만 허용한다.

### 3단계 확인: spec 변경과 status [cp-1]

각 변경 후 대기 시간은 예시다. 결과를 읽을 때 generation과 observedGeneration을 비교하고 phase도 확인한다. 반영이 늦으면 변경 명령을 반복하지 말고 먼저 상태와 로그를 확인한다.

```bash
kubectl -n short patch sl docs-start --type merge \
    -p '{"spec":{"target":"https://www.example.com/docs/v2"}}'
sleep 3
kubectl -n short get sl docs-start \
    -o jsonpath='{.metadata.generation} {.status.observedGeneration} {.status.phase}{"\n"}'
kubectl -n short patch sl docs-start --subresource=status --type merge \
    -p '{"spec":{"target":"https://x.example.com/"},"status":{"phase":"Manual"}}'
sleep 2
kubectl -n short get sl docs-start \
    -o jsonpath='{.metadata.generation} {.spec.target}{"\n"}'
kubectl apply -f ch22/docs-start.yaml && sleep 3
kubectl -n short get sl docs-start \
    -o jsonpath='{.metadata.generation} {.status.observedGeneration} {.status.phase}{"\n"}'
kubectl -n short logs deploy/link-controller | tail -4
```

이미 있는 링크의 대상이 다르면 Controller는 덮어쓰지 않고 `Conflict`를 적는다. `--subresource=status`로 보낸 spec은 무시되고 generation도 그대로이며, 손으로 바꾼 status는 Controller가 다음 조정에서 되돌린다.

### 3단계 확인: 다시 시작한 Controller [cp-1]

```bash
for i in 1 2 3; do curl -s -o /dev/null $H/a1b2c3; done
kubectl -n short rollout restart deploy/link-controller
kubectl -n short rollout status deploy/link-controller --timeout 120s > /dev/null
sleep 5
kubectl -n short logs deploy/link-controller
kubectl -n short get sl
kubectl -n short logs -l app=api --tail=-1 | grep -c '"method": "POST"'
```

Controller는 시작할 때 목록 전체를 다시 맞춘다. 링크가 이미 있으므로 이 링크에 POST를 보내지 않는다(POST 수에는 준비 단계의 임시 링크가 들어 있다). 변경 알림으로 더 일찍 확인하기도 하며 기본 재확인 간격은 30초다.

### 4단계: Controller가 없을 때의 삭제 [cp-1]

docs-guide와 g7h8i9가 여전히 미사용인지 확인한 뒤 적용한다. 삭제 전에는 실습에서 생성한 링크인지 확인한다. 충돌이나 소유권 불일치가 있으면 삭제하지 않는다.

```bash
kubectl apply -f ch22/docs-guide.yaml && sleep 3
curl -s -o /dev/null -w "$F" $H/g7h8i9
kubectl -n short get sl docs-guide -o yaml
```

docs-guide의 대상과 코드, 최종 처리 조건 Ready, 최신 observedGeneration 및 finalizer short.example.com/cleanup을 확인한다. 실습 전용 링크인지 확인한 뒤 Controller를 중지한다. Pod 종료 확인이 실패하면 삭제하지 않는다.

```bash
kubectl -n short scale deploy/link-controller --replicas 0
kubectl -n short wait --for=delete pod -l app=link-controller --timeout 60s
kubectl -n short delete sl docs-guide --wait=false
sleep 2
kubectl -n short get sl docs-guide \
    -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}{"\n"}'
curl -s -o /dev/null -w "$F" $H/g7h8i9
```

`scale --replicas 0` 뒤에는 Pod가 정말 없어질 때까지 기다린다. 종료 중인 Controller가 삭제를 먼저 처리할 수 있다.

### 4단계 확인: 뒷정리와 주인 관계 [cp-1]

```bash
kubectl -n short scale deploy/link-controller --replicas 1
kubectl -n short wait --for=delete sl/docs-guide --timeout 60s
curl -s -o /dev/null -w "$F" $H/g7h8i9
kubectl -n short logs deploy/link-controller | grep docs-guide
kubectl -n short get rs,pods -l app=api -o custom-columns=\
'KIND:.kind,NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].name'
```

Controller가 `DELETE /links/g7h8i9`를 보낸 뒤 finalizer를 빼면 API 서버가 Object를 지운다. Pod의 주인은 ReplicaSet, ReplicaSet의 주인은 Deployment다.

### 5단계: CloudNativePG 설치와 Cluster db [cp-1]

```bash
G=https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg
U=$G/release-1.30/releases; V=1.30.1
kubectl apply --server-side -f "$U/cnpg-$V.yaml"
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager \
    --timeout 180s > /dev/null
kubectl get crd -o name | grep -c '\.postgresql\.cnpg\.io$'
kubectl -n cnpg-system get pods
kubectl -n short get -f "${S:?}/db.yaml"
```

각 명령이 실패하면 중단한다. 격리된 실습 환경에서 백업 복원을 검증하고 현재 컨텍스트와 파일 경로, short의 실습용 Service db와 StatefulSet db 두 개만 대상인지 확인한다. 설치와 배포가 완료됐는지 확인하고 원본 데이터가 필요하거나 공유 환경이면 진행하지 않는다.

```bash
kubectl -n short delete -f "${S:?}/db.yaml"
kubectl apply -f ch22/db-cluster.yaml
```

CloudNativePG 1.30.1 공식 Manifest(CRD가 커서 `--server-side`)로 설치한다. URL이 길어 변수 G, U로 나눈다. 1.30은 Kubernetes 1.34~1.36을 지원하고 1.37은 시험만 된 버전이다. StatefulSet db를 지우면 그 데이터는 새 Cluster로 옮겨지지 않는다(링크는 Controller가 다시 만든다).

### 5단계 확인: Operator가 만든 Object [cp-1]

```bash
kubectl -n short wait --for=condition=Ready cluster/db --timeout 600s
kubectl -n short get cluster db
kubectl -n short get pods -l cnpg.io/cluster=db -L cnpg.io/instanceRole
kubectl -n short get pods,svc,pvc,secret -l cnpg.io/cluster=db \
  -o 'custom-columns=KIND:.kind,NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].kind'
kubectl -n short get svc db-rw -o jsonpath='{.spec.selector}{"\n"}'
```

처음 만들 때는 Image를 받느라 몇 분 걸릴 수 있다. 기본 PostgreSQL Image는 `ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie`이고, Pod는 restricted 수준을 통과한다(UID 26).

### 5단계 확인: api를 db-rw로 바꾸기 [cp-1]

```bash
kubectl -n short patch deployment api --patch-file ch22/api-db-rw.yaml
kubectl -n short rollout status deploy/api --timeout 180s > /dev/null
curl -s -o /dev/null -w "$F" $H/a1b2c3
kubectl -n short get sl docs-start
kubectl -n short logs deploy/link-controller | grep docs-start | tail -3
curl -s -o /dev/null -w "$F" $H/a1b2c3
```

Secret `db-app`의 `uri`는 `postgresql://short:...@db-rw.short:5432/short`다. Controller가 선언된 링크를 다시 만들기 전에는 404가 나올 수 있다. 교재에서는 첫 조회 전에 이미 링크가 생성됐다. 기존 클릭 수는 이전되지 않는다. 302가 확인되지 않으면 다음 단계로 넘어가지 말고 상태와 로그를 점검한다.

### 6단계: primary Pod의 갑작스러운 종료 [cp-1]

```bash
O=$(kubectl -n short get cluster db -o jsonpath='{.status.currentPrimary}')
kubectl -n short get cluster db
kubectl -n short get pods -l cnpg.io/cluster=db -L cnpg.io/instanceRole
```

격리된 실습 환경에서 백업과 복제 상태를 확인한다. 두 인스턴스 모두 준비되고 O에 현재 primary 이름이 들어 있는지 확인한다. 장애 조치 중에는 최근 쓰기가 유실될 수 있다. 실습 대상이 불확실하거나 다른 작업이 진행 중이면 중단한다.

```bash
bash ch22/failover.sh "$H/a1b2c3"
kubectl -n short get pods -l cnpg.io/cluster=db -L cnpg.io/instanceRole
```

`failover.sh`는 primary Pod를 `--grace-period=1`로 지운 뒤 각 요청 뒤 0.5초를 기다리며 최대 240회 요청해 응답 코드가 바뀐 시각만 찍는다. grace period 없이 지우면 PostgreSQL이 연결 종료를 기다리는 smart shutdown(기본 180초) 때문에 승격이 늦다. 복제는 기본값이 비동기다.

### 6단계 확인: 옛 primary의 재합류 [cp-1]

```bash
kubectl -n short wait --for=condition=Ready cluster/db --timeout 300s
kubectl -n short get pods -l cnpg.io/cluster=db -L cnpg.io/instanceRole
kubectl -n short logs $O -c postgres | grep -o '"msg":"pg_rewind: [^"]*"' \
    | grep -E 'diverged|Done'
kubectl -n short get sl
```

이 예에서 옛 primary는 pg_rewind를 마치고 replica로 합류했다. 두 Pod의 준비 상태와 역할을 확인한다. 클릭 수는 성공한 요청 수와 상태 갱신 시점에 따라 달라진다.

### 정리: ShortLink, Namespace, Operator [cp-1]

실습 전 목록과 아래 결과를 비교한다. 다른 작업과 공유하거나 소유권이 불분명하면 정리를 중단한다.

```bash
kubectl config current-context
kubectl get shortlinks.short.example.com -A
kubectl get clusters.postgresql.cnpg.io -A
kubectl get pvc -A
kubectl get pv
kubectl get crd
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations
```

1. 링크와 DB의 백업 및 복원 가능 여부를 확인한다. Controller와 API가 동작하는 동안 이번 실습용 ShortLink만 개별 정리한다. 링크가 정리되고 finalizer가 제거되는지 확인한다.
2. 실습용 워크로드와 DB의 종료 상태를 확인한다. PVC와 PV의 연결 관계와 회수 정책을 먼저 살핀다. 다른 작업의 자원이 남아 있으면 Namespace를 유지한다.
3. 모든 Namespace에서 관련 사용자 정의 자원과 의존 관계를 확인한다. 기존 설치나 공유 중인 Operator, CRD, Webhook은 보존한다. 실습 전과 CRD 개수가 같아도 이름과 설정을 비교한다.

### 정리: Namespace 밖의 Object와 Image [cp-1, docker-1, worker-1, worker-2]

```bash
kubectl -n traefik get gateway short-gw
kubectl get storageclass
grep -F short.example.com /etc/hosts
ls -ld ch22
ls -ld /srv/nfs/short    # docker-1
sudo crictl images | grep -E 'cloudnative-pg|link-controller'    # 두 워커에서 확인
kubectl get pods -A
```

실습 전 목록과 대조하고 이번에 추가한 매핑만 원복한다. 기존 Gateway, 공유 저장소, 다른 작업의 파일과 이미지는 보존한다. Registry의 api 1.3.0과 link-controller 0.1.0도 유지한다. 기존 서비스가 정상인지 확인한다.

## 자주 만나는 오류

| 증상 | 가능한 원인 | 해결 |
|---|---|---|
| `scale --replicas 0` 직후 지운 ShortLink가 바로 정리된다 | 종료 중인 Controller Pod가 아직 일한다 | `kubectl wait --for=delete pod -l app=link-controller` 뒤에 지운다 |
| Controller 교체나 scale 0이 30초씩 걸린다 | Container의 PID 1은 처리기가 없는 SIGTERM을 무시해 terminationGracePeriodSeconds까지 기다린다 | `controller.py`처럼 SIGTERM 처리기를 둔다 |
| primary Pod를 그냥 지웠는데 3분 동안 승격되지 않는다(`Failing over`) | PostgreSQL smart shutdown이 연결이 끝나기를 기다린다(`smartShutdownTimeout` 180초) | 종료 로그와 연결 상태를 확인한다. 계획된 교체는 switchover를 쓴다 |
| `kubectl delete namespace short`가 3분쯤 걸린다 | 위와 같은 PostgreSQL 종료 대기 | 기다린다 |
| db를 Cluster로 바꾼 직후 Redirect가 404 | 새 db가 비어 있다 | Controller가 다시 조정할 때까지(실패 재시도는 최대 60초 간격) 기다린다 |
| 같은 Tag로 다시 Build한 Controller가 옛 코드로 돈다 | Node에 받아 둔 Image를 쓴다(IfNotPresent) | 새 Tag로 배포하고 실제 Image를 확인한다 |

## 출처

- The Kubernetes Authors. Custom Resources, Extend the Kubernetes API with CustomResourceDefinitions, Versions in CustomResourceDefinitions, Kubernetes API Aggregation Layer, Controllers, Operator pattern, Finalizers, Owners and Dependents, Garbage Collection, Common Expression Language in Kubernetes. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Kubernetes Authors. kubernetes-client/python (v37.0.1). https://github.com/kubernetes-client/python (Apache-2.0)
- CloudNativePG Authors. Installation and upgrades, Supported releases, Architecture, Service management, Automated failover. CloudNativePG Documentation. https://cloudnative-pg.io/documentation/current/ (Apache-2.0)
- The PostgreSQL Global Development Group. pg_rewind. PostgreSQL Documentation. https://www.postgresql.org/docs/current/app-pgrewind.html
