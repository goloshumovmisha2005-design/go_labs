#!/bin/bash
# Установка анализаторов с закреплёнными версиями.
# Отклонение фиксируется явно, а не подменяется молча.
set -eu
cd "$(dirname "$0")/.."
mkdir -p tools/bin tools/downloads evidence/lab13
export GOBIN="$PWD/tools/bin"
export GOFLAGS=
export GOPROXY=https://proxy.golang.org,direct

{
  echo "== pinned targets =="
  echo "govulncheck v1.8.0"
  echo "golangci-lint v2.14.0"
} > evidence/lab13/tools-target.txt

if go install golang.org/x/vuln/cmd/govulncheck@v1.8.0 2>>evidence/lab13/tools-install.txt; then
  echo "govulncheck=v1.8.0" >> evidence/lab13/tools-target.txt
else
  echo "govulncheck v1.8.0 unavailable; falling back to latest" >> evidence/lab13/tools-install.txt
  go install golang.org/x/vuln/cmd/govulncheck@latest 2>>evidence/lab13/tools-install.txt
  echo "govulncheck=latest (deviation)" >> evidence/lab13/tools-target.txt
fi

ver=2.14.0
tarball="golangci-lint-${ver}-linux-amd64.tar.gz"
base="https://github.com/golangci/golangci-lint/releases/download/v${ver}"
if curl -fsSL "$base/$tarball" -o "tools/downloads/$tarball" \
  && curl -fsSL "$base/golangci-lint-${ver}-checksums.txt" -o "tools/downloads/checksums.txt"; then
  (
    cd tools/downloads
    grep " $tarball\$" checksums.txt > expected.txt
    sha256sum -c expected.txt
    tar -xzf "$tarball"
    find . -name golangci-lint -type f -exec cp {} ../bin/golangci-lint \;
  ) >> evidence/lab13/tools-install.txt 2>&1
  echo "golangci-lint=v${ver} (checksum verified)" >> evidence/lab13/tools-target.txt
else
  echo "golangci-lint v${ver} tarball unavailable; falling back to go install" >> evidence/lab13/tools-install.txt
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest 2>>evidence/lab13/tools-install.txt
  echo "golangci-lint=latest (deviation)" >> evidence/lab13/tools-target.txt
fi

tools/bin/govulncheck -version >> evidence/lab13/tools-target.txt 2>&1 || true
tools/bin/golangci-lint version >> evidence/lab13/tools-target.txt 2>&1 || true
cat evidence/lab13/tools-target.txt
