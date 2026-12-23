# 17강 Workload 보안과 공급망

17강 "따라 해 보기"의 실행 순서다. Namespace `short`에 db, api, web을 그대로 띄운 뒤, Container가 Node 위에서 갖는 권한을 보고 api, db, web을 차례로 non-root·drop ALL로 고친다. Namespace에 Pod Security `restricted`를 걸고, ValidatingAdmissionPolicy로 Tag 규칙을 더한다. 이어 docker-1의 Registry를 자체 CA의 인증서로 TLS로 바꾸고, CI Pipeline에 Trivy Scan 관문, Syft SBOM, cosign 서명을 붙인 뒤, Cluster에서는 Kyverno가 서명을 확인하게 한다.

**이 강의부터 Registry는 TLS(HTTPS)다.** 5단계를 마치면 docker-1의 `daemon.json`의 `insecure-registries`에서 실습 Registry 주소만 빠지고, 세 Node의 hosts.toml은 `https://10.0.1.10:5000`과 실습 CA를 쓴다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Pod Security Admission과 ValidatingAdmissionPolicy는 기본으로 켜져 있다 |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: docker-1의 `registry:3`(registry 3.1.2), 각 Node의 `hosts.toml`(HTTP 버전). 5단계에서 TLS로 바꾼다 |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| Git 서버와 CI | [ch15-cicd-gitops](../ch15-cicd-gitops/)의 준비 단계와 1단계: docker-1의 Gitea 28.3.0, Gitea runner v5.3.0(Label `docker-1:host`), `~/.gitea-token` |
| 도구 (이 강의에서 설치) | docker-1: [Trivy](https://github.com/aquasecurity/trivy) 0.76.1, [Syft](https://github.com/anchore/syft) 1.56.0, [cosign](https://github.com/sigstore/cosign) 3.1.4(`install-tools.sh`). cp-1: [Kyverno](https://github.com/kyverno/kyverno) 1.19.2(Helm Chart 3.9.2, cp-1의 helm v4.3.1, [ch14](../ch14-helm-kustomize/) 준비 단계) |
| Image | `10.0.1.10:5000/short/api:1.1.0`, CI가 만드는 `short/api:<Commit 7자리>`, `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0` |

trivy는 처음 실행할 때 취약점 데이터베이스를 인터넷에서 내려받는다. Private Key(`ca/ca.key`, `tls/registry.key`, `cosign/cosign.key`)와 cosign 비밀번호는 권한 600 파일로만 두고 화면이나 저장소에 적지 않는다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `api-config-v1.yaml` | 준비 | StorageClass 둘과 api의 ConfigMap |
| `capnames.sh` | 1 | `/proc/PID/status`의 capability 값(16진수)을 이름으로 바꾼다 |
| `node-peek.yaml` | 1, 3 | 적용하지 않는다. 교재의 관찰 기록과 거부 사례만 비교한다 |
| `api-nonroot.yaml` | 2 | api Deployment에 `runAsNonRoot: true`만 더하는 patch |
| `api.yaml` | 2 | api 보안 버전: ServiceAccount api, runAsUser 10001, seccomp RuntimeDefault, allowPrivilegeEscalation false, readOnlyRootFilesystem, drop ALL, `/tmp` emptyDir |
| `db.yaml` | 3 | db 보안 버전: runAsUser·runAsGroup·fsGroup 999, seccomp, drop ALL |
| `web.yaml`, `web/` | 3 | web 보안 버전: nginx 사용자(UID 101), 포트 8080, `/var/cache/nginx`·`/run` emptyDir, 읽기 전용. Service는 80 → 8080. `web/default.conf`는 listen 8080 버전 |
| `brief.sh` | 3 | PodSecurity 메시지에서 위반 항목 이름만 남긴다 |
| `bad-deploy.yaml` | 3 | securityContext가 없는 busybox Deployment |
| `tag-policy.yaml`, `tag-test.yaml` | 4 | ValidatingAdmissionPolicy `pinned-tag`(일반 Container에서 Tag와 Digest가 모두 없거나 이름이 :latest로 끝나면 거부)와 ns short용 Binding, restricted를 지키는 시험 Pod |
| `registry/hosts.toml` | 5 | Node의 `/etc/containerd/certs.d/10.0.1.10:5000/hosts.toml` TLS 버전(https, `ca`) |
| `install-tools.sh`, `vulns.sh` | 6 | trivy·syft·cosign 설치(sha256 확인), trivy JSON 요약 |
| `gitea-secret.sh` | 7 | 이 예에서는 사용하지 않는다. 새 저장소의 설정에서 등록한다 |
| `api-repo/` | 7 | 앱 저장소에 더하는 파일: Pipeline `.gitea/workflows/image.yaml`(scan, sbom, sign 추가), `ci/smoke.sh`, `ci/signing-config.json`(투명성 Log를 쓰지 않는 cosign 설정) |
| `ci-wait.sh` | 7 | Commit의 Pipeline 결과와 단계별 결과, 시험·Scan·서명 줄을 찍는다 |
| `Dockerfile.nopip` | 7 | 실행 단계에서 pip을 지운 Dockerfile |
| `kyverno-values.yaml`, `signed-policy.yaml` | 8 | Kyverno 설치 값(admission controller 하나)과 ImageValidatingPolicy `short-signed` |

## 실행 순서

### 준비: Cluster와 Namespace short [cp-1, docker-1]

```bash
# 새 Bash에서 실습 전용 환경과 자원 이름을 확인한다.
# 같은 이름의 폴더나 자원이 있거나 오류가 발생하면 중단한다.
set -o pipefail
umask 077
kubectl config current-context
kubectl get nodes
cp -r docker-kubernetes-labs/ch17-workload-supply-chain ~/ch17
cp -r docker-kubernetes-labs/ch17-workload-supply-chain ~/ch17    # docker-1
kubectl apply -f ch17/storageclass.yaml && kubectl create namespace short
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
create_db_secret short
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계대로 먼저 만든다. db 비밀번호는 함수 안에서 생성하고 명령 인수와 파일에 남기지 않는다. web의 설정과 첫 화면은 [ch13](../ch13-ingress-gateway/)의 `web/` 파일을 쓴다.

### 준비: db, api, web [cp-1]

```bash
L=docker-kubernetes-labs; W=$L/ch13-ingress-gateway
kubectl apply -f $L/ch12-stateful-storage/db.yaml
kubectl -n short rollout status sts/db --timeout 180s > /dev/null
kubectl -n short create configmap web-nginx --from-file=$W/web/default.conf
kubectl -n short create configmap web-html --from-file=$W/web/html/index.html
kubectl apply -f ch17/api-config-v1.yaml -f $W/api.yaml -f $W/web.yaml
for d in api web; do kubectl -n short rollout status deploy/$d \
    --timeout 180s > /dev/null; done
kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,NODE:.spec.nodeName
```

db는 ch12의 StatefulSet, api와 web은 ch13의 Manifest(securityContext 없음) 그대로다. db가 준비된 뒤 api를 띄운다.

### 1단계: Container의 사용자와 capability [cp-1]

```bash
for d in web api; do kubectl -n short exec deploy/$d -- id; done
kubectl -n short exec deploy/web -- grep CapEff /proc/1/status
kubectl -n short exec deploy/api -- \
    grep -E 'Cap(Eff|Bnd)|Seccomp:' /proc/1/status
bash ch17/capnames.sh a80425fb
kubectl -n short exec deploy/api -- cat /proc/1/attr/current
```

`capnames.sh`는 `/proc/1/status`의 16진수 값을 capability 이름으로 바꾼다. `Seccomp: 0`은 제한 없음, `2`는 Filter 적용이다.

### 1단계 확인: privileged와 hostPath를 가진 Pod

특권 Pod를 생성하거나 노드 파일을 열지 않는다. 교재의 관찰 기록을 읽고, 일반 앱에 필요한 권한과 비교한다. 노드 설정과 인증서 파일 이름이 노출된 이유를 검토하고 호스트 경로 대신 전용 볼륨을 사용할 수 있는지 확인한다. 예외를 승인할 때는 담당자와 만료 시점을 기록한다.

### 2단계: runAsNonRoot만 켜면 [cp-1]

```bash
kubectl -n short patch deployment api --patch-file ch17/api-nonroot.yaml
sleep 15; kubectl -n short get pods -l app=api -o custom-columns=\
NAME:.metadata.name,WAITING:.status.containerStatuses[0].state.waiting.reason
# 위 목록에서 해당 Pod 이름을 확인하고 입력한다.
read -r -p "Pod 이름: " resource_name
kubectl -n short get events --field-selector "involvedObject.kind=Pod,involvedObject.name=${resource_name:?},reason=Failed" -o custom-columns=MSG:.message
```

### 2단계 확인: api의 securityContext [cp-1]

```bash
kubectl apply -f ch17/api.yaml
kubectl -n short rollout status deploy/api --timeout 120s | tail -1
sleep 10
kubectl -n short exec deploy/api -- \
    grep -E 'Cap(Eff|Bnd)|NoNewPrivs|Seccomp:' /proc/1/status
kubectl -n short exec deploy/api -- touch /app/x
kubectl -n short exec deploy/api -- touch /tmp/x && echo "/tmp: ok"
```

`api.yaml`은 api 완성 버전과 전용 ServiceAccount(`automountServiceAccountToken: false`)에 securityContext와 `/tmp` emptyDir를 더한 버전이다.

### 3단계: 위반부터 모으고 구성 요소 고치기 [cp-1]

```bash
kubectl label --dry-run=server --overwrite ns short \
    pod-security.kubernetes.io/enforce=restricted
kubectl label ns short pod-security.kubernetes.io/warn=restricted \
    pod-security.kubernetes.io/audit=restricted
kubectl -n short create configmap web-nginx \
    --from-file=ch17/web/default.conf --dry-run=client -o yaml | kubectl replace -f -
kubectl apply -f ch17/db.yaml -f ch17/web.yaml
```

`--dry-run=server`는 Label을 바꾸지 않고 기존 Pod의 위반만 알려 준다. web은 포트 8080에서 듣는 설정(`web/default.conf`)으로 ConfigMap을 바꾼다.

### 3단계 확인: 세 구성 요소의 UID와 enforce [cp-1]

```bash
kubectl -n short rollout status sts/db --timeout 180s > /dev/null
kubectl -n short rollout status deploy/web --timeout 120s > /dev/null
kubectl -n short rollout status deploy/api --timeout 120s > /dev/null
sleep 10
kubectl -n short get pods -o custom-columns=\
NAME:.metadata.name,UID:.spec.securityContext.runAsUser,STATUS:.status.phase
kubectl -n short exec deploy/api -- python3 -c \
    "import urllib.request as u; print(u.urlopen('http://web/').status)"
# 위반 경고나 오류가 있으면 적용하지 말고 설정부터 수정한다.
kubectl label --dry-run=server ns short pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/enforce-version=v1.37
kubectl label ns short pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/enforce-version=v1.37
```

### 3단계 확인: Pod는 거절, Deployment는 생성 [cp-1]

```bash
# 특권 Pod의 거부 사례는 교재 기록으로만 확인한다.
# short의 restricted 강제 적용을 확인한 뒤 다음 예제로 진행한다.
# 기존 tool이 없는 실습 환경에서만 새로 만든다.
kubectl apply -f ch17/bad-deploy.yaml 2>&1 | sh ch17/brief.sh
sleep 5; kubectl -n short get rs -l app=tool
# 위 목록에서 해당 ReplicaSet 이름을 확인하고 입력한다.
read -r -p "ReplicaSet 이름: " resource_name
kubectl -n short get events --field-selector "involvedObject.kind=ReplicaSet,involvedObject.name=${resource_name:?},reason=FailedCreate" -o custom-columns=MSG:.message
# 이번 단계에서 tool을 새로 만든 경우에만 개별 정리한다.
```

`brief.sh`는 PodSecurity 메시지의 괄호 안 설명을 지워 위반 항목 이름만 남긴다.

### 4단계: Tag 규칙(ValidatingAdmissionPolicy) [cp-1]

```bash
kubectl apply -f ch17/tag-policy.yaml && sleep 3
for i in busybox busybox:latest 10.0.1.10:5000/short/api busybox:1.37.0; do \
    echo -n "$i -> "; sed "s#IMAGE#$i#" ch17/tag-test.yaml \
    | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: /denied: /'; done
```

`tag-test.yaml`은 restricted를 지키는 시험 Pod이고, `IMAGE` 자리를 바꿔 서버 dry-run으로만 보낸다.

### 5단계: 자체 CA와 Registry TLS [docker-1]

```bash
# 전용 실습 환경에서만 진행한다. 기존 ca, tls, registry-http가 있으면 중단한다.
# 실습 Registry의 저장 Volume을 확인하고 백업한 뒤 각 단계의 성공 여부를 확인한다.
umask 077
mkdir -m 700 ca tls && EC="-newkey ec -pkeyopt ec_paramgen_curve:P-256"
openssl req -x509 $EC -noenc -days 365 -subj /CN=short-lab-ca \
    -keyout ca/ca.key -out ca/ca.crt 2> /dev/null
openssl req $EC -noenc -subj /CN=10.0.1.10 -keyout tls/registry.key \
    -out tls/registry.csr 2> /dev/null
openssl x509 -req -in tls/registry.csr -CA ca/ca.crt -CAkey ca/ca.key \
    -days 365 -extfile <(echo subjectAltName=IP:10.0.1.10) -out tls/registry.crt
docker stop registry > /dev/null && docker rename registry registry-http
docker run -d --name registry --restart unless-stopped -p 5000:5000 \
    --volumes-from registry-http -v ~/tls:/certs:ro \
    -e REGISTRY_HTTP_TLS_KEY=/certs/registry.key \
    -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt registry:3
# TLS와 저장 자료를 확인할 때까지 registry-http는 중지 상태로 보존한다.
```

`ca/ca.key`와 `tls/registry.key`는 권한 600으로 docker-1에만 둔다. `--volumes-from`으로 옛 registry Container의 저장 Volume을 이어받으므로 Image와 Chart가 그대로 남는다.

### 5단계: docker-1이 Registry를 믿게 하기 [docker-1]

```bash
R=10.0.1.10:5000; sleep 2; curl -s http://$R/v2/
# 먼저 daemon.json을 별도 위치에 백업한다. 백업에 실패하면 중단한다.
# insecure-registries에서 10.0.1.10:5000만 제거한다. 다른 항목과 JSON 형식을 유지한다.
# 해당 항목이 없으면 편집하지 않는다. 공유 서비스가 있으면 재시작하지 않는다.
sudoedit /etc/docker/daemon.json
sudo dockerd --validate --config-file=/etc/docker/daemon.json && sudo systemctl restart docker
# 재시작 후 Registry와 Gitea의 상태를 확인한다. CA 등록 전후의 push 결과는 교재에서 비교한다.
# 이전 CA 파일이 있으면 덮어쓰지 않는다. 기존 신뢰 설정과 출처를 확인한다.
C=/etc/docker/certs.d/$R; sudo mkdir -p $C && sudo cp ca/ca.crt $C/
sudo cp ca/ca.crt /usr/local/share/ca-certificates/short-lab-ca.crt \
    && sudo update-ca-certificates 2> /dev/null | grep added
curl -fsS https://$R/v2/short/api/tags/list
```

실습 Registry가 신뢰 예외에서 빠졌는지 확인한다. 실습 CA를 시스템에 등록하면 이 CA의 다른 인증서도 신뢰할 수 있으므로 격리된 실습용 장비에만 등록한다. 기존 Image와 Chart가 그대로 있는지 확인한다. 이 단계에서는 기존 Tag에 다시 push하지 않는다.

### 5단계 확인: Node의 hosts.toml [worker-1, worker-2, cp-1]

먼저 각 Node의 hosts.toml과 기존 인증서 설정을 백업한다. 실습용 HTTP 설정 외에 다른 내용이 있으면 파일을 통째로 교체하지 않고 실습 Registry 항목만 수정한다. CA 인증서만 전송하며 개인 키는 docker-1 밖으로 내보내지 않는다. 등록 전에 각 Node에서 받은 인증서의 SHA-256 지문을 docker-1에서 직접 확인한 지문과 대조한다. 불일치하거나 기존 파일의 출처를 확인할 수 없으면 중단한다.

```bash
R=10.0.1.10:5000; C=/etc/containerd/certs.d/$R    # worker-1
sudo crictl pull $R/short/api:1.1.0 2>&1 | grep -o 'unexpected status.*'    # worker-1
sudo cp registry-ca.crt $C/ca.crt    # worker-1
sudo cp \
    docker-kubernetes-labs/ch17-workload-supply-chain/registry/hosts.toml $C/    # worker-1
sudo cp registry-ca.crt /usr/local/share/ca-certificates/short-lab-ca.crt \
    && sudo update-ca-certificates 2> /dev/null | grep added    # worker-1
sudo crictl pull $R/short/api:1.1.0 | cut -c1-60    # worker-1
grep -E "^server|ca =" $C/hosts.toml    # worker-1
R=10.0.1.10:5000; C=/etc/containerd/certs.d/$R    # worker-2
sudo cp registry-ca.crt $C/ca.crt    # worker-2
sudo cp \
    docker-kubernetes-labs/ch17-workload-supply-chain/registry/hosts.toml $C/    # worker-2
sudo cp registry-ca.crt /usr/local/share/ca-certificates/short-lab-ca.crt \
    && sudo update-ca-certificates 2> /dev/null | grep added    # worker-2
sudo crictl pull $R/short/api:1.1.0 | cut -c1-60    # worker-2
R=10.0.1.10:5000; C=/etc/containerd/certs.d/$R
sudo cp registry-ca.crt $C/ca.crt
sudo cp \
    docker-kubernetes-labs/ch17-workload-supply-chain/registry/hosts.toml $C/
sudo cp registry-ca.crt /usr/local/share/ca-certificates/short-lab-ca.crt \
    && sudo update-ca-certificates 2> /dev/null | grep added
sudo crictl pull $R/short/api:1.1.0 | cut -c1-60
```

먼저 docker-1의 `ca/ca.crt`를 세 Node(cp-1, worker-1, worker-2)의 홈 디렉터리에 `registry-ca.crt`로 복사한다(예: 각 Node에서 `scp ubuntu@10.0.1.10:ca/ca.crt registry-ca.crt`). 위 명령은 worker-1, worker-2, cp-1 순서로 세 Node에서 모두 실행한다(마지막 묶음이 cp-1). hosts.toml은 pull할 때마다 읽으므로 containerd를 재시작하지 않아도 된다.

### 6단계: Scan과 SBOM [docker-1]

```bash
bash ch17/install-tools.sh
I=$R/short/api:1.1.0; trivy image -q --format json $I > scan.json
bash ch17/vulns.sh scan.json
syft -q $I -o spdx-json=sbom.spdx.json \
    && jq '.packages | length' sbom.spdx.json
jq -r '.packages[] | "\(.name) \(.versionInfo)"' sbom.spdx.json \
    | grep -E '^(fastapi|uvicorn|python) '
```

`install-tools.sh`는 trivy 0.76.1, syft 1.56.0, cosign 3.1.4를 GitHub Release에서 받아 sha256을 확인한 뒤 설치한다. trivy는 처음 실행할 때 취약점 데이터베이스를 내려받는다(인터넷 필요). `vulns.sh`는 trivy의 JSON 결과를 대상과 심각도별로 센다.

### 7단계: 서명 Key와 CI의 secret [docker-1]

이 예는 docker-1에서 Gitea와 전용 runner를 함께 쓰는 격리된 실습 환경을 전제로 한다. 실습용 단기 인증 정보와 임시 서명 키만 사용한다. 외부 네트워크에서는 인증 정보를 HTTP로 보내지 않는다. 기존 short/api 저장소, 작업 폴더 api 또는 cosign이 있으면 중단하고 실습 환경을 분리한다. 저장소 생성에 실패하면 기존 저장소에 secret을 등록하지 않는다.

runner가 인증 없이 읽을 수 있는 실습용 코드만 사용한다. 서명에 접근할 수 있으므로 다른 사용자의 쓰기 권한과 신뢰할 수 없는 작업을 허용하지 않는다. 검토한 main Commit만 한 번에 하나씩 실행한다. 실습 후 임시 키와 등록한 비밀값을 정리한다.

```bash
set +x; umask 077; mkdir -m 700 cosign
(umask 077; openssl rand -hex 16 | tr -d "\n" > cosign/password)
COSIGN_PASSWORD=$(cat cosign/password) cosign generate-key-pair \
    --output-key-prefix cosign/cosign
G=http://127.0.0.1:3000
```

docker-1의 로컬 Gitea에서 새 저장소 short/api를 만든다. 기존 저장소가 있으면 중단한다. 새 저장소의 Actions 비밀값으로 COSIGN_KEY에는 cosign/cosign.key 내용, COSIGN_PASSWORD에는 cosign/password 내용을 등록한다. 비밀번호 끝에 개행을 덧붙이지 않는다. 개인 키와 비밀번호는 터미널이나 로그에 출력하지 않는다.

### 7단계: Scan 관문에 걸린 첫 Pipeline [docker-1]

복사할 때 숨김 폴더 .gitea도 포함한다. 15강과 같이 현재 셸에서 Git 자격 증명 저장을 끄고 인증 요청 시에만 실습용 Token을 암호 입력란에 입력한다. Commit 앞 일곱 자리가 기존 Tag와 겹치면 중단한다.

```bash
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
mkdir api && cp -r \
    docker-kubernetes-labs/ch03-network-volume-compose/app/. ch17/api-repo/. api/
git -C api init -q -b main && git -C api add . \
    && git -C api commit -qm "short api 1.1.0"
git -C api remote add origin $G/short/api.git \
    && git -C api push -q -u origin main 2>&1 | grep -v ^remote
S=$(git -C api rev-parse HEAD | cut -c1-7); bash ch17/ci-wait.sh api $S
```

Pipeline(`api-repo/.gitea/workflows/image.yaml`)은 checkout, build, test, scan, push, sbom, sign 순서다. `ci-wait.sh`는 ch15와 같고, Scan 요약(`Total:`)과 서명한 Digest 줄도 찍는다.

### 7단계 확인: pip을 뺀 Image의 서명 [docker-1]

```bash
cp ch17/Dockerfile.nopip api/Dockerfile \
    && git -C api commit -qam "drop pip from runtime image"
git -C api push -q 2>&1 | grep -v ^remote
S=$(git -C api rev-parse HEAD | cut -c1-7); bash ch17/ci-wait.sh api $S
cosign tree $R/short/api:$S 2>&1 | grep -oE 'https://[^ ]+ artifacts'
```

`Dockerfile.nopip`은 실행 단계의 Base python과 venv에서 pip을 지운 버전이다. 앱 코드와 버전(1.1.0)은 그대로다.

### 8단계: Kyverno와 서명 정책 [cp-1]

```bash
helm install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 \
    -n kyverno --create-namespace -f ch17/kyverno-values.yaml --wait --timeout 5m \
    --set-file admissionController.caCertificates.data=registry-ca.crt \
    | grep -E '^(NAME|STATUS):'
kubectl -n kyverno create configmap cosign-pub --from-file=cosign.pub
kubectl apply -f ch17/signed-policy.yaml && sleep 5
kubectl get imagevalidatingpolicy short-signed \
    -o jsonpath='{.status.conditionStatus.ready}'; echo
```

먼저 docker-1의 `cosign/cosign.pub`를 cp-1의 홈 디렉터리로 복사한다(scp 등). Kyverno는 Helm Chart 3.9.2(Kyverno 1.19.2)이고, `kyverno-values.yaml`은 admission controller 하나만 띄운다. `caCertificates.data`에 넣은 실습 CA로 Registry에 TLS로 접속한다.

### 8단계 확인: 서명 없는 버전은 거절, 서명 버전은 Digest로 [cp-1]

```bash
# 서명 없는 1.1.0의 거부 결과는 교재에서 확인한다.
# 정책이 ready이고 서명에 성공한 CI 기록을 확인한 경우에만 진행한다.
read -r -p "Commit Tag: " S
if [[ "$S" =~ ^[0-9a-f]{7}$ ]]; then
    kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:"$S"
else
    echo "Tag를 다시 확인한다." >&2
fi
# 적용이 실패하면 중단한다.
kubectl -n short rollout status deploy/api --timeout 120s | tail -1
kubectl -n short get deploy api \
    -o jsonpath='{.spec.template.spec.containers[0].image}'; echo
```

### 8단계 확인: 같은 Tag에 다른 Image [cp-1]

기존 Tag를 덮어쓰거나 api를 재시작하지 않는다. 교재에서는 Tag가 가리키는 새 Digest에 신뢰하는 서명이 없어 시험 요청이 거절됐다. 기존 Deployment는 서명된 Digest로 고정돼 있었다. 다음 조회 결과에서 두 Pod의 전체 Digest를 7단계 CI 서명 기록 및 Deployment에 표시된 전체 Digest와 대조한다. 불일치하면 실습을 중단하고 Image 출처와 서명 기록을 확인한다.

```bash
kubectl -n short get pods -l app=api -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
```

### 정리: Cluster와 docker-1 [cp-1, docker-1]

```bash
# cp-1에서 실습 대상 확인
kubectl config current-context
kubectl get namespace short kyverno
helm list -n kyverno
kubectl get -f ch17/tag-policy.yaml
kubectl get -f ch17/storageclass.yaml
kubectl get pvc -A
kubectl get pv

# docker-1에서 확인
ls -ld api cosign ch17 scan.json sbom.spdx.json
ls -ld /srv/nfs/short
```

위 명령은 조회만 한다. 실습 전후의 목록, 정책 적용 범위, PVC와 PV 연결, 회수 정책과 백업을 확인한다. Gitea 저장소 소유자와 공유 여부도 확인한다. 불분명하면 중단한다.

이번 실습에서만 만든 자원과 파일을 개별 정리한다. 실습용 서명 키와 CI에 등록한 실습용 비밀값도 정리한다. 기존 저장소, 공용 캐시와 정책은 보존한다. Cluster 전체 PV와 공유 NFS 경로의 내용을 일괄 삭제하지 않는다. 정리 후 목록을 다시 비교한다.

Registry는 TLS 그대로 두고, Node의 hosts.toml과 CA, docker-1의 `ca/`, `tls/`, trivy·syft·cosign은 뒤 강의에서도 쓰므로 남긴다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| `image has non-numeric user (app), cannot verify user is non-root` | `runAsNonRoot`만 켰고 Image의 USER가 이름이다 | `runAsUser`에 UID(10001)를 적거나 Image를 `USER 10001`로 고친다 |
| `violates PodSecurity "restricted:v1.37": ...` | Pod에 restricted가 요구하는 설정이 없다 | 메시지의 항목(allowPrivilegeEscalation, capabilities, runAsNonRoot, seccompProfile)을 더한다. Deployment는 `describe rs`의 Event를 본다 |
| `x509: certificate signed by unknown authority` | 실습 CA를 믿지 않는다 | docker-1은 `/etc/docker/certs.d/10.0.1.10:5000/ca.crt`, Node는 hosts.toml의 `ca` |
| `400 Bad Request` (crictl pull) | Node의 hosts.toml이 아직 `http://`다 | TLS 버전 hosts.toml과 ca.crt를 둔다 |
| `decryption failed` (cosign sign) | secret의 비밀번호 끝에 줄바꿈이 들어갔다 | 의도하지 않은 개행인지 확인하고 원래 값으로 다시 등록한다 |
| `--tlog-upload=false is not supported with --signing-config` | cosign 3은 서명 설정 파일로 투명성 Log를 고른다 | `--signing-config ci/signing-config.json`(빈 설정) |
| `Secret "sh.helm.release.v1.kyverno.v1" is invalid: ... Too long` | `caCertificates.data`에 시스템 인증서 묶음 전체를 넣었다 | 실습 CA 한 장(`registry-ca.crt`)만 넣는다 |
| `Policy short-signed failed: image is not signed by the CI key` | 서명이 없거나 Tag가 다른 Image로 바뀌었다 | 배포를 멈추고 출처와 Digest, 검증 키를 확인한다. 확인되지 않은 Image를 다시 서명하지 않는다. |

## 출처

- Sigstore cosign v3.1.4의 [서명 옵션](https://github.com/sigstore/cosign/blob/v3.1.4/cmd/cosign/cli/options/sign.go)과 [증명 옵션](https://github.com/sigstore/cosign/blob/v3.1.4/cmd/cosign/cli/options/attest.go)

- The Kubernetes Authors. Configure a Security Context for a Pod or Container, Linux kernel security constraints for Pods and containers, Pod Security Standards, Pod Security Admission, Enforce Pod Security Standards with Namespace Labels, Validating Admission Policy, Dynamic Admission Control. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Docker Inc. Verify repository client with certificates; dockerd insecure registries. Docker Documentation. https://docs.docker.com/
- containerd Authors. Registry Configuration (hosts.toml). https://github.com/containerd/containerd/blob/main/docs/hosts.md (Apache-2.0)
- CNCF Distribution Authors. Deploy a registry server. https://distribution.github.io/distribution/ (Apache-2.0)
- Aqua Security. Trivy Documentation. https://trivy.dev/ (Apache-2.0); Anchore. Syft. https://github.com/anchore/syft (Apache-2.0)
- The Sigstore Authors. Signing Containers, signing-config. https://docs.sigstore.dev/ (Apache-2.0)
- The Kyverno Authors. Installation, ImageValidatingPolicy. https://kyverno.io/docs/ (Apache-2.0)
