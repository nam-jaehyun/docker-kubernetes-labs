# 25강 Cluster 운영: Upgrade·백업

25강 "따라 해 보기"의 실행 순서다. 1.36.6으로 만든 kubeadm Cluster를 요청을 받는 채로 1.37.2로 올리고(control plane, worker 한 대씩), etcd Snapshot을 저장한 뒤 격리된 환경에서 데이터 복원을 시험하고 기존 장애 기록과 비교한다. 마지막으로 인증서의 남은 기간을 보고 worker-2를 교체한다. HA control plane과 Multi-Cluster는 이론만 다룬다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)대로 만든 cp-1, worker-1, worker-2. **단, Kubernetes 1.36.6으로 만든다**(아래 준비 단계) |
| 올릴 버전 | Kubernetes 1.36.6 → 1.37.2 (`pkgs.k8s.io`의 `v1.36` → `v1.37` 저장소, Package `1.36.6-1.1` → `1.37.2-1.1`). etcd 3.6.8 → 3.7.0, CoreDNS 1.14.2 → 1.14.6 |
| 그 밖의 버전 | containerd 2.4.2, runc 1.5.2, Calico 3.33.0, NFS CSI Driver v4.13.6, etcdctl·etcdutl 3.7.0(공식 Release) |
| Registry | docker-1의 `registry:3`(TLS): [ch05](../ch05-workloads/) 1~2단계 + [ch17](../ch17-workload-supply-chain/) 5단계 |
| db 저장소 | docker-1의 NFS 서버: [ch12](../ch12-stateful-storage/)의 "docker-1의 NFS 서버" |
| Image | `10.0.1.10:5000/short/api:1.3.0`, `postgres:18.6`, `redis:8.10.3`, `busybox:1.37.0` |

Upgrade와 etcd 복구는 Cluster 전체를 바꾼다. 다른 실습이나 서비스가 쓰는 Cluster에서는 하지 않는다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml` | 준비 | StorageClass `short-nfs`(Retain), `short-nfs-tmp` |
| `db.yaml` | 준비 | db 보안 버전(Headless Service, StatefulSet, short-nfs 1Gi) |
| `cache.yaml` | 준비 | Redis 8.10.3 Deployment와 Service `cache`(emptyDir) |
| `api-config-v2.yaml`, `api.yaml` | 준비 | api 1.3.0 보안 버전(replicas 2, `/tmp`는 emptyDir), SHORT_CACHE_URL |
| `pdb.yaml` | 준비 | api의 PodDisruptionBudget(`maxUnavailable: 1`) |
| `hit.sh` | 2~3 | api와 apiserver `/readyz`에 요청하고 응답 코드를 적는다 |
| `hits.sh` | 3 | `hit.sh` 기록의 요약(코드별 수, 실패가 이어진 구간) |
| `install-etcd.sh` | 4 | etcd 공식 Release에서 `etcdctl`, `etcdutl`을 받아 SHA256 확인 후 설치 |
| `after-snap.yaml` | 5 | 강의의 사고 사례에서 Snapshot 뒤에 만든 시험용 Deployment(busybox) |

## 1.36.6으로 만들기

새 VM에서 시작하면 [ch04](../ch04-k8s-architecture/) README의 1~5단계를 그대로 하되 다음 세 곳만 바꾼다.

```bash
# 2단계 [모든 Node]: 저장소와 Package
K=https://pkgs.k8s.io/core:/stable:/v1.36/deb
sudo apt-get install -y -qq kubelet=1.36.6-1.1 kubeadm=1.36.6-1.1 kubectl=1.36.6-1.1 > /dev/null 2>&1
# 3단계 [cp-1]: init의 판
umask 077
# 기존 kubeadm-init.log가 없을 때만 진행한다. 가입 정보가 포함될 수 있다.
sudo kubeadm init --apiserver-advertise-address=10.0.1.21 \
    --pod-network-cidr=192.168.0.0/16 --kubernetes-version=v1.36.6 \
    > kubeadm-init.log 2>&1
```

`kubernetes.list`의 줄도 `v1.36`이 된다(위 `K`로 만든다). containerd 설정, Calico, worker 합류는 ch04와 같다.

## 기존 Cluster와 분리하기

기존 환경을 유지하고 별도의 새 실습 VM 세 대를 준비한다. 실습 전용 네트워크와 전용 NFS 저장소를 사용한다. 경로가 같아도 기존 데이터가 있거나 다른 서비스와 연결되어 있으면 중단한다. 위 준비 절차와 ch04의 설치 순서를 따라 새 환경을 구성한다. 실습 전 노드, 저장소, 네임스페이스 목록과 백업 위치를 기록한다.

## 실행 순서

`[cp-1]`, `[worker-1]` 같은 표시는 명령을 실행할 Node다. 한 단계에 여러 Node가 있으면 cp-1이 아닌 줄 끝에 Node 이름을 주석으로 달았다.

### 준비: 1.36.6 Cluster [cp-1]

```bash
kubectl get nodes
kubectl version
```

이 강의는 Cluster를 1.36에서 1.37로 올리므로, 1.36으로 만든 Cluster에서 시작한다. [ch04](../ch04-k8s-architecture/)의 README를 그대로 따르되 위의 ‘1.36.6으로 만들기’를 참조한다. 기존 환경을 유지하고 새 VM을 준비한다.

### 준비: 앱과 요청 기록 [cp-1]

홈 디렉터리에서 시작한다. Python 3과 새 전용 DB가 필요하다. 각 명령의 성공 여부를 확인하고 오류가 나면 중단한다.

```bash
kubectl config current-context
kubectl get storageclass,csidriver
kubectl get ns
```

short, short-nfs, short-nfs-tmp, NFS CSI Driver, ch25 폴더가 이미 있거나 저장소가 기존 서비스와 연결되어 있다면 중단한다. NFS 주소와 경로가 이번 실습 전용인지 확인한다.

```bash
L=docker-kubernetes-labs
mkdir ch25 && cp -r "$L/ch25-cluster-ops/." ch25/
```

복사 성공 후 설치할 파일의 출처와 버전을 확인한다.

```bash
G=https://raw.githubusercontent.com/kubernetes-csi
N=$G/csi-driver-nfs/v4.13.6/deploy/v4.13.6
kubectl apply -f $N/rbac-csi-nfs.yaml -f $N/csi-nfs-driverinfo.yaml \
    -f $N/csi-nfs-controller.yaml -f $N/csi-nfs-node.yaml > /dev/null
kubectl -n kube-system rollout status deploy/csi-nfs-controller --timeout=180s
kubectl -n kube-system rollout status ds/csi-nfs-node --timeout=180s
kubectl apply -f ch25/storageclass.yaml > /dev/null && kubectl create ns short
kubectl label ns short pod-security.kubernetes.io/enforce=restricted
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

Secret 생성에 성공한 뒤에만 앱을 배포한다.

```bash
for f in db cache api-config-v2 api pdb; do kubectl apply -f ch25/$f.yaml || break; \
    done > /dev/null
kubectl -n short rollout status sts/db --timeout 180s > /dev/null
for d in cache api; do kubectl -n short rollout status deploy/$d \
    --timeout 180s > /dev/null; done
```

배포가 끝나고 모든 앱이 준비되면 서비스 주소를 확인한다. 새 DB에서 a1b2c3이 사용되지 않았을 때만 생성하고 성공 응답을 확인한 뒤 조회한다.

```bash
C=http://$(kubectl -n short get svc api -o jsonpath='{.spec.clusterIP}'):8000
curl -s -o /dev/null -w '%{http_code}\n' -X POST \
    -H 'Content-Type: application/json' \
    -d '{"code":"a1b2c3","url":"https://www.example.com/docs/start"}' $C/links
curl -s -o /dev/null -w '%{http_code}\n' $C/a1b2c3
kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

Registry는 [ch05](../ch05-workloads/) 1~2단계와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS)대로, docker-1의 NFS 서버는 [ch12](../ch12-stateful-storage/)의 "docker-1의 NFS 서버"대로 먼저 만든다. Node의 `/etc/containerd/certs.d/10.0.1.10:5000/hosts.toml`과 CA는 kubeadm reset으로 지워지지 않는다. api Image `10.0.1.10:5000/short/api:1.3.0`이 Registry에 없으면 docker-1에서 `docker build -t 10.0.1.10:5000/short/api:1.3.0 app && docker push 10.0.1.10:5000/short/api:1.3.0`(저장소 최상위 [`app/`](../app/))으로 올린다. 위 명령은 NFS CSI Driver v4.13.6도 설치한다(새로 만든 Cluster에는 없다). db와 api는 보안 버전, cache는 Redis 8.10.3, `pdb.yaml`은 api에 `maxUnavailable: 1`을 건다. 이 강의는 입구(Gateway, Traefik) 없이 cp-1에서 api Service의 ClusterIP로 요청한다.

### 1단계: 지금 버전과 올릴 수 있는 버전 [cp-1]

```bash
sudo kubeadm upgrade plan > pre.log 2>&1; echo "exit $?"
grep -E 'versions|newer' pre.log | sed 's/^I[0-9]* [0-9:.]* *[0-9]* //'
kubectl get --raw /metrics | grep '^apiserver_requested_deprecated_apis' \
    | cut -d'{' -f2 | cut -c1-80
kubectl get nodes -o custom-columns=NAME:.metadata.name,\
KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion
```

`kubeadm upgrade plan`은 자기 버전(1.36.6)보다 새로운 Minor Version을 제안하지 않는다(`remote version is much newer ... falling back to: stable-1.36`). `apiserver_requested_deprecated_apis`는 사라질 예정인 API를 요청한 기록이다. 1.36에서는 core/v1 Endpoints가 남는다(EndpointSlice로 대체 예정, 제거 버전은 정해지지 않음).

### 2단계: kubeadm을 1.37.2로 [cp-1]

먼저 복구 가능한 백업과 변경 계획을 확인한다. 각 노드에서 저장소 설정을 백업하고 대상 줄과 버전이 예시와 일치하는지 확인한다. 기존 로그가 있으면 별도로 보존하고 새 파일을 사용한다. 각 명령이 실패하면 다음 작업을 중단하고 패키지 잠금 상태도 점검한다.

cp-1의 별도 터미널에서 실습 클러스터와 앱 주소를 확인하고 기록을 시작한다. 이 터미널은 3단계가 끝날 때까지 유지한다.

```bash
kubectl config current-context
IP=$(kubectl -n short get svc api -o jsonpath='{.spec.clusterIP}')
C=http://${IP:?}:8000
set -C
bash ch25/hit.sh "${C:?}/a1b2c3" > hits.txt
```

원래 터미널에서 진행한다.

```bash
sudo sed -i 's/v1[.]36/v1.37/' /etc/apt/sources.list.d/kubernetes.list
sudo apt-get update -qq
sudo apt-mark unhold kubeadm > /dev/null && sudo apt-get install -y -qq \
    kubeadm=1.37.2-1.1 > /dev/null 2>&1 && sudo apt-mark hold kubeadm
kubeadm version -o short
sudo kubeadm upgrade plan > plan.log 2>&1; echo "exit $?"
grep -E '^(kubelet|kube-[a-z-]*|etcd|CoreDNS) ' plan.log \
    | awk '{print $1, $(NF-1), $NF}' | uniq | column -t
```

`hit.sh`는 api(`302`가 정상)와 apiserver의 `/readyz`(`200`이 정상)에 요청하고 두 요청을 마친 시각과 응답 코드를 `hits.txt`에 적고 0.5초를 기다린다. 000은 HTTP 응답 코드를 얻지 못한 경우다. 3단계 끝에서 멈춘다. 저장소 줄은 Minor Version마다 다르므로 `v1.36`을 `v1.37`로 바꾼다(Key는 같다).

### 2단계 확인: upgrade apply [cp-1]

```bash
S0=$(date +%s); sudo kubeadm upgrade apply v1.37.2 --yes > apply.log 2>&1; \
    echo "exit $? after $(( $(date +%s) - S0 ))s"
grep -E 'Component|addon|SUCCESS' apply.log | sed 's/^\[[a-z/-]*\] //'
grep -c Renewing apply.log
kubectl -n kube-system get pods -l tier=control-plane \
    -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
```

apply는 3분쯤 걸린다. 새 Image를 받고, etcd, kube-apiserver, kube-controller-manager, kube-scheduler 순서로 정적 Pod Manifest를 바꾸며(옛 Manifest는 `/etc/kubernetes/tmp`에 남는다), 구성 요소 인증서를 새로 만들고, 끝에 CoreDNS와 kube-proxy를 바꾼다. etcd는 3.6.8에서 3.7.0으로 바뀐다.

### 2단계 확인: cp-1의 kubelet [cp-1]

```bash
kubectl drain cp-1 --ignore-daemonsets
sudo apt-mark unhold kubelet kubectl > /dev/null && \
    sudo apt-get install -y -qq kubelet=1.37.2-1.1 kubectl=1.37.2-1.1 > /dev/null 2>&1 && \
    sudo apt-mark hold kubelet kubectl > /dev/null
sudo systemctl daemon-reload && sudo systemctl restart kubelet
kubectl wait --for=condition=Ready node/cp-1 --timeout=180s &&
kubectl uncordon cp-1
kubectl get nodes
```

Ready가 확인된 뒤에만 uncordon한다. Forbidden이 지속되면 접속 대상과 권한을 확인한다. 노드와 앱이 정상으로 돌아오기 전에는 다음 작업을 진행하지 않는다.

두 워커 모두 drain 전에 다른 노드의 여유 용량, PDB와 데이터 보존 여부를 확인한다. --delete-emptydir-data는 emptyDir의 데이터를 삭제하므로 보존할 데이터가 없고 중단이 허용되는 이 실습 환경에만 사용한다.

### 3단계: worker-1 비우기 [worker-1, cp-1]

```bash
sudo sed -i 's/v1[.]36/v1.37/' /etc/apt/sources.list.d/kubernetes.list    # worker-1
sudo apt-get update -qq && sudo apt-mark unhold kubeadm > /dev/null && \
    sudo apt-get install -y -qq kubeadm=1.37.2-1.1 > /dev/null 2>&1    # worker-1
sudo kubeadm upgrade node > node.log 2>&1 && tail -1 node.log    # worker-1
kubectl drain worker-1 --ignore-daemonsets
```

worker에서는 `kubeadm upgrade node`가 kubelet 설정만 새로 받는다. `--delete-emptydir-data` 없이 drain하면 emptyDir를 쓰는 Pod(api의 `/tmp`, CSI Controller) 때문에 멈추지만, Node는 cordon된 채로 남는다.

### 3단계 확인: worker-1 비우기와 패키지 갱신

cp-1에서 데이터 보존 및 퇴거 조건을 확인한 후 진행한다.

```bash
kubectl drain worker-1 --ignore-daemonsets --delete-emptydir-data
kubectl -n short get pods -o wide
```

퇴거 성공과 대체 Pod의 준비를 확인하고 worker-1에서 다음 명령을 실행한다.

```bash
sudo apt-mark unhold kubelet kubectl &&
    sudo apt-get install -y kubelet=1.37.2-1.1 kubectl=1.37.2-1.1 &&
    sudo apt-mark hold kubeadm kubelet kubectl
sudo systemctl daemon-reload && sudo systemctl restart kubelet
```

cp-1에서 worker-1의 준비 상태와 버전을 확인한다.

```bash
kubectl wait --for=condition=Ready node/worker-1 --timeout=180s &&
    kubectl uncordon worker-1
kubectl get nodes
kubectl -n short get pods -o wide
```

uncordon은 새 Pod를 받게 할 뿐, 옮겨 간 Pod를 되돌리지 않는다.

### 3단계 확인: worker-2와 요청 기록 [worker-2, cp-1]

```bash
sudo sed -i 's/v1[.]36/v1.37/' /etc/apt/sources.list.d/kubernetes.list && \
    sudo apt-get update -qq && \
    sudo apt-mark unhold kubeadm kubelet kubectl > /dev/null && \
    sudo apt-get install -y -qq kubeadm=1.37.2-1.1 > /dev/null 2>&1    # worker-2
sudo kubeadm upgrade node > node.log 2>&1 && tail -1 node.log    # worker-2
kubectl drain worker-2 --ignore-daemonsets --delete-emptydir-data
sudo apt-get install -y -qq kubelet=1.37.2-1.1 kubectl=1.37.2-1.1 \
    > /dev/null 2>&1 && sudo apt-mark hold kubeadm kubelet kubectl > /dev/null    # worker-2
sudo systemctl daemon-reload && sudo systemctl restart kubelet    # worker-2
kubectl wait --for=condition=Ready node/worker-2 --timeout=180s &&
kubectl uncordon worker-2
kubectl get nodes
```

api 두 개가 모두 worker-2에 있으므로 drain은 PDB 때문에 하나씩 퇴거하며 5초마다 다시 시도한다. db-0가 옮겨 가는 동안 api의 readiness(`/readyz`는 db 연결을 본다)가 실패해 요청이 끊긴다. 실패 구간은 실행할 때마다 다르다.

### 3단계 확인: 요청 기록 집계 [cp-1]

기록 전용 터미널에서 Ctrl+C로 이번 수집만 종료한 뒤 집계한다.

```bash
bash ch25/hits.sh hits.txt
```

한 행에는 앱과 API 서버 요청이 하나씩 있다. 강의의 647행에서 앱의 302 응답은 571건이고 나머지는 76건이다. API 서버 점검은 200 응답 513건과 나머지 134건이다. 실패 시각을 배포 기록과 대조한다.

### 4단계: etcd Snapshot [cp-1]

전용 실습 환경과 설치 경로를 확인한다. Linux amd64 예시다. 같은 버전의 도구가 있으면 설치를 건너뛴다. 기존 도구를 덮어쓰지 않는다. 아래 설치 도구는 공식 배포본과 같은 곳에서 받은 SHA256SUMS를 대조한다.

```bash
bash ch25/install-etcd.sh v3.7.0
```

보호된 저장 경로를 준비한다. 같은 이름의 파일이나 링크가 있으면 새 이름으로 바꾼다. 명령이 실패하면 중단한다.

```bash
P=/etc/kubernetes/pki/etcd
S=/var/backups/etcd-$(date +%F-%H%M).db
sudo etcdctl --endpoints=https://127.0.0.1:2379 --cacert="$P/ca.crt" \
    --cert="$P/server.crt" --key="$P/server.key" snapshot save "$S"
sudo etcdutl --write-out=table snapshot status "$S"
sudo ls -l "$S"
```

이 실습의 Snapshot에는 Secret이 포함될 수 있다. 접근을 제한하고 클러스터 밖에도 암호화한 사본을 보관한다. DB 데이터와 인증서는 별도로 백업한다.

### 5단계: 사고 기록 대조

기존 강의에서 백업 시점에는 short가 존재했다. 그 뒤 default에 after-snap이 생성되고 short가 삭제되면서 api 주소에 대한 HTTP 응답 코드를 얻지 못했다. 이 사례는 기록으로만 비교한다. 실제 Namespace를 삭제하거나 운영 중인 Manifest와 데이터 디렉터리를 옮기지 않는다.

### 5단계 확인: 격리된 단일 노드 복원 시험

원본 클러스터와 네트워크 및 저장소가 분리된 시험용 VM에서 실행한다. 검증한 사본의 절대 경로를 S에 지정한다. 원본 저장소는 연결하지 않는다. 사본과 설치된 도구의 버전, 접근 권한, 사용 가능한 공간을 먼저 확인한다.

```bash
sudo etcdutl snapshot status "${S:?}" -w table
D=$(sudo mktemp -d /var/lib/etcd-test.XXXXXXXX)
sudo etcdutl snapshot restore "${S:?}" --data-dir "${D:?}/data"
```

복원 명령이 성공했는지 확인하고 생성 경로를 기록한다. 이 단계는 새 데이터 디렉터리 생성까지만 시험한다. API 서버나 앱이 자동으로 시작되지는 않는다. 복구 데이터에도 원본과 같은 접근 제한 및 보존 정책을 적용한다.

### 5단계 확인: 기존 복구 사례와 비교

기존 사례에서 작업을 시작한 뒤 API가 준비되기까지 37초가 걸렸다. 이는 앱 정상화까지 걸린 시간이 아니다. 아래 조회는 별도의 복구 클러스터까지 준비된 경우에만 진행한다. 대상과 인증서, 구성원 정보와 전용 스토리지 연결을 확인한다.

```bash
kubectl config current-context
kubectl get --raw /readyz --request-timeout=10s
kubectl get nodes
kubectl -n kube-system get pods -o wide
kubectl -n short get pods -o wide
kubectl -n short get events
kubectl -n short get svc db
kubectl -n short get endpointslice -l kubernetes.io/service-name=db
kubectl -n short get pvc
kubectl -n short rollout status deploy/api --timeout=180s
kubectl -n default get deploy after-snap
```

기존 사례에서는 short가 돌아오고 after-snap은 NotFound였다. 링크 데이터는 NFS에 남아 있었다. 복구 환경의 전용 DB가 연결되고 api 주소가 맞는지 확인해 링크의 응답과 이동 대상을 검사한다. db 이름 해석에 문제가 있으면 서비스, DNS 응답, 관련 로그를 먼저 확인한다. 이름으로 실행 중인 컨테이너를 찾지 못한 것만으로 특정 Pod의 정리를 확정할 수 없다.

### 6단계: 인증서의 남은 기간 [cp-1]

원래의 실습 클러스터로 돌아와 접속 대상을 다시 확인한다.

```bash
sudo kubeadm certs check-expiration
```

강의에서는 admin.conf 등 갱신된 구성 요소 인증서에 364일이 남았고 CA의 만료일은 그대로였다. 실제 결과는 발급일과 갱신 설정, 조회 시점에 따라 달라진다.

### 6단계 확인: worker-2 교체 전후 비교 [cp-1]

응답 중인 실습용 worker-2를 교체하는 예다. 다음 조회로 실습 대상을 확인한다.

```bash
kubectl config current-context
kubectl get nodes -o wide
kubectl get pods -A --field-selector spec.nodeName=worker-2
kubectl get pdb -A
```

1. 로컬 데이터와 연결된 볼륨을 확인한다. 필요한 데이터를 백업하고 다른 노드의 여유 용량과 퇴거 허용 범위를 확인한다. 확인할 수 없다면 교체하지 않는다.
2. 별도 VM에 버전과 설정을 맞추고 Registry CA와 hosts.toml을 준비한다. 기존 노드의 작업을 안전하게 옮긴 뒤 기존 노드를 분리한다. 기존 VM과 새 VM이 같은 이름으로 동시에 접속하지 않게 한다.
3. 관리자가 승인한 절차에 따라 새 노드를 가입시킨다. 가입 명령은 자격 증명을 포함하므로 비공개로 전달하고 화면이나 일반 로그에 남기지 않는다. 가입 직후 이번 교체용 토큰을 폐기한다.

```bash
kubectl get nodes
kubectl -n short get pods -o wide
```

새 worker-2가 Ready인지 확인한다. 기존 Pod는 worker-1에 남을 수 있다. 새 Pod의 배치는 여유 자원과 배치 조건에 따라 달라진다.

### 정리 전 확인 [cp-1]

```bash
kubectl config current-context
kubectl get namespace short
kubectl -n short get pods -o wide
kubectl get pvc -A
kubectl get pv
kubectl get storageclass
kubectl get nodes
kubectl get pods -A
```

실습 전 기록과 비교한다. 이번 실습에만 속한 자원을 확인하고 소유자, 연결된 PVC와 PV, 회수 정책 및 백업을 검토한 뒤 개별 정리한다. 공유 NFS 경로, 기존 도구, 다른 작업의 로그와 복구에 필요한 사본은 보존한다.

Snapshot과 이전 etcd 데이터, /etc/kubernetes/tmp의 사본에는 Secret이 들어 있을 수 있다. 접근을 제한하고 복구 검증 후 보존 기한이 지난 사본만 안전하게 폐기한다. 마지막으로 노드 상태와 앱 응답, 기존 서비스의 정상 동작을 확인한다.

## 자주 만나는 오류

| 증상 | 가능한 원인 | 먼저 확인할 사항 |
|---|---|---|
| Forbidden | 잘못된 접속 대상, 권한 부족 | 현재 컨텍스트와 사용자 권한 |
| drain 중 로컬 저장소 경고 | emptyDir 사용 | 데이터 보존 및 백업 필요 여부 |
| 퇴거 거절 | PDB가 허용하는 중단 수 초과 | 대체 Pod 준비 상태와 남은 용량 |
| 복구 뒤 Manifest 미반영 | 경로 오류, 권한 부족 | 관리자 권한으로 실제 경로와 파일 확인 |
| db 이름 해석 실패 | Service 누락, DNS 장애 | Service와 DNS 응답, 관련 로그 |
| CRI 연결 거절 | 런타임 중단, 소켓 설정 오류 | 런타임 상태와 소켓 경로 |

## 출처

- Kubernetes 공식 문서(kubernetes.io, CC BY 4.0): Upgrading kubeadm clusters, Upgrading Linux nodes, Changing The Kubernetes Package Repository, Version Skew Policy, Operating etcd clusters for Kubernetes, Certificate Management with kubeadm, kubeadm join, kubeadm reset, Safely Drain a Node
- etcd 문서(etcd.io, Apache-2.0): Disaster recovery

