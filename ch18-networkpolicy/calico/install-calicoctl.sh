#!/bin/bash
# calicoctl v3.33.0(Cluster의 Calico와 같은 판)을 GitHub Release에서 받아 sha256을 확인한 뒤 설치한다
set -e
V=v3.33.0; U=https://github.com/projectcalico/calico/releases/download/$V
cd "$(mktemp -d)"
curl -fsSLO $U/calicoctl-linux-amd64
curl -fsSL $U/SHA256SUMS | grep ' calicoctl-linux-amd64$' | sha256sum -c --quiet
sudo install -m 755 calicoctl-linux-amd64 /usr/local/bin/calicoctl
calicoctl version --client 2>/dev/null | head -1 || calicoctl version | head -1
