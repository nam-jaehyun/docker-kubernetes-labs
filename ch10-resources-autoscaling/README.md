# 10강 Resource 관리와 Autoscaling

10강 "따라 해 보기"의 실행 순서다. metrics-server와 VPA Recommender를 설치하고, api와 db에 requests와 메모리 limits를 적어 QoS Class와 Node에 놓인 requests를 본다. api를 16개로 늘려 Pending을 만들고, CPU 상한의 Throttling, 실행 중 resize, 메모리 상한의 OOMKilled, QoS 세 Class의 oom_score_adj를 확인한다. 끝으로 부하를 걸어 HPA가 Pod 수를 늘리고 5분 뒤에 줄이는 모습과, VPA가 추천한 requests를 본다.

Node Autoscaling(Cluster Autoscaler, Karpenter)은 Cloud 제공자의 VM API가 있어야 동작하므로 이 실습에서는 다루지 않는다. 2단계의 `Pending`과 `Insufficient cpu`가 Node Autoscaler가 반응하는 신호다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Node마다 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| add-on | metrics-server 0.9.1, VPA 1.8.1 Recommender (준비 단계에서 공식 Manifest로 설치) |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `postgres:18.6`, `busybox:1.37.0` |
| 저장소 | worker-1의 디렉터리 `/srv/short/db` (local PV, 2Gi) |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `db-pv.yaml`, `db-pvc.yaml`, `api-config-v1.yaml` | 1 | local PV, PVC, immutable ConfigMap |
| `db.yaml` | 1 | db Deployment: `pg_isready` Probe에 requests(cpu 250m, memory 256Mi)와 limits(memory 512Mi)를 더한 버전, Service `db` |
| `api.yaml` | 1 | api Deployment 완성 버전: Probe 세 가지, preStop 5초, requests(cpu 250m, memory 192Mi), limits(memory 192Mi), Service `api` |
| `client-pod.yaml` | 1 | 요청을 보낼 busybox Pod (resources 없음, BestEffort) |
| `vpa.yaml` | 1 | api를 지켜보는 VerticalPodAutoscaler (updateMode Off, 추천만) |
| `cpu-burn.yaml` | 3 | CPU를 쉬지 않고 쓰는 Pod (requests 100m, limits 200m) |
| `cpu-resize.yaml` | 4 | `--subresource resize`로 cpu-burn을 requests 200m, limits 400m으로 바꾸는 patch |
| `resize.jsonpath` | 4 | spec과 status의 resources, restartCount |
| `mem-hog.yaml` | 5 | 1초마다 50MiB씩 메모리를 더 쓰는 Pod (limits 128Mi, restartPolicy Never) |
| `oom.jsonpath` | 5 | 종료한 Container의 reason과 exitCode |
| `qos.yaml` | 6 | Guaranteed, Burstable, BestEffort Pod 하나씩 (busybox) |
| `hpa.yaml` | 7 | HPA `api`: CPU 평균 사용률 60%, Pod 2~8개 (autoscaling/v2) |
| `load.yaml` | 7, 8 | 부하 발생기: ConfigMap `load-script`(load.py)와 Deployment `load`. Thread 2개가 `GET /links/a1b2c3`을 요청마다 새 연결로 보내고 10초마다 rps와 err를 적는다 |
| `watch-hpa.sh` | 7, 8 | HPA를 N초마다 M번 보고 지난 시간, 평균 CPU 사용률, 지금 Pod 수와 HPA가 정한 Pod 수를 한 줄씩 적는다 |
| `vpa.jsonpath` | 9 | VPA 추천값(lowerBound, target, upperBound) |

## 실행 순서

### 준비: Cluster와 Registry [cp-1, docker-1]

```bash
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list    # docker-1
cp -r docker-kubernetes-labs/ch10-resources-autoscaling ~/ch10
```

### 준비: kubelet의 서버 인증서 [cp-1, worker-1, worker-2]

실습 전용 Cluster인지 먼저 확인한다. 각 Node의 기존 설정과 인증서를 확인한다. 이미 올바른 서버 인증서가 있으면 다시 발급하지 않는다.

```bash
kubectl config current-context                                      # cp-1
sudo grep -n serverTLSBootstrap /var/lib/kubelet/config.yaml         # 각 Node
```

파일을 읽을 수 없거나 기존 설정이 false라면 원인을 확인한다. 설정이 없는 경우에만 설정 파일을 백업한 뒤 최상위에 `serverTLSBootstrap: true`를 한 번만 추가한다. 변경한 Node에서만 kubelet을 재시작하고 Ready를 확인한 뒤 다음 Node로 넘어간다.

cp-1에서 각 요청을 개별 검토한다. 아래 csr-58rxm은 출력 예시의 이름이다. 실제 이름으로 바꿔 조회한다.

```bash
kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving
kubectl get csr csr-58rxm -o yaml
kubectl get csr csr-58rxm -o jsonpath='{.spec.request}' \
    | base64 -d | openssl req -noout -text
```

요청자와 CN이 해당 Node의 `system:node:노드명`과 일치하는지, 조직이 `system:nodes`인지, 서버 인증용 요청인지 확인한다. SAN에 해당 Node의 IP와 DNS 이름만 포함돼 있는지 신뢰할 수 있는 실습 환경 목록과 대조한다. 다른 주소나 확인할 수 없는 값이 있으면 승인하지 않는다.

검토를 마친 Pending 요청만 클러스터 관리자가 실제 이름으로 하나씩 승인한다. 예시의 이름을 그대로 사용하거나 목록 전체를 일괄 승인하지 않는다. 승인 후 발급 여부를 확인한다. metrics-server의 인증서 검증은 유지한다.

참고 자료는 [Kubernetes의 kubelet 인증서 안내](https://kubernetes.io/docs/reference/access-authn-authz/kubelet-tls-bootstrapping/)다.

### 준비: metrics-server 0.9.1과 VPA 1.8.1 Recommender [cp-1]

```bash
M=https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.9.1
kubectl apply -f $M/components.yaml > /dev/null
A=https://raw.githubusercontent.com/kubernetes/autoscaler
V=$A/vertical-pod-autoscaler-1.8.1/vertical-pod-autoscaler/deploy
kubectl apply -f $V/vpa-v1-crd-gen.yaml -f $V/vpa-rbac.yaml \
    -f $V/recommender-deployment.yaml > /dev/null
kubectl -n kube-system rollout status deploy/metrics-server
kubectl -n kube-system rollout status deploy/vpa-recommender
sleep 30; kubectl top nodes
```

두 add-on 모두 버전을 고정한 공식 Manifest로 설치한다. 실습은 VPA의 추천만 보므로 Recommender만 설치한다(Updater와 Admission Controller 없음). 뒤 강의도 metrics-server를 쓴다.

### 1단계: 자원 값을 적은 db와 api [cp-1, worker-1]

```bash
kubectl config current-context
```

실습용 Cluster에서만 진행한다. 기존 short Namespace, db-pv, worker-1의 /srv/short/db가 있으면 중단하고 사용처를 확인한다.

```bash
kubectl create namespace short
P=$(openssl rand -hex 12)
kubectl -n short create secret generic db-secret \
    --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short
unset P
sudo mkdir -p /srv/short/db    # worker-1
kubectl apply -f ch10/db-pv.yaml -f ch10/db-pvc.yaml -f ch10/db.yaml \
    -f ch10/client-pod.yaml
kubectl -n short rollout status deploy/db --timeout=180s > /dev/null
kubectl apply -f ch10/api-config-v1.yaml -f ch10/api.yaml -f ch10/vpa.yaml
kubectl -n short rollout status deploy/api --timeout=180s
kubectl -n short wait --for=condition=Ready pod/client --timeout=120s
kubectl -n short exec client -- wget -qO- \
    --header 'Content-Type: application/json' \
    --post-data '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' \
    http://api:8000/links; echo
```

### 1단계 확인: QoS Class와 Node의 requests [cp-1]

```bash
kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,QOS:.status.qosClass
kubectl describe node worker-1 | grep -A4 'Allocated resources'
sleep 30; kubectl -n short top pods
```

### 2단계: 자리가 모자라면 Pending [cp-1]

```bash
kubectl -n short scale deploy/api --replicas=16
sleep 20; kubectl -n short get pods -l app=api --no-headers \
    | awk '{print $3}' | sort | uniq -c
kubectl -n short get events --field-selector reason=FailedScheduling \
    -o custom-columns=MESSAGE:.message --no-headers | grep Insufficient | tail -1
kubectl describe node worker-2 | grep -A5 'Allocated resources' | grep cpu
kubectl -n short scale deploy/api --replicas=2
kubectl -n short rollout status deploy/api > /dev/null
```

Node Autoscaler(Cluster Autoscaler, Karpenter)는 Cloud 제공자의 VM API가 있어야 동작하므로 이 실습에서는 설치하지 않는다. 이 예의 `Pending`과 `Insufficient cpu`는 확장을 검토할 신호다. 배치 조건과 확장 한도에 따라 실제 확장 여부가 달라진다.

### 3단계: CPU 상한 200m과 Throttling [cp-1]

```bash
kubectl -n short apply -f ch10/cpu-burn.yaml
kubectl -n short wait --for=condition=Ready pod/cpu-burn --timeout=60s > /dev/null
sleep 60; kubectl -n short top pod cpu-burn
kubectl -n short exec cpu-burn -- cat /sys/fs/cgroup/cpu.max
kubectl -n short exec cpu-burn -- \
    grep -E 'nr_periods|nr_throttled' /sys/fs/cgroup/cpu.stat
```

### 4단계: 재시작 없이 CPU를 400m으로 (In-place Resize) [cp-1]

```bash
kubectl -n short patch pod cpu-burn --subresource resize \
    --patch-file ch10/cpu-resize.yaml
sleep 5; kubectl -n short get pod cpu-burn \
    -o jsonpath-file=ch10/resize.jsonpath
kubectl -n short exec cpu-burn -- cat /sys/fs/cgroup/cpu.max
sleep 60; kubectl -n short top pod cpu-burn
```

### 5단계: 메모리 상한 128Mi를 넘으면 [cp-1]

```bash
kubectl -n short apply -f ch10/mem-hog.yaml
sleep 20; kubectl -n short get pod mem-hog
kubectl -n short get pod mem-hog -o jsonpath-file=ch10/oom.jsonpath
kubectl -n short logs mem-hog
```

### 6단계: QoS Class 세 가지와 oom_score_adj [cp-1]

```bash
kubectl -n short apply -f ch10/qos.yaml
kubectl -n short wait --for=condition=Ready pod -l demo=qos --timeout=60s > /dev/null
kubectl -n short get pods -l demo=qos \
    -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass
for p in qos-guaranteed qos-burstable qos-besteffort; do \
    echo "$p $(kubectl -n short exec $p -- cat /proc/1/oom_score_adj)"; done
kubectl -n short delete pod cpu-burn mem-hog \
    qos-guaranteed qos-burstable qos-besteffort
```

### 7단계: api에 HPA 두기 [cp-1]

```bash
kubectl -n short apply -f ch10/hpa.yaml
sleep 30; kubectl -n short get hpa api
```

HPA는 부하가 없을 때 만든다. 직전 부하의 측정값이 남아 있으면 생성 직후 Pod 수가 크게 늘 수 있다.

### 7단계: 부하를 걸고 HPA 지켜보기 [cp-1]

```bash
kubectl -n short apply -f ch10/load.yaml
sh ch10/watch-hpa.sh 15 12
```

### 7단계 확인: 처리량, Pod별 사용량, HPA Event [cp-1]

```bash
kubectl -n short logs deploy/load --tail=3
kubectl -n short top pods -l app=api
kubectl -n short get events --field-selector reason=SuccessfulRescale \
    -o custom-columns=MESSAGE:.message --no-headers
```

### 8단계: 부하를 멈추면 [cp-1]

```bash
kubectl -n short scale deploy/load --replicas=0
sh ch10/watch-hpa.sh 30 13
kubectl -n short get events --field-selector reason=SuccessfulRescale \
    -o custom-columns=MESSAGE:.message --no-headers | tail -1
```

축소할 때는 최근 300초 동안의 최대 추천값을 사용한다. 이 예에서 361초에 목표가 2개였고, 391초에 현재 수도 2개였다.

### 9단계: VPA가 추천한 api의 값 [cp-1]

```bash
kubectl -n short get vpa api
kubectl -n short get vpa api -o jsonpath-file=ch10/vpa.jsonpath
kubectl -n short get deploy api \
    -o jsonpath='{.spec.template.spec.containers[0].resources}'; echo
```

### 정리 [cp-1, worker-1, docker-1]

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl get pv db-pv -o wide
```

목록에는 일부 리소스만 표시된다. short를 삭제하면 그 안의 모든 자원이 삭제된다. short 전체와 db-pv가 이번 실습 전용인지 확인하고 필요한 데이터를 백업한다.

```bash
kubectl delete namespace short
kubectl get pv db-pv
```

회수 정책이 Retain이고 상태가 Released인 실습용 db-pv만 정리한다.

```bash
kubectl delete pv db-pv
sudo du -sh /srv/short/db    # worker-1
kubectl -n kube-system get deploy metrics-server vpa-recommender
curl -s 10.0.1.10:5000/v2/short/api/tags/list    # docker-1
```

데이터와 상위 디렉터리는 남긴다. 백업을 확인하고 폐기로 결정한 경우에만 이번 실습의 하위 경로 `/srv/short/db`를 정리한다. metrics-server와 VPA Recommender, docker-1의 Registry는 다음 실습에서도 쓰므로 남긴다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| HPA를 만들자마자 maxReplicas까지 늘어남 | 직전 부하의 사용량이 Metrics API에 남아 있다 | 부하가 끝나고 1분쯤 지난 뒤, 부하가 없을 때 만든다 |
| load.yaml의 ConfigMap을 고쳤는데 동작이 같음 | 실행 중인 Process는 Script를 다시 읽지 않는다 | `kubectl -n short rollout restart deploy/load` |
| `logs --previous`가 `unable to retrieve container logs` | 이전 인스턴스의 로그가 없다 | 이 예의 mem-hog는 재시작하지 않았으므로 `kubectl -n short logs mem-hog`로 확인한다 |
| `get hpa`를 awk로 자르면 열이 밀림 | TARGETS 칸이 `cpu: 1%/60%`처럼 공백을 포함한다 | `-o jsonpath`로 읽는다 (`watch-hpa.sh`) |
| `error: name cannot be provided when a selector is specified` | `kubectl delete`에 이름과 `-l`을 함께 줬다 | 이름만 나열하거나 `-l`만 쓴다 |
| VPA의 메모리 추천이 250Mi에 머묾 | Recommender의 기본 하한(Pod당 250Mi)보다 사용량이 작다 | 추천값과 실제 사용량(`kubectl top`)을 함께 보고 정한다 |
| `kubectl top`: `Metrics API not available` | metrics-server가 아직 준비되지 않았거나 kubelet 인증서가 승인되지 않았다 | CSR 승인과 `rollout status`를 확인하고 잠시 뒤 다시 본다 |

## 출처

- The Kubernetes Authors. Resource Management for Pods and Containers, Pod Quality of Service Classes, Node-pressure Eviction, Resize CPU and Memory Resources assigned to Containers, Horizontal Pod Autoscaling, Node Autoscaling, Certificate Management with kubeadm. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Kubernetes SIGs. metrics-server. https://github.com/kubernetes-sigs/metrics-server (Apache-2.0)
- Kubernetes Authors. Vertical Pod Autoscaler. https://github.com/kubernetes/autoscaler/tree/master/vertical-pod-autoscaler (Apache-2.0)
