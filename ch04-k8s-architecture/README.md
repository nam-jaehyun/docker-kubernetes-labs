# 4강 Kubernetes 구조와 선언적 관리: kubeadm Cluster 만들기

4강 "따라 해 보기"의 실행 순서다. Ubuntu VM 세 대(cp-1, worker-1, worker-2)로 kubeadm Cluster를 만들고, web Deployment 하나로 Control Plane과 Node의 구성 요소, Reconcile Loop, Object의 spec과 status를 확인한다.

마지막 단계에서도 Node와 Control Plane은 지우지 않는다.

## 필요한 것

| 항목 | 값 |
|---|---|
| 서버 | Ubuntu 24.04 LTS VM 세 대. 각 2 vCPU, 메모리 4GB, 디스크 20GB 이상 (kubeadm은 Control Plane에 2 vCPU 이상을 요구한다) |
| 네트워크 | 세 VM이 서로 통신할 수 있는 같은 네트워크. Node 사이에 TCP 6443(apiserver), 10250(kubelet), 179(Calico BGP)와 IP-in-IP(IP 프로토콜 4)가 통해야 한다 |
| Kubernetes | 1.37.2 (`pkgs.k8s.io`의 `v1.37` 저장소, Package `1.37.2-1.1`) |
| Container Runtime | containerd 2.4.2, runc 1.5.2 (Docker 공식 apt 저장소의 `containerd.io` Package `2.4.2-3~ubuntu.24.04~noble`, Docker Engine은 설치하지 않는다) |
| CNI | Calico 3.33.0 (Manifest `calico.yaml`, Pod 주소 범위 `192.168.0.0/16`) |
| 그 밖의 버전 | etcd 3.7.0, CoreDNS(kubeadm 기본), kubernetes-cni 1.9.1, cri-tools 1.37.0 |
| Image | `nginx:1.29.8` (web Deployment) |

| Host | 주소 | 역할 |
|---|---|---|
| cp-1 | 10.0.1.21 | Control Plane |
| worker-1 | 10.0.1.31 | Worker |
| worker-2 | 10.0.1.32 | Worker |

주소는 예시다. 자기 VM의 주소를 쓰고, 아래 명령의 `10.0.1.21`, `10.0.1.31`, `10.0.1.32`도 같이 바꾼다. Pod 주소 범위 `192.168.0.0/16`이 VM 네트워크와 겹치면 다른 범위를 쓰고, Calico Manifest의 `CALICO_IPV4POOL_CIDR`도 같은 값으로 바꾼다.

이 저장소를 cp-1의 홈 디렉터리에 `docker-kubernetes-labs`라는 이름으로 받아 둔다.

```bash
git clone https://github.com/nam-jaehyun/docker-kubernetes-labs ~/docker-kubernetes-labs
```

## 이 폴더의 파일

| 파일 | 쓰는 단계 | 내용 |
|---|---|---|
| `k8s-sysctl.conf` | 1 | `/etc/sysctl.d/k8s.conf`에 두는 Kernel 설정 (IPv4 Forwarding) |
| `kubernetes.list` | 2 | `/etc/apt/sources.list.d/kubernetes.list`에 두는 저장소 줄 (v1.37) |
| `web.yaml` | 8~11 | Namespace `short`의 web Deployment (nginx:1.29.8, replicas 3) |

Calico Manifest는 저장소에 두지 않고, 4단계에서 버전을 고정한 주소로 받는다.

## 실행 순서

`[모든 Node]`는 cp-1, worker-1, worker-2에서 모두 실행하고, `[cp-1]`, `[worker]`는 해당 Node에서만 실행한다.

### 1단계: Node 준비 [모든 Node]

Hostname은 Node마다 `cp-1`, `worker-1`, `worker-2`로 바꾼다.

```bash
sudo hostnamectl set-hostname cp-1          # worker-1, worker-2에서는 각자의 이름
echo '10.0.1.21 cp-1' | sudo tee -a /etc/hosts
echo '10.0.1.31 worker-1' | sudo tee -a /etc/hosts
echo '10.0.1.32 worker-2' | sudo tee -a /etc/hosts

sudo swapoff -a
sudo sed -i '/\sswap\s/ s/^/#/' /etc/fstab

echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/k8s.conf
sudo sysctl --system > /dev/null; sysctl net.ipv4.ip_forward
```

containerd는 docker-1과 같은 Docker 공식 apt 저장소에서 받는다. Node에는 Docker Engine 없이 `containerd.io`만 설치한다.

```bash
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
sudo tee /etc/apt/sources.list.d/docker.sources > /dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
sudo apt-get update -qq; apt-cache policy containerd.io | head -3
sudo apt-get install -y -qq containerd.io > /dev/null 2>&1
containerd --version; runc --version | head -1
```

`containerd.io`가 설치하는 `/etc/containerd/config.toml`은 `disabled_plugins = ["cri"]`로 CRI Plugin을 꺼 둔다(Docker Engine용 설정). Kubernetes에서는 기본 설정을 새로 만들고, cgroup Driver를 systemd로 바꾸고, Registry별 접속 설정을 둘 디렉터리(`/etc/containerd/certs.d`)를 지정한다. 기본 설정은 이 디렉터리 값(`config_path`)이 비어 있어, 나중에 `hosts.toml`을 두어도 읽지 않는다.

```bash
grep -n disabled_plugins /etc/containerd/config.toml       # 15:disabled_plugins = ["cri"]
F=/etc/containerd/config.toml
containerd config default | sudo tee $F > /dev/null
sudo sed -i -e 's/SystemdCgroup = false/SystemdCgroup = true/' \
    -e "/images'.registry]/,+1 s|config_path = ''|config_path = '/etc/containerd/certs.d'|" $F
grep -n -E 'SystemdCgroup|sandbox = |disabled_plugins|certs.d' $F
sudo systemctl restart containerd; systemctl is-active containerd
```

확인할 값: `disabled_plugins = []`, `sandbox = 'registry.k8s.io/pause:3.10.2'`, `config_path = '/etc/containerd/certs.d'`, `SystemdCgroup = true`, `active`.

### 2단계: kubeadm, kubelet, kubectl [모든 Node]

```bash
sudo apt-get install -y -qq apt-transport-https ca-certificates curl gpg > /dev/null 2>&1
K=https://pkgs.k8s.io/core:/stable:/v1.37/deb
curl -fsSL $K/Release.key \
    | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] $K/ /" \
    | sudo tee /etc/apt/sources.list.d/kubernetes.list > /dev/null
sudo apt-get update -qq; apt-cache madison kubeadm | head -2
sudo apt-get install -y -qq kubelet=1.37.2-1.1 kubeadm=1.37.2-1.1 kubectl=1.37.2-1.1 > /dev/null 2>&1
sudo apt-mark hold kubelet kubeadm kubectl

dpkg-query -W kubeadm kubelet kubectl kubernetes-cni containerd runc
kubeadm version -o short; kubelet --version
systemctl is-enabled kubelet; systemctl is-active kubelet     # enabled, inactive
```

kubelet은 init이나 join이 설정 파일을 쓰기 전까지 `inactive`다.

### 3단계: kubeadm init [cp-1]

```bash
sudo kubeadm init --apiserver-advertise-address=10.0.1.21 \
    --pod-network-cidr=192.168.0.0/16 --kubernetes-version=v1.37.2 \
    > kubeadm-init.log 2>&1; echo "exit $?"
grep -E 'apiserver serving|Creating static|essential addon|initialized' kubeadm-init.log
tail -20 kubeadm-init.log
```

`kubeadm-init.log`의 마지막에 나오는 `kubeadm join ...` 명령에는 Token과 CA Hash가 들어 있다. 저장소나 공개된 곳에 올리지 않는다.

### 4단계: kubeconfig와 Calico [cp-1]

```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
kubectl get nodes                                   # cp-1 NotReady (CNI 없음)
kubectl describe node cp-1 | grep -E '^\s+Ready\s'

curl -fsSLO https://raw.githubusercontent.com/projectcalico/calico/v3.33.0/manifests/calico.yaml
grep -E 'image: ' calico.yaml | sort -u
grep -A1 -E 'CALICO_IPV4POOL_(IPIP|VXLAN)$' calico.yaml
kubectl apply -f calico.yaml > calico-apply.log; wc -l < calico-apply.log
kubectl -n kube-system rollout status ds/calico-node --timeout=300s
kubectl get nodes                                   # cp-1 Ready
```

기본 Manifest는 Node 사이를 IP-in-IP로 잇는다. Hypervisor나 Cloud의 방화벽이 IP-in-IP를 막아 다른 Node의 Pod에 닿지 않으면, apply 전에 `calico.yaml`에서 `CALICO_IPV4POOL_IPIP`를 `Never`, `CALICO_IPV4POOL_VXLAN`을 `Always`로 바꾸고 UDP 4789를 연다.

### 5단계: worker 합류 [worker]

cp-1에서 join 명령을 새로 만들어 worker에서 실행한다(init Log의 명령도 24시간 안에는 쓸 수 있다).

```bash
kubeadm token create --print-join-command          # cp-1
sudo kubeadm join 10.0.1.21:6443 --token <토큰> \
    --discovery-token-ca-cert-hash sha256:<해시>     # worker-1, worker-2
sudo ls /etc/kubernetes /etc/kubernetes/manifests   # manifests는 비어 있다
```

### 6~7단계: Node와 구성 요소 [cp-1, worker-1]

```bash
kubectl -n kube-system rollout status ds/calico-node --timeout=300s
kubectl get nodes -o wide
ls /etc/kubernetes/manifests
sudo grep -h -E '^\s+image:' /etc/kubernetes/manifests/*.yaml
sudo grep -E -- '--(etcd-servers|advertise-address|service-cluster-ip-range)=' \
    /etc/kubernetes/manifests/kube-apiserver.yaml
kubectl get pods -n kube-system -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,STATUS:.status.phase
kubectl get pod -n kube-system kube-apiserver-cp-1 \
    -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}'; echo
kubectl get daemonset -n kube-system
ps -eo comm | grep -E '^(kube|etcd)' | sort
```

worker-1에서:

```bash
sudo apt-get install -y -qq cri-tools > /dev/null 2>&1
echo 'runtime-endpoint: unix:///run/containerd/containerd.sock' | sudo tee /etc/crictl.yaml
systemctl is-active kubelet containerd
ps -eo comm | grep -E '^(kube|etcd|containerd)' | sort | uniq -c
sudo crictl ps | awk 'NR>1 {print $(NF-4), $(NF-1), $NF}' | column -t
```

### 8단계: web Deployment와 Event [cp-1]

```bash
cp -r docker-kubernetes-labs/ch04-k8s-architecture ~/short
kubectl create namespace short
kubectl apply -f short/web.yaml
kubectl -n short rollout status deploy/web --timeout=180s
kubectl -n short get deploy,rs
kubectl -n short get pods -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,IP:.status.podIP,NODE:.spec.nodeName
kubectl -n short get events --sort-by=.metadata.creationTimestamp \
    -o custom-columns=FROM:.source.component,REASON:.reason,OBJECT:.involvedObject.name
```

### 9단계: Reconcile Loop [cp-1]

```bash
POD=$(kubectl -n short get pods -o jsonpath='{.items[0].metadata.name}'); echo $POD
kubectl -n short delete pod $POD
kubectl -n short get events --sort-by=.metadata.creationTimestamp \
    -o custom-columns=FROM:.source.component,REASON:.reason,OBJECT:.involvedObject.name | tail -6

sed -i 's/replicas: 3/replicas: 5/' short/web.yaml
kubectl diff -f short/web.yaml | grep -E '^[-+] '
kubectl apply -f short/web.yaml
kubectl apply -f short/web.yaml          # unchanged
kubectl create -f short/web.yaml         # AlreadyExists
kubectl -n short scale deploy web --replicas=2
kubectl diff -f short/web.yaml | grep -E '^[-+] '
kubectl apply -f short/web.yaml          # 다시 5개
```

Node 장애 확인(선택, 약 6분): worker-2를 끄고(`sudo systemctl poweroff` 또는 Hypervisor에서 정지) cp-1에서 `kubectl get nodes`, `kubectl -n short get pods -o wide`를 몇 분 간격으로 본다. 약 50초 뒤 worker-2가 `NotReady`가 되고, 5분(기본 `tolerationSeconds` 300초) 뒤 worker-2의 Pod는 `Terminating`, 같은 수의 새 Pod가 worker-1에 생긴다. 확인한 뒤 worker-2를 다시 켠다.

### 10~11단계: spec과 status, etcd [cp-1]

```bash
kubectl -n short get deploy web -o yaml \
    | grep -E '^(spec|status):|^  [a-zA-Z]*(eneration|eplicas):'
kubectl -n short scale deploy web --replicas=2; kubectl apply -f short/web.yaml
kubectl -n short get deploy web -o jsonpath='{.spec.replicas} {.status.readyReplicas}{"\n"}'
kubectl -n short rollout status deploy/web --timeout=120s > /dev/null
kubectl -n short get deploy web -o jsonpath='{.spec.replicas} {.status.readyReplicas}{"\n"}'
kubectl -n short get pods --show-labels
kubectl get ns

E="kubectl -n kube-system exec etcd-cp-1 -- etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key"
$E get /registry --prefix --keys-only | grep -v '^$' | grep '/short/' | grep -v events
```

etcd에는 Cluster의 모든 비밀 값도 들어 있다. `etcdctl`로는 읽기만 하고, Key를 지우거나 바꾸지 않는다.

### 12단계: 정리 [cp-1]

```bash
kubectl delete namespace short
kubectl get nodes
```

Cluster를 처음부터 다시 만들어야 할 때만 각 Node에서 `sudo kubeadm reset -f`를 실행하고, cp-1에서 `rm -rf $HOME/.kube`, worker는 cp-1에서 `kubectl delete node <이름>`으로 지운 뒤 3단계부터 다시 한다.

## 자주 만나는 오류

| 메시지 (일부) | 원인 | 해결 |
|---|---|---|
| `[ERROR CRI]: ... unknown service runtime.v1.RuntimeService` | `containerd.io`가 설치한 설정 파일(`disabled_plugins = ["cri"]`)을 그대로 둠 | `containerd config default`로 설정을 새로 만들고 재시작 (1단계) |
| `[ERROR FileContent--proc-sys-net-ipv4-ip_forward]` | IP Forwarding이 꺼져 있음 | 1단계의 `k8s.conf`와 `sysctl --system` |
| `running with swap on is not supported` (kubelet Log), join이 `kubelet is not healthy`로 4분 뒤 실패 | swap이 켜져 있음 | `swapoff -a`, `/etc/fstab`의 swap 줄 주석 처리 |
| `The connection to the server localhost:8080 was refused` | kubeconfig가 없음 | `~/.kube/config` 복사 (4단계) |
| `NotReady`, `cni plugin not initialized` | CNI 설치 전 | Calico 설치 후 `calico-node`가 Running인지 확인 |
| `could not find a JWS signature in the cluster-info ConfigMap for token ID` | join Token 만료(기본 24시간) | cp-1에서 `kubeadm token create --print-join-command` |
| `Using cgroup driver setting received from the CRI runtime" cgroupDriver="cgroupfs"` (kubelet Log) | containerd의 `SystemdCgroup`이 false | `SystemdCgroup = true`로 바꾸고 containerd 재시작 (Node는 Ready로 보여도 systemd와 cgroupfs가 함께 cgroup을 관리하게 된다) |
| `AlreadyExists` | 이미 있는 Object를 `create` | `apply`로 바꾼다 |

## 출처

- Kubernetes 공식 문서(kubernetes.io, CC BY 4.0): Installing kubeadm, Creating a cluster with kubeadm, Container Runtimes
- Docker 문서: Install Docker Engine on Ubuntu (docs.docker.com)
- Calico 문서: Install Calico networking and network policy for on-premises deployments (docs.tigera.io)
