# 11강 Scheduling과 배치

11강 "따라 해 보기"의 실행 순서다. local PV로 worker-1에 묶인 db와 별도 배치 조건이 없는 api를 띄워 Scheduler가 남긴 결정을 본 뒤, Node Label과 nodeSelector, preferred nodeAffinity, drain과 uncordon, Taint로 만든 db 전용 Node, required podAntiAffinity, Topology Spread, PriorityClass와 선점을 하나씩 더하며 Pod가 놓인 Node와 Pending의 이유를 확인한다. 끝으로 worker-2의 kubelet을 멈춰 Node 장애 때 붙는 Taint와 tolerationSeconds를 본다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Node마다 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| add-on | 필요 없음. [ch10-resources-autoscaling](../ch10-resources-autoscaling/)의 metrics-server와 VPA Recommender가 있어도 되며, 그러면 worker의 requests 합이 조금 커진다 |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `postgres:18.6`, `busybox:1.37.0` |
| 저장소 | worker-1의 디렉터리 `/srv/short/db` (local PV, 2Gi) |

실습 VM에는 구역(zone)이 없으므로 worker-1을 `zone-a`, worker-2를 `zone-b`로 Label만 붙인다. 구역이 Node 하나씩이므로 구역 기준의 분산과 Node 기준의 분산이 같은 결과를 낸다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `db-pv.yaml`, `db-pvc.yaml`, `api-config-v1.yaml`, `db.yaml` | 준비 | local PV, PVC, immutable ConfigMap, db Deployment(Probe, requests cpu 250m) |
| `api.yaml` | 준비, 3 | api 기본 버전: 완성 버전(Probe, preStop, requests cpu 250m·memory 192Mi), 배치 조건 없음 |
| `report-pod.yaml` | 1 | nodeSelector `pool: data`인 busybox Pod |
| `api-zone.yaml` | 2 | api.yaml + nodeAffinity: `kubernetes.io/arch` In amd64(required), zone-a(preferred, weight 50) |
| `db-dedicated.yaml` | 4 | db.yaml + nodeSelector `pool: data`, Toleration `pool=data:NoSchedule` |
| `api-anti.yaml` | 5 | api.yaml + required podAntiAffinity(`kubernetes.io/hostname`), replicas 4 |
| `api-spread.yaml` | 6 | api.yaml + topologySpreadConstraints(zone, maxSkew 1, DoNotSchedule), replicas 4 |
| `priority.yaml` | 7 | PriorityClass `short-critical`(100000), `short-batch`(1000) |
| `db-priority.yaml`, `api-priority.yaml` | 7 | db-dedicated.yaml, api.yaml + `priorityClassName: short-critical` |
| `report-job.yaml` | 7 | Report Job: `short-batch`, Pod 2개가 cpu 1100m씩 요청 |
| `api-toleration.yaml` | 8 | api.yaml + not-ready·unreachable Toleration 30초 |
| `tolerations.jsonpath` | 8 | 첫 Pod의 Toleration(Key, 효과, 초) |
| `watch-node.sh` | 8 | Node의 Ready와 Taint, Node별 api Pod 수를 N초마다 적는다 |

`api-*.yaml`은 단계별 실습에 맞춰 `api.yaml`의 배치 규칙이나 복제본 수 등을 바꾼 버전이다. 5~7단계에서 api를 교체할 때는 서비스 중단을 감수하고 `kubectl -n short delete deploy api`로 먼저 지운다(아래 오류 표).

## 실행 순서

### 준비: Cluster와 Registry [cp-1, docker-1]

```bash
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list    # docker-1
```

cp-1에 ~/ch11이 이미 있으면 복사를 멈추고 내용을 확인한다. 폴더가 없을 때만 복사한다.

```bash
cp -r docker-kubernetes-labs/ch11-scheduling ~/ch11
```

### 준비: db와 api 띄우기 [cp-1, worker-1]

```bash
kubectl config current-context
kubectl get nodes -L pool,topology.kubernetes.io/zone
kubectl describe nodes | grep -E '^Name:|^Taints:|^Unschedulable:'
kubectl get priorityclass
kubectl get namespace short
kubectl get pv db-pv
```

실습 전용 Cluster에서만 진행한다. short와 db-pv는 NotFound인지 확인한다. 다른 오류가 있거나 worker-1의 /srv/short/db, short-critical 또는 short-batch가 이미 있으면 중단한다. 두 worker가 Ready이고 배치 가능하며 기존 pool·zone Label과 Taint가 없어야 한다. 각 명령의 실행 위치를 확인하고 실패하면 다음 명령을 실행하지 않는다.

```bash
kubectl create namespace short
P=$(openssl rand -hex 12)
kubectl -n short create secret generic db-secret \
    --from-literal=POSTGRES_PASSWORD=$P \
    --from-literal=SHORT_DB_URL=postgresql://short:$P@db:5432/short
unset P
sudo mkdir -p /srv/short/db    # worker-1
kubectl apply -f ch11/db-pv.yaml -f ch11/db-pvc.yaml -f ch11/db.yaml
kubectl -n short rollout status deploy/db --timeout=180s > /dev/null
kubectl apply -f ch11/api-config-v1.yaml -f ch11/api.yaml
kubectl -n short rollout status deploy/api --timeout=180s
```

db는 local PV 때문에 worker-1에 묶인다. api는 CPU 250m과 메모리 192Mi를 요청하며 별도의 배치 조건이 없다. 대기 시간과 배치는 예시다. 결과가 다르면 Pod의 NODE와 Event를 확인한다. 이 강의는 metrics-server를 쓰지 않는다.

### 1단계: Scheduler가 남긴 결정 [cp-1]

```bash
kubectl -n short get events --field-selector reason=Scheduled \
    -o custom-columns=MESSAGE:.message --no-headers
kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

### 1단계: 맞는 Node가 없는 nodeSelector [cp-1]

```bash
grep -A1 nodeSelector ch11/report-pod.yaml
kubectl apply -f ch11/report-pod.yaml
sleep 5; kubectl -n short get pod report
kubectl -n short get events --field-selector involvedObject.name=report \
    -o custom-columns=MESSAGE:.message --no-headers
```

### 1단계 확인: Label을 붙이고 다시 떼면 [cp-1]

```bash
kubectl label node worker-1 pool=data
sleep 5; kubectl -n short get pod report \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

report의 NODE가 worker-1인지 확인한 후에만 이번에 붙인 Label을 제거한다.

```bash
kubectl label node worker-1 pool-
sleep 5; kubectl -n short get pod report \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl -n short delete pod report
```

### 2단계: zone Label과 preferred nodeAffinity [cp-1]

```bash
kubectl label node worker-1 topology.kubernetes.io/zone=zone-a
kubectl label node worker-2 topology.kubernetes.io/zone=zone-b
kubectl get nodes -L topology.kubernetes.io/zone
kubectl apply -f ch11/api-zone.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 10; sh ch11/count.sh api
kubectl -n short scale deploy/api --replicas=6
sleep 20; sh ch11/count.sh api
```

실습 VM에는 구역이 없으므로 worker-1을 zone-a, worker-2를 zone-b로 Label만 붙인다. 클라우드 연동 환경에서는 이 Label이 자동으로 붙기도 한다. 두 구역의 개수만으로 CPU 부족 여부를 단정할 수 없다.

### 3단계: drain으로 worker-2 비우기 [cp-1]

```bash
kubectl apply -f ch11/api.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 10; sh ch11/count.sh api
kubectl get pods -A --field-selector spec.nodeName=worker-2
```

아래 drain은 내보내는 Pod의 emptyDir 데이터를 삭제한다. 실습 외 작업이나 보존할 데이터가 있으면 중단한다. 백업과 대체 Pod를 수용할 worker-1의 여유 자원을 확인한다. DaemonSet Pod는 남는다. 중간에 실패해도 이번에 cordon한 worker-2의 상태를 확인하고 점검이 끝나면 uncordon한다.

```bash
kubectl drain worker-2 --ignore-daemonsets --delete-emptydir-data
sleep 10; sh ch11/count.sh api
```

### 3단계 확인: uncordon 뒤의 배치 [cp-1]

```bash
kubectl describe node worker-2 | grep -A1 Taints
kubectl uncordon worker-2
sleep 10; sh ch11/count.sh api
kubectl -n short rollout restart deploy/api
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 10; sh ch11/count.sh api
```

### 4단계: worker-1에 Taint 달기 [cp-1]

```bash
kubectl label node worker-1 pool=data
kubectl taint nodes worker-1 pool=data:NoSchedule
kubectl -n short rollout restart deploy/db
sleep 10; kubectl -n short get pods -l app=db
sh ch11/pending-reason.sh db
```

### 4단계 확인: db 전용 Node [cp-1]

```bash
kubectl apply -f ch11/db-dedicated.yaml
kubectl -n short rollout status deploy/db --timeout=180s
kubectl -n short rollout restart deploy/api
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 10; kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl taint nodes worker-1 pool=data:NoSchedule-
```

끝에서 Taint를 지운다. Label pool=data는 db-dedicated.yaml의 nodeSelector가 쓰므로 정리 단계까지 남긴다.

### 5단계: required podAntiAffinity와 api 4개 [cp-1]

```bash
kubectl -n short delete deploy api
kubectl apply -f ch11/api-anti.yaml
sleep 20; sh ch11/count.sh api
sh ch11/pending-reason.sh api
```

이 실습에서는 옛 Pod가 anti-affinity의 대상이 되어 rollout이 멈출 수 있어 Deployment를 지운다. 두 worker에 하나씩만 놓을 수 있어 새 복제본 4개 중 2개는 여전히 배치를 기다린다.

### 6단계: Topology Spread로 구역마다 둘씩 [cp-1]

```bash
kubectl -n short delete deploy api
grep -A6 topologySpreadConstraints ch11/api-spread.yaml
kubectl apply -f ch11/api-spread.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 10; sh ch11/count.sh api
```

### 6단계 확인: 한 구역을 cordon하고 6개로 [cp-1]

```bash
kubectl cordon worker-2
kubectl -n short scale deploy/api --replicas=6
sleep 20; sh ch11/count.sh api
sh ch11/pending-reason.sh api
kubectl uncordon worker-2
sleep 15; sh ch11/count.sh api
```

### 7단계: PriorityClass와 Report Job [cp-1]

```bash
kubectl -n short delete deploy api
kubectl apply -f ch11/priority.yaml -f ch11/db-priority.yaml \
    -f ch11/api-priority.yaml
kubectl -n short rollout status deploy/db --timeout=180s > /dev/null
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
kubectl apply -f ch11/report-job.yaml
sleep 15; kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,NODE:.spec.nodeName
```

PriorityClass는 Cluster 범위다. db에도 short-critical을 준다. 기본 Class가 없을 때 Class를 생략한 Pod는 우선순위가 0이다. 이 예에서 Report Job(1000)의 선점 대상이 될 수 있다.

### 7단계 확인: api를 8개로 늘리면 [cp-1]

```bash
kubectl -n short scale deploy/api --replicas=8
sleep 3; kubectl -n short get pods -l app=api \
    --field-selector status.phase=Pending \
    -o custom-columns=NAME:.metadata.name,NOMINATED:.status.nominatedNodeName
sleep 40; sh ch11/count.sh api
```

NOMINATED는 후보이며 실제 배치는 달라질 수 있다. 이 예에서는 선점된 Report Pod 두 개가 Job의 실패로 집계됐다. 실패 정책으로 제외할 수도 있다. 새 Report Pod 두 개 중 하나는 Running, 하나는 Pending이었다.

### 8단계: Pod에 붙은 기본 Toleration [cp-1]

```bash
kubectl -n short delete job report
kubectl apply -f ch11/api-toleration.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
sleep 10; sh ch11/count.sh api
kubectl -n short get pods -l app=db -o jsonpath-file=ch11/tolerations.jsonpath
kubectl -n short get pods -l app=api -o jsonpath-file=ch11/tolerations.jsonpath
```

### 8단계 확인: worker-2의 kubelet을 멈추면 [worker-2, cp-1]

```bash
kubectl get nodes
kubectl get pods -A --field-selector spec.nodeName=worker-2
```

실습용 worker-2에 다른 작업이 없고 worker-1이 대체 Pod를 수용할 수 있는지 확인한다. worker-2의 복구용 터미널을 열어 두고 관찰이 중단되더라도 kubelet을 다시 시작한다.

```bash
sudo systemctl stop kubelet    # worker-2
sh ch11/watch-node.sh worker-2 10 10
sudo systemctl start kubelet    # worker-2
kubectl get nodes    # cp-1에서 worker-2의 Ready 복구 확인
sleep 20; sh ch11/count.sh api
```

kube-controller-manager는 Node의 보고가 50초(node-monitor-grace-period 기본값) 끊기면 Ready를 Unknown으로 바꾸고 unreachable Taint를 붙인다. 이 예에서 축출 대상인 기존 api Pod는 kubelet이 돌아올 때까지 Terminating으로 남았다. 마지막에 kubelet을 반드시 다시 띄운다.

### 정리 [cp-1, worker-1]

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl get pv db-pv -o wide
kubectl get priorityclass short-critical short-batch
kubectl get nodes -L pool,topology.kubernetes.io/zone
```

목록은 일부 자원만 보여 준다. short 전체와 db-pv가 이 실습 전용인지 확인하고 필요한 자료를 백업한다. 아래 명령은 short 안의 모든 자원을 삭제한다.

```bash
kubectl delete namespace short
kubectl get pv db-pv
```

db-pv가 Retain이고 Released 상태인지 확인한다. 이번에 직접 만든 PV와 PriorityClass, 직접 붙인 Label만 정리한다.

```bash
kubectl delete pv db-pv
kubectl delete priorityclass short-critical short-batch
kubectl label node worker-1 pool- topology.kubernetes.io/zone-
kubectl label node worker-2 topology.kubernetes.io/zone-
sudo ls -la /srv/short    # worker-1
kubectl describe nodes | grep -E '^Name:|^Taints:'
```

상위 폴더와 데이터는 남긴다. 백업이 확인되고 폐기를 결정한 경우에만 이번 실습의 /srv/short/db를 별도로 정리한다. Taint는 4단계 끝에서 지웠고, cordon은 3·6단계에서 풀었다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| api-anti.yaml을 적용하자 rollout이 멈추고 새 Pod가 Pending | 옛 버전의 api가 두 Node를 차지하고 있어, 새 Pod가 놓일 Node마다 같은 Label의 Pod가 있다 | `kubectl -n short delete deploy api` 뒤에 적용한다 |
| api-spread.yaml의 새 Pod가 `didn't satisfy existing pods anti-affinity rules` | 앞 버전의 required anti-affinity Pod가 남아, 다른 api가 그 Node에 오지 못하게 막는다 | Deployment를 지우고 적용한다 |
| db가 `Preempted`되고 대체 Pod가 Pending | 기본 Class도 지정한 Class도 없어 우선순위가 0이면 Report Job(1000)이 선점할 수 있다 | db에도 `short-critical`을 준다(`db-priority.yaml`) |
| `get events ... \| tail -1`이 다른 Pod의 메시지를 보여 줌 | Event 목록은 시간순으로 정렬되지 않는다 | `--field-selector involvedObject.name=<Pod>`로 고른다 |
| kubelet을 멈춘 Node의 Pod가 계속 Terminating | 그 Node의 kubelet이 없어 Container 정리를 확인하지 못한다 | kubelet을 다시 띄우면 사라진다. 대체 Pod의 배치와 Ready 상태는 따로 확인한다 |

## 출처

- The Kubernetes Authors. Kubernetes Scheduler, Scheduling Framework, Assigning Pods to Nodes, Taints and Tolerations, Pod Topology Spread Constraints, Pod Priority and Preemption, Well-Known Labels, Annotations and Taints, Nodes, Safely Drain a Node. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
