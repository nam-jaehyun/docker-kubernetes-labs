#!/bin/bash
# cp-1에 etcdctl과 etcdutl을 설치한다. Cluster의 etcd와 같은 판(kubeadm 1.37.2의 etcd 3.7.0)을 쓴다.
# 공식 Release tarball을 받아 SHA256SUMS로 확인한 뒤 /usr/local/bin에 둔다.
set -euo pipefail
V=${1:-v3.7.0}
U=https://github.com/etcd-io/etcd/releases/download/$V
T=etcd-$V-linux-amd64
[[ "$V" == v3.7.0 && "$(uname -sm)" == "Linux x86_64" ]] || exit 1
for tool in etcdctl etcdutl; do
  if command -v "$tool" >/dev/null || [[ -e /usr/local/bin/$tool || -L /usr/local/bin/$tool ]]; then
    echo "기존 도구 확인 필요: $tool" >&2
    exit 1
  fi
done
work=$(mktemp -d)
trap 'rm -f -- "$work/$T.tar.gz" "$work/$T/etcdctl" "$work/$T/etcdutl"; rmdir -- "$work/$T" "$work" 2>/dev/null || true' EXIT
cd "$work"
curl -fsSLO $U/$T.tar.gz
curl -fsSL $U/SHA256SUMS | grep " $T.tar.gz\$" | sha256sum -c -
tar xzf "$T.tar.gz" "$T/etcdctl" "$T/etcdutl"
sudo install -m 0755 $T/etcdctl $T/etcdutl /usr/local/bin/
cd - > /dev/null
etcdctl version | sed -n 1p; etcdutl version | sed -n 1p
