#!/bin/bash
# Негативные эксперименты выполняются без изменения исправленного варианта.
set -eu
cd "$(dirname "$0")/.."
ev="evidence/lab13"
mkdir -p "$ev"

# 1. Грязное дерево блокирует выпуск.
touch .release-dirty-marker
set +e
bash scripts/release.sh 0.13.0 > "$ev/dirty-tree.txt" 2>&1
echo "dirty exit=$?" >> "$ev/dirty-tree.txt"
set -e
rm -f .release-dirty-marker

# 2. Сборка без -trimpath даёт другой бинарник.
cache=$(mktemp -d)
trap 'rm -rf -- "$cache"' EXIT
REV=$(git rev-parse HEAD)
LDFLAGS="-X example.org/auguard/internal/buildinfo.Version=0.13.0 -X example.org/auguard/internal/buildinfo.Revision=$REV"
GOFLAGS=-mod=vendor CGO_ENABLED=1 GOPROXY=off GOCACHE="$cache/a" \
  go build -trimpath -buildvcs=false -ldflags "$LDFLAGS" -o "$cache/trim" ./cmd/au-guard
GOFLAGS=-mod=vendor CGO_ENABLED=1 GOPROXY=off GOCACHE="$cache/b" \
  go build -buildvcs=false -ldflags "$LDFLAGS" -o "$cache/notrim" ./cmd/au-guard
set +e
cmp "$cache/trim" "$cache/notrim" > "$ev/trimpath-diff.txt" 2>&1
echo "cmp exit=$?" >> "$ev/trimpath-diff.txt"
set -e

# 3. Недоступная база уязвимостей валит gate, а не даёт «чисто».
set +e
HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 \
  tools/bin/govulncheck ./... > "$ev/vuln-db-unavailable.txt" 2>&1
echo "govulncheck exit=$?" >> "$ev/vuln-db-unavailable.txt"
set -e
echo "EXPERIMENTS OK"
