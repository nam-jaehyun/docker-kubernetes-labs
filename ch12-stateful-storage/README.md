# 12강 Stateful Workload와 Storage

12강 "따라 해 보기"의 실행 순서다. docker-1에 NFS 서버를 두고 NFS CSI Driver와 snapshot-controller를 설치한 뒤, reclaimPolicy가 다른 StorageClass 두 개로 동적 Provisioning을 확인한다. db를 Headless Service와 volumeClaimTemplates를 가진 StatefulSet으로 옮기고, db-0 삭제와 Node 전원 끄기(out-of-service Taint) 뒤에도 링크 `a1b2c3`이 남는지 본다. busybox StatefulSet으로 생성 순서와 PVC 보존을 보고, VolumeSnapshot으로 지운 링크를 되살린 뒤 pg_dump로 논리 백업을 받는다.

## 필요한 것

| 항목 | 값 |
|---|---|
| Cluster | [ch04-k8s-architecture](../ch04-k8s-architecture/)의 README대로 만든 cp-1, worker-1, worker-2 (Kubernetes 1.37.2, containerd 2.4.2, Calico 3.33.0). Node마다 2 vCPU, 메모리 4GB |
| Registry | [ch05-workloads](../ch05-workloads/) 1~2단계: `10.0.1.10:5000/short/api:1.1.0`, 각 Node의 `hosts.toml` |
| NFS 서버 | docker-1(10.0.1.10)의 `nfs-kernel-server` 2.6.4, 공유 `/srv/nfs/short` (준비 단계에서 설치) |
| add-on | [NFS CSI Driver](https://github.com/kubernetes-csi/csi-driver-nfs) v4.13.6, [external-snapshotter](https://github.com/kubernetes-csi/external-snapshotter) v8.7.0의 VolumeSnapshot CRD와 snapshot-controller(Image v8.6.0) (준비 단계에서 설치, 정리 단계에서 남긴다) |
| Image | `10.0.1.10:5000/short/api:1.1.0`, `postgres:18.6`, `busybox:1.37.0` |

4단계에서 worker 한 대의 전원을 끈다. 그 VM을 다시 켤 수 있는 Hypervisor나 Cloud Console이 필요하다. 운영의 db에는 Block 저장소나 관리형 db를 쓰며, 이 실습은 Node를 옮겨 가는 db를 보이려고 NFS를 쓴다.

## 이 폴더의 파일

| 파일 | 단계 | 내용 |
|---|---|---|
| `storageclass.yaml` | 1 | StorageClass `short-nfs`(Retain)와 `short-nfs-tmp`(reclaimPolicy 기본값 Delete). provisioner `nfs.csi.k8s.io`, server `10.0.1.10`, share `/srv/nfs/short`, Immediate, NFS 4.2 hard |
| `test-pvc.yaml` | 1 | 두 Class에 하나씩 요청하는 PVC `test-keep`, `test-tmp` (100Mi) |
| `db.yaml` | 2~7 | Headless Service `db`와 StatefulSet `db`(replicas 1, db Container, not-ready·unreachable Toleration 30초, volumeClaimTemplates `data` 1Gi `short-nfs`) |
| `api-config-v1.yaml`, `api.yaml`, `client-pod.yaml` | 2 | ConfigMap, api 완성 버전(Probe, preStop, requests), busybox client Pod |
| `watch-db.sh` | 4 | N초마다 Node의 Ready와 db-0의 Node, Ready 조건, 상태를 적는다 |
| `seq.yaml` | 5 | busybox StatefulSet `seq`(replicas 3). 시작할 때마다 `/data/born.txt`에 한 줄을 더한다 |
| `snapclass.yaml`, `snapshot.yaml` | 6 | VolumeSnapshotClass `short-nfs-snap`(deletionPolicy Delete), VolumeSnapshot `db-snap-1`(data-db-0) |
| `restore-pvc.yaml` | 6 | Snapshot `db-snap-1`을 dataSource로 삼는 새 PVC `data-db-0` |

## 실행 순서

### 준비: Cluster와 Registry [cp-1, docker-1]

cp-1에서 ~/ch12가 이미 있으면 중단한다. 두 worker의 Ready 상태와 여유 자원을 확인한다.

```bash
kubectl get nodes
curl -s 10.0.1.10:5000/v2/short/api/tags/list    # docker-1
cp -r docker-kubernetes-labs/ch12-stateful-storage ~/ch12
```

### 준비: docker-1의 NFS 서버 [docker-1]

신뢰하는 실습 VM만 있는 격리망인지 먼저 확인한다. 대역 전체에 root 권한으로 쓰기가 허용되므로 다른 호스트가 있거나 기존 /srv/nfs/short 경로 또는 공유 설정이 있으면 중단한다.

```bash
sudo apt-get update -qq
sudo apt-get install -y -qq nfs-kernel-server
sudo mkdir -p /srv/nfs/short
sudo tee -a /etc/exports > /dev/null <<EOF
/srv/nfs/short 10.0.1.0/24(rw,sync,no_subtree_check,no_root_squash)
EOF
sudo exportfs -ra
sudo exportfs -v
```

이 설정은 `10.0.1.0/24`의 모든 호스트에 쓰기를 허용하며 클라이언트의 root 권한도 유지한다. `no_root_squash`는 CSI Driver가 root로 디렉터리를 만들고 postgres Image가 데이터 디렉터리의 소유자를 바꾸는 데 필요하다. 실습 네트워크 밖에는 공개하지 않는다.

### 준비: CSI Driver와 snapshot-controller [cp-1]

```bash
G=https://raw.githubusercontent.com/kubernetes-csi
C=$G/csi-driver-nfs/v4.13.6/deploy/v4.13.6
kubectl apply -f $C/rbac-csi-nfs.yaml -f $C/csi-nfs-driverinfo.yaml \
    -f $C/csi-nfs-controller.yaml -f $C/csi-nfs-node.yaml
S=$G/external-snapshotter/v8.7.0
for r in volumesnapshotclasses volumesnapshotcontents volumesnapshots; do \
    kubectl apply -f $S/client/config/crd/snapshot.storage.k8s.io_$r.yaml; done
K=$S/deploy/kubernetes/snapshot-controller
kubectl apply -f $K/rbac-snapshot-controller.yaml \
    -f $K/setup-snapshot-controller.yaml
kubectl -n kube-system rollout status deploy/csi-nfs-controller --timeout=180s
kubectl -n kube-system rollout status deploy/snapshot-controller --timeout=180s
```

NFS CSI Driver v4.13.6과 external-snapshotter v8.7.0의 공식 Manifest를 그대로 적용한다. Node에는 NFS 클라이언트 Package를 따로 설치하지 않는다(Driver의 node Pod가 Mount한다). 뒤 강의에서도 쓰므로 정리 단계에서 지우지 않는다.

### 1단계: CSI Driver의 controller와 node [cp-1]

```bash
kubectl -n kube-system rollout status ds/csi-nfs-node --timeout=180s
kubectl -n kube-system get pods -l 'app in (csi-nfs-controller,csi-nfs-node)' \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl -n kube-system get pods -l app=csi-nfs-controller \
    -o jsonpath='{.items[0].spec.containers[*].name}'; echo
kubectl get csidriver -o custom-columns=NAME:.metadata.name,\
ATTACH:.spec.attachRequired,MODES:.spec.volumeLifecycleModes
```

### 1단계: StorageClass와 Test PVC [cp-1]

```bash
kubectl config current-context
kubectl get namespace short
kubectl get storageclass,volumesnapshotclass
```

실습 Cluster에서 short가 NotFound이고 short-nfs, short-nfs-tmp, short-nfs-snap이 목록에 없는 경우에만 진행한다. 조회에 실패하면 중단한다. 아래 5초는 예시다. 두 PVC가 모두 Bound인지 확인한다.

```bash
kubectl create namespace short
kubectl apply -f ch12/storageclass.yaml
kubectl get storageclass -o custom-columns=NAME:.metadata.name,\
PROVISIONER:.provisioner,RECLAIM:.reclaimPolicy,BINDING:.volumeBindingMode
kubectl apply -f ch12/test-pvc.yaml
sleep 5; kubectl -n short get pvc \
    -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,VOLUME:.spec.volumeName
```

### 1단계 확인: reclaimPolicy에 따라 남는 것 [docker-1, cp-1]

```bash
kubectl config current-context
kubectl -n short get pvc test-keep test-tmp -o wide
kubectl get pv
sudo ls /srv/nfs/short    # docker-1
```

두 PVC가 이번 실습용이고 Bound인지 확인하고 각 PV 이름과 회수 정책을 기록한다. test-tmp는 저장소의 데이터도 삭제된다. 폐기할 수 없는 자료가 있으면 중단한다.

```bash
kubectl -n short delete pvc test-keep test-tmp
kubectl get pv -o wide
sudo ls /srv/nfs/short    # docker-1
```

회수가 완료되면 기록한 이름과 대조한다. test-keep의 PV는 Retain 정책으로 Released가 되고 디렉터리도 남는다. 둘 다 보존한다.

### 2단계: db를 StatefulSet으로 [cp-1]

```bash
P=$(openssl rand -hex 12) &&
printf '%s\n' "POSTGRES_PASSWORD=$P" \
    "SHORT_DB_URL=postgresql://short:$P@db:5432/short" |
    kubectl -n short create secret generic db-secret --from-env-file=/dev/stdin
unset P
```

비밀번호 생성과 Secret 생성이 모두 성공한 경우에만 다음 단계로 넘어간다.

```bash
kubectl apply -f ch12/db.yaml
kubectl -n short rollout status sts/db --timeout=180s > /dev/null
kubectl -n short get pods -l app=db \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl -n short get pvc \
    -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,VOLUME:.spec.volumeName
```

### 2단계 확인: api와 링크, 저장소의 디렉터리 [cp-1, docker-1]

```bash
kubectl apply -f ch12/api-config-v1.yaml -f ch12/api.yaml \
    -f ch12/client-pod.yaml
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
A=$(kubectl -n short get svc api -o jsonpath='{.spec.clusterIP}')
curl -s -H 'Content-Type: application/json' \
    -d '{"url": "https://www.example.com/docs/start", "code": "a1b2c3"}' \
    $A:8000/links; echo
curl -so /dev/null -w '%{http_code} %{redirect_url}\n' $A:8000/a1b2c3
kubectl -n short get pvc data-db-0 -o wide
```

data-db-0이 Bound인지 확인한다. docker-1에서 아래 예시 이름을 방금 확인한 VOLUME 값으로 바꿔 해당 디렉터리만 살펴본다. 앞 단계에서 보존한 test-keep 디렉터리와 구별한다.

```bash
sudo ls /srv/nfs/short/pvc-6338f8ac-6167-4a28-8317-f348af1fb5ea
```

### 3단계: Headless Service와 Pod의 DNS 이름 [cp-1]

```bash
kubectl -n short get service db api
kubectl -n short wait --for=condition=Ready pod/client --timeout=60s > /dev/null
kubectl -n short exec client -- nslookup db.short.svc.cluster.local
kubectl -n short exec client -- nslookup db-0.db.short.svc.cluster.local
kubectl -n short get pod db-0 -o jsonpath='{.status.podIP}'; echo
```

busybox의 nslookup은 검색 Domain을 붙인 짧은 이름(`db-0.db`)을 찾지 못할 때가 있으므로 전체 이름으로 묻는다.

### 3단계 확인: db-0을 지우면 [cp-1]

실습 전용 db-0인지 확인한다. 삭제 후 wait에서 NotFound가 나오면 새 Pod가 생성된 뒤 wait부터 다시 확인한다. Ready가 아니면 중단한다. 10초는 예시이며 응답 코드와 이동 주소를 모두 비교한다.

```bash
kubectl -n short get pod db-0 \
    -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,NODE:.spec.nodeName
kubectl -n short delete pod db-0
kubectl -n short wait --for=condition=Ready pod/db-0 --timeout=120s
kubectl -n short get pod db-0 -o custom-columns=NAME:.metadata.name,\
UID:.metadata.uid,NODE:.spec.nodeName,PVC:.spec.volumes[0].persistentVolumeClaim.claimName
sleep 10; curl -so /dev/null -w '%{http_code} %{redirect_url}\n' $A:8000/a1b2c3
```

### 4단계: db-0이 있는 Node의 전원 끄기 [cp-1, db-0이 있는 worker]

```bash
N=$(kubectl -n short get pod db-0 -o jsonpath='{.spec.nodeName}'); echo $N
kubectl get nodes
kubectl get pods -A -o wide
```

실습 전용 VM에서만 진행한다. db-0의 worker 이름과 복구 수단, 백업을 확인하고 다른 작업이 있거나 대상이 불분명하면 중단한다. 아래 한 줄은 cp-1이 아니라 확인한 worker의 터미널에서 실행한다.

```bash
sudo systemctl poweroff
```

cp-1의 기존 터미널에서 상태를 관찰한다.

```bash
sh ch12/watch-db.sh "$N" 15 9
```

`$N`은 db-0이 놓인 worker의 이름이다. 그 worker에서 전원을 끈다. db.yaml에는 not-ready·unreachable Toleration 30초를 적어 기다림을 줄였다.

### 4단계 확인: out-of-service Taint [cp-1]

Ready가 Unknown이라는 사실만으로 전원 상태를 판단할 수 없다. 가상화 관리 화면에서 해당 worker의 전원이 완전히 꺼졌고 다시 시작 중이 아님을 확인한 뒤에만 진행한다. 확인할 수 없으면 Taint를 추가하지 않는다.

```bash
kubectl taint node $N node.kubernetes.io/out-of-service=nodeshutdown:NoExecute
sh ch12/watch-db.sh $N 10 3
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
curl -so /dev/null -w '%{http_code} %{redirect_url}\n' $A:8000/a1b2c3
kubectl -n short get pods \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

`node.kubernetes.io/out-of-service` Taint는 Node가 정말 꺼져 있을 때만 단다. Node가 살아 있는데 달면 같은 Volume을 두 Pod가 함께 쓸 수 있다.

### 4단계 정리: Node를 다시 켜고 Taint 떼기 [cp-1]

```bash
kubectl wait --for=condition=Ready node/$N --timeout=300s
kubectl taint node $N node.kubernetes.io/out-of-service=nodeshutdown:NoExecute-
sleep 10; kubectl describe node $N | grep -A1 Taints
kubectl -n short get pods -l app=db \
    -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
```

끈 VM을 Hypervisor나 Cloud Console에서 다시 켠 뒤 실행한다.

### 5단계: seq로 보는 만드는 순서 [cp-1]

```bash
kubectl apply -f ch12/seq.yaml
kubectl -n short rollout status sts/seq --timeout=180s
kubectl -n short get pods -l app=seq \
    -o custom-columns=NAME:.metadata.name,START:.status.startTime
```

### 5단계 확인: 줄였다가 다시 늘리면 [cp-1]

```bash
kubectl -n short scale sts/seq --replicas=1
sleep 15; kubectl -n short get pods -l app=seq
kubectl -n short get pvc -o name
kubectl -n short scale sts/seq --replicas=3
kubectl -n short rollout status sts/seq --timeout=180s > /dev/null
kubectl -n short exec seq-2 -- cat /data/born.txt
```

### 6단계: VolumeSnapshot 찍기 [cp-1, docker-1]

실습용 DB와 별도 백업을 확인한다. 7단계의 pg_dump로 미리 백업한다면 별도 파일명을 사용한다. db-snap-1이나 short-nfs-snap이 이미 있으면 중단한다.

```bash
kubectl apply -f ch12/snapclass.yaml
kubectl -n short scale sts/db --replicas=0
kubectl -n short wait --for=delete pod/db-0 --timeout=120s
```

실습 전용 DB가 정상 종료됐고 다른 쓰기가 없는지 확인한다. 종료를 확인할 수 없거나 명령이 실패하면 중단한다. CHECKPOINT만으로는 이후의 쓰기를 막을 수 없다.

```bash
kubectl apply -f ch12/snapshot.yaml
sleep 10; kubectl -n short get volumesnapshot db-snap-1 -o custom-columns=\
NAME:.metadata.name,READY:.status.readyToUse,SIZE:.status.restoreSize
sudo ls /srv/nfs/short | grep snapshot    # docker-1
sudo ls /srv/nfs/short/snapshot-*    # docker-1
```

이 Driver는 PV 디렉터리를 tar.gz로 묶는다. 10초는 예시다. db-snap-1의 READY가 true인지 확인한 뒤에만 cp-1에서 아래 단계를 진행한다. db와 api가 모두 준비되지 않으면 다음 단계로 넘어가지 않는다.

```bash
kubectl -n short scale sts/db --replicas=1
kubectl -n short rollout status sts/db --timeout=180s
kubectl -n short rollout status deploy/api --timeout=180s
```

### 6단계 확인: 링크를 지우고 Snapshot에서 복구 [cp-1]

```bash
kubectl -n short get volumesnapshot db-snap-1 -o yaml
kubectl -n short get pvc data-db-0 -o wide
kubectl get pv -o wide
```

실습 전용 데이터인지 확인하고 별도 백업을 확보한다. db-snap-1이 data-db-0에서 생성됐고 readyToUse가 true인지, 현재 연결된 PV의 회수 정책이 Retain인지 확인한다. 하나라도 불확실하면 중단한다. 복원 시 촬영 이후의 변경은 반영되지 않는다.

```bash
kubectl -n short exec db-0 -- \
    psql -U short -c "DELETE FROM links WHERE code = 'a1b2c3'"
curl -s $A:8000/links/a1b2c3; echo
kubectl -n short scale sts/db --replicas=0
kubectl -n short wait --for=delete pod/db-0 --timeout=120s
```

db-0 삭제 대기가 성공하고 기존 PV의 이름과 Retain 정책을 다시 확인한 경우에만 계속한다.

```bash
kubectl -n short delete pvc data-db-0
kubectl apply -f ch12/restore-pvc.yaml
kubectl -n short get pvc data-db-0 -o wide
```

새 data-db-0이 Bound가 되고 새 PV가 연결된 것을 확인한 뒤에만 진행한다.

```bash
kubectl -n short scale sts/db --replicas=1
kubectl -n short rollout status sts/db --timeout=180s > /dev/null
kubectl -n short rollout status deploy/api --timeout=180s > /dev/null
curl -s $A:8000/links/a1b2c3; echo
```

### 6단계 확인: 복구한 db의 기록 [cp-1]

정상 종료 후 찍은 경우 교재의 비정상 종료 복구 로그는 없을 수 있다. PV 이름과 원본 Snapshot을 대조한다. 링크 하나가 복원됐더라도 전체 데이터의 일관성은 따로 검증한다.

```bash
kubectl -n short logs db-0 | grep -E 'not properly|redo done' | cut -d' ' -f5-
kubectl get pv -o custom-columns=NAME:.metadata.name,\
STATUS:.status.phase,CLAIM:.spec.claimRef.name | grep db-0
kubectl -n short get pvc data-db-0 -o jsonpath='{.spec.dataSource.name}'; echo
```

### 7단계: pg_dump로 논리 백업 [cp-1]

```bash
(set -C; kubectl -n short exec db-0 -- pg_dump -U short short > short.sql)
```

기존 short.sql이 있거나 백업 명령이 실패하면 중단한다. 새 백업이 성공했을 때만 아래 검증을 진행한다.

```bash
wc -l short.sql
grep a1b2c3 short.sql
kubectl -n short exec db-0 -- createdb -U short restore_test
```

기존 restore_test가 있거나 생성에 실패하면 중단한다. 새 빈 DB에만 복원하고 오류가 나면 중단한다.

```bash
kubectl -n short exec -i db-0 -- \
    psql -v ON_ERROR_STOP=1 -q -U short restore_test < short.sql > /dev/null
kubectl -n short exec db-0 -- \
    psql -U short restore_test -c 'SELECT code, url FROM links'
```

### 정리 [cp-1, docker-1]

```bash
kubectl config current-context
kubectl -n short get all,pvc
kubectl -n short get volumesnapshot
kubectl get pv -o wide
```

목록에는 일부 자원만 표시된다. short 전체가 이번 실습 전용이고 백업이 복구 가능한지 확인한다. 각 PVC와 PV 이름, 회수 정책을 기록한다. 아래 명령은 short 안의 모든 자원을 삭제한다. Snapshot도 삭제될 수 있다.

```bash
kubectl delete namespace short
kubectl get pv -o wide
kubectl get storageclass short-nfs short-nfs-tmp
kubectl get volumesnapshotclass short-nfs-snap
kubectl get volumesnapshot -A
sudo ls -la /srv/nfs/short    # docker-1
ls -l short.sql    # cp-1
```

Released 상태와 기존 Claim을 기록과 대조한다. 이번 실습에서 만든 미사용 PV와 전용 Class만 선별해 정리한다. 공유 폴더와 short.sql은 보존한다. NFS 서버, CSI Driver, snapshot-controller는 뒤 강의에서도 사용한다.

## 자주 만나는 오류

| 증상 | 원인 | 해결 |
|---|---|---|
| `nslookup db-0.db`가 NXDOMAIN | busybox의 nslookup이 검색 Domain을 붙인 짧은 이름을 찾지 못한다 | `db-0.db.short.svc.cluster.local`처럼 전체 이름으로 묻는다 |
| 전원을 끈 Node의 db-0이 `1/1 Running`으로 보임 | READY 칸은 그 Node의 kubelet이 마지막으로 보고한 Container 상태다 | Pod의 Ready 조건을 본다(`watch-db.sh`) |
| db가 돌아온 뒤 api가 한동안 503 | api의 연결 풀이 db에 다시 접속할 때까지 시간이 걸린다 | `kubectl -n short rollout status deploy/api`로 기다린 뒤 확인한다 |
| 다른 Node로 옮겨 간 새 api가 재시작을 거듭 | postgres 저장소의 api는 시작할 때 db에 접속하지 못하면 종료된다 | db-0이 Ready가 되면 다음 재시작에서 풀린다 |
| `psql -q`로 넣는데도 `set_config` 결과가 나옴 | pg_dump 파일 안의 `SELECT pg_catalog.set_config(...)` 결과다 | 출력을 `/dev/null`로 보낸다 |
| `/etc/exports.d/`에 파일을 쓸 수 없음 | Ubuntu 24.04의 nfs-kernel-server는 이 디렉터리를 만들지 않는다 | `/etc/exports`에 한 줄을 더한다 |

## 출처

- The Kubernetes Authors. Storage Classes, Dynamic Volume Provisioning, Persistent Volumes, StatefulSets, StatefulSet Basics, DNS for Services and Pods, Service, Volume Snapshots, Volume Snapshot Classes, Node Shutdowns, Taints and Tolerations. Kubernetes Documentation. https://kubernetes.io/docs/ (CC BY 4.0)
- Kubernetes CSI Authors. NFS CSI driver for Kubernetes (v4.13.6), external-snapshotter (v8.7.0), Kubernetes CSI Developer Documentation. (Apache-2.0)
- The PostgreSQL Global Development Group. 백업 and Restore, pg_dump. PostgreSQL Documentation.
