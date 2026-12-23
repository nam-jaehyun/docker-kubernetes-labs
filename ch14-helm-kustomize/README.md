# 14강 Helm과 Kustomize

14강 "따라 해 보기"의 실행 순서다. 같은 short 앱(api, db, web, HTTPRoute)을 개발(Namespace `short-dev`, api 1.1.1 한 개, `dev.short.example.com`)과 운영(`short`, api 1.1.0 두 개, `short.example.com`) 두 환경에 올린다. 먼저 Kustomize의 base와 두 overlay로 Render하고 `apply -k`로 적용해 configMapGenerator의 Hash 이름과 rollout을 본다. 이어 같은 Manifest를 Helm Chart로 바꿔 Release를 설치하고, upgrade, rollback, server-side apply 충돌, Chart에서 뺀 Object의 삭제를 확인한 뒤 Chart를 OCI Registry에 올린다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Node마다 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml`. `1.1.1`은 [ch13-ingress-gateway](../ch13-ingress-gateway/)의 준비 단계로 Build한다 |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버(`/srv/nfs/short`), NFS CSI Driver v4.13.6. StorageClass는 이 폴더의 `storageclass.yaml`로 준비 단계에서 만든다 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/)의 2단계: Gateway API v1.6.3 표준 CRD와 Traefik v3.7.17(NodePort 30081) |
| 도구 (이 강의에서 설치) | [Helm](https://github.com/helm/helm) v4.3.1 (cp-1, `/usr/local/bin/helm`). Kustomize는 kubectl 1.37.2에 들어 있는 v5.8.1을 쓴다 |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `1.1.1`, `nginx:1.29.8`, `postgres:18.6` |

두 환경은 같은 Cluster의 Namespace로 나눈다. Domain은 가상이므로 cp-1의 `/etc/hosts`에 worker-1의 주소로 적는다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml` | 준비 | StorageClass 둘(`short-nfs` Retain, `short-nfs-tmp` Delete) |
| `gateway.yaml` | 준비 | Gateway `short-gw`(ns traefik): listener http 8000 하나, Label `gw: short`인 Namespace의 Route |
| `kustomize/base/` | 1~3 | `api.yaml`, `db.yaml`, `web.yaml`(완성 버전), `route.yaml`(HTTPRoute `short`, sectionName http), `api.env`, `web/`, `kustomization.yaml`(resources와 configMapGenerator 셋) |
| `kustomize/overlays/prod/` | 1~4 | Namespace `short`, Image Tag 1.1.0, api replicas 2 |
| `kustomize/overlays/dev/` | 1~3, 6 | Namespace `short-dev`, Tag 1.1.1, replicas 1, `SHORT_BASE_URL` 병합, 병합 Patch `api-cpu.yaml`(requests cpu 100m), JSON Patch 둘(Host, db의 StorageClass) |
| `chart/short/` | 4~6 | Chart `short` 0.1.0(appVersion 1.1.0): `values.yaml`(운영 값), `values.schema.json`, `templates/`(api, config, db, web, route, `_helpers.tpl`, `NOTES.txt`), `files/`(web 설정 두 파일) |
| `chart/values-dev.yaml` | 4, 6 | 개발 환경 값 |
| `chart/kustomization.yaml` | 6 | `helmCharts`로 `short/`를 Render하고 api의 memory limits를 JSON Patch로 바꾸는 예 |

Chart의 api와 web에는 `checksum/config` annotation이 있어, ConfigMap 내용이 바뀌면 upgrade가 Pod를 교체한다(configMapGenerator의 Hash 이름에 해당).

## 실행 순서

### 준비: Cluster, 입구, 저장소 [cp-1]

전용 실습 Cluster에서만 진행한다. cp-1 홈 폴더의 Bash에서 한 단계씩 실행하고 오류가 나면 중단한다. 현재 접속 대상과 권한을 확인한다. ~/ch14, short와 short-dev Namespace, short-nfs와 short-nfs-tmp StorageClass, traefik의 short-gw가 이미 있거나 gw=short로 연결되는 다른 Namespace가 있으면 중단한다. /etc/hosts 원본을 백업하고 아래 두 이름의 기존 항목이 없는지 확인한다.

```bash
kubectl get nodes
curl -fsS 10.0.1.10:5000/v2/short/api/tags/list
kubectl get gatewayclass
cp -r docker-kubernetes-labs/ch14-helm-kustomize ~/ch14
kubectl apply -f ch14/storageclass.yaml -f ch14/gateway.yaml
echo "10.0.1.31 short.example.com dev.short.example.com" \
    | sudo tee -a /etc/hosts
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, Gateway API CRD와 Traefik은 [ch13](../ch13-ingress-gateway/)의 2단계대로 먼저 만든다(`kubectl apply --server-side -f $G/standard-install.yaml`, `kubectl apply -f ch13/traefik.yaml`). api 1.1.1이 Registry에 없으면 ch13의 준비 단계(`Dockerfile.version`)로 Build해 push한다. `gateway.yaml`은 http listener 하나만 연다.

### 준비: helm 설치와 두 도구의 버전 [cp-1]

Linux amd64 환경의 예다. 기존 helm 설치, 같은 이름의 압축 파일이나 linux-amd64 폴더가 있으면 덮어쓰지 않는다. 다운로드와 체크섬 검증이 모두 성공해야 설치한다.

```bash
V=v4.3.1; U=https://get.helm.sh/helm-$V-linux-amd64.tar.gz
(set -eo pipefail
curl -fsSLO "$U"
curl -fsSL "$U.sha256sum" | sha256sum -c
tar xzf helm-$V-linux-amd64.tar.gz linux-amd64/helm \
    && sudo install linux-amd64/helm /usr/local/bin/
)
helm version --short
kubectl version | grep Kustomize
```

Helm은 공식 Release의 Binary를 sha256 Checksum으로 확인해 설치한다. Kustomize는 kubectl에 들어 있는 버전(`kubectl kustomize`, `kubectl apply -k`)을 쓴다.

### 1단계: base와 overlay Rendering [cp-1]

```bash
K=ch14/kustomize
ls $K/base $K/overlays/dev $K/overlays/prod
kubectl kustomize $K/overlays/prod | grep -c '^kind:'
kubectl kustomize $K/overlays/prod | grep -E '^  name: api-config|image: 10'
```

### 1단계 확인: 두 환경의 차이 [cp-1]

```bash
diff <(kubectl kustomize $K/overlays/prod) \
    <(kubectl kustomize $K/overlays/dev) | grep '^>' | sort | uniq -c
```

### 2단계: 두 환경에 apply -k [cp-1]

명령 인자에 비밀번호가 보일 수 있으므로 다른 사용자와 공유하지 않는 실습 환경에서만 실행하고 실습용 임시 값만 사용한다. 두 Namespace를 새로 만들고 각 Secret 생성이 성공한 뒤에만 배포한다. 실패하면 일부만 적용됐을 수 있으므로 상태를 확인하고 중단한다.

```bash
(set -e
for n in short short-dev; do kubectl create namespace $n; \
    kubectl label namespace $n gw=short; done
for n in short short-dev; do P=$(openssl rand -hex 12); \
    kubectl -n $n create secret generic db-secret --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short; done
kubectl apply -k $K/overlays/prod
kubectl apply -k $K/overlays/dev
for n in short short-dev; do kubectl -n $n rollout status sts/db --timeout=180s; \
    kubectl -n $n rollout status deploy/api --timeout=180s
    kubectl -n $n rollout status deploy/web --timeout=180s; done
)
```

Namespace(Label `gw=short`, Gateway의 allowedRoutes)와 db-secret은 명령으로 만든다. 비밀 값은 overlay와 Chart에 두지 않는다.

### 2단계 확인: Host마다 다른 버전 [cp-1]

두 Route가 연결됐는지 확인하고 진행한다. HTTP 요청으로 확인한 응답의 short_url은 SHORT_BASE_URL을 따른다. HTTPS 연결을 시험한 결과는 아니다. 링크 생성은 각 환경에서 한 번만 실행한다.

```bash
kubectl get pvc -A \
    -o custom-columns=NS:.metadata.namespace,CLASS:.spec.storageClassName
kubectl get httproute -A
H=http://short.example.com:30081; J=http://dev.short.example.com:30081
curl -fsS $H/openapi.json | grep -o '"version":"[^"]*"'
curl -fsS $J/openapi.json | grep -o '"version":"[^"]*"'
curl -fsS -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' $H/links; echo
curl -fsS -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' $J/links; echo
```

### 3단계: 설정 값 바꾸기 [cp-1]

실습용 사본인지 확인한다. kustomization.yaml.bak이 이미 있으면 중단한다. 변경 후 백업과 대조해 SHORT_BASE_URL만 바뀌었는지 확인한 뒤 적용한다.

```bash
kubectl -n short-dev get cm
S=SHORT_BASE_URL=http://dev.short.example.com:30081
sed -i.bak "s#SHORT_BASE_URL=.*#$S#" $K/overlays/dev/kustomization.yaml
kubectl apply -k $K/overlays/dev | grep -E 'api-config|deploy'
kubectl -n short-dev rollout status deploy/api --timeout=120s
kubectl -n short-dev get rs -l app=api
```

`sed`로 개발 overlay의 `SHORT_BASE_URL`을 바꾼다. 복원할 때는 .bak 파일과 현재 파일을 대조하고 본인이 바꾼 값만 되돌린다. 지금은 복원하지 않는다.

### 3단계 확인: Hash 이름과 남은 ConfigMap [cp-1]

새 Pod가 준비되고 요청이 전달되는지 확인한다. 링크 d4e5f6은 한 번만 생성한다.

```bash
kubectl -n short-dev get deploy api -o yaml | grep 'name: api-config'
kubectl -n short-dev get cm | grep api-config
curl -fsS -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/next", "code": "d4e5f6"}' $J/links; echo
```

### 3단계 확인: rollout undo와 다시 apply [cp-1]

직전 ReplicaSet과 해당 ConfigMap이 남아 있는지 확인한다. undo는 파일을 복원하지 않는다. 여기서는 변경된 overlay를 그대로 재적용한다.

```bash
kubectl -n short-dev rollout undo deploy/api
kubectl -n short-dev rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short-dev get deploy api -o yaml | grep 'name: api-config'
kubectl apply -k $K/overlays/dev | grep deployment
kubectl -n short-dev rollout status deploy/api --timeout=120s
kubectl -n short-dev get deploy api -o yaml | grep 'name: api-config'
```

### 4단계: Chart 검사와 Rendering [cp-1]

개발 값 파일의 기본 주소는 여전히 HTTPS다. 마지막 명령은 문자열 two가 정수 제약을 위반해 실패하는 예다.

```bash
helm lint ch14/chart/short
helm template short ch14/chart/short -f ch14/chart/values-dev.yaml \
    | grep -E 'image: "|replicas:|storageClassName|hostnames'
helm template short ch14/chart/short --set api.replicas=two
```

### 4단계 확인: 이미 있는 Object와 설치 [cp-1]

```bash
helm install short ch14/chart/short -n short
```

예상한 소유권 충돌이 맞을 때만 다음 단계로 간다. 설치가 성공했거나 다른 오류가 나면 중단한다. 전환 중 서비스가 중단된다. 실습용 short의 현재 Object와 운영 overlay의 출력이 일치하는지 확인한다. PVC 보존 정책과 연결된 볼륨을 기록하고 필요한 데이터를 백업한다. 다른 자원이 포함되어 있으면 삭제하지 않는다.

```bash
kubectl delete -k $K/overlays/prod
kubectl -n short get pvc,secret -o name
```

Helm은 Label `app.kubernetes.io/managed-by: Helm`과 annotation `meta.helm.sh/release-*`가 없는 같은 이름의 Object를 가져오지 않는다. 이 예에서는 StatefulSet의 기본 보존 정책으로 PVC `data-db-0`이 남고 db-secret은 삭제 목록에 없어 남는다. 기존 볼륨 연결과 db-secret을 확인한 뒤 진행한다.

### 4단계 확인: Release 설치 [cp-1]

```bash
helm install short ch14/chart/short -n short --wait --timeout 3m
helm list -n short
curl -fsS $H/links/a1b2c3; echo
```

### 5단계: upgrade와 rollback [cp-1]

번호는 예시다. 각 rollback 전에 helm history로 실제 복원할 revision을 확인한다. DB 데이터는 rollback으로 복원되지 않는다. 실습용 값에 비밀 정보가 없을 때만 값을 조회한다.

```bash
helm upgrade short ch14/chart/short -n short --set api.tag=1.1.1 \
    --wait --timeout 2m | grep -E "^(STATUS|REVISION)"
curl -s $H/openapi.json | grep -o '"version":"[^"]*"'
helm rollback short 1 -n short --wait --timeout 2m
curl -s $H/openapi.json | grep -o '"version":"[^"]*"'
```

### 5단계 확인: revision 기록 [cp-1]

```bash
helm history short -n short
kubectl -n short get secret -l owner=helm,name=short
helm get values short -n short --revision 2
```

### 5단계 확인: kubectl scale 뒤의 upgrade [cp-1]

```bash
kubectl -n short scale deploy/api --replicas=3
helm upgrade short ch14/chart/short -n short 2>&1
```

실습 전용 api에서 방금 변경한 replicas만 충돌했는지 오류 전체와 관리 주체를 확인한다. --force-conflicts는 다른 변경도 덮어쓸 수 있다. 다른 관리자나 충돌이 있거나 결과가 다르면 중단한다.

```bash
helm upgrade short ch14/chart/short -n short --force-conflicts \
    --wait --timeout 2m | grep REVISION
kubectl -n short get deploy api
```

Helm 4는 새로 설치한 Release를 server-side apply로 적용한다. 다른 관리자(kubectl scale)가 가진 Field를 바꾸려 하면 upgrade가 실패하고 revision이 failed로 남는다.

### 5단계 확인: Chart에서 뺀 Object [cp-1]

경로가 중단된다. 이력에서 정상 상태의 복원 대상(예시 5)을 확인한다. 응답이 예상과 달라도 경로를 복원한 뒤 Route 연결과 실제 응답을 확인한다. 대기 시간은 예시다.

```bash
helm upgrade short ch14/chart/short -n short --set route.enabled=false \
    | grep REVISION
sleep 3; kubectl -n short get httproute
curl -so /dev/null -w "%{http_code}\n" $H/a1b2c3
helm rollback short 5 -n short --wait
curl -so /dev/null -w "%{http_code}\n" $H/a1b2c3
```

### 6단계: Chart를 Registry에 [cp-1]

격리된 실습용 Registry에서만 평문 HTTP를 사용한다. 인증 정보와 비밀 값은 보내지 않는다. 같은 이름의 파일이나 태그가 있으면 덮어쓰지 않는다.

```bash
helm package ch14/chart/short
helm push short-0.1.0.tgz oci://10.0.1.10:5000/charts --plain-http
curl -s 10.0.1.10:5000/v2/charts/short/tags/list; echo

```

패키지 등록과 버전을 확인한다. 개발 서비스가 중단되므로 개발 overlay가 이번 실습용 자원만 포함하는지 확인하고 PVC 보존 정책과 백업을 확인한다. 삭제 후 기존 PVC 연결과 db-secret이 유지됐는지 확인한 뒤 설치한다.

```bash
kubectl delete -k $K/overlays/dev
kubectl -n short-dev get pvc,secret -o name
helm install short-dev oci://10.0.1.10:5000/charts/short \
    --version 0.1.0 --plain-http -n short-dev -f ch14/chart/values-dev.yaml \
    --wait --timeout 3m | grep -E "^(Pulled|STATUS)"
helm list -A
sleep 5; curl -s $J/openapi.json | grep -o '"version":"[^"]*"'
```

실습 Registry는 HTTP라서 `--plain-http`를 준다.

### 6단계 확인: Chart 위에 Kustomize Patch [cp-1]

```bash
grep -v '^#' ch14/chart/kustomization.yaml | grep -E -A3 'helmCharts|patches'
kubectl kustomize --enable-helm ch14/chart \
    | grep -E '^  replicas: 3|memory: 384Mi'
kubectl kustomize --enable-helm ch14/chart | grep -Fc 'meta.helm.sh'
```

`chart/kustomization.yaml`은 `helmCharts`로 `chart/short`를 Render하고, values에 없는 api의 memory limits를 JSON Patch로 384Mi로 바꾼다. Rendering만 하고 적용하지 않는다. 렌더링이 성공한 뒤 마지막 검색에서 일치하는 줄이 없으면 0을 출력하고 grep 종료 상태는 1이다.

### 정리 [cp-1, docker-1]

cp-1에서 실습 Cluster인지 확인하고 두 Release의 리소스와 PVC에 연결된 PV 이름, 회수 정책, NFS 경로를 기록한다. 필요한 데이터를 먼저 백업한다. Namespace를 삭제하면 그 안의 다른 자원도 모두 삭제된다. 아래 조회는 전체 목록이 아니므로 공유 중이거나 대상이 확실하지 않으면 중단한다.

```bash
kubectl config current-context
helm list -A
kubectl -n short get all,pvc
kubectl -n short-dev get all,pvc
kubectl get pv -o wide
kubectl get -f ch14/storageclass.yaml -f ch14/gateway.yaml
```

두 Release와 Namespace가 이번 실습 전용일 때만 아래 단계를 한 줄씩 진행한다. 실패 시 중단한다. StorageClass 둘과 Gateway는 다른 사용자가 없고 실습에서 직접 만든 경우에만 삭제한다.

```bash
helm uninstall short -n short
helm uninstall short-dev -n short-dev
kubectl delete namespace short short-dev
kubectl get pv -o wide
kubectl delete -f ch14/storageclass.yaml -f ch14/gateway.yaml
helm list -A
```

기록과 대조해 남은 실습 전용 미사용 PV만 개별 정리한다. docker-1에서는 공유 폴더를 보존하고 이번 실습의 NFS 데이터만 정리한다. cp-1에서는 /etc/hosts에 직접 추가한 두 이름이 있는 한 줄과 이번에 받은 파일 및 만든 패키지만 정리한다. helm, Registry의 charts/short:0.1.0, Traefik, IngressClass, GatewayClass, Gateway API CRD는 남긴다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| `no matches for Id Deployment.v1.apps/api.[noNs]` | base Object에는 `namespace: short`가 있는데 병합 Patch에는 없어 대상을 찾지 못한다 | patches 항목에 `target: {kind: Deployment, name: api}`를 적는다 |
| `exists and cannot be imported into the current release: invalid ownership metadata` | kubectl이나 다른 Release가 만든 같은 이름의 Object가 있다 | 기존 소유자를 확인하고 Namespace나 이름을 분리한다. 다른 배포의 자원은 지우거나 인수하지 않는다 |
| `UPGRADE FAILED: conflict occurred ... conflict with "kubectl" with subresource "scale"` | kubectl scale로 바꾼 replicas를 Helm의 server-side apply가 덮지 않는다 | 필드 관리 주체를 확인하고 합의한 값을 values와 실제 설정에 맞춘다 |
| `security; file '.../values.yaml' is not in or below` | helmCharts의 Chart가 kustomization.yaml 폴더 밖에 있다 | `helmGlobals.chartHome`을 그 폴더 안으로 둔다 |
| `rollout undo`의 `Warning: ... previously managed with 'kubectl apply'` | undo는 last-applied 기록을 바꾸지 않아, 다음 apply가 overlay의 버전으로 되돌린다 | 되돌릴 때는 overlay를 고쳐 `apply -k` 한다 |
| Route를 뺀 뒤에도 잠시 302 | Traefik이 Route 삭제를 반영하기 전이다 | 몇 초 기다린 뒤 요청한다 |

## 출처

- The Kubernetes Authors. Declarative Management of Kubernetes Objects Using Kustomize, Server-Side Apply, ConfigMaps. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Kubernetes SIG CLI. Kustomization File Reference. https://kubectl.docs.kubernetes.io/references/kustomize/kustomization/
- Helm Authors. Charts, Chart Template Guide, Values Files, Helm Commands, Use OCI-based Registries, Helm 4 Overview, Version Support Policy. https://helm.sh/docs/
