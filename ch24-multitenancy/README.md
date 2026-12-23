# 24강 Multi-tenancy와 Governance

24강 "따라 해 보기"의 실행 순서다. Kustomize Template 하나(`tenants/base`)로 두 Tenant, 운영 `short`와 개발 `short-dev`를 만든다. Tenant마다 Namespace(Label team·cost-center, Pod Security restricted), ResourceQuota, LimitRange, RoleBinding, NetworkPolicy가 함께 붙는다. short-dev에 db, web, api 1.3.0을 올려 Quota의 합계 계산과 생성 거절을 보고, Quota를 낮춘 뒤의 동작, LimitRange의 기본값과 max, PriorityClass 범위 Quota, Quota의 합과 Node 용량을 확인한다. 끝으로 필수 Label이 빠진 Namespace를 거절하는 ValidatingAdmissionPolicy와 팀장(admin) 역할의 권한을 본다. 비용 배분은 이론만 다룬다. 추가로 설치하는 것은 없다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, Calico 3.33.0). Worker는 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계와 [ch17-workload-supply-chain](../ch17-workload-supply-chain/) 5단계: docker-1의 `registry:3`(TLS) |
| db 저장소 | [ch12-stateful-storage](../ch12-stateful-storage/)의 준비 단계: docker-1의 NFS 서버, NFS CSI Driver v4.13.6 |
| 앱 | 저장소 최상위 [`app/`](../app/) 1.3.0. db와 web은 ch17의 보안 버전 |
| 도구 | Kustomize(kubectl 1.37.2 내장 v5.8.1), jq 1.7(`capacity.sh`, Ubuntu 24.04 기본) |
| Image | `10.0.1.10:5000/short/api:1.3.0`, `postgres:18.6`, `nginx:1.29.8`, `busybox:1.37.0` |

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml` | 준비 | StorageClass `short-nfs`, `short-nfs-tmp` |
| `tenants/base/` | 1 | Tenant Template: `namespace.yaml`(Label), `quota.yaml`(compute: requests.cpu 1, requests.memory 1Gi, limits.memory 2Gi, pods 10, Deployment 5, PVC 2), `critical-quota.yaml`(PriorityClass short-critical Pod 0개), `limitrange.yaml`(defaultRequest 100m·64Mi, default memory 128Mi, max memory 512Mi, PVC max 2Gi), `rolebinding.yaml`(short-devs: edit, short-leads: admin), `same-namespace.yaml`(같은 Namespace에서 오는 연결만 받는 NetworkPolicy) |
| `tenants/short/`, `tenants/short-dev/` | 1 | Tenant 폴더: Namespace 이름, Label(cost-center c100·c200), short의 hard 값(requests.cpu 2 등, short-critical 1개)과 개발자 그룹 view |
| `app/` | 2 | short-dev용 앱: ch22의 api 1.3.0 보안 버전, ch17의 db·web 보안 버전을 복사하고 Kustomize로 Namespace와 replicas(1)를 바꾼다. web ConfigMap 두 개도 여기서 만든다 |
| `client.yaml` | 4 | resources를 적지 않은 시험용 Pod(busybox, restricted 통과) |
| `big.yaml` | 4 | memory limit 1Gi를 적은 시험용 Pod(LimitRange max에 걸린다) |
| `urgent.yaml` | 5 | PriorityClass short-critical을 쓰는 시험용 Pod |
| `capacity.sh` | 5 | Worker마다 할당 가능한 CPU와 Namespace별 requests.cpu 합 |
| `tenant-labels.yaml` | 6 | ValidatingAdmissionPolicy와 Binding: team, cost-center Label이 없는 Namespace의 생성·수정을 거절 |

## 실행 순서

### 준비: Tenant가 함께 쓰는 Object [cp-1]

```bash
kubectl get nodes
kubectl config current-context
kubectl get ns
kubectl get storageclass,priorityclass
```

실습 전용 클러스터인지 확인한다. short, short-dev, short-nfs, short-nfs-tmp, short-critical, short-batch 중 하나라도 이미 있거나 조회가 실패하면 중단한다. 홈 디렉터리에서 시작하며 기존 ch24 폴더가 있거나 아래 명령이 실패하면 후속 단계로 넘어가지 않는다.

```bash
L=docker-kubernetes-labs
mkdir ch24 && cp -r "$L/ch24-multitenancy/." ch24/
```

복사가 성공한 경우에만 다음 두 파일을 적용한다.

```bash
kubectl apply -f ch24/storageclass.yaml
kubectl apply -f $L/ch11-scheduling/priority.yaml
kubectl get priorityclass
```

Cluster와 Registry는 [ch04](../ch04-k8s-architecture/)·[ch05](../ch05-workloads/)와 [ch17](../ch17-workload-supply-chain/) 5단계(Registry TLS), db 저장소(NFS 서버, NFS CSI Driver)는 [ch12](../ch12-stateful-storage/)의 준비 단계대로 먼저 만든다. api Image `10.0.1.10:5000/short/api:1.3.0`이 Registry에 없으면 docker-1에서 `docker build -t 10.0.1.10:5000/short/api:1.3.0 app && docker push 10.0.1.10:5000/short/api:1.3.0`(저장소 최상위 [`app/`](../app/))으로 올린다. StorageClass와 PriorityClass(`short-critical` 100000, `short-batch` 1000, [ch11](../ch11-scheduling/)의 파일)는 Cluster 범위 Object라 Tenant가 아니라 Platform 팀이 만든다. 이 강의는 입구(Gateway, Traefik)를 쓰지 않는다.

### 1단계: Template으로 만든 두 Tenant [cp-1]

short와 short-dev가 모두 없는지 다시 확인한다. 하나라도 있으면 적용하지 않는다.

```bash
kubectl apply -k ch24/tenants/short-dev
kubectl apply -k ch24/tenants/short
kubectl get quota -A -o custom-columns=\
'NAMESPACE:.metadata.namespace,NAME:.metadata.name,CPU:.spec.hard.requests\.cpu'
```

`tenants/base`는 모든 Tenant에 같은 Object 일곱 개(Namespace, ResourceQuota `compute`·`critical`, LimitRange `defaults`, RoleBinding `devs`·`leads`, NetworkPolicy `same-namespace`)를 담고, `tenants/short`와 `tenants/short-dev`는 Kustomize의 `namespace`와 Patch로 이름, Label, hard 값, 역할만 바꾼다. short는 requests.cpu 2-Core, short-critical Pod 1개, 개발자 그룹은 view다. short-dev는 1-Core, short-critical 0개, 개발자 그룹은 edit다.

### 1단계 확인: Label과 기본값 [cp-1]

```bash
kubectl get ns short short-dev \
    -L team,cost-center,pod-security.kubernetes.io/enforce
kubectl -n short-dev describe limitrange defaults
kubectl -n short-dev get rolebinding -o wide | cut -c1-80
```

두 Namespace 모두 `team`, `cost-center`, `pod-security.kubernetes.io/enforce=restricted` Label을 받는다. LimitRange는 cpu에 기본 requests 100m만 두고 limit은 두지 않는다(api가 CPU limit을 쓰지 않으므로).

### 2단계: short-dev에 앱 올리기 [cp-1]

Python 3이 필요하다. 새 실습 전용 DB에만 적용한다. 비밀번호는 표준 입력으로 전달한다. 기존 Secret이 있거나 생성·배포가 실패하면 중단한다.

```bash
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
create_db_secret short-dev &&
kubectl apply -k ch24/app
kubectl -n short-dev rollout status sts/db --timeout 180s > /dev/null
for d in api web; do kubectl -n short-dev rollout status deploy/$d \
    --timeout 180s > /dev/null; done
kubectl -n short-dev get pods
kubectl -n short-dev describe quota compute
```

`app/`은 ch17의 db·web 보안 버전과 ch22의 api 1.3.0 보안 버전을 복사해 Kustomize로 Namespace를 short-dev로, api·web의 replicas를 1로 바꾼다. requests 합은 api 250m·192Mi, web 50m·32Mi, db 250m·256Mi로 550m·480Mi다. 처음 뜬 api Pod는 db를 기다리며 몇 번 다시 시작할 수 있다.

### 2단계 확인: 세 번째 api의 거절 [cp-1]

```bash
kubectl -n short-dev scale deploy/api --replicas 2
kubectl -n short-dev rollout status deploy/api --timeout 120s > /dev/null
kubectl -n short-dev get quota compute \
    -o jsonpath='{.status.used.requests\.cpu}'; echo
kubectl -n short-dev scale deploy/api --replicas 3
sleep 10
kubectl -n short-dev get deploy api
kubectl -n short-dev get deploy api \
    -o jsonpath='{range .status.conditions[*]}{.type} {.status} {.reason}{"\n"}{end}'
kubectl -n short-dev get events --field-selector reason=FailedCreate \
    -o custom-columns=MESSAGE:.message | grep -m1 '"api-'
```

`kubectl scale`은 성공으로 끝난다. Quota에 걸린 Pod 생성은 ReplicaSet의 `FailedCreate` Event와 Deployment의 `ReplicaFailure` 조건에서 확인한다.

### 3단계: 현재 요청량보다 낮춘 Quota [cp-1]

```bash
kubectl -n short-dev patch resourcequota compute \
    -p '{"spec":{"hard":{"requests.cpu":"500m"}}}'
kubectl -n short-dev get quota compute \
    -o jsonpath='{.status.used.requests\.cpu} / {.status.hard.requests\.cpu}'; echo
kubectl -n short-dev get pods
```

hard를 Used보다 낮춰도 실행 중인 Pod는 지워지지 않는다.

### 3단계 확인: 다시 만들 때의 거절 [cp-1]

```bash
kubectl -n short-dev scale deploy/api --replicas 1
kubectl -n short-dev rollout status deploy/api --timeout 120s
kubectl -n short-dev get pods
kubectl -n short-dev get quota compute
kubectl -n short-dev get pods -l app=web -o wide
kubectl -n short-dev get rs -l app=web
```

이 단계에서 일시적으로 web이 중단된다. api가 한 개로 줄고 요청량이 550m인지 확인한다. web Pod가 하나이고 이번 실습의 web Deployment와 그 ReplicaSet이 관리하는지 확인한 뒤 해당 Pod의 정확한 이름만 입력한다. 확인할 수 없으면 삭제를 생략하고 바로 아래 복원 단계로 간다.

```bash
read -r -p '확인한 실습용 web Pod 이름: ' WEB_POD
kubectl -n short-dev describe pod "${WEB_POD:?}"
```

소유자가 일치할 때만 실행한다.

```bash
kubectl -n short-dev delete pod "${WEB_POD:?}" --timeout=60s
kubectl -n short-dev get events --field-selector reason=FailedCreate
```

web의 최신 이벤트를 확인한다. 예시에서는 삭제 반영 전 Used가 550m다. 삭제 반영 뒤에도 api와 db의 요청량 합이 500m라서 web의 50m를 추가할 수 없다.

**복원** 단계는 이벤트가 아직 보이지 않거나 앞선 확인이 실패해도 진행한다. 적용에 실패하면 다음 실습을 중단하고 원인을 확인한다.

```bash
kubectl apply -k ch24/tenants/short-dev
kubectl -n short-dev get quota compute
kubectl -n short-dev rollout status deploy/web --timeout 300s
kubectl -n short-dev get pods -l app=web
```

상한이 1코어로 돌아오고 web이 준비됐는지 확인한다. ReplicaSet의 재시도 간격에 따라 복구 시간이 달라진다. 강의의 38초는 한 번의 관측값이다.

### 4단계: LimitRange가 없을 때 [cp-1]

이번 실습에서 만든 short-dev의 defaults만 대상으로 삼는다. client와 big이 이미 있으면 중단한다. 거절 여부와 관계없이 즉시 다음 절에서 설정을 복원한다.

```bash
kubectl -n short-dev delete limitrange defaults
kubectl -n short-dev apply -f ch24/client.yaml
```

requests.cpu, requests.memory, limits.memory를 세는 Quota가 있는 Namespace에서는, 기본값 적용 후에도 세 항목이 모두 비어 있는 이 Pod가 `must specify`로 거절된다.

### 4단계 확인: 채워진 기본값과 max [cp-1]

```bash
kubectl apply -k ch24/tenants/short-dev
kubectl -n short-dev describe limitrange defaults
kubectl -n short-dev apply -f ch24/client.yaml
kubectl -n short-dev get pod client \
    -o jsonpath='{.spec.containers[0].resources}'; echo
kubectl -n short-dev get pod client \
    -o jsonpath='{.metadata.annotations.kubernetes\.io/limit-ranger}'; echo
kubectl -n short-dev apply -f ch24/big.yaml
```

LimitRanger가 채운 값은 Pod의 annotation `kubernetes.io/limit-ranger`에 남는다. max를 넘는 limit을 적은 Pod는 Quota 검사 전에 LimitRange에서 거절된다.

### 4단계 확인: max에 cpu만 더할 때 [cp-1]

먼저 defaults의 첫 항목이 Container이고 CPU 상한이 없는지 확인한다. 다른 설정이면 중단한다.

```bash
kubectl -n short-dev patch limitrange defaults --type json \
    -p '[{"op":"add","path":"/spec/limits/0/max/cpu","value":"1"}]'
kubectl -n short-dev get limitrange defaults \
    -o jsonpath='{.spec.limits[0].default}'; echo
kubectl -n short-dev rollout restart deploy/api
kubectl -n short-dev rollout status deploy/api --timeout 180s
kubectl -n short-dev get pods -l app=api \
    -o custom-columns=NAME:.metadata.name,CPU_LIMIT:.spec.containers[0].resources.limits.cpu
```

조회나 배포가 실패해도 실습용 설정을 복원한다. 복원이 실패하면 다음 단계로 넘어가지 않는다.

```bash
kubectl -n short-dev delete limitrange defaults &&
    kubectl apply -k ch24/tenants/short-dev
kubectl -n short-dev describe limitrange defaults
```

CPU 상한과 기본 CPU limit이 모두 사라진 것을 확인한 후에만 재배포한다. 이전 Pod가 종료되고 새 Pod의 CPU_LIMIT이 비었는지 확인한다.

```bash
kubectl -n short-dev rollout restart deploy/api
kubectl -n short-dev rollout status deploy/api --timeout 180s
kubectl -n short-dev get pods -l app=api \
    -o custom-columns=NAME:.metadata.name,CPU_LIMIT:.spec.containers[0].resources.limits.cpu
```

LimitRange 항목에 `default`가 없고 `max`만 있으면 API 서버가 default를 max와 같은 값으로 채운다. 그래서 CPU limit을 두지 않은 api도 새 Pod부터 CPU limit 1을 받는다. 확인한 뒤 LimitRange를 Template으로 다시 만들고, api를 다시 배포해 CPU limit 없는 Pod로 바꾼다.

### 5단계: short-critical의 몫 [cp-1]

```bash
kubectl -n short-dev rollout status deploy/api --timeout 120s > /dev/null
kubectl -n short-dev apply -f ch24/urgent.yaml
kubectl -n short apply -f ch24/urgent.yaml
sed 's/name: urgent/name: urgent-2/' ch24/urgent.yaml \
    | kubectl -n short apply -f -
kubectl -n short describe quota critical
kubectl -n short get pod urgent -o custom-columns=NAME:.metadata.name,\
CLASS:.spec.priorityClassName,PRIORITY:.spec.priority
```

ResourceQuota `critical`은 `scopeSelector`로 PriorityClass `short-critical`을 쓰는 Pod만 센다. short-dev는 0개, short는 1개(db 하나에 쓸 몫)다.

### 5단계 확인: Quota의 합과 Node [cp-1]

```bash
kubectl get quota -A -o custom-columns=\
'NAMESPACE:.metadata.namespace,NAME:.metadata.name,CPU:.spec.hard.requests\.cpu'
bash ch24/capacity.sh
```

`capacity.sh`는 Worker마다 할당 가능한 CPU와, 해당 노드에 배치된 Pod의 일반 컨테이너 CPU 요청량을 Namespace별로 합산한다. 완료·실패한 Pod는 제외하지만 종료 중인 Pod는 포함될 수 있다. 이 값은 스케줄러가 계산하는 총량과 다를 수 있다. 강의 화면의 short-dev 합은 900m다. 교체가 끝나고 api, db, web, client가 하나씩이면 250 + 250 + 50 + 100 = 650m다. 차이가 나면 Pod 목록과 종료 상태를 확인한다. Quota는 Namespace마다 따로 정하므로, hard의 합에 시스템 Pod의 requests를 더한 값이 Worker의 할당 가능한 CPU를 넘지 않는지는 Platform 팀이 따로 본다.

### 6단계: Label 없는 Namespace의 거절 [cp-1]

정책과 Binding은 실제로 클러스터에 적용된다. 격리된 실습 클러스터를 확인하고 다른 사용자가 있거나 같은 이름의 정책, Binding 또는 scratch가 이미 있으면 중단한다. short-dev에 team과 cost-center가 있고 owner는 없는지 확인한다.

```bash
kubectl config current-context
kubectl get ns --show-labels
kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding
```

```bash
kubectl apply -f ch24/tenant-labels.yaml
kubectl get validatingadmissionpolicybinding tenant-labels -o yaml
kubectl create ns scratch --dry-run=server
kubectl label ns short-dev cost-center- --dry-run=server
kubectl label ns short-dev owner=jiwoo --dry-run=server
```

서버 측 모의 요청 세 건은 변경 내용을 저장하지 않는다. 정책 반영 후 처음 두 건은 필수 키가 없어 거절되고 마지막 요청은 두 키가 남아 이 정책을 통과한다. 정책은 값의 내용까지 검사하지 않는다. kube-system은 직접 수정하지 않고 Binding의 제외 목록에서 확인한다.

### 6단계 확인: 팀장(admin)의 권한 [cp-1]

지정한 사용자와 그룹을 대신해 조회하도록 허가된 실습 관리자만 진행한다. 결과는 이 실습의 권한 설정에 한정된다. RoleBinding 생성 권한이 있어도 임의의 권한을 부여할 수는 없다.

```bash
for v in "create deployments" "create rolebindings" "delete networkpolicies" \
    "update resourcequotas" "delete limitranges"; do printf "%-24s %s\n" "$v" \
    "$(kubectl auth can-i $v -n short-dev --as minho --as-group short-leads)"; done
kubectl auth can-i patch namespaces/short-dev --as minho --as-group short-leads
kubectl auth can-i create deployments -n short --as jiwoo --as-group short-devs
```

`--as`·`--as-group`으로 사용자를 흉내 내어 묻는다. 기본 ClusterRole admin은 Namespace 안의 RoleBinding과 NetworkPolicy는 바꿀 수 있지만 ResourceQuota, LimitRange, Namespace 자체는 바꿀 수 없다. Cluster 범위 Object에 `-n`을 붙이지 않아도 kubectl이 경고를 찍는데, 조회 대상과 권한 오류 여부를 함께 확인한다.

### 정리: Tenant와 Cluster 범위 Object [cp-1, docker-1]

```bash
kubectl config current-context
kubectl get ns --show-labels
kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding
kubectl get priorityclass,storageclass
kubectl get pvc -A
kubectl get pv
ls -ld /srv/nfs/short    # docker-1
ls -ld ch24              # cp-1
kubectl get pods -A
```

실습 전후 목록과 소유자, PVC 연결, PV 회수 정책 및 백업 복원을 확인한다. 불확실하면 중단한다. 이번에 만든 실습 전용 Binding과 정책만 개별 정리한다. Namespace 삭제는 내부 자원과 저장 데이터에도 영향을 줄 수 있다. PriorityClass와 StorageClass는 다른 작업에서도 사용하는지 확인한다. PV 전체나 공유 NFS 경로를 일괄 삭제하지 않는다. 기존 서비스가 정상인지 확인한다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| `kubectl scale`은 성공했는데 READY가 `2/3`에서 멈춘다 | Quota에 걸린 Pod 생성은 ReplicaSet의 FailedCreate Event에서 확인할 수 있다 | `kubectl get events --field-selector reason=FailedCreate`, `describe quota`로 Used와 Hard를 본다 |
| Quota를 되돌렸는데 지운 Pod가 1분 넘게 다시 생기지 않는다 | ReplicaSet이 실패한 생성을 점점 긴 간격으로 다시 시도한다 | 이벤트와 재시도 상태를 확인한다 |
| `failed quota: compute: must specify limits.memory ...` | Quota가 세는 값을 적지 않은 Pod다. 그 Namespace에 LimitRange가 없다 | LimitRange로 기본값을 채우거나 Pod에 resources를 적는다 |
| CPU limit을 적지 않은 Pod에 CPU limit이 생겼다 | LimitRange 항목에 `max.cpu`만 두면 `default.cpu`가 max와 같은 값으로 채워진다 | CPU limit을 쓰지 않는다면 max에 cpu를 두지 않는다 |
| 줄인 직후의 `describe quota`가 줄기 전 값이다 | 종료 처리 또는 사용량 갱신이 늦을 수 있다 | Pod가 사라진 뒤 다시 본다 |
| `kubectl auth can-i patch namespaces/...` 앞에 `Warning: resource 'namespaces' is not namespace scoped` | Cluster 범위 Object를 kubeconfig의 기본 Namespace 안에서 묻는다는 경고 | 대상 범위와 권한 오류를 확인한다 |

## 출처

- The Kubernetes Authors. Multi-tenancy, Namespaces, Resource Quotas, Limit Ranges, Configure Default CPU Requests and Limits for a Namespace, Pod Priority and Preemption, Validating Admission Policy, Using RBAC Authorization, Network Policies. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- The Kubernetes Authors. Declarative Management of Kubernetes Objects Using Kustomize. Kubernetes Documentation. https://kubernetes.io/docs/tasks/manage-kubernetes-objects/kustomization/ (CC BY 4.0)
