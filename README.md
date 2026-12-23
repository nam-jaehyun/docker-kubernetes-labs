# docker-kubernetes-labs

「도커·쿠버네티스」 강의와 『도커와 쿠버네티스』 교재의 "따라 해 보기" 실습 파일 저장소입니다. 슬라이드와 교재에는 명령, 바꾸는 부분, 확인할 출력만 싣고, 전체 파일과 실행 순서는 이 저장소에 둡니다. 폴더 번호는 강의 번호이며 교재의 장 번호와 같습니다.

가상의 URL 단축 서비스(short.example.com)를 Container 한 개에서 시작해, Kubernetes 위에서 여러 서비스로 운영하는 단계까지 강의마다 직접 키워 갑니다.

실습 VM의 홈 디렉터리에서 받아 `~/docker-kubernetes-labs`에 둡니다.

```bash
cd ~
git clone https://github.com/nam-jaehyun/docker-kubernetes-labs
```

## 강의별 폴더

| 폴더 | 강의 | 내용 | 환경 |
|---|---|---|---|
| [ch01-container-basics](ch01-container-basics/) | 1강 Container와 Cloud Native | Docker Engine 설치, Namespace·cgroup·OverlayFS 관찰 | docker-1 |
| [ch02-image-build](ch02-image-build/) | 2강 Image와 Dockerfile | api Image Build, Context·Cache·Base·Multi-Stage, Local Registry와 Digest | docker-1 |
| [ch03-network-volume-compose](ch03-network-volume-compose/) | 3강 Container 네트워크·Volume과 Compose | bridge 네트워크와 내장 DNS, 포트 공개, Named Volume·Bind Mount·백업, Compose로 web·api·worker·db·cache 실행 | docker-1 |
| [ch04-k8s-architecture](ch04-k8s-architecture/) | 4강 Kubernetes 구조와 선언적 관리 | kubeadm으로 3Node Cluster 구성(containerd.io, Calico), static Pod와 Node 구성 요소, web Deployment로 Reconcile Loop·spec과 status·etcd 확인 | cp-1, worker-1, worker-2 |
| [ch05-workloads](ch05-workloads/) | 5강 Pod와 Workload Resource | docker-1의 registry:3에 api Image push, Node의 hosts.toml, 단독 Pod·두 Container Pod, ReplicaSet과 Label, Deployment Rollout·이력·undo, DaemonSet, Job | docker-1, cp-1, worker-1, worker-2 |
| [ch06-service-networking](ch06-service-networking/) | 6강 Service와 Cluster Networking | Pod IP와 Calico 경로, ClusterIP Service와 EndpointSlice, kube-proxy의 iptables 규칙, CoreDNS와 Headless Service, NodePort, LoadBalancer(pending), 오류 문구로 단계 짚기 | docker-1, cp-1, worker-1, worker-2 |
| [ch07-config-storage](ch07-config-storage/) | 7강 구성·비밀과 Storage 기초 | ConfigMap(환경 변수, nginx 설정 파일), Secret, local PV와 PVC로 PostgreSQL, api의 postgres 저장소, web → api 연결, 설정 변경과 rollout restart | docker-1, cp-1, worker-1, worker-2 |
| [ch08-rollout](ch08-rollout/) | 8강 Rollout 전략과 무중단 배포 | api 1.1.0~1.1.3을 요청을 보내며 교체: RollingUpdate(maxSurge·maxUnavailable)와 Recreate의 실패 요청 수, Digest와 immutable ConfigMap, 오타가 든 버전과 minReadySeconds·progressDeadlineSeconds·undo, Service selector로 Blue-Green, track Label로 Canary | docker-1, cp-1, worker-1, worker-2 |
| [ch09-health-selfhealing](ch09-health-selfhealing/) | 9강 Health Check와 자가 치유 | 요청을 보내며 Probe와 preStop을 하나씩 더해 교체 중 실패 수 비교, Probe를 단 db, 오타 버전을 멈추는 readiness, db 정지와 readiness·잘못 건 liveness, SIGSTOP으로 멈춘 Process의 재시작, restartPolicy 여섯 조합과 재시작 대기 시간, Pod 종료 순서, PodDisruptionBudget과 drain | docker-1, cp-1, worker-1, worker-2 |
| [ch10-resources-autoscaling](ch10-resources-autoscaling/) | 10강 Resource 관리와 Autoscaling | kubelet 서버 인증서와 metrics-server 0.9.1, VPA 1.8.1 Recommender, api·db의 requests·limits와 QoS Class, requests가 모자란 Pending, CPU Throttling과 in-place resize, OOMKilled, oom_score_adj, 부하 발생기로 HPA 확장과 5분 뒤 축소, VPA 추천값 (Node Autoscaling은 개념만) | docker-1, cp-1, worker-1, worker-2 |
| [ch11-scheduling](ch11-scheduling/) | 11강 Scheduling과 배치 | Scheduled Event와 FailedScheduling 메시지, Node Label과 nodeSelector, preferred nodeAffinity, drain·uncordon 뒤의 배치, Taint로 만든 db 전용 Node, required podAntiAffinity, Topology Spread와 cordon한 구역, PriorityClass와 Report Job 선점, kubelet을 멈춘 Node의 unreachable Taint와 tolerationSeconds | docker-1, cp-1, worker-1, worker-2 |
| [ch12-stateful-storage](ch12-stateful-storage/) | 12강 Stateful Workload와 Storage | docker-1의 NFS 서버와 NFS CSI Driver 4.13.6, StorageClass 두 개(Retain·Delete)의 동적 Provisioning, db를 Headless Service와 StatefulSet으로, db-0 삭제와 Node 전원 끄기(out-of-service Taint) 뒤의 링크, busybox StatefulSet의 순서와 PVC 보존, snapshot-controller(external-snapshotter 8.7.0)와 VolumeSnapshot 복구, pg_dump | docker-1, cp-1, worker-1, worker-2 |
| [ch13-ingress-gateway](ch13-ingress-gateway/) | 13강 Ingress와 Gateway API | web을 ClusterIP로 닫고 Traefik 3.7.17 한 개를 NodePort(30081, 30443) 입구로, Gateway API 1.6.3 표준 CRD, Ingress의 경로별 대상과 IngressClass·Prefix 해석, 자체 서명 인증서의 TLS 종료와 교체, Gateway·HTTPRoute와 Namespace Label·listener 상태, weight 90:10과 Header 조건 Canary, http를 https로 Redirect | docker-1, cp-1, worker-1, worker-2 |
| [ch14-helm-kustomize](ch14-helm-kustomize/) | 14강 Helm과 Kustomize | 같은 short 앱을 개발(short-dev)과 운영(short) 두 Namespace에: Kustomize base와 overlay 둘(images, replicas, 병합·JSON Patch), apply -k, configMapGenerator의 Hash 이름과 rollout·undo, Helm 4.3.1 Chart(values, schema)와 설치 충돌, upgrade·rollback·revision 기록, server-side apply 충돌, Chart에서 뺀 Object 삭제, OCI Registry의 Chart, helmCharts 위의 Kustomize Patch | docker-1, cp-1, worker-1, worker-2 |
| [ch15-cicd-gitops](ch15-cicd-gitops/) | 15강 CI/CD와 GitOps | docker-1의 Gitea 28.3.0과 Gitea runner 5.3.0(host Mode), 앱 저장소와 배포 저장소, run:만 쓰는 Pipeline(build, Image smoke Test, push, 개발 overlay Tag Commit)과 실패한 Test, Argo CD 3.6.0과 Application 두 개(개발 자동 동기화, 운영 수동 Sync), Commit Hash Tag와 같은 Digest의 1.1.2 승격, kubectl scale Drift와 selfHeal, prune, 없는 Tag의 Degraded와 git revert, OCI Helm Chart Source | docker-1, cp-1, worker-1, worker-2 |
| [ch16-rbac](ch16-rbac/) | 16강 인증·인가와 RBAC | 관리자 kubeconfig의 신원과 401·403, CertificateSigningRequest로 개발자 인증서 발급과 kubeconfig, 그룹 RoleBinding(edit·view)과 auth can-i, Pod에 묶인 ServiceAccount Token(지운 Pod의 Token은 401), api 전용 ServiceAccount와 자동 Mount 끄기, CI용 ServiceAccount와 한 시간 Token, 권한 상승 검사와 Pod·impersonate 우회, Argo CD·Traefik Controller의 권한과 AppProject | cp-1 (docker-1, worker-1, worker-2) |
| [ch17-workload-supply-chain](ch17-workload-supply-chain/) | 17강 Workload 보안과 공급망 | privileged·hostPath Pod로 본 Node 권한, api·db·web의 securityContext(비루트, drop ALL, seccomp, 읽기 전용), Pod Security restricted(dry-run·warn·enforce), ValidatingAdmissionPolicy Tag 규칙, Registry TLS(자체 CA, certs.d, hosts.toml), Trivy Scan·Syft SBOM, CI Scan 관문과 cosign 서명, Kyverno 서명 확인과 Tag 바꿔치기 | docker-1, cp-1, worker-1, worker-2 |
| [ch18-networkpolicy](ch18-networkpolicy/) | 18강 NetworkPolicy와 Zero Trust | 정책이 없을 때 열린 연결(conn.sh), db-from-api로 db 격리, 기본 차단과 DNS 허용(새 Pod·이미 맺은 연결), namespaceSelector와 podSelector의 AND·OR, api·web 짝 정책으로 통신 지도 완성, calicoctl 3.33.0과 Calico GlobalNetworkPolicy(명시적 Deny order 100, Cluster 전체 기본 차단), 연결 검증 표(check.sh) | cp-1 (docker-1, worker-1, worker-2) |
| [ch19-observability](ch19-observability/) | 19강 관측성: Metrics·Log·Trace | api 1.2.0(HELP·TYPE 지표, JSON Log, OpenTelemetry), kube-prometheus-stack 92.18.0·Loki 3.7.9·Fluent Bit 5.1.3·OTel Collector 0.164.0·Jaeger 2.22.0, ServiceMonitor와 수집 대상, PromQL(rate, sum, histogram_quantile, 시계열 수), PrometheusRule pending·firing과 Alertmanager 억제, Node Log 파일과 LogQL, Traefik에서 api·db까지의 Trace, 느린 요청의 Log에서 trace_id로 Trace 찾기 | cp-1 (docker-1, worker-1, worker-2) |
| [ch20-troubleshooting](ch20-troubleshooting/) | 20강 Troubleshooting | Pod 상태 Field와 Event(triage.sh), Pending(FailedScheduling), ImagePullBackOff와 Node의 crictl pull, CreateContainerConfigError, CrashLoopBackOff의 이전 Log와 종료 코드, liveness가 내린 재시작, kubectl debug(restricted Profile의 Ephemeral Container, Pod 복사본, Node Debugging), 빈 EndpointSlice, DNS 차단, 빠진 NetworkPolicy | cp-1 (docker-1, worker-1) |
| [ch21-service-mesh](ch21-service-mesh/) | 21강 Service Mesh | Istio 1.31.3 Ambient Mode(istiod, istio-cni, ztunnel)를 istioctl로 설치, Mesh 편입 전후 Node 사이 패킷(평문 대 HBONE 15008), ServiceAccount에서 나온 SPIFFE 신원과 24시간 인증서, PeerAuthentication STRICT와 Mesh 밖 Pod, AuthorizationPolicy(L4), waypoint와 바뀐 출발지 신원·L7 허용 규칙(403), Service에 붙인 HTTPRoute(GAMMA)로 api 1.2.1에 10%와 1초 Timeout, waypoint의 istio_requests_total, Istio 완전 삭제 (Sidecar는 이론만) | cp-1 (docker-1, worker-1, worker-2) |
| [ch22-crd-operator](ch22-crd-operator/) | 22강 CRD와 Operator | api 1.3.0(링크 삭제), ShortLink CRD(Schema pattern·CEL 규칙, status 하위 Resource, 출력 칸)와 거절된 Object, kubernetes Python 클라이언트로 직접 쓴 link-controller(list·watch, 작업 Queue, reconcile, spec 변경과 generation, 재시작), Controller를 멈춘 채 지운 Object와 Finalizer, ownerReferences, CloudNativePG 1.30.1 Operator와 Instance 두 개짜리 Cluster db(db-rw, Secret db-app), primary Pod 종료 뒤 장애 조치와 pg_rewind 재합류, Operator 완전 삭제 | cp-1 (docker-1, worker-1, worker-2) |
| [ch23-batch-event-serverless](ch23-batch-event-serverless/) | 23강 Batch·Event·Serverless | cache(Redis 8.10.3)와 worker를 Cluster에 올려 클릭이 Queue `short:clicks`를 거치게 하기, pg_dump 백업 Job과 재시도 간격·backoffLimit·podFailurePolicy(종료 코드 2는 바로 실패), Indexed Job으로 링크 표 네 조각 세기, CronJob(timeZone, create job --from, 예정 시각 이름, Forbid와 JobAlreadyActive, suspend), worker 1·3·6개의 Queue 비우는 속도, KEDA 2.21.0 ScaledObject(redis Trigger)와 keda-hpa-worker, 0 → 1 → 6 → 0과 잃지 않은 클릭 합, KEDA 완전 삭제 (Knative는 이론만) | cp-1 (docker-1, worker-1, worker-2) |
| [ch24-multitenancy](ch24-multitenancy/) | 24강 Multi-tenancy와 Governance | Kustomize Tenant Template으로 만든 운영 short·개발 short-dev(Label, Pod Security, ResourceQuota, LimitRange, RoleBinding, NetworkPolicy), short-dev의 requests 합계와 세 번째 api의 생성 거절(FailedCreate, ReplicaFailure), Used보다 낮춘 Quota와 다시 만들 때의 거절, LimitRange 없는 Quota의 must specify·채워진 기본값·max 거절·max.cpu만 둘 때의 CPU limit, PriorityClass short-critical 범위 Quota, Quota의 합과 Node 용량(capacity.sh), Label 없는 Namespace를 거절하는 ValidatingAdmissionPolicy, admin 역할의 권한 (비용 배분은 이론만) | cp-1 (docker-1) |
| [ch25-cluster-ops](ch25-cluster-ops/) | 25강 Cluster 운영: Upgrade·백업 | 1.36.6으로 만든 Cluster를 요청을 보내며 1.37.2로(kubeadm upgrade plan과 사라지는 API 지표, upgrade apply와 정적 Pod·인증서, cp-1의 kubelet, worker의 drain과 emptyDir 거절·PDB 재시도, 요청 기록 hit.sh), etcdctl·etcdutl 3.7.0 Snapshot, 지운 Namespace를 Snapshot으로 복구하고 kube-system 재시작, 인증서 만료 확인, worker-2를 reset 뒤 다시 join (HA·Multi-Cluster는 이론만) | docker-1, cp-1, worker-1, worker-2 |

26강 「Platform Engineering과 Trend」는 실습이 없는 이론 강의라 폴더가 없습니다.

예제 앱은 [`app/`](app/)에 있습니다. ch02에서 Image로 만들고, ch03에서 PostgreSQL 저장소와 Redis Cache, worker를 더했습니다. ch19에서 Prometheus 지표, JSON Log, OpenTelemetry Trace를 더했고(1.2.0), ch22에서 링크 삭제 `DELETE /links/{code}`를 더했습니다(1.3.0).

최상위 `app/`은 ch22부터 사용하는 최신 버전(1.3.0)입니다. 이전 강의는 버전을 고정한 폴더의 앱을 사용합니다: `ch02-image-build/app/`(1.0.0, ch02), `ch03-network-volume-compose/app/`(1.1.0, ch03~ch18), `ch19-observability/app/`(1.2.0, ch19~ch21).

## 예시 서비스

| 이름 | 역할 | 기술 |
|---|---|---|
| `web` | 단축 링크 입력 화면, 정적 파일 | Nginx |
| `api` | 링크 생성·조회·Redirect, `/healthz`·`/readyz`·`/metrics` | Python 3.13 + FastAPI + uvicorn ([`app/`](app/)) |
| `db` | 링크 저장 | PostgreSQL |
| `cache` | 인기 링크 조회 Cache | Redis |
| `worker` | 클릭 수 집계 (Redis Queue에서 꺼내 PostgreSQL에 합산) | api와 같은 코드의 별도 진입점 (`app/short/worker.py`) |

예시 값: 단축 코드 `a1b2c3` → `https://www.example.com/docs/start`, Namespace `short`, Image `registry.example.com/short/api:1.0.0`. Domain과 주소는 모두 예시용입니다.

## 실습 환경

- 운영체제는 모든 서버가 Ubuntu 24.04 LTS입니다.
- 자기 컴퓨터의 Hypervisor(VirtualBox, VMware, UTM, Hyper-V 등)나 아무 Cloud의 VM으로 아래 서버를 만듭니다.
- Docker 실습(docker-1)은 VM 한 대, Kubernetes 실습은 kubeadm Cluster(Control Plane 1대, Worker 2대)를 씁니다.
- ch01의 기준 버전은 Ubuntu 24.04.3 LTS(Kernel 6.8.0-71-generic), Docker Engine 29.9.2, containerd 2.4.2, runc 1.5.2, docker-buildx-plugin 0.38.1, docker-compose-plugin 5.7.0입니다. ch02는 같은 버전에 Python 3.13.18, FastAPI 0.162.0, uvicorn 0.54.0, registry 3 Image를 씁니다. ch03은 Docker Engine 29.9.3, Docker Compose 5.7.0에서 postgres 18.6, redis 8.10.3, nginx 1.29.8 Image와 psycopg 3.3.7, redis-py 8.1.0을 씁니다. ch04부터의 Kubernetes Cluster는 Kubernetes 1.37.2(ch25는 1.36.6에서 시작해 1.37.2로 올린다, `pkgs.k8s.io` v1.37 저장소, Package 1.37.2-1.1), containerd 2.4.2, runc 1.5.2(Docker 공식 apt 저장소의 `containerd.io`, Docker Engine 없이), Calico 3.33.0, etcd 3.7.0입니다. 자세한 버전과 설치 순서는 [ch04-k8s-architecture](ch04-k8s-architecture/)에 있습니다. ch05부터는 docker-1(Docker Engine 29.9.3)의 `registry:3`(registry 3.1.2)이 Cluster Registry이며, Image 이름은 `10.0.1.10:5000/short/api:<버전>`입니다. 

| Host | 주소 | 역할 |
|---|---|---|
| docker-1 | 10.0.1.10 | Docker 실습 VM |
| cp-1 | 10.0.1.21 | Control Plane |
| worker-1 | 10.0.1.31 | Worker |
| worker-2 | 10.0.1.32 | Worker |

docker-1과 Kubernetes Node 세 대의 권장 사양은 각각 2 vCPU, 메모리 4GB, 디스크 20GB입니다. 주소는 사설 대역이며, 자기 환경에 맞게 바꿔도 됩니다.

## 주의

- **docker 그룹:** docker 그룹은 root와 같은 권한을 줍니다. 실습 VM이 아닌 서버에서는 구성원을 최소로 둡니다.
- **실습 Registry:** ch02의 `registry:3` Container는 TLS와 인증 없이 `localhost:5000`에서만 씁니다. ch05부터는 Cluster Node가 받을 수 있도록 docker-1의 `10.0.1.10:5000`에서 HTTP로 열고, Docker(`insecure-registries`)와 각 Node의 containerd(`hosts.toml`)에 그 주소 하나만 허용합니다. 이 Registry는 실습 네트워크 밖에 공개하지 않습니다. [ch17-workload-supply-chain](ch17-workload-supply-chain/)의 5단계부터는 자체 CA가 서명한 인증서로 TLS(HTTPS)를 켜고, `insecure-registries`를 지운 뒤 Docker의 `certs.d`와 Node의 hosts.toml(`https://`, `ca`)로 확인합니다.
- **비밀 값:** kubeconfig, Private Key, `.env` 파일은 저장소에 올리지 않습니다. `.gitignore`가 막아 두었고, 예시는 `*.example` 파일로만 둡니다.
- **포트 공개:** `docker run -p`로 공개한 포트는 ufw 규칙을 거치지 않습니다. 실습 VM은 외부에서 접속할 수 없는 네트워크에 둡니다.
- ID, PID, 시각, 디렉터리 번호는 실행할 때마다 다릅니다. Package 버전에 따라 출력 모양이 조금 다를 수 있습니다.

## License

[MIT License](LICENSE)
