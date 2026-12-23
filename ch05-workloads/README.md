# 5강 Pod와 Workload Resource: Cluster Registry와 Controller

5강 "따라 해 보기"의 실행 순서다. docker-1에 `registry:3`을 띄워 api Image를 올리고, Cluster의 세 Node가 그 Image를 받아 Pod, ReplicaSet, Deployment, DaemonSet, Job으로 실행한다.

## 필요한 것

| 항목 | 값 |
|---|---|
| 서버 | docker-1(10.0.1.10)과 ch04로 만든 Cluster(cp-1, worker-1, worker-2). 모두 Ubuntu 24.04, 2 vCPU, 4GB |
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 것. containerd 설정의 `config_path = '/etc/containerd/certs.d'`까지 들어 있어야 한다 |
| docker-1 | Docker Engine 29.9.3, containerd 2.4.2 ([ch01-container-basics](../ch01-container-basics/)의 설치 순서) |
| Registry | `registry:3` Image (registry 3.1.2), TLS와 인증 없이 HTTP 포트 5000 |
| Kubernetes | 1.37.2, containerd 2.4.2, Calico 3.33.0 |
| 앱 | [ch03-network-volume-compose/app/](../ch03-network-volume-compose/app/) (1.1.0, 바꾸지 않았다). Image `10.0.1.10:5000/short/api:1.1.0`, `SHORT_STORE=memory` |
| 그 밖의 Image | `busybox:1.37.0` (보조 Container, node-agent) |

docker-1과 cp-1의 홈 디렉터리에 이 저장소를 `docker-kubernetes-labs`로 받아 둔다.

```bash
git clone https://github.com/nam-jaehyun/docker-kubernetes-labs ~/docker-kubernetes-labs
```

docker-1의 주소가 다르면 아래 명령과 이 폴더 파일의 `10.0.1.10`을 자기 docker-1 주소로 바꾼다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `registry/daemon.json` | 1 | docker-1의 `/etc/docker/daemon.json`. `10.0.1.10:5000`에만 HTTP 허용 |
| `Dockerfile.1.1.1` | 1 | 1.1.0 Image에서 **버전 문자열만 바꾼 Image**(1.1.1). Rollout 실습용이며 동작은 1.1.0과 같다 |
| `registry/hosts.toml` | 2 | Node의 `/etc/containerd/certs.d/10.0.1.10:5000/hosts.toml` |
| `api-pod.yaml` | 3 | 단독 api Pod |
| `api-metrics-pod.yaml` | 4 | api와, localhost로 `/metrics`를 읽는 metrics Container를 한 Pod에 |
| `api-rs.yaml` | 5 | api ReplicaSet (replicas 3) |
| `api-rs-bad.yaml` | 5 | Selector와 template Label이 다른 ReplicaSet (오류 확인용) |
| `api-deploy.yaml` | 6~7 | api Deployment (replicas 3, change-cause 주석) |
| `node-agent-ds.yaml` | 8 | Node마다 디스크 사용량을 기록하는 DaemonSet |
| `code-check-job.yaml` | 9 | 단축 코드 100만 개의 중복 수를 세는 Job (completions 4, parallelism 2) |
| `code-check-bad-job.yaml` | 9 | 없는 Module을 실행해 실패하는 Job (backoffLimit 2) |

## 실행 순서

### 준비 [cp-1, worker-1, docker-1]

```bash
kubectl get nodes                                          # cp-1: 세 Node Ready
grep -n 'certs.d' /etc/containerd/config.toml              # 각 Node: 31:      config_path = '/etc/containerd/certs.d'
docker version --format '{{.Server.Version}} {{range .Server.Components}}{{.Name}}={{.Version}} {{end}}'   # docker-1
cp -r docker-kubernetes-labs/ch05-workloads ~/ch05         # cp-1
kubectl create namespace short                             # cp-1
```

`config_path`가 `''`이면 ch04 README 1단계의 containerd 설정을 다시 만든다(아래 오류 표).

### 1단계: Build, registry:3, push [docker-1]

```bash
cd ~/docker-kubernetes-labs/ch03-network-volume-compose/app && docker build -q -t 10.0.1.10:5000/short/api:1.1.0 . && cd ~
docker images 10.0.1.10:5000/short/api
docker run -d --name registry --restart unless-stopped -p 5000:5000 registry:3 > /dev/null
sleep 2; curl -s 10.0.1.10:5000/v2/_catalog                # {"repositories":[]}

docker push 10.0.1.10:5000/short/api:1.1.0                 # http: server gave HTTP response to HTTPS client
sudo cp docker-kubernetes-labs/ch05-workloads/registry/daemon.json /etc/docker/daemon.json
sudo systemctl restart docker
docker info --format '{{range .RegistryConfig.IndexConfigs}}{{.Name}}={{.Secure}} {{end}}'   # 10.0.1.10:5000=false

docker push 10.0.1.10:5000/short/api:1.1.0 | tail -1
curl -s 10.0.1.10:5000/v2/_catalog                         # {"repositories":["short/api"]}
cd ~/docker-kubernetes-labs/ch05-workloads && \
    docker build -q -t 10.0.1.10:5000/short/api:1.1.1 -f Dockerfile.1.1.1 . && cd ~
docker push 10.0.1.10:5000/short/api:1.1.1 > /dev/null
curl -s 10.0.1.10:5000/v2/short/api/tags/list              # {"name":"short/api","tags":["1.1.0","1.1.1"]}
```

Docker는 `localhost`가 아닌 Registry에 HTTPS로 접속한다. `insecure-registries`에는 실습 Registry 하나만 적고, 이 Registry는 외부에서 접속할 수 없는 네트워크에 둔다. `--restart unless-stopped`이므로 Docker를 재시작해도 registry Container가 다시 뜬다.

### 2단계: Node의 hosts.toml [cp-1, worker-1, worker-2 모두]

```bash
sudo crictl pull 10.0.1.10:5000/short/api:1.1.0            # 실패: http: server gave HTTP response to HTTPS client
R=10.0.1.10:5000; sudo mkdir -p /etc/containerd/certs.d/$R
sudo tee /etc/containerd/certs.d/$R/hosts.toml > /dev/null <<EOF
server = "http://10.0.1.10:5000"

[host."http://10.0.1.10:5000"]
  capabilities = ["pull", "resolve"]
EOF
sudo crictl pull $R/short/api:1.1.0                        # Image is up to date for sha256:...
```

hosts.toml은 pull할 때마다 읽으므로 containerd를 재시작하지 않아도 된다. 디렉터리 이름은 Image 이름의 Registry 부분(`10.0.1.10:5000`)과 같아야 한다.

### 3단계: 단독 Pod와 port-forward [cp-1]

```bash
kubectl apply -f ch05/api-pod.yaml
kubectl -n short get pod api
kubectl -n short wait --for=condition=Ready pod/api --timeout=120s > /dev/null
kubectl -n short get events -o custom-columns=FROM:.source.component,REASON:.reason,MESSAGE:.message
kubectl -n short get pod api -o wide | cut -c1-70

kubectl -n short port-forward pod/api 8000:8000 > /dev/null & sleep 2
curl -s localhost:8000/healthz; echo
curl -s -X POST localhost:8000/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' \
    | python3 -m json.tool | grep short_url
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' localhost:8000/a1b2c3
kill %1; kubectl -n short logs api | tail -3
```

Pod가 놓인 Node에 Image가 이미 있으면 Event는 `Pulled ... already present on machine`이고, 없으면 `Pulling`과 `Successfully pulled`가 나온다(`imagePullPolicy: IfNotPresent`).

### 4단계: Container 두 개인 Pod [cp-1]

```bash
kubectl apply -f ch05/api-metrics-pod.yaml
kubectl -n short wait --for=condition=Ready pod/api-metrics --timeout=120s > /dev/null
kubectl -n short get pod api-metrics -o wide | cut -c1-76
kubectl -n short exec api-metrics -c metrics -- hostname -i
kubectl -n short exec api-metrics -c api -- hostname -i      # 같은 IP
kubectl -n short exec api-metrics -c metrics -- ps -o pid,comm   # metrics의 Process만 보인다

kubectl -n short port-forward pod/api-metrics 8001:8000 > /dev/null & sleep 2
curl -s -X POST localhost:8001/links -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' > /dev/null
for i in 1 2 3; do curl -s -o /dev/null -w '%{http_code} ' localhost:8001/a1b2c3; done; echo
kill %1; sleep 16; kubectl -n short logs api-metrics -c metrics   # short_redirects_total 3
kubectl -n short get pod api-metrics \
    -o jsonpath='{range .status.containerStatuses[*]}{.name} {.state.running.startedAt}{"\n"}{end}'
```

두 Container는 순서 없이 시작된다. metrics가 api보다 먼저 요청하면 첫 줄이 `wget: can't connect to remote host (127.0.0.1): Connection refused`가 될 수 있다.

### 5단계: ReplicaSet [cp-1]

```bash
kubectl -n short delete pod api api-metrics > /dev/null
kubectl -n short get pods                                  # No resources found (다시 생기지 않는다)
kubectl apply -f ch05/api-rs.yaml
kubectl -n short wait --for=condition=Ready pod -l app=api --timeout=120s > /dev/null
POD=$(kubectl -n short get pods -l app=api -o jsonpath='{.items[0].metadata.name}'); echo $POD
kubectl -n short delete pod $POD; kubectl -n short get pods -l app=api   # 새 Pod가 자리를 채운다

POD=$(kubectl -n short get pods -l app=api -o jsonpath='{.items[0].metadata.name}')
kubectl -n short label pod $POD app=debug --overwrite
sleep 3; kubectl -n short get pods -L app                  # debug 하나 + api 세 개
kubectl -n short get pod $POD -o jsonpath='{.metadata.ownerReferences}'; echo   # 비어 있다
kubectl -n short label pod $POD app=api --overwrite > /dev/null
sleep 3; kubectl -n short get events --field-selector reason=SuccessfulDelete \
    -o custom-columns=FROM:.source.component,MESSAGE:.message   # 넘친 하나를 지운다

grep -n -A1 -E 'matchLabels|labels:' ch05/api-rs-bad.yaml
kubectl apply -f ch05/api-rs-bad.yaml                      # `selector` does not match template `labels`
```

### 6단계: Deployment, set image, 이력, undo [cp-1]

```bash
kubectl -n short delete rs api > /dev/null
kubectl apply -f ch05/api-deploy.yaml
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short get deploy,rs -l app=api
kubectl -n short get pods -l pod-template-hash --show-labels

kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:1.1.1
kubectl -n short annotate deploy api kubernetes.io/change-cause="1.1.1 version string" > /dev/null
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short get events --sort-by=.metadata.creationTimestamp \
    --field-selector involvedObject.kind=Deployment -o custom-columns=MESSAGE:.message
kubectl -n short get rs -l app=api \
    -o custom-columns=NAME:.metadata.name,DESIRED:.spec.replicas,IMAGE:.spec.template.spec.containers[0].image
kubectl -n short rollout history deploy/api
kubectl -n short exec deploy/api -- python -c "import short; print(short.__version__)"   # 1.1.1

kubectl -n short rollout undo deploy/api                   # last-applied-configuration 경고
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short exec deploy/api -- python -c "import short; print(short.__version__)"   # 1.1.0
kubectl -n short rollout history deploy/api                # revision 2, 3

kubectl -n short set image deploy/api api=10.0.1.10:5000/short/api:9.9.9   # 없는 Tag
sleep 25; kubectl -n short get pods -l app=api             # ImagePullBackOff 하나, Running 셋
kubectl -n short get events --field-selector reason=Failed | grep 'Failed to pull'   # ... not found
kubectl -n short rollout undo deploy/api 2> /dev/null
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
```

`rollout undo`는 Cluster의 이력으로 되돌리므로 파일(`api-deploy.yaml`)과 실제 상태가 달라질 수 있다. 운영에서는 파일의 image를 고쳐 `apply`하는 것을 기본으로 한다.

### 7단계: replicas 6 [cp-1]

```bash
sed -i 's/replicas: 3/replicas: 6/' ch05/api-deploy.yaml
kubectl diff -f ch05/api-deploy.yaml | grep -E '^[-+] '
kubectl apply -f ch05/api-deploy.yaml
kubectl -n short rollout status deploy/api --timeout=120s > /dev/null
kubectl -n short get pods -l app=api \
    -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | uniq -c   # worker-1 3, worker-2 3
```

api 하나가 초당 약 500건을 처리한다고 보면, 행사 때 초당 3,000건에는 6개가 필요하다(가상의 예시 값). memory 저장소는 Pod마다 따로이므로 Pod끼리 링크를 공유하지 않는다.

### 8단계: DaemonSet [cp-1]

```bash
kubectl apply -f ch05/node-agent-ds.yaml
kubectl -n short rollout status ds/node-agent --timeout=120s > /dev/null
kubectl -n short get pods -l app=node-agent \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,STATUS:.status.phase   # worker-1, worker-2
kubectl get node cp-1 -o jsonpath='{range .spec.taints[*]}{.key}:{.effect}{"\n"}{end}'
kubectl -n kube-system get ds | cut -c1-48                 # calico-node, kube-proxy는 3
kubectl -n short logs -l app=node-agent --prefix           # worker-1 22% used ...
```

### 9단계: Job [cp-1]

```bash
kubectl apply -f ch05/code-check-job.yaml
sleep 3; kubectl -n short get pods -l job-name=code-check  # 두 개씩 실행
kubectl -n short wait --for=condition=Complete job/code-check --timeout=180s
kubectl -n short logs -l job-name=code-check               # 네 줄, 각각 약 230 duplicates in 1000000

kubectl apply -f ch05/code-check-bad-job.yaml
kubectl -n short wait --for=condition=Failed job/code-check-bad --timeout=180s
kubectl -n short get pods -l job-name=code-check-bad       # Error 세 개 (첫 실행 + 다시 시도 2번)
kubectl -n short logs job/code-check-bad                   # No module named short.codecheck
kubectl -n short get job code-check-bad                    # Failed 0/1
```

코드는 소문자와 숫자 6자리(36⁶ ≈ 21억 가지)다. 100만 개를 뽑으면 겹치는 수의 기댓값은 약 1,000,000² ÷ (2 × 36⁶) ≈ 230이다.

### 10단계: kubectl 습관 [cp-1]

```bash
kubectl explain deployment.spec.revisionHistoryLimit | sed -n 9,10p
kubectl create deployment web --image=nginx:1.29.8 --replicas=2 -n short \
    --dry-run=client -o yaml | sed -n 10,17p
kubectl -n short get pods -l 'app in (api,node-agent)' --no-headers | wc -l
kubectl -n short describe deploy api | grep -E '^(Replicas|StrategyType|RollingUpdateStrategy):'
```

### 11단계: 정리 [cp-1, docker-1]

```bash
kubectl delete namespace short
kubectl get pods -A --no-headers | wc -l                   # kube-system의 13개
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list              # docker-1: Registry는 그대로 둔다
```



## 자주 만나는 오류

| 메시지 (일부) | 원인 | 해결 |
|---|---|---|
| `http: server gave HTTP response to HTTPS client` (docker push) | Docker가 TLS 없는 Registry에 HTTPS로 접속 | `registry/daemon.json`의 `insecure-registries`, Docker 재시작 |
| `http: server gave HTTP response to HTTPS client` (crictl pull, Event) | Node에 `hosts.toml`이 없음, 또는 containerd의 `config_path`가 `''` | 2단계의 hosts.toml. `config_path`는 ch04 README 1단계 설정 |
| `ImagePullBackOff`, `... not found` | Registry에 없는 Tag | `curl .../v2/short/api/tags/list`로 확인, `rollout undo` |
| `` `selector` does not match template `labels` `` | ReplicaSet·Deployment의 Selector와 template Label이 다름 | 두 Label을 맞춘다 (`--dry-run=client -o yaml` 초안에서 시작) |
| `spec.selector: Invalid value: ...: field is immutable` | 만든 뒤 Deployment의 Selector를 바꿔 apply | Selector는 바꿀 수 없다. 새 이름으로 만들고 옛 것을 지운다 |
| `BackoffLimitExceeded` | Job의 Pod가 backoffLimit을 넘어 계속 실패 | `logs job/<이름>`으로 원인 확인 후 수정 |
| `Rolling back will not update the kubectl.kubernetes.io/last-applied-configuration annotation` | `rollout undo` 뒤 파일과 Cluster가 어긋남 | 파일의 image를 실제 버전에 맞춰 고친다 |

## 출처

- Kubernetes 공식 문서(kubernetes.io, CC BY 4.0): Pods, Pod Lifecycle, Init Containers, Sidecar Containers, ReplicaSet, Deployments, DaemonSet, Jobs, CronJob, Images, Labels and Selectors, Owners and Dependents, Use Port Forwarding to Access Applications in a Cluster, kubectl Quick Reference
- containerd 문서: Registry Configuration - Introduction (docs/hosts.md), Configure Image Registry (docs/cri/registry.md)
- CNCF Distribution 문서: Deploy a registry server, Test an insecure registry
- Docker 문서: dockerd (insecure registries)
