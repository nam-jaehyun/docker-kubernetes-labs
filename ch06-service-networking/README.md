# 6강 Service와 Cluster Networking

6강 "따라 해 보기"의 실행 순서다. api 3개와 요청을 보낼 client Pod를 띄우고, Pod IP로 직접 부르는 것에서 시작해 ClusterIP Service, kube-proxy 규칙, CoreDNS, Headless Service, NodePort, LoadBalancer까지 차례로 확인한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0, CoreDNS 1.14.6, kube-proxy iptables Mode) |
| Registry | [ch05-workloads](../ch05-workloads/)의 1~2단계: docker-1의 `registry:3`(registry 3.1.2)에 `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| Image | `10.0.1.10:5000/short/api:1.1.0`(memory 저장소), `busybox:1.37.0`(client) |
| 주소 | Service 주소 범위 `10.96.0.0/12`(kubeadm 기본), Pod 주소 범위 `192.168.0.0/16` |

cp-1의 홈 디렉터리에 이 저장소를 `docker-kubernetes-labs`로 받아 둔다.

```bash
git clone https://github.com/nam-jaehyun/docker-kubernetes-labs ~/docker-kubernetes-labs
```

NodePort 확인은 Cluster 밖의 docker-1에서 한다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `api-deploy.yaml` | 준비 | api Deployment (replicas 3, `SHORT_STORE` 기본값 memory) |
| `client-pod.yaml` | 준비 | wget과 nslookup이 들어 있는 busybox Pod |
| `api-svc.yaml` | 2 | ClusterIP Service `api` (port 80 → targetPort 8000) |
| `api-headless.yaml` | 6 | Headless Service `api-pods` (`clusterIP: None`) |
| `api-nodeport.yaml` | 7 | NodePort Service `api-nodeport` (nodePort 30080) |
| `api-lb.yaml` | 8 | LoadBalancer Service `api-lb` |
| `api-svc-bad.yaml` | 9 | 오류 확인용: Selector 오타(`api-typo`), 잘못된 targetPort(`api-port`) |

## 실행 순서

### 준비 [cp-1, docker-1]

```bash
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list                      # docker-1
cp -r docker-kubernetes-labs/ch06-service-networking ~/ch06
kubectl create namespace short
kubectl apply -f ch06/api-deploy.yaml -f ch06/client-pod.yaml
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short wait --for=condition=Ready pod/client --timeout=120s > /dev/null
```

api에는 준비 상태를 알리는 설정이 없어, Container가 시작되자마자 Ready로 표시된다. 바로 부르면 uvicorn이 아직 포트를 열기 전이라 `Connection refused`가 날 수 있으므로 몇 초 뒤 부른다.

### 1단계: Pod 네트워크 [cp-1, worker-1]

```bash
kubectl -n short get pods -o custom-columns=NAME:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName
NODE=$(kubectl -n short get pod client -o jsonpath='{.spec.nodeName}')
POD=$(kubectl -n short get pods -l app=api --field-selector spec.nodeName!=$NODE \
    -o jsonpath='{.items[0].metadata.name}')
IP=$(kubectl -n short get pod $POD -o jsonpath='{.status.podIP}'); echo $POD $IP

# worker-1에서
sudo ls /etc/cni/net.d
ip -4 addr show tunl0 | grep inet
ip route | grep -E 'tunl0|cali|blackhole'

# cp-1에서
kubectl -n short exec client -- wget -qO- $IP:8000/healthz; echo     # 다른 Node의 Pod
kubectl -n short delete pod $POD
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short exec client -- wget -qO- -T 3 $IP:8000/healthz     # download timed out
kubectl -n short get pods -l app=api -o custom-columns=NAME:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName
```

### 2단계: ClusterIP Service [cp-1]

```bash
grep -A7 '^spec' ch06/api-svc.yaml
kubectl apply -f ch06/api-svc.yaml
kubectl -n short get svc api
kubectl -n short get endpointslices -l kubernetes.io/service-name=api

kubectl -n short exec client -- wget -qO- api/healthz; echo
CIP=$(kubectl -n short get svc api -o jsonpath='{.spec.clusterIP}'); echo $CIP
kubectl -n short exec client -- wget -qO- $CIP/healthz; echo
kubectl -n short exec client -- wget -qO- -T 3 $CIP:8000/healthz   # download timed out (port는 80)
```

### 3단계: 분산과 memory 저장소 [cp-1]

```bash
kubectl -n short exec client -- sh -c 'for i in $(seq 30); do wget -qO- api/healthz > /dev/null; done'
kubectl -n short logs -l app=api --prefix --tail=-1 | grep 'GET /healthz' | cut -d' ' -f1 | sort | uniq -c

kubectl -n short exec client -- wget -qO- --header=Content-Type:application/json \
    --post-data='{"url":"https://www.example.com/docs/start","code":"a1b2c3"}' api/links; echo
kubectl -n short exec client -- sh -c 'for i in 1 2 3 4 5 6; do wget -q -O /dev/null api/links/a1b2c3 2> /dev/null && echo 200 || echo 404; done' | sort | uniq -c
```

`--tail=-1`을 주지 않으면 Label로 고른 Log는 Pod마다 마지막 10줄만 나온다. 200과 404의 비율은 실행할 때마다 다르다. 링크는 그것을 만든 Pod의 메모리에만 있다.

### 4단계: EndpointSlice [cp-1]

```bash
kubectl -n short scale deploy api --replicas=2
sleep 5; kubectl -n short get endpointslices -l kubernetes.io/service-name=api
kubectl -n short scale deploy api --replicas=3
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short get endpointslices -l kubernetes.io/service-name=api \
    -o jsonpath='{range .items[0].endpoints[*]}{.addresses[0]} {.nodeName}{"\n"}{end}'
```

### 5단계: kube-proxy 규칙 [worker-1]

```bash
curl -s localhost:10249/proxyMode; echo                            # iptables
sudo iptables -t nat -S KUBE-SERVICES 2> /dev/null | grep 'short/api cluster IP'
SVC=$(sudo iptables -t nat -S KUBE-SERVICES 2> /dev/null | grep 'short/api cluster IP' | grep -o 'KUBE-SVC-[A-Z0-9]*')
sudo iptables -t nat -S $SVC 2> /dev/null | grep KUBE-SEP          # probability 0.333, 0.5, 나머지
SEP=$(sudo iptables -t nat -S $SVC 2> /dev/null | grep -o 'KUBE-SEP-[A-Z0-9]*' | head -1)
sudo iptables -t nat -S $SEP 2> /dev/null | grep DNAT
```

`2> /dev/null`은 Calico가 남긴 legacy Table에 대한 `iptables-legacy tables present` 경고를 숨긴다.

### 6단계: DNS와 Headless Service [cp-1]

```bash
kubectl -n short exec client -- grep -E 'nameserver|options' /etc/resolv.conf
kubectl -n short exec client -- grep search /etc/resolv.conf | cut -d' ' -f1-4
kubectl -n short exec client -- nslookup api.short.svc.cluster.local
kubectl -n kube-system get svc kube-dns
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide

kubectl -n default run client2 --image=busybox:1.37.0 -- sleep 3600
kubectl -n default wait --for=condition=Ready pod/client2 --timeout=120s > /dev/null
kubectl -n default exec client2 -- wget -qO- -T 3 api/healthz        # bad address 'api'
kubectl -n default exec client2 -- wget -qO- api.short/healthz; echo

kubectl apply -f ch06/api-headless.yaml
kubectl -n short get svc api-pods                                  # CLUSTER-IP None
kubectl -n short exec client -- nslookup api-pods.short.svc.cluster.local   # Pod IP 세 개
```

`search` 줄의 뒤에는 VM이 속한 네트워크의 Domain이 더 붙을 수 있어 앞의 세 항목만 본다.

### 7~8단계: NodePort와 LoadBalancer [cp-1, docker-1]

```bash
kubectl apply -f ch06/api-nodeport.yaml
kubectl -n short get svc api-nodeport
sleep 5; curl -s 10.0.1.31:30080/healthz; echo                     # docker-1
curl -s 10.0.1.21:30080/healthz; echo                              # docker-1, api Pod가 없는 cp-1

kubectl apply -f ch06/api-lb.yaml
sleep 30; kubectl -n short get svc api-lb                          # EXTERNAL-IP <pending>
```

Service를 만든 직후에는 kube-proxy가 아직 규칙을 쓰지 않았을 수 있어 몇 초 기다린다. kubeadm Cluster에는 LoadBalancer의 외부 주소를 만들어 줄 Controller가 없어 `<pending>`에 머문다. Cloud의 관리형 Cluster에서는 Cloud Controller가, 자체 서버에서는 MetalLB 같은 도구가 이 일을 한다.

### 9단계: 문제 해결 [cp-1]

```bash
kubectl apply -f ch06/api-svc-bad.yaml
kubectl -n short get endpointslices -l kubernetes.io/service-name=api-typo   # ENDPOINTS <unset>
kubectl -n short exec client -- wget -qO- -T 3 api-typo/healthz      # Connection refused
kubectl -n short exec client -- wget -qO- -T 3 api-port/healthz      # Connection refused
```

### 10단계: 정리 [cp-1]

```bash
kubectl delete namespace short
kubectl -n default delete pod client2
kubectl get svc -A                                                 # kubernetes, kube-dns만 남는다
```



## 자주 만나는 오류

| 메시지 (일부) | 원인 | 해결 |
|---|---|---|
| `wget: bad address 'api'` | 다른 Namespace에서 짧은 이름으로 부름 | `api.short` 또는 `api.short.svc.cluster.local` |
| `Connection refused` (Service 이름이나 IP로) | EndpointSlice가 비었다 (Selector와 Pod Label이 다름) | `get endpointslices -l kubernetes.io/service-name=<이름>`, Selector 수정 |
| `Connection refused` (EndpointSlice는 차 있음) | targetPort가 Container가 듣는 포트와 다름 | Service의 `targetPort` (api는 8000) |
| `download timed out` (Pod IP로) | 지워진 Pod의 옛 IP | Service 이름으로 부른다 |
| `download timed out` (Service IP로) | Service에 정의하지 않은 포트로 보냄 | `get svc`의 PORT(S) 확인 |
| `Connection refused` (Pod 시작 직후) | Container가 아직 포트를 열기 전 | 몇 초 뒤 다시 부른다 |
| `EXTERNAL-IP <pending>` | LoadBalancer Controller가 없음 | NodePort를 쓰거나 MetalLB 같은 도구를 설치 |
| NodePort가 응답하지 않음 (만든 직후) | kube-proxy가 아직 규칙을 쓰기 전 | 몇 초 뒤 다시 부른다 |

## 출처

- Kubernetes 공식 문서(kubernetes.io, CC BY 4.0): Cluster Networking, Service, EndpointSlices, Virtual IPs and Service Proxies, DNS for Services and Pods, Debugging DNS Resolution, Debug Services, Network Plugins, Cloud Controller Manager
- CNI Specification (cni.dev), Calico 문서: Overlay networking (docs.tigera.io), CoreDNS: kubernetes plugin (coredns.io), MetalLB (metallb.io)
