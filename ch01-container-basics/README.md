# 1강 Container 기초: Docker Engine 설치와 격리 관찰

1강 "따라 해 보기"의 실행 순서다. Ubuntu 24.04 VM 한 대(docker-1)에 Docker 공식 apt 저장소로 Docker Engine을 설치하고, Container를 만드는 세 가지 Kernel 기능(Namespace, cgroup, OverlayFS)과 Runtime(containerd, runc)을 직접 확인한다.

## 필요한 서버

| Host | 주소 | 사양 |
|---|---|---|
| docker-1 | 10.0.1.10 | Ubuntu 24.04 LTS, 2 vCPU, 메모리 4GB, 디스크 20GB, 인터넷 연결 |

기준 버전: Docker Engine 29.9.2, containerd 2.4.2, runc 1.5.2, docker-buildx-plugin 0.38.1, docker-compose-plugin 5.7.0, Kernel 6.8.0-71-generic. Image는 `nginx:1.29`(1.29.8), `alpine:3.22`, `hello-world`를 쓴다.

## 실행 순서

명령은 모두 docker-1에서 실행한다. `$PID`, `$ID`, `$S`, `$B`는 앞 단계에서 정한 Shell 변수이므로 같은 Terminal에서 이어서 실행한다.

### 1단계 (1/3): 충돌 Package 확인과 GPG Key 등록

```bash
sudo apt remove $(dpkg --get-selections docker.io docker-compose \
    docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc | cut -f1)
sudo apt update && sudo apt install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
ls -l /etc/apt/keyrings/docker.asc
```

새 VM에서는 `dpkg: no packages found matching ...`과 `0 to remove`가 나오는 것이 정상이다.

### 1단계 (2/3): Docker apt 저장소 등록

```bash
sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
sudo apt update 2>/dev/null | grep docker
apt-cache policy docker-ce | head -5
```

확인: 출력에 `Suites: noble`, `Architectures: amd64`가 있고, `Candidate:`가 `5:29.x...~ubuntu.24.04~noble` 형식이다.

### 1단계 (3/3): Docker Engine 설치와 확인

```bash
sudo apt install -y docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin
systemctl is-active docker containerd
sudo docker version
```

확인: `active`가 두 줄 나오고, `Server` 부분에 Engine, containerd, runc 버전이 나온다.

### 1단계 문제 해결: hello-world와 docker 그룹

```bash
sudo docker run hello-world
docker ps                          # permission denied
ls -l /var/run/docker.sock
sudo usermod -aG docker $USER
id -nG                             # 같은 Shell에서는 아직 docker가 없다
```

로그아웃했다가 다시 접속한 뒤 `id -nG`에 `docker`가 보이면 sudo 없이 docker 명령을 쓸 수 있다. docker 그룹은 root와 같은 권한을 준다.

### 2단계: web Container 실행 (Image와 Container)

```bash
docker run -d --name web -p 8080:80 nginx:1.29
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
curl -s localhost:8080 | grep title
docker logs web 2>&1 | tail -1
```

확인: `<title>Welcome to nginx!</title>`, Log의 출발지는 `172.17.0.1`(docker0 브리지)이다.

### 3단계: Namespace 관찰

```bash
docker run -d --name box alpine:3.22 sleep 3600
docker exec box ps
PID=$(docker inspect -f '{{.State.Pid}}' box); echo $PID
ps -o pid,ppid,cmd -p $PID
ps -e --no-headers | wc -l
sudo lsns -p $PID
sudo readlink /proc/1/ns/pid /proc/$PID/ns/pid
docker exec box hostname; hostname
docker exec box ip -4 addr show eth0
docker exec box head -1 /etc/os-release
docker exec box uname -r; uname -r
docker top web -o user,pid,cmd
docker exec web id nginx
id -u messagebus
```

확인할 것:
- box 안에서는 `sleep 3600`이 PID 1이고, Host에서는 다른 번호다. 부모는 `containerd-shim-runc-v2`다.
- `lsns`에서 mnt, uts, ipc, pid, cgroup, net, time은 Container만의 번호이고, user는 `/sbin/init`과 같은 번호다.
- Kernel 버전(`uname -r`)은 Container와 Host가 같다.
- `docker top`에서 Nginx worker가 `message+`로 보인다. Container의 nginx(UID 101)와 Host의 messagebus(UID 101)가 같은 UID이기 때문이다.

### 4단계: cgroup 한도

```bash
docker run -d --name mem --memory 64m --cpus 0.5 alpine:3.22 sleep 3600
docker exec mem cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/cpu.max
ID=$(docker inspect -f '{{.Id}}' mem)
cat /sys/fs/cgroup/system.slice/docker-$ID.scope/memory.max
docker exec box cat /sys/fs/cgroup/memory.max
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}'

# 메모리 한도 초과
docker run --name oom --memory 64m alpine:3.22 tail /dev/zero
echo $?
docker inspect \
    -f '{{.State.Status}} {{.State.OOMKilled}} {{.State.ExitCode}}' oom
sudo journalctl -k -o cat \
    | grep -o "Killed process [0-9]* ([a-z]*)" | tail -1
docker ps --format '{{.Names}}'

# CPU 한도
docker exec -d mem sh -c "while :; do :; done"
docker run -d --name hog alpine:3.22 sh -c "while :; do :; done"
sleep 5; docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}'
grep throttled /sys/fs/cgroup/system.slice/docker-$ID.scope/cpu.stat
docker rm -f hog
```

확인할 것:
- `memory.max`는 `67108864`, `cpu.max`는 `50000 100000`, 한도가 없는 box는 `max`다.
- oom Container는 종료 코드 `137`, `OOMKilled`는 `true`다. 다른 Container는 계속 실행 중이다.
- hog는 CPU 약 100%, mem은 약 50%이고 `nr_throttled`가 0보다 크다.
- `--memory`의 최솟값은 6MB다(`--memory 4m`은 `Minimum memory limit allowed is 6MB` 오류).

### 5단계: Layer와 OverlayFS

```bash
docker image inspect nginx:1.29 --format '{{len .RootFS.Layers}}'
docker history nginx:1.29 --format '{{.Size}}\t{{.CreatedBy}}' \
    | grep -v "^0B"
docker info | grep -A1 "Storage Driver"
ID=$(docker inspect -f '{{.Id}}' web)
mount -t overlay | grep $ID | tr ',:' '\n\n' | grep -E 'dir=|snapshots'

docker exec web \
    sh -c "echo short.example.com > /usr/share/nginx/html/index.html"
curl -s localhost:8080
docker diff web | grep html
S=/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots
sudo find $S -path "*nginx/html/index.html" \
    -exec grep -H -o -m1 "short.example.com\|Welcome to nginx" {} \; | sed "s|$S/||"

docker stop web && docker start web && curl -s localhost:8080
docker rm -f web && docker run -d --name web -p 8080:80 nginx:1.29
sleep 1; curl -s localhost:8080 | grep title
docker run -d --name web2 -p 8081:80 nginx:1.29
docker ps -s --filter name=web --format 'table {{.Names}}\t{{.Size}}'
```

확인할 것:
- Layer는 7개, 저장소는 `overlayfs`와 `driver-type: io.containerd.snapshotter.v1`이다(Docker Engine 29 이후 새로 설치한 경우).
- `lowerdir`에 디렉터리 8개(Image Layer 7개와 초기화 Layer 1개), `upperdir`에 1개가 있다.
- 수정한 index.html은 upperdir의 Snapshot에만 있고, Nginx 설치 Layer의 원본은 그대로다.
- Container를 지우고 새로 만들면 원래 Page로 돌아온다. web과 web2의 SIZE는 수십 kB이고 virtual은 같은 174MB다.

### 6단계: Runtime 확인 (Runtime과 OCI)

```bash
ps -eo pid,ppid,cmd --forest | grep -E "containerd|nginx" \
    | grep -v grep | cut -c1-74
sudo runc --root /run/docker/runtime-runc/moby list \
    | awk '{print substr($1,1,12), $2, $3}'
B=/run/containerd/io.containerd.runtime.v2.task/moby/\
$(docker inspect -f '{{.Id}}' mem)
sudo jq -r '.ociVersion, .process.args[]' $B/config.json
sudo jq -c '.linux.resources.memory' $B/config.json
sudo jq -r '.linux.namespaces | map(.type) | join(" ")' $B/config.json
```

`jq`가 없으면 `sudo apt install -y jq`로 설치한다.

확인: Container마다 `containerd-shim-runc-v2`가 있고 그 아래에 nginx가 있다. runc Process는 없다. `config.json`의 `ociVersion`은 `1.3.0`, 메모리는 `{"limit":67108864,"swap":134217728}`이다.

### 7단계: 정리

```bash
docker rm -f $(docker ps -aq)
docker image prune -a -f
docker system df
```

Docker Engine은 지우지 않는다. 다음 실습에서 같은 VM을 쓴다.

## 실습 중 만날 수 있는 오류

| 메시지 (일부) | 원인 | 해결 |
|---|---|---|
| `permission denied while trying to connect to the docker API` | docker 그룹에 속하지 않음 | `usermod -aG docker $USER` 후 다시 접속 |
| `Bind for 0.0.0.0:8080 failed: port is already allocated` | 같은 포트를 다른 Container가 씀 | 다른 Host 포트 사용. 실패한 Container는 Created로 남으므로 `docker rm` |
| `The container name "/web" is already in use` | 같은 이름의 Container가 있음 | `docker rm`으로 지우거나 다른 이름 사용 |
| `cannot remove container "web": container is running` | 실행 중인 Container 삭제 | `docker rm -f` |
| `cd: .../snapshots: Permission denied` | Snapshot 디렉터리는 root 소유 | `cd` 대신 `sudo find`처럼 경로를 sudo 명령에 넘긴다 |
| `map has no entry for key "GraphDriver"` | containerd Image 저장소에는 GraphDriver 정보가 없음 | `mount -t overlay` 출력으로 확인 |
