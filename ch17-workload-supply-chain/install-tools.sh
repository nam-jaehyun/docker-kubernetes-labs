#!/bin/bash
# docker-1에 trivy, syft, cosign을 공식 Release에서 받아 sha256으로 확인한 뒤 /usr/local/bin에 설치한다
set -e
T=0.76.1; S=1.56.0; C=3.1.4
cd $(mktemp -d)
U=https://github.com/aquasecurity/trivy/releases/download/v$T; F=trivy_${T}_Linux-64bit.tar.gz
curl -sLO $U/$F && curl -sL $U/trivy_${T}_checksums.txt | grep " $F$" | sha256sum -c --quiet
tar xzf $F trivy && sudo install trivy /usr/local/bin/
U=https://github.com/anchore/syft/releases/download/v$S; F=syft_${S}_linux_amd64.tar.gz
curl -sLO $U/$F && curl -sL $U/syft_${S}_checksums.txt | grep " $F$" | sha256sum -c --quiet
tar xzf $F syft && sudo install syft /usr/local/bin/
U=https://github.com/sigstore/cosign/releases/download/v$C; F=cosign-linux-amd64
curl -sLO $U/$F && curl -sL $U/cosign_checksums.txt | grep " $F$" | sha256sum -c --quiet
sudo install $F /usr/local/bin/cosign
cd - > /dev/null
echo "trivy $(trivy --version | awk '/^Version/ {print $2}')," \
     "syft $(syft version | awk '/^Version/ {print $2}')," \
     "cosign $(cosign version 2>&1 | awk '/^GitVersion/ {print $2}')"
