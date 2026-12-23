# 16강 인증·인가와 RBAC

16강 "따라 해 보기"의 실행 순서다. short 앱을 운영(`short`)과 개발(`short-dev`) 두 Namespace에 두고, API 서버에 요청을 보내는 주체를 하나씩 따라간다. 관리자 kubeconfig의 신원과 401·403을 보고, 개발자 jiwoo에게 CertificateSigningRequest로 인증서를 발급해 그룹 `short-devs`에 RoleBinding으로 권한을 준다. 이어 Pod에 들어가는 ServiceAccount Token, api 전용 ServiceAccount, CI용 ServiceAccount와 한 시간 Token, 권한 상승 검사와 계정 사용 정책, Argo CD·Traefik Controller의 권한과 AppProject를 확인한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). 인가 방식은 kubeadm 기본값 `Node,RBAC` |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: docker-1의 `registry:3`, 각 Node의 `hosts.toml`. Registry에 `short/api:1.1.0`, `1.1.1`, `1.1.2`([ch13](../ch13-ingress-gateway/) 준비 단계, [ch15](../ch15-cicd-gitops/) 4단계) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 입구 | [ch13-ingress-gateway](../ch13-ingress-gateway/)의 2단계: Gateway API v1.6.3 표준 CRD와 Traefik v3.7.17. Traefik의 ClusterRole은 7단계에서 읽는다 |
| 앱 | [ch14-helm-kustomize](../ch14-helm-kustomize/)의 `kustomize/overlays/prod`, `overlays/dev`. 7단계는 ch14 6단계로 올린 Chart `oci://10.0.1.10:5000/charts/short` 0.1.0 |
| 도구 | cp-1의 openssl 3.0.13과 python3(Ubuntu 기본). 7단계는 [Argo CD](https://github.com/argoproj/argo-cd) v3.6.0(`install.yaml`, non-HA)을 설치한다 |

Private Key, 인증서가 든 kubeconfig, Token 파일은 권한 600으로만 두고 화면이나 저장소에 적지 않는다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml`, `gateway.yaml` | 준비 | StorageClass 둘과 Gateway `short-gw`(http listener 하나) |
| `csr-jiwoo.yaml` | 2 | CertificateSigningRequest `jiwoo`: signer `kubernetes.io/kube-apiserver-client`, 기간 86400초. `REQUEST` 자리에 CSR이 들어간다 |
| `devs-rolebindings.yaml` | 3 | 그룹 `short-devs`를 short-dev에는 ClusterRole `edit`, short에는 `view`로 잇는 RoleBinding 둘 |
| `api-sa.yaml`, `api-sa-patch.yaml` | 4 | ServiceAccount `api`(automountServiceAccountToken false)와 api Deployment에 더하는 두 줄 |
| `ci-deployer.yaml` | 5 | ServiceAccount `ci-deployer`, Role `api-deployer`(Deployment get·list·watch·patch, Pod·Log 읽기), RoleBinding |
| `argocd/oci-repo.yaml` | 7 | Argo CD가 docker-1의 OCI Chart 저장소를 읽게 하는 저장소 Secret(ch15와 같음) |
| `argocd/project.yaml` | 7 | AppProject `short`: Source는 Chart 저장소만, 대상은 `short*` Namespace만 |
| `argocd/app-chart.yaml`, `argocd/app-system.yaml` | 7 | Project short의 Application 둘: short-chart(허용), kube-system(거절) |

## 실행 순서

### 준비: Cluster와 두 Namespace [cp-1]

```bash
# 격리된 실습 환경의 새 Bash에서 한 단계씩 실행한다.
# 기존 파일이나 같은 이름의 자원이 있거나 오류가 발생하면 중단한다.
set -o pipefail
umask 077
kubectl config current-context
kubectl get nodes
cp -r docker-kubernetes-labs/ch16-rbac ~/ch16
kubectl apply -f ch16/storageclass.yaml -f ch16/gateway.yaml
for n in short short-dev; do kubectl create namespace $n; \
    kubectl label namespace $n gw=short; done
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
for n in short short-dev; do create_db_secret "$n" || break; done
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계, Gateway API CRD와 Traefik은 [ch13](../ch13-ingress-gateway/)의 2단계대로 먼저 만든다(`kubectl apply --server-side -f $G/standard-install.yaml`, `kubectl apply -f ch13/traefik.yaml`). 앱은 [ch14](../ch14-helm-kustomize/)의 Kustomize overlay `prod`(short)와 `dev`(short-dev)를 그대로 쓴다. 비밀번호는 생성한 프로세스에서 kubectl의 표준 입력으로 전달한다. 위 함수의 파이프라인은 나누어 실행하거나 로그에 남기지 않는다.

### 준비: overlay 둘 [cp-1]

```bash
K=docker-kubernetes-labs/ch14-helm-kustomize/kustomize/overlays
kubectl apply -k $K/prod > /dev/null && kubectl apply -k $K/dev > /dev/null
for n in short short-dev; do kubectl -n $n rollout status deploy/api \
    --timeout 180s > /dev/null; done
kubectl get deploy,sts -A | grep -E 'NAMESPACE|short'
```

### 1단계: 관리자 kubeconfig의 신원 [cp-1]

```bash
kubectl auth whoami \
    -o jsonpath='{.status.userInfo.username} {.status.userInfo.groups}'; echo
kubectl get clusterrolebinding kubeadm:cluster-admins \
    -o jsonpath='{.roleRef.name} <- {.subjects[0].kind} {.subjects[0].name}{"\n"}'
sudo grep authorization-mode /etc/kubernetes/manifests/kube-apiserver.yaml
kubectl auth can-i '*' '*' -A
```

### 1단계 확인: 401과 403 [cp-1]

```bash
A=https://10.0.1.21:6443; CA=/etc/kubernetes/pki/ca.crt
U=$A/api/v1/namespaces/short/pods
curl -s --cacert $CA $U | grep -E '"(message|code)"'
curl -s --cacert $CA -H "Authorization: Bearer abc" $U \
    | grep -E '"(message|code)"'
```

`$A`, `$CA`는 뒤 단계에서도 쓴다. 이 실습에서는 익명 요청을 허용한다. 인증 정보가 없는 요청은 `system:anonymous`가 되어 인가에서 403, 틀린 Token은 인증에서 401이다.

### 2단계: jiwoo의 Key와 인증서 서명 요청 [cp-1]

```bash
# 기존 jiwoo.key, jiwoo.csr, jiwoo.crt, jiwoo.conf 및 동명의 CSR이 없을 때만 진행한다.
umask 077
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \
    -out jiwoo.key && chmod 600 jiwoo.key
openssl req -new -key jiwoo.key -subj "/CN=jiwoo/O=short-devs" -out jiwoo.csr
sed "s|REQUEST|$(base64 -w0 jiwoo.csr)|" ch16/csr-jiwoo.yaml \
    | kubectl create -f -
kubectl get csr jiwoo | awk '{print $1, $4, $5, $6}' | column -t
kubectl describe csr jiwoo
kubectl get csr jiwoo -o jsonpath='{.spec.request}' | base64 -d | cmp - jiwoo.csr
openssl req -in jiwoo.csr -noout -verify -subject
```

관리자는 제출된 요청과 원본이 일치하고 요청자의 신원과 서명, CN jiwoo, 그룹 short-devs, 클라이언트 인증 용도, 서명자 kubernetes.io/kube-apiserver-client, 요청 기간 86400초가 승인 대상과 일치하는지 확인한다. 출력의 REQUESTOR는 제출자다. 인증서의 주체와 구별한다. 하나라도 불명확하면 승인하지 않는다. 이 실습에서 검토한 요청만 관리자가 별도로 승인한다.

```bash
kubectl certificate approve jiwoo
kubectl get csr jiwoo | awk '{print $1, $4, $5, $6}' | column -t
```

실습에서는 cp-1이 개발자 컴퓨터 역할도 한다. Private Key `jiwoo.key`(권한 600)는 화면에 찍지 않는다. `csr-jiwoo.yaml`의 `REQUEST` 자리에 CSR을 base64로 넣는다. 승인과 발급은 별도 단계다. Pending에서 Approved로 바뀐 뒤 Issued와 status.certificate를 모두 확인한 후 다음 단계로 넘어간다.

### 2단계: 인증서와 kubeconfig [cp-1]

```bash
kubectl get csr jiwoo -o jsonpath='{.status.certificate}' \
    | base64 -d > jiwoo.crt
openssl x509 -in jiwoo.crt -noout -subject -issuer -enddate
KC="--kubeconfig jiwoo.conf"
kubectl config set-cluster short --server=$A --certificate-authority=$CA \
    --embed-certs $KC > /dev/null
kubectl config set-credentials jiwoo --client-certificate=jiwoo.crt \
    --client-key=jiwoo.key --embed-certs $KC > /dev/null
kubectl config set-context jiwoo@short-dev --cluster short --user jiwoo \
    --namespace short-dev $KC && kubectl config use-context jiwoo@short-dev $KC
```

`--embed-certs`는 인증서와 개인 키를 파일 안에 넣는다. 원본 jiwoo.key도 남으므로 jiwoo.conf와 jiwoo.key 모두 소유자만 읽고 쓸 수 있게 관리한다. `kubectl config view`는 값을 `DATA+OMITTED`로 가리지만, `--raw`는 그대로 찍으므로 쓰지 않는다.

### 2단계 확인: 인증은 통과, 인가에서 403 [cp-1]

```bash
kubectl $KC auth whoami \
    -o jsonpath='{.status.userInfo.username} {.status.userInfo.groups}'; echo
kubectl $KC get pods
```

### 3단계: 그룹에 RoleBinding 두 개 [cp-1]

```bash
kubectl apply -f ch16/devs-rolebindings.yaml
for n in short-dev short; do for v in "get pods" "create deployments" \
    "get secrets" "create pods/exec"; do \
    echo "$n $v: $(kubectl $KC auth can-i $v -n $n)"; done; done
kubectl auth can-i create deployments -n short-dev --as jiwoo --as-group short-devs
kubectl auth can-i get secrets -n short --as jiwoo --as-group short-devs
```

### 3단계 확인: 개발은 쓰고, 운영은 읽기만 [cp-1]

```bash
kubectl $KC get secret db-secret
kubectl $KC -n short get deploy api
kubectl $KC -n short get secret db-secret
kubectl $KC -n short scale deploy/api --replicas 3
kubectl $KC get nodes
```

### 4단계: Pod에 들어 있는 Token [cp-1]

```bash
kubectl -n short get pod -l app=api \
    -o jsonpath='{.items[0].spec.serviceAccountName}'; echo
kubectl -n short exec deploy/api -- \
    ls /var/run/secrets/kubernetes.io/serviceaccount
```

실제 Token은 읽거나 복사하지 않는다. 교재의 예에서 수명은 1년이지만 발급 후 3,607초는 경고 기준이다.

### 4단계 확인: Pod 삭제 전후의 인증 결과

Pod를 삭제하지 않고 교재의 응답 기록을 비교한다. 삭제 전에는 인증에 성공해도 목록 조회 권한이 없어 403이었다. 삭제가 반영된 뒤에는 해당 Pod에 묶인 Token이 무효가 되어 401이었다. 반영 시간은 환경에 따라 다르다.

### 4단계 확인: api 전용 ServiceAccount [cp-1]

```bash
kubectl apply -f ch16/api-sa.yaml
kubectl -n short patch deployment api --patch-file ch16/api-sa-patch.yaml
kubectl -n short rollout status deploy/api > /dev/null && sleep 10
kubectl -n short get pods -l app=api -o custom-columns=\
NAME:.metadata.name,SA:.spec.serviceAccountName,AUTO:.spec.automountServiceAccountToken
kubectl -n short exec deploy/api -- ls /var/run/secrets/kubernetes.io/
```

배포 저장소에서는 base의 `api.yaml`에 `serviceAccountName: api`와 `automountServiceAccountToken: false`를 적는다.

### 5단계: CI용 ServiceAccount와 한 시간 Token

ci-deployer.yaml을 열어 Role의 resources와 verbs, RoleBinding의 subjects와 roleRef를 비교한다. 파일은 적용하지 않는다. 교재에서 Token 수명은 3,600초였으며 실제 Token은 발급하거나 저장하지 않는다.

### 5단계 확인: CI 요청별 허용과 거부

교재의 요청 기록을 읽는다. short-dev의 api Image 변경과 Rollout 확인은 성공했지만 web 삭제, Secret 목록 조회, short의 Pod 목록 조회는 거부됐다. 이 Role의 patch는 short-dev의 모든 Deployment에 적용되며 Image 외의 필드도 변경할 수 있다. 삭제 요청은 실행하지 않는다.

### 6단계: 권한 상승 검사

교재의 두 거절 사례에서 요청 범위와 보유 권한을 비교한다. 민호에게 Role과 RoleBinding 생성 권한이 있어도 두 요청 모두 보유 권한 범위를 벗어나 거부됐다. 실습에서는 권한을 새로 부여하지 않는다.

### 6단계 확인: 계정 사용 권한 점검

개발자와 배포 계정의 업무를 나누어 적는다. 배포 계정의 사용 대상, 대리 권한의 필요성, 기본 Token 자동 마운트 설정을 검토한다. 감사 기록에서 요청자, 사용 계정, 시각과 작업 대상을 승인 내역과 대조한다.

### 7단계: Controller의 권한 [cp-1]

실습 전용 환경과 공식 install.yaml의 내용을 확인한다. 기존 설치나 동일한 이름의 자원이 있으면 시작하지 않는다. 각 명령의 성공을 확인한 뒤 다음 명령으로 넘어간다. 충돌이나 오류가 발생하면 중단하고 자원 소유자를 확인한다.

```bash
kubectl create namespace argocd
AC=https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.0/manifests
kubectl apply -n argocd --server-side -f $AC/install.yaml \
    | grep -c serverside-applied
kubectl -n argocd rollout status sts/argocd-application-controller \
    --timeout 300s > /dev/null
kubectl get clusterrole argocd-application-controller \
    -o jsonpath='{.rules[0]}'; echo
kubectl auth can-i '*' '*' -A \
    --as system:serviceaccount:argocd:argocd-application-controller
kubectl auth can-i list secrets -A --as system:serviceaccount:traefik:traefik
kubectl auth can-i delete secrets -A --as system:serviceaccount:traefik:traefik
```

Argo CD는 [ch15-cicd-gitops](../ch15-cicd-gitops/) 3단계와 같은 v3.6.0 공식 `install.yaml`(non-HA)이다. CLI는 쓰지 않는다.

### 7단계 확인: AppProject로 배포할 곳 좁히기 [cp-1]

```bash
n=short-chart; kubectl create namespace $n; kubectl label namespace $n gw=short
# 준비 단계에서 정의한 함수를 같은 셸에서 사용한다.
create_db_secret "$n"
kubectl -n argocd rollout status deploy/argocd-repo-server > /dev/null
kubectl apply -f ch16/argocd/oci-repo.yaml -f ch16/argocd/project.yaml
# Project short의 허용 대상이 short*인지 먼저 확인한다.
# short-system은 검증용이다. 수동 Sync를 하지 않고 거부 사유를 확인한다.
kubectl apply -f ch16/argocd/app-chart.yaml -f ch16/argocd/app-system.yaml
kubectl -n argocd wait app/short-chart --timeout 300s \
    --for=jsonpath='{.status.health.status}'=Healthy > /dev/null
kubectl -n argocd wait app/short-chart --timeout 180s \
    --for=jsonpath='{.status.sync.status}'=Synced > /dev/null
kubectl -n argocd get app
kubectl -n argocd get app short-system \
    -o jsonpath='{.status.conditions[0].message}'; echo
kubectl -n kube-system get deploy api
```

Chart는 [ch14](../ch14-helm-kustomize/) 6단계로 Registry에 올린 `charts/short:0.1.0`(OCI)이다. 저장소 Secret은 ch15와 같은 `oci-repo.yaml`이다. Namespace short-chart와 db-secret은 1단계처럼 명령으로 만든다.

### 정리: Cluster와 docker-1 [cp-1, docker-1]

```bash
# 아래는 대상 확인용이다. cp-1에서 실습 전후의 자원 목록을 비교한다.
kubectl config current-context
kubectl -n argocd get app,appproject
kubectl get ns short short-dev short-chart argocd
kubectl get pvc -A
kubectl get pv,storageclass
kubectl get csr jiwoo
kubectl get -f ch16/storageclass.yaml -f ch16/gateway.yaml
ls -ld jiwoo.key jiwoo.conf
ls -ld /srv/nfs/short    # docker-1
```

실습용 Application의 관리 자원과 동기화 상태, Namespace 안의 다른 자원, PVC와 PV 연결, 회수 정책과 백업을 먼저 확인한다. 소유자나 공유 여부가 불분명하면 중단한다. 이번 실습에서만 만든 자원과 파일을 개별 정리한다. Cluster 전체 PV와 공유 NFS 경로를 일괄 삭제하지 않는다. 다른 강의의 자료와 기존 Argo CD 설치도 보존한다.

실습용 RoleBinding 등 부여한 권한을 회수하고 남은 접근 권한을 확인한다. CSR 삭제로 이미 발급된 인증서가 폐기되지는 않는다. 실습용 Token의 만료와 무효화 여부를 확인하고 실습용 개인 키, 인증 정보가 포함된 설정 파일과 Token 사본만 정리한다.

Traefik, Gateway API CRD, helm, Registry, Gitea와 runner는 뒤 강의에서도 쓰므로 남긴다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| `Unauthorized` (401) | Token이 틀렸거나, 묶인 Pod가 지워졌거나, 만료되었다 | Token을 새로 받는다(`kubectl create token`, Pod 재시작) |
| `User "jiwoo" cannot list resource "pods"` (403) | 해당 Namespace에서 목록 조회 권한이 부족할 수 있다 | RoleBinding의 Namespace와 그룹 이름(인증서의 O)을 확인한다 |
| `cannot patch resource "deployments/scale"` | view에는 쓰기 동작이 없다 | 그 Namespace의 변경은 배포 저장소나 권한 있는 주체로 한다 |
| `is attempting to grant RBAC permissions not currently held` | 권한 상승 검사: 자기에게 없는 권한을 Role이나 Binding으로 주려 했다 | 관리자가 필요성과 최소 권한을 검토한다 |
| `ls: cannot access '/var/run/secrets/kubernetes.io/'` | ServiceAccount나 Pod에서 자동 Mount를 껐다 | API가 필요한 Pod만 켜고, 그 ServiceAccount에 필요한 Role만 잇는다 |
| `do not match any of the allowed destinations in project` | Application의 대상이 AppProject의 destinations에 없다 | 이 실습에서는 예상한 거부다. 허용 범위를 넓히지 않는다 |

## 출처

- The Kubernetes Authors. Controlling Access to the Kubernetes API, Authenticating, Authorization, Using RBAC Authorization, Role Based Access Control Good Practices, Service Accounts, Managing Service Accounts, Certificates and Certificate Signing Requests, Organizing Cluster Access Using kubeconfig Files. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Argo Project Authors. Argo CD Documentation: Projects, RBAC Configuration, Architectural Overview. https://argo-cd.readthedocs.io/ (Apache-2.0)
- Jones, M., Bradley, J., & Sakimura, N. (2015). JSON Web Token (JWT). RFC 7519. https://www.rfc-editor.org/rfc/rfc7519
