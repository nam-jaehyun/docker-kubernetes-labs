# 13강 Ingress와 Gateway API

13강 "따라 해 보기"의 실행 순서다. web Service를 ClusterIP로 바꿔 바깥 입구를 닫고, Ingress와 Gateway API를 모두 읽는 Traefik 한 개를 NodePort(30081, 30443)로 연다. 같은 규칙(`/links`는 api, 나머지는 web, `api.short.example.com`은 api)을 먼저 Ingress로 적어 경로별 대상, IngressClass, Prefix 해석, 자체 서명 인증서의 TLS 종료와 교체를 확인한다. 이어 Gateway와 HTTPRoute로 옮겨 Namespace Label과 listener 상태를 보고, weight 90:10과 Header 조건으로 api 1.1.1에 요청을 나눈 뒤 http를 https로 돌려보낸다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Node마다 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버(`/srv/nfs/short`), NFS CSI Driver v4.13.6, snapshot-controller. StorageClass는 이 폴더의 `storageclass.yaml`로 1단계에서 만든다 |
| add-on (이 강의에서 설치) | [Gateway API](https://github.com/kubernetes-sigs/gateway-api) v1.6.3 표준 채널 CRD, [Traefik](https://github.com/traefik/traefik) v3.7.17 (`traefik.yaml`, Helm 없이). 정리 단계에서 남긴다 |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `1.1.1`(준비 단계에서 Build), `traefik:v3.7.17`, `nginx:1.29.8`, `postgres:18.6` |
| 도구 | cp-1의 curl 8.5(`%header{}` 형식), OpenSSL 3.0.13 (Ubuntu 24.04 기본) |

LoadBalancer의 외부 주소를 줄 Controller(Cloud, MetalLB)가 없어도 되도록 Traefik을 NodePort로 연다. Domain short.example.com은 가상이므로 cp-1의 `/etc/hosts`에 worker-1의 주소로 적고, 인증서는 자체 서명으로 만든다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `Dockerfile.version` | 준비 | 1.1.0 Image에서 버전 문자열만 바꾼 Image(`--build-arg VERSION=1.1.1`) |
| `storageclass.yaml`, `db.yaml` | 1 | StorageClass 둘과 db(Headless Service + StatefulSet) |
| `api-config-v1.yaml`, `api.yaml` | 1 | ConfigMap과 api 완성 버전(Probe, preStop, requests) |
| `web.yaml`, `web/` | 1 | web Deployment(nginx 1.29.8, 첫 화면과 api로 넘기는 설정)와 ClusterIP Service. `web/`의 두 파일로 ConfigMap `web-nginx`, `web-html`을 만든다 |
| `traefik.yaml` | 2 | Namespace traefik, ServiceAccount, ClusterRole(Ingress, Gateway API, Service, EndpointSlice, Secret 읽기와 status 쓰기), Deployment(entryPoint web 8000, websecure 8443 + `http.tls`, 두 provider, `/ping` Probe, 비root), NodePort Service(30081, 30443), IngressClass `traefik`, GatewayClass `traefik` |
| `ingress.yaml` | 3 | Ingress `short`: short.example.com의 Prefix `/links` → api:8000, Prefix `/` → web:80, api.short.example.com → api:8000 |
| `ingress-tls.yaml` | 4 | `ingress.yaml`에 `tls`(두 Host, Secret `short-tls`)를 더한 버전 |
| `gateway.yaml` | 5 | Gateway `short-gw`(ns traefik): listener http 8000, https 8443(Terminate, `short-tls`), allowedRoutes는 Label `gw: short`인 Namespace |
| `route.yaml` | 5 | HTTPRoute `short`(PathPrefix `/links` → api, `/` → web)와 `short-api`(api.short.example.com → api), sectionName https |
| `gw.jsonpath`, `route.jsonpath` | 5~7 | listener마다 붙은 Route 수와 조건, Route의 parent마다 조건을 한 줄로 |
| `api-canary.yaml` | 6 | Deployment `api-canary`(1.1.1 × 1)와 Service `api-canary` |
| `route-canary.yaml` | 6 | `short-api`에 Header 조건(`X-Canary: always` → api-canary)과 weight 90:10을 더한 버전 |
| `count.sh` | 6 | api.short.example.com에 N번 요청해 응답한 버전을 센다 |
| `route-redirect.yaml` | 7 | http listener에 붙는 HTTPRoute `to-https`: RequestRedirect(https, 30443, 301) |

## 실행 순서

### 준비: Cluster, Registry, Canary Image [cp-1, docker-1]

```bash
kubectl get nodes
docker image ls 10.0.1.10:5000/short/api:1.1.1    # docker-1
curl -fsS 10.0.1.10:5000/v2/short/api/tags/list    # docker-1
```

격리된 실습 환경에서 cp-1과 docker-1의 ~/ch13이 모두 아직 존재하지 않는 경로인지 확인한다. 경로가 이미 있거나 로컬 또는 Registry에 1.1.1 태그가 있으면 덮어쓰지 않고 중단한다. 조회에 실패하거나 1.1.0이 없을 때도 중단한다.

```bash
cp -r docker-kubernetes-labs/ch13-ingress-gateway ~/ch13    # docker-1
I=10.0.1.10:5000/short/api:1.1.1    # docker-1
docker build -q --build-arg VERSION=1.1.1 -t $I \
    -f ch13/Dockerfile.version ch13 > /dev/null && docker push -q $I    # docker-1
curl -s 10.0.1.10:5000/v2/short/api/tags/list    # docker-1
cp -r docker-kubernetes-labs/ch13-ingress-gateway ~/ch13
```

db는 [ch12-stateful-storage](../ch12-stateful-storage/)의 StatefulSet과 StorageClass를 그대로 쓴다. ch12의 준비 단계(docker-1의 NFS 서버, NFS CSI Driver, snapshot-controller)를 먼저 실행해 둔다. api 1.1.1은 1.1.0에서 버전 문자열만 바꾼 Image다.

### 1단계: short 앱 띄우기 [cp-1]

```bash
kubectl config current-context
kubectl get namespace short
kubectl get storageclass -o yaml
```

실습 Cluster이고 short가 NotFound일 때만 진행한다. short-nfs와 short-nfs-tmp가 모두 없으면 새로 만든다. 두 개 모두 12강에서 직접 만들었고 ch13/storageclass.yaml과 설정이 같다면 재사용하고 아래 storageclass.yaml 적용을 건너뛴다. 일부만 있거나 다르면 중단한다. 생성과 배포는 한 단계씩 실행하고 실패하면 중단한다.

```bash
kubectl create namespace short
P=$(openssl rand -hex 12) &&
printf '%s\n' "POSTGRES_PASSWORD=$P" \
    "SHORT_DB_URL=postgresql://short:$P@db:5432/short" |
    kubectl -n short create secret generic db-secret --from-env-file=/dev/stdin
unset P
```

비밀번호 생성과 Secret 생성이 모두 성공한 경우에만 다음 단계로 넘어간다.

```bash
# 두 Class가 모두 없을 때만 다음 한 줄을 적용한다.
kubectl apply -f ch13/storageclass.yaml
kubectl apply -f ch13/db.yaml
kubectl -n short create configmap web-nginx --from-file=ch13/web/default.conf
kubectl -n short create configmap web-html --from-file=ch13/web/html/index.html
kubectl -n short rollout status sts/db --timeout=180s > /dev/null
kubectl apply -f ch13/api-config-v1.yaml -f ch13/api.yaml -f ch13/web.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
kubectl -n short rollout status deploy/web --timeout=120s > /dev/null
kubectl -n short get deploy,sts
```

### 1단계 확인: 입구가 없는 Service [cp-1]

```bash
kubectl -n short get svc
curl -sS -m 5 http://10.0.1.31:30080/
kubectl get node worker-1 -o wide
grep -F short.example.com /etc/hosts
```

30080 접속 실패는 이 구성에서 예상한 결과다. 실습용 cp-1에서 worker-1의 주소가 예시와 같은지 확인한다. 두 이름 중 하나라도 파일에 있으면 추가하지 않는다. 이미 두 이름 모두 올바르게 연결돼 있으면 조회만 하고, 일부만 있거나 충돌하면 중단한다. 새로 추가할 때는 원본을 백업하고 이번에 추가한 줄을 기록한다.

```bash
echo "10.0.1.31 short.example.com api.short.example.com" \
    | sudo tee -a /etc/hosts
getent hosts short.example.com
getent hosts api.short.example.com
```

이 강의부터 web Service는 ClusterIP다. 운영에서는 `/etc/hosts` 대신 DNS Record가 이름을 입구 주소로 푼다. Node 주소는 아무 Node나 써도 된다(NodePort는 모든 Node에서 열린다).

### 2단계: Gateway API CRD와 Traefik 설치 [cp-1]

전용 실습 Cluster에서 기존 Gateway API CRD, Traefik 자원과 NodePort 30081·30443 사용 여부를 확인한다. 기존 설치가 있거나 충돌이 예상되면 중단한다. 각 단계가 성공하고 Traefik 배포가 완료된 뒤에만 진행한다.

```bash
G=https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.3
kubectl apply --server-side -f $G/standard-install.yaml
kubectl get crd -o name | grep -F gateway.networking | cut -d/ -f2
kubectl apply -f ch13/traefik.yaml
kubectl -n traefik rollout status deploy/traefik --timeout=120s > /dev/null
```

Gateway API v1.6.3의 표준 채널(`standard-install.yaml`)은 Traefik v3.7이 지원하는 버전이다. `--server-side`로 적용한다. `traefik.yaml`은 Helm 없이 Namespace, ServiceAccount, RBAC, Deployment, NodePort Service(30081, 30443), IngressClass, GatewayClass를 한 파일에 담았다. 뒤 강의에서도 쓰므로 정리 단계에서 지우지 않는다.

### 2단계 확인: Controller와 두 Class [cp-1]

```bash
kubectl -n traefik get pods,svc
kubectl get ingressclass
kubectl wait --for=condition=Accepted gatewayclass/traefik --timeout=60s
kubectl get gatewayclass
curl -s http://short.example.com:30081/
```

### 3단계: Ingress 적용과 링크 만들기 [cp-1]

```bash
kubectl apply -f ch13/ingress.yaml
sleep 3; kubectl -n short get ingress
H=http://short.example.com:30081
curl -s -H 'Content-Type: application/json' -w ' %{http_code}\n' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' \
    $H/links
```

### 3단계 확인: 경로마다 받는 Service [cp-1]

```bash
F='%{http_code} %header{server} %{redirect_url}\n'
for p in / /a1b2c3 /links/a1b2c3; do echo -n "$p  "; \
    curl -so /dev/null -w "$F" $H$p; done
curl -s $H/ | grep title
curl -s http://api.short.example.com:30081/links/a1b2c3; echo
curl -so /dev/null -w "$F" -H 'Host: www.example.org' $H/
```

`F`는 상태 코드, 응답의 Server Header(nginx는 web, uvicorn은 api), Location을 한 줄로 찍는 curl 형식이다.

### 3단계 확인: IngressClass와 Prefix의 해석 [cp-1]

실습용 short Ingress가 ch13/ingress.yaml과 일치하고 nginx Class 및 다른 Ingress Controller가 없는 경우에만 시험한다. 3초는 예시다. 결과가 다르더라도 변경한 규칙을 원래 파일로 복원하고 /의 200 응답을 확인한다.

```bash
curl -so /dev/null -w "$F" $H/linksx
kubectl -n short patch ingress short -p '{"spec":{"ingressClassName":"nginx"}}'
sleep 3; curl -so /dev/null -w "$F" $H/
kubectl apply -f ch13/ingress.yaml
sleep 3; curl -so /dev/null -w "$F" $H/
```

Traefik의 Ingress는 기본값이 글자 단위 Prefix라 `/links`가 `/linksx`에도 맞는다. Kubernetes의 정의대로 `/` 단위로 맞추려면 Traefik에 `--providers.kubernetesIngress.strictPrefixMatching`을 준다.

### 4단계: 자체 서명 인증서와 TLS Secret [cp-1]

개인 키는 암호화되지 않으므로 실습 전용 계정의 비공개 경로에만 두고 공유하지 않는다. t30.key, t30.crt 또는 short Namespace의 short-tls가 이미 있으면 중단한다. 교재와 달리 30일 파일은 t30이라는 이름으로 분리한다. 생성에 실패하거나 SAN에 두 이름이 모두 들어 있지 않으면 중단한다.

```bash
umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
    -subj /CN=short.example.com -keyout t30.key -out t30.crt \
    -addext subjectAltName=DNS:short.example.com,DNS:api.short.example.com
openssl x509 -in t30.crt -noout -ext subjectAltName -enddate
kubectl -n short create secret tls short-tls --cert=t30.crt --key=t30.key
kubectl -n short get secret short-tls
kubectl apply -f ch13/ingress-tls.yaml
sleep 3; kubectl -n short get ingress
```

### 4단계 확인: HTTPS로 요청하기 [cp-1]

```bash
T=https://short.example.com:30443
curl -sS $T/a1b2c3
curl -sS --cacert t30.crt -o /dev/null -w "$F" $T/a1b2c3
curl -so /dev/null -w "$F" $H/a1b2c3
```

Traefik은 Ingress의 `tls` 항목만으로는 라우터에 TLS를 켜지 않는다. `traefik.yaml`의 `--entryPoints.websecure.http.tls`가 8443으로 온 요청을 TLS로 받게 한다. `-k`(검증 끄기) 대신 `--cacert`로 그 인증서를 믿게 한다.

### 4단계 확인: 인증서 교체 [cp-1]

short.key 또는 short.crt가 이미 있으면 중단한다. 직전 단계에서 직접 만든 실습용 Secret만 교체한다. 오류가 나면 중단하며 30일 파일은 보존한다. 5초는 예시다. 새 연결에서 만료일과 인증서 검증 결과를 확인한다.

```bash
openssl s_client -connect short.example.com:30443 < /dev/null 2> /dev/null \
    | openssl x509 -noout -enddate
umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 90 \
    -subj /CN=short.example.com -keyout short.key -out short.crt \
    -addext subjectAltName=DNS:short.example.com,DNS:api.short.example.com
kubectl -n short create secret tls short-tls --cert=short.crt --key=short.key \
    --dry-run=client -o yaml | kubectl replace -f -
sleep 5
openssl s_client -connect short.example.com:30443 < /dev/null 2> /dev/null \
    | openssl x509 -noout -enddate
curl -sS --cacert short.crt -o /dev/null -w "$F" $T/a1b2c3
```

### 5단계: Gateway와 HTTPRoute [cp-1]

실습 전용 Ingress인지 확인하고 ch13/ingress-tls.yaml로 복구할 수 있는지 확인한다. traefik의 short-tls 또는 short-gw, short의 HTTPRoute short 또는 short-api가 이미 있으면 중단한다. 90일 인증서와 키를 사용한다. 전환 중에는 접속이 일시 중단된다.

```bash
kubectl -n short delete ingress short
kubectl -n traefik create secret tls short-tls --cert=short.crt --key=short.key
kubectl apply -f ch13/gateway.yaml; sleep 3
kubectl -n traefik get gateway
kubectl apply -f ch13/route.yaml; sleep 3
kubectl -n short get httproute short -o jsonpath-file=ch13/route.jsonpath
```

Gateway의 `certificateRefs`는 같은 Namespace(traefik)의 Secret을 가리키므로 인증서를 traefik Namespace에 한 벌 더 만든다.

### 5단계 확인: Namespace에 Label을 달면 [cp-1]

실습용 short에 연결을 허용할 Route만 있는지 확인한다. Label 추가 후 https에 두 Route가 연결될 때까지 기다린다.

```bash
kubectl label namespace short gw=short; sleep 3
kubectl -n short get httproute short -o jsonpath-file=ch13/route.jsonpath
kubectl -n traefik get gateway short-gw -o jsonpath-file=ch13/gw.jsonpath
for p in / /a1b2c3 /links/a1b2c3 /linksx; do echo -n "$p  "; \
    curl -sS --cacert short.crt -o /dev/null -w "$F" $T$p; done
```

### 5단계 확인: listener의 port가 틀리면 [cp-1]

HTTPS가 중단되므로 전용 실습 Gateway에서만 진행한다. 변경 전 gateway.yaml이 현재 설정과 일치하고 https 포트가 8443인지 확인한다. 시험 결과와 관계없이 원본을 다시 적용한다. 복원 후 두 Route가 연결될 때까지 기다리고 앞 단계의 HTTPS 요청을 다시 확인한다.

```bash
sed 's/port: 8443/port: 443/' ch13/gateway.yaml | kubectl apply -f -; sleep 3
kubectl -n traefik get gateway
kubectl -n traefik get gateway short-gw -o jsonpath-file=ch13/gw.jsonpath
kubectl apply -f ch13/gateway.yaml; sleep 3
kubectl -n traefik get gateway short-gw -o jsonpath-file=ch13/gw.jsonpath
```

Traefik에서 listener의 port는 entryPoint의 포트(8000, 8443)와 같아야 한다.

### 6단계: weight 90:10과 Header 조건 [cp-1]

배포가 완료되고 Route 변경이 반영된 뒤 집계한다. weight는 목표 비율이므로 실제 건수는 달라질 수 있다. 버전별 합계가 요청 수와 다르면 비율을 판단하기 전에 응답과 버전 추출 결과를 확인한다.

```bash
kubectl apply -f ch13/api-canary.yaml
kubectl -n short rollout status deploy/api-canary --timeout=120s > /dev/null
kubectl apply -f ch13/route-canary.yaml; sleep 3
bash ch13/count.sh 1000
bash ch13/count.sh 20 'X-Canary: always'
```

`count.sh N [Header]`는 api.short.example.com의 `/openapi.json`을 N번 불러 응답한 버전(`info.version`)을 센다.

### 6단계 확인: weight를 0으로 [cp-1]

short-api의 두 번째 규칙에서 두 번째 대상이 api-canary인지 확인한다. 순서가 다르면 아래 변경을 중단한다. 변경 후 200건은 전용 Header 없이 보낸다. 첫 규칙은 그대로여서 X-Canary: always 요청은 여전히 1.1.1로 간다.

```bash
kubectl -n short patch httproute short-api --type=json \
    -p '[{"op": "replace", "path": "/spec/rules/1/backendRefs/1/weight", "value": 0}]'
sleep 3; kubectl -n short get httproute short-api \
    -o jsonpath='{range .spec.rules[1].backendRefs[*]}{.name}={.weight} {end}'; echo
bash ch13/count.sh 200
```

### 7단계: http를 https로 돌려보내기 [cp-1]

short.example.com에서 규칙 적용 후 /a1b2c3은 301과 이동 주소만 확인한다. /links/a1b2c3은 이동 주소를 한 번 따라가 HTTPS에서 200을 확인한다. 404가 나오면 Host와 경로, Route와 listener 상태, 앱 로그를 대조한다.

```bash
curl -so /dev/null -w "$F" $H/a1b2c3
kubectl apply -f ch13/route-redirect.yaml; sleep 3
curl -so /dev/null -w "$F" $H/a1b2c3
curl -sSL --cacert short.crt -o /dev/null \
    -w '%{num_redirects} %{http_code} %{url_effective}\n' $H/links/a1b2c3
kubectl -n traefik get gateway short-gw -o jsonpath-file=ch13/gw.jsonpath
```

### 정리 [cp-1, docker-1]

먼저 실습 Cluster인지 확인한다. 아래 목록은 일부 자원만 보여 준다. short 전체와 traefik의 short-gw 및 short-tls가 이번 실습 전용인지 확인하고 필요한 데이터를 백업한다. PVC에 연결된 PV 이름과 회수 정책을 기록한다.

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl get pv -o wide
kubectl -n traefik get gateway/short-gw secret/short-tls
```

다음 단계에서는 short 안의 모든 자원과 지정한 Gateway 및 인증서가 삭제된다. 공유 중인 자원이 있거나 대상 또는 백업이 불확실하면 중단한다.

```bash
kubectl delete namespace short
kubectl -n traefik delete gateway/short-gw secret/short-tls
```

아래 명령은 남은 자원을 조회한다. 기록한 이름과 기존 Claim을 대조한다. 다른 강의나 사용자가 쓰는 PV, StorageClass, 인증서, 공유 폴더는 보존한다. 이번 실습에서 만든 미사용 자원과 직접 추가한 hosts 줄 및 전용 파일만 골라 정리한다. Traefik, IngressClass, GatewayClass, Gateway API CRD는 남긴다.

```bash
kubectl get pv -o wide
kubectl get storageclass short-nfs short-nfs-tmp
sudo ls -la /srv/nfs/short    # docker-1
grep -F short.example.com /etc/hosts
ls -l t30.crt t30.key short.crt short.key
kubectl -n traefik get deploy traefik
```

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| 30443의 HTTPS 요청이 `404 page not found` | Traefik은 Ingress의 `tls` 항목만으로 라우터에 TLS를 켜지 않는다(인증서만 읽는다) | entryPoint에 `--entryPoints.websecure.http.tls`를 준다(`traefik.yaml`). Ingress마다 annotation `traefik.ingress.kubernetes.io/router.tls: "true"`를 달아도 된다 |
| `/linksx`가 api로 간다 | Traefik Ingress의 Prefix는 기본값이 글자 단위다 | `--providers.kubernetesIngress.strictPrefixMatching`을 준다. Gateway API의 PathPrefix는 처음부터 `/` 단위다 |
| `ingressClassName`이 다른 Ingress가 404 | 그 이름의 IngressClass를 읽는 Controller가 없다 | `kubectl get ingressclass`의 이름을 쓴다 |
| HTTPRoute가 `Accepted=False (NotAllowedByListeners)` | Namespace의 Label이 listener의 allowedRoutes selector와 다르다 | `kubectl label namespace short gw=short` |
| Gateway는 `PROGRAMMED True`인데 https만 응답이 없음 | listener의 port가 Traefik의 entryPoint 포트와 다르다(`PortUnavailable`) | listener마다 상태를 본다(`gw.jsonpath`). port는 8443 |
| GatewayClass의 ACCEPTED가 `Unknown` | Traefik이 막 떠서 아직 status를 쓰지 않았다 | `kubectl wait --for=condition=Accepted gatewayclass/traefik` |
| `curl: (60) SSL certificate problem: self-signed certificate` | 클라이언트가 자체 서명 인증서를 모른다 | 교체 전에는 `--cacert t30.crt`, 교체 후에는 `--cacert short.crt`로 검증한다. `-k`는 검증을 끄므로 쓰지 않는다 |

## 출처

- The Kubernetes Authors. Ingress Controllers, Gateway API, Service, Secrets. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Kubernetes SIG Network. Gateway API (v1.6.3), HTTPRoute, Roles and Personas. https://gateway-api.sigs.k8s.io/ (Apache-2.0)
- Traefik Labs. Traefik (v3.7.17), Kubernetes Ingress and Gateway API providers. https://doc.traefik.io/traefik/ (MIT)
- Kubernetes SIG Network and Security Response Committee (2025). Ingress NGINX Retirement: What You Need to Know. Kubernetes Blog.
