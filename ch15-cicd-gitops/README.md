# 15강 CI/CD와 GitOps

15강 "따라 해 보기"의 실행 순서다. docker-1에 Git 서버(Gitea)와 runner를 두고, 앱 저장소 `short/api`에 push하면 Pipeline이 Image를 Build하고 시험해 Registry에 올린 뒤 배포 저장소 `short/deploy`의 개발 overlay Tag를 고친다. Cluster에는 Argo CD를 설치해, 배포 저장소의 overlay를 개발(`short-dev`, 자동 동기화)과 운영(`short`, 사람이 Sync) 두 환경에 맞춘다. 이어 같은 Image를 운영으로 승격하고, Drift와 selfHeal, prune, 잘못된 Tag와 git revert, OCI Chart Source를 확인한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Node마다 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: docker-1의 `registry:3`, 각 Node의 `hosts.toml`. Registry에 `short/api:1.1.0`, `1.1.1`([ch13](../ch13-ingress-gateway/) 준비 단계) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/)의 2단계: Gateway API v1.6.3 표준 CRD와 Traefik v3.7.17(NodePort 30081) |
| Chart | [ch14-helm-kustomize](../ch14-helm-kustomize/)의 6단계로 올린 `oci://10.0.1.10:5000/charts/short` 0.1.0 (7단계), cp-1의 helm v4.3.1 |
| 도구 (이 강의에서 설치) | docker-1: Gitea 28.3.0(`gitea/gitea:28.3.0`), [Gitea runner](https://gitea.com/gitea/runner) v5.3.0. cp-1: [Argo CD](https://github.com/argoproj/argo-cd) v3.6.0(`install.yaml`, non-HA)과 argocd CLI v3.6.0 |
| Image | Pipeline이 만드는 `10.0.1.10:5000/short/api:<Commit 7자리>`, 승격 Tag `1.1.2`, `nginx:1.29.8`, `postgres:18.6` |

docker-1에는 Docker Engine과 git이 있어야 한다(ch01, ch05). Domain은 가상이므로 cp-1의 `/etc/hosts`에 worker-1의 주소로 적는다. Gitea Token은 `~/.gitea-token`에만 두고 화면이나 저장소에 적지 않는다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `gateway.yaml` | 준비 | StorageClass 둘과 Gateway `short-gw`(http listener 하나) |
| `gitea-runner.service` | 준비 | docker-1에서 runner를 서비스로 실행하는 systemd Unit |
| `api-repo/.gitea/workflows/image.yaml` | 1~4 | Pipeline: checkout, build, test, push, deploy-dev. `uses:` 없이 `run:`만 쓴다 |
| `api-repo/ci/smoke.sh` | 1~4 | Build한 Image를 띄워 `/healthz`, 링크 생성, 302 Redirect를 확인하는 Test |
| `deploy-repo/` | 1~6 | 배포 저장소의 첫 내용: Kustomize `base/`와 `overlays/dev`(short-dev), `overlays/prod`(short) |
| `ci-wait.sh` | 1~4 | Commit의 Pipeline이 끝날 때까지 기다려 결과와 단계별 결과를 찍는다 |
| `argocd/app-dev.yaml` | 3~6 | Application `short-dev`: overlays/dev, automated(prune, selfHeal) |
| `argocd/app-prod.yaml` | 3~5 | Application `short-prod`: overlays/prod, 자동 동기화 없음 |
| `argocd/oci-repo.yaml`, `argocd/app-chart.yaml` | 7 | OCI Helm 저장소 Secret과 Chart short 0.1.0을 쓰는 Application `short-chart` |

앱 저장소의 코드는 [ch03-network-volume-compose/app/](../ch03-network-volume-compose/app/)(1.1.0)을 복사해 쓴다. 4단계의 1.1.2는 버전 문자열만 바꾼 Commit이다.

## 실행 순서

### 준비: Cluster, 입구, 저장소 [cp-1]

```bash
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list
cp -r docker-kubernetes-labs/ch15-cicd-gitops ~/ch15
kubectl apply -f ch15/storageclass.yaml -f ch15/gateway.yaml
echo "10.0.1.31 short.example.com dev.short.example.com \
    chart.short.example.com" | sudo tee -a /etc/hosts
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, Gateway API CRD와 Traefik은 [ch13](../ch13-ingress-gateway/)의 2단계대로 먼저 만든다(`kubectl apply --server-side -f $G/standard-install.yaml`, `kubectl apply -f ch13/traefik.yaml`). 7단계는 [ch14](../ch14-helm-kustomize/)의 6단계로 Registry에 올린 Chart `charts/short:0.1.0`을 쓴다(`helm package`, `helm push ... --plain-http`). Registry에 api 1.1.1이 없으면 ch13의 준비 단계로 Build한다.

### 준비: docker-1의 Git 서버 [docker-1]

다른 사용자가 접속할 수 없는 폐쇄된 전용 실습 환경에서만 진행한다. Host에서 실행하는 runner는 사용자 파일과 Docker에 접근할 수 있다. 다른 자격 증명이나 개인 자료가 있는 서버는 사용하지 않는다. 실습용 Gitea를 새로 만들고 외부 접속과 임의 가입을 차단한다. 기존 gitea-data, ~/.gitea-token 또는 같은 이름의 실습 디렉터리가 있으면 덮어쓰지 말고 중단한다. Bash에서 한 단계씩 진행하며 오류가 나면 다음 단계로 넘어가지 않는다. 일반 계정 short의 새 실습용 비밀번호는 이후 Gitea 로그인에도 필요하다. 프로세스 인자에 비밀번호가 잠시 포함되므로 공유 환경에서는 이 절차를 사용하지 않는다.

```bash
docker pull -q gitea/gitea:28.3.0
docker run -d --name gitea --restart unless-stopped -p 3000:3000 \
    -v gitea-data:/data -e GITEA__security__INSTALL_LOCK=true \
    -e GITEA__server__ROOT_URL=http://10.0.1.10:3000/ \
    -e GITEA__server__DISABLE_SSH=true gitea/gitea:28.3.0 > /dev/null
until curl -sf localhost:3000/api/v1/version; do sleep 2; done; echo
set +x; read -rsp "Lab password: " GP; echo
docker exec -u git gitea gitea admin user create --username short \
    --password "$GP" --email short@example.com --must-change-password=false
unset GP
(umask 077; set -C; docker exec -u git gitea \
    gitea admin user generate-access-token -u short -t lab \
    --scopes write:repository,write:user --raw > ~/.gitea-token)
wc -c < ~/.gitea-token
```

Gitea를 Container 하나로 띄운다. 비밀번호는 만들 때만 Shell 변수에 두고, 접근 Token은 `~/.gitea-token`(권한 600)에만 둔다. Token 값을 화면이나 파일 밖에 찍지 않는다.

### 준비: runner 등록 [docker-1]

```bash
V=5.3.0; U=https://gitea.com/gitea/runner/releases/download/v$V
F=gitea-runner-$V-linux-amd64; curl -sLO $U/$F.xz \
    && curl -sL $U/$F.xz.sha256 | sha256sum -c
# Checksum이 OK일 때만 다음 줄을 실행한다.
xz -d $F.xz && sudo install $F /usr/local/bin/gitea-runner
gitea-runner -v
RT=$(docker exec -u git gitea gitea actions generate-runner-token)
mkdir -p runner && (cd runner && gitea-runner register --no-interactive \
    --token $RT --instance http://10.0.1.10:3000 --name docker-1 \
    --labels docker-1:host); unset RT
cp -r docker-kubernetes-labs/ch15-cicd-gitops ~/ch15
sudo cp ch15/gitea-runner.service /etc/systemd/system/ \
    && sudo systemctl enable --now gitea-runner
sleep 3; systemctl is-active gitea-runner
```

Gitea runner를 sha256으로 확인해 설치하고, 등록 Token으로 등록한다. Label `docker-1:host`는 job을 docker-1 Host에서 바로 실행한다(사용자 ubuntu, docker 그룹). 서비스 파일은 이 폴더의 `gitea-runner.service`.

### 1단계: 두 저장소와 CI의 Token [docker-1]

```bash
G=http://10.0.1.10:3000
for r in api deploy; do
    printf "Authorization: token %s\n" "$(cat ~/.gitea-token)" |
    curl -sS -o /dev/null -w "$r %{http_code}\n" -H @- \
        -H 'Content-Type: application/json' -d "{\"name\":\"$r\"}" \
        "$G/api/v1/user/repos"; done
# api와 deploy 모두 응답 코드 201 확인
# short/api의 Actions secret에 DEPLOY_TOKEN 등록
# 배포용 Token은 저장소 생성용과 분리한다
# 아래 설정은 현재 실습 셸에서만 적용한다
export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=credential.helper
export GIT_CONFIG_VALUE_0=''
export GIT_CONFIG_KEY_1=user.name GIT_CONFIG_VALUE_1=short
export GIT_CONFIG_KEY_2=user.email GIT_CONFIG_VALUE_2=short@example.com
```

저장소 `short/api`(앱 코드, Pipeline)와 `short/deploy`(Kustomize base와 overlay)를 만든다. 앱 저장소의 Actions secret `DEPLOY_TOKEN`은 Pipeline이 배포 저장소에 push할 때 쓴다. short로 로그인해 저장소 생성용과 별개로 배포용 Token을 발급하고 앱 저장소의 Actions 설정에서 등록한다. 이 실습에서는 두 저장소를 모두 공개 읽기로 두고 외부 네트워크 접근을 차단한다. Workflow 수정 권한은 신뢰하는 실습자에게만 준다. 기존 인증 파일은 덮어쓰지 않는다. Git이 인증을 요청하면 사용자 short와 실습용 Token을 암호 입력란에 입력한다. 이 예의 HTTP는 격리된 전용 환경에서만 사용한다. 실습 종료 후 셸을 닫고 실습용 Token을 폐기한다.

### 1단계: 배포 저장소 올리기 [docker-1]

```bash
cp -r ch15/deploy-repo deploy && find deploy -name kustomization.yaml
git -C deploy init -q -b main && git -C deploy add . \
    && git -C deploy commit -qm "base and overlays"
git -C deploy remote add origin $G/short/deploy.git
git -C deploy push -q -u origin main
grep -H newTag deploy/overlays/*/kustomization.yaml
```

### 1단계: 앱 저장소와 첫 Pipeline [docker-1]

15강 6쪽 예제의 전체 파일은 `api-repo/.gitea/workflows/image.yaml`이다. 복사할 때 숨김 폴더 .gitea도 포함한다. runner와 Gitea가 같은 docker-1에 있고 두 저장소를 인증 없이 읽을 수 있는 격리된 실습 환경을 전제로 한다. 다른 사용자가 쓸 수 없는 전용 환경에서 검토한 main Commit만 한 번에 하나씩 실행한다. DEPLOY_TOKEN은 개발 배포에 필요한 최소 권한으로 제한한다. 기존 Tag와 앞 일곱 자리가 겹치면 중단한다.

```bash
mkdir api && cp -r \
    docker-kubernetes-labs/ch03-network-volume-compose/app/. ch15/api-repo/. api/
find api/.gitea api/ci -type f
git -C api init -q -b main && git -C api add . \
    && git -C api commit -qm "short api 1.1.0"
git -C api remote add origin $G/short/api.git \
    && git -C api push -q -u origin main
S=$(git -C api rev-parse HEAD); bash ch15/ci-wait.sh api $S
```

`ci-wait.sh REPO SHA`는 Commit 상태가 끝날 때까지 기다린 뒤, Actions API로 run과 단계별 결과, smoke Test 줄을 찍는다.

### 1단계 확인: Commit Hash Tag와 CI의 Commit [docker-1]

```bash
curl -s 10.0.1.10:5000/v2/short/api/tags/list
(cd deploy && git pull --ff-only -q && git log --format='%h %an %s')
grep -H newTag deploy/overlays/*/kustomization.yaml
git -C api rev-parse HEAD | cut -c1-7
git -C deploy diff --name-only HEAD~1 HEAD
# 인증 정보가 포함될 수 있는 원문 로그는 출력하지 않는다.
```

### 2단계: Test가 실패하는 Commit [docker-1]

```bash
sed -i 's/status_code=302/status_code=307/' api/short/main.py
git -C api commit -qam "redirect with 307"
git -C api push -q
S=$(git -C api rev-parse HEAD); bash ch15/ci-wait.sh api $S
curl -s 10.0.1.10:5000/v2/short/api/tags/list
git -C deploy pull -q --ff-only && git -C deploy rev-list --count HEAD
```

### 2단계 확인: 되돌린 Commit도 Pipeline으로 [docker-1]

```bash
# HEAD가 방금 307로 바꾼 실습 Commit인지 확인한다.
git -C api revert --no-edit HEAD > /dev/null
git -C api push -q
S=$(git -C api rev-parse HEAD); bash ch15/ci-wait.sh api $S
git -C api log --oneline
(cd deploy && git pull --ff-only -q && git log --format='%h %an %s')
```

### 3단계: Argo CD 설치 [cp-1]

```bash
# cp-1의 새 실습 전용 Bash에서 시작한다. 각 명령이 실패하면 중단한다.
set -o pipefail
kubectl config current-context
kubectl get nodes
# 현재 대상이 전용 실습 Cluster이고 기존 Argo CD 설치가 없는지 확인한다.
# 실습용 설정은 인증 정보가 포함된 사본이다. 화면에 출력하거나 공유하지 않는다.
LAB_DIR=$(mktemp -d) || exit 1
# 기본 파일 하나에 실습용 설정과 인증서가 포함된 경우에만 복사한다.
cp "$HOME/.kube/config" "$LAB_DIR/config" || exit 1
export KUBECONFIG="$LAB_DIR/config"
kubectl config current-context
kubectl create namespace argocd
AC=https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.0/manifests
kubectl apply -n argocd --server-side -f $AC/install.yaml \
    | grep -c serverside-applied
kubectl -n argocd wait --for=condition=Available deploy --all \
    --timeout=300s > /dev/null
kubectl -n argocd rollout status sts/argocd-application-controller > /dev/null
kubectl -n argocd get pods
```

설치 대상이나 같은 이름의 자원이 이미 있거나 충돌이 발생하면 중단한다. 출력 개수만으로 성공 여부를 판단하지 않는다. non-HA 설치(`install.yaml`)다. CRD가 커서 `--server-side`로 적용한다.

### 3단계: CLI와 Application 두 개 [cp-1]

```bash
V=v3.6.0; U=https://github.com/argoproj/argo-cd/releases/download/$V
curl -fsSLO $U/argocd-linux-amd64 && curl -fsSL $U/cli_checksums.txt \
    | grep ' argocd-linux-amd64$' | sha256sum -c
# 체크섬이 OK인 경우에만 설치한다. 기존 CLI와 설정이 있으면 덮어쓰지 않는다.
sudo install argocd-linux-amd64 /usr/local/bin/argocd \
    && argocd version --client --short
kubectl config set-context --current --namespace=argocd > /dev/null
argocd login --core
for n in short short-dev; do kubectl create namespace $n; \
    kubectl label namespace $n gw=short; done
set +x
for n in short short-dev; do P=$(openssl rand -hex 12); \
    kubectl -n $n create secret generic db-secret --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short; done
unset P
kubectl apply -f ch15/argocd/app-dev.yaml -f ch15/argocd/app-prod.yaml
sleep 20; kubectl -n argocd get app
```

`argocd login --core`는 argocd-server에 로그인하지 않고 kubeconfig로 직접 접근한다. 이 실습 셸에서는 설정 사본의 기본 Namespace만 argocd로 바꾼다. 20초 뒤의 상태는 예시다.

### 3단계 확인: 운영의 수동 Sync [cp-1]

```bash
argocd app wait short-dev --sync --health --timeout 180 > /dev/null
argocd app sync short-prod --timeout 180 \
    | grep -E '^(Sync Revision|Phase|Message)'
argocd app wait short-prod --sync --health --timeout 180 > /dev/null
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
kubectl -n argocd get app
H=http://short.example.com:30081; J=http://dev.short.example.com:30081
for u in $H $J; do curl -fsS $u/openapi.json | grep -o '"version":"[^"]*"'; done
kubectl -n short-dev get deploy api -o jsonpath='{..image}{"\n"}'
```

### 4단계: 코드 한 줄을 개발 환경까지 [docker-1, cp-1]

```bash
# cp-1에서 측정 함수를 먼저 정의한다. 300초는 실습에서 정한 대기 한도다.
wait_version() {
    local start=$SECONDS v
    elapsed=timeout
    while (( SECONDS - start < 300 )); do
        v=$(curl -fsS --max-time 4 "$1/openapi.json" |
            python3 -c 'import sys,json; print(json.load(sys.stdin)["info"]["version"])') || v=''
        if [[ $v == "$2" ]]; then
            elapsed="$((SECONDS-start))s"
            return 0
        fi
        sleep 5
    done
    return 1
}
# 다음 네 줄은 docker-1에서 실행한다.
sed -i 's/1[.]1[.]0/1.1.2/' api/short/__init__.py    # docker-1
git -C api commit -qam "api 1.1.2"    # docker-1
git -C api push -q    # docker-1
S=$(git -C api rev-parse HEAD); bash ch15/ci-wait.sh api $S    # docker-1
# cp-1에서 시작한다. timeout이면 원인을 확인하고 승격하지 않는다.
wait_version "$J" 1.1.2
echo "$elapsed"
curl -s $J/openapi.json | grep -o '"version":"[^"]*"'
argocd app get short-dev | grep -E '^(Sync|Health) Status'
```

기본 Git 확인 간격은 120초에 최대 60초의 지터를 더한 값이다. 136초는 측정 시작부터 버전 확인까지 걸린 예시이며 배포 완료 시간에는 동기화와 기동 시간도 포함된다. 예상한 배포 Commit이 Synced이고 Healthy인지 확인한다.

### 4단계 확인: 같은 Image에 버전 번호 [docker-1]

```bash
# 개발에서 검증한 Commit과 현재 HEAD가 같고 1.1.2가 아직 없을 때만 진행한다.
# 이 실습에서는 기존 Tag를 다시 쓰지 않는다.
manifest_digest() {
    local accept headers digest
    accept='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json'
    accept+=', application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
    headers=$(curl -fsSI --max-time 10 -H "Accept: $accept" "http://10.0.1.10:5000/v2/short/api/manifests/$1") || return 1
    digest=$(printf '%s\n' "$headers" | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:" {print $2}')
    [[ $digest =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
    printf '%s\n' "$digest"
}
compare_digest() {
    local a b
    a=$(manifest_digest "$1") && b=$(manifest_digest "$2") || { echo "조회 실패" >&2; return 1; }
    [[ $a == "$b" ]] || { echo "불일치" >&2; return 1; }
    echo MATCH
}
I=10.0.1.10:5000/short/api; T=$(git -C api rev-parse HEAD | cut -c1-7)
docker tag $I:$T $I:1.1.2 && docker push -q $I:1.1.2
compare_digest "$T" 1.1.2
# MATCH가 아니면 중단한다. 오류나 불일치가 있으면 운영 overlay를 바꾸지 않는다.
curl -s 10.0.1.10:5000/v2/short/api/tags/list
```

### 4단계 확인: 운영 overlay와 Sync [docker-1, cp-1]

```bash
git -C deploy pull -q    # docker-1
sed -i 's/newTag: .*/newTag: 1.1.2/' \
    deploy/overlays/prod/kustomization.yaml    # docker-1
git -C deploy commit -qam "prod: api 1.1.2"    # docker-1
git -C deploy push -q    # docker-1
argocd app get short-prod --refresh | grep -E '^(Sync|Health) Status'
# 전체 변경을 먼저 검토한다. 차이가 있으면 diff의 종료 코드는 1일 수 있다.
argocd app diff short-prod
# 슬라이드에는 Image 변경 줄만 발췌했다. 예상 밖의 차이나 조회 오류가 있으면 중단한다.
argocd app sync short-prod --timeout 180 | grep -E '^(Phase|Message)'
argocd app wait short-prod --sync --health --timeout 180 > /dev/null
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
curl -s $H/openapi.json | grep -o '"version":"[^"]*"'
```

실습에서는 직접 push한다. 실제 운영은 PR 검토와 병합 후 수동으로 Sync한다.

### 5단계: kubectl로 만든 Drift [cp-1]

```bash
# 격리된 실습 환경에서만 진행한다. 15초는 조회 예시이며 복구 시점은 다를 수 있다.
for n in short-dev short; do kubectl -n $n scale deploy/api --replicas=3; done
sleep 15; kubectl get deploy -A --field-selector metadata.name=api
kubectl -n argocd get app
argocd app diff short-prod | grep replicas
kubectl -n short-dev get events --sort-by=.lastTimestamp \
    --field-selector involvedObject.name=api,reason=ScalingReplicaSet \
    -o custom-columns=MESSAGE:.message | tail -2
```

### 5단계 확인: 설정 변경과 prune [cp-1, docker-1]

```bash
argocd app sync short-prod > /dev/null && kubectl -n short get deploy api
kubectl -n short-dev get cm | grep api-config
git -C deploy pull -q && BU=SHORT_BASE_URL=http://dev.short.example.com:30081    # docker-1
sed -i "s#SHORT_BASE_URL=.*#${BU:?}#" deploy/overlays/dev/kustomization.yaml    # docker-1
git -C deploy commit -qam "dev: base url"    # docker-1
git -C deploy push -q    # docker-1
argocd app get short-dev --refresh > /dev/null && sleep 10
argocd app wait short-dev --sync --health --timeout 120 > /dev/null
kubectl -n short-dev get cm | grep api-config
```

### 6단계: 없는 Tag를 Commit하면 [docker-1, cp-1]

```bash
git -C deploy pull -q    # docker-1
# 격리된 개발 실습에서만 진행한다. 9.9.9가 이미 있거나 작업 폴더에 다른 변경이 있으면 중단한다.
sed -i 's/newTag: .*/newTag: 9.9.9/' \
    deploy/overlays/dev/kustomization.yaml    # docker-1
git -C deploy commit -qam "dev: api 9.9.9"    # docker-1
git -C deploy push -q    # docker-1
argocd app get short-dev --refresh > /dev/null && sleep 90
kubectl -n argocd get app short-dev
kubectl -n short-dev get pods -l app=api
curl -s $J/openapi.json | grep -o '"version":"[^"]*"'
# short-dev에서 자동 동기화가 켜진 것을 확인한 경우에만 거부 메시지를 확인한다.
argocd app rollback short-dev 2>&1 | grep -o 'rollback cannot[^"]*'
```

api Deployment의 `progressDeadlineSeconds`는 60초라서, 배포 진행이 60초간 멈추면 진행 기한 초과로 판단한다. 상태가 Degraded로 표시되는 시점은 달라질 수 있다. 기존 Pod의 Ready 상태와 실제 응답도 확인한다.

### 6단계 확인: git revert로 되돌리기 [docker-1, cp-1]

```bash
# HEAD가 방금 9.9.9로 바꾼 Commit인지 확인한다. 다른 변경이 있으면 중단한다.
git -C deploy log -1 --oneline    # docker-1
git -C deploy revert --no-edit HEAD > /dev/null    # docker-1
git -C deploy push -q    # docker-1
git -C deploy log -3 --format='%h %an %s'    # docker-1
argocd app get short-dev --refresh > /dev/null && sleep 5
argocd app wait short-dev --sync --health --timeout 180 | grep -E '^(Sync|Health) Status'
kubectl -n short-dev get pods -l app=api
argocd app history short-dev | tail -3
```

개발 환경의 자동 동기화 결과로 적용된 Commit과 응답을 확인한다. 운영에서 되돌릴 때는 PR 검토와 병합 후 short-prod를 수동으로 Sync한다.

### 7단계: OCI Chart를 Source로 [cp-1]

```bash
n=short-chart; kubectl create namespace $n; kubectl label namespace $n gw=short
P=$(openssl rand -hex 12); kubectl -n $n create secret generic db-secret \
    --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short
unset P
grep -hE ' (url|repoURL|chart|targetRevision|enableOCI|insecureOCI\w*):' \
    ch15/argocd/oci-repo.yaml ch15/argocd/app-chart.yaml
kubectl apply -f ch15/argocd/oci-repo.yaml -f ch15/argocd/app-chart.yaml
sleep 10; argocd app wait short-chart --sync --health --timeout 180 > /dev/null
kubectl -n argocd get app short-chart; helm list -A
C=http://chart.short.example.com:30081
curl -s $C/openapi.json | grep -o '"version":"[^"]*"'
kubectl -n short-chart get secret
```

저장소 Secret `charts-oci`는 `type: helm`, `enableOCI`, `insecureOCIForceHttp`(HTTP Registry)를 쓴다. repoURL에는 `oci://`를 붙이지 않는다.

### 정리: Cluster [cp-1]

다음 명령은 확인용이다. kubectl과 Argo CD가 모두 이번 실습 환경을 가리키는지 확인한다. 목록만으로 전체 소유 관계를 알 수 없으므로 Application별 관리 자원과 각 Namespace의 다른 자원도 확인한다. PVC와 PV의 연결, 회수 정책, NFS 경로를 기록하고 필요한 데이터를 백업한다. 공유 중이거나 불확실하면 중단한다.

```bash
kubectl config current-context
argocd app list
kubectl get pv -o wide
kubectl get pvc -A
kubectl get -f ch15/storageclass.yaml -f ch15/gateway.yaml
kubectl get namespace short short-dev short-chart argocd
grep -F short.example.com /etc/hosts
ls -ld /usr/local/bin/argocd ~/.config/argocd
```

1. 배포와 동기화가 끝난 뒤 이번 실습용 short-dev, short-prod, short-chart만 개별 정리한다. cascade 삭제는 관리하는 자원도 함께 지운다.
2. 남은 자원을 다시 확인한다. Namespace 삭제는 안에 있는 모든 자원을 지운다. 이번 실습 전용으로 확인한 Namespace와 미사용 볼륨만 정리한다. 다른 Application이나 사용자가 있으면 Argo CD와 공용 설정을 보존한다.
3. StorageClass와 Gateway도 다른 사용자가 없는 실습 전용 자원만 정리한다. Traefik, Gateway API CRD, helm은 남긴다.
4. 기본 Namespace는 실습 전 값으로 복원한다. /etc/hosts에서 직접 추가한 항목만 정리한다. 기존 CLI와 다른 계정의 설정, 설정 폴더 전체를 지우지 않는다.

### 정리: docker-1 [docker-1]

```bash
pwd
ls -ld api deploy /srv/nfs/short
ls -ld ~/.git-credentials ~/.gitea-token
systemctl is-active gitea-runner
docker ps --format "{{.Names}}"
curl -fsS 10.0.1.10:5000/v2/short/api/tags/list
```

공유 NFS 폴더는 보존한다. 필요한 데이터를 백업하고 기록과 대조한 뒤 이번 실습의 미사용 데이터와 전용 작업 폴더만 개별 정리한다. Gitea의 short/api, short/deploy는 소유자와 사용 여부를 확인하고 백업 후 실습용으로 새로 만든 저장소만 정리한다. Gitea 서버와 runner, Registry Image는 남긴다.

cp-1의 실습 셸을 닫기 전에 LAB_DIR 경로와 파일의 소유자를 확인해 이번에 만든 민감한 설정 사본만 안전하게 정리한다. 실습 셸을 닫으면 기존 kubeconfig를 다시 사용한다. 실습용 Token은 Gitea에서 폐기한다. Actions의 DEPLOY_TOKEN과 로컬 파일, Git 인증 정보에서 이번 실습용 항목만 제거한다. 기존 설정과 다른 인증 정보는 보존한다. 인증 정보가 화면이나 로그에 노출됐다면 즉시 폐기하고 필요 시 새로 발급한다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| `rollback cannot be initiated when auto-sync is enabled` | automated가 켜진 Application은 `argocd app rollback`을 받지 않는다 | 배포 저장소에서 `git revert`로 되돌린다(또는 automated를 끄고 rollback) |
| Synced인데 Degraded, Pod는 `ImagePullBackOff` | Git에 적힌 Tag가 Registry에 없다. `progressDeadlineSeconds`(60초)가 지나 Deployment가 실패로 바뀐다 | Tag를 확인하고 잘못된 Commit을 revert한다. 기존 Pod의 준비 상태와 실제 응답도 확인한다 |
| `kubectl scale`이나 `set image`가 곧 되돌아감 | selfHeal이 Cluster를 Git 값으로 맞춘다 | 바꿀 값은 배포 저장소에 Commit한다 |
| Commit 뒤 몇 분 동안 반영되지 않음 | 기본 Git 확인 간격은 2~3분이며 배포 완료 시간과 다르다 | `argocd app get NAME --refresh` 후 Sync와 Health 확인. 이 실습의 운영 환경은 복구 시에도 수동 Sync가 필요하다 |
| `{"message":"token is required"}` | Gitea의 Actions API(run, job, Log)는 공개 저장소라도 인증이 필요하다 | `Authorization: token ...` Header를 붙인다 |
| Pipeline의 test가 failure, push와 deploy-dev는 skipped | smoke Test가 실패하면 뒤 단계는 실행하지 않는다 | job Log의 `test:` 줄을 보고 코드를 고쳐 다시 push한다 |

## 출처

- Gitea Authors. Gitea Actions, Gitea Runner, Configuration Cheat Sheet. https://docs.gitea.com/ (MIT)
- Argo Project Authors. Argo CD Documentation: Architectural Overview, Declarative Setup, Automated Sync Policy, Resource Health, Helm. https://argo-cd.readthedocs.io/ (Apache-2.0)
- OpenGitOps (2021). GitOps Principles v1.0.0. https://opengitops.dev/
- The Kubernetes Authors. Declarative Management of Kubernetes Objects Using Kustomize, Images. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
