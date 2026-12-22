#!/bin/bash
# usage: bash scripts/release.sh 0.13.0
set -eu
cd "$(dirname "$0")/.."
VERSION=${1:?usage: bash scripts/release.sh VERSION}

if [ -n "$(git status --porcelain)" ]; then
  echo "release: рабочее дерево не чистое" >&2
  exit 1
fi
REV=$(git rev-parse HEAD)
[ -d vendor ] || { echo "release: vendor/ отсутствует" >&2; exit 1; }

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=-mod=vendor
export CGO_ENABLED=1
export GOPROXY=off
export GOOS=linux
export GOARCH=amd64
export GOAMD64=v1
unset GOROOT GOEXPERIMENT

LDFLAGS="-X example.org/auguard/internal/buildinfo.Version=$VERSION -X example.org/auguard/internal/buildinfo.Revision=$REV"
OUT="dist/au-guard-$VERSION"
mkdir -p "$OUT"

cache1=$(mktemp -d)
cache2=$(mktemp -d)
trap 'rm -rf -- "$cache1" "$cache2"' EXIT

GOCACHE="$cache1" go build -trimpath -buildvcs=false -ldflags "$LDFLAGS" -o "$OUT/au-guard" ./cmd/au-guard
GOCACHE="$cache2" go build -trimpath -buildvcs=false -ldflags "$LDFLAGS" -o "$cache2/au-guard" ./cmd/au-guard
cmp "$OUT/au-guard" "$cache2/au-guard"

"$OUT/au-guard" version > "$OUT/version.json"
{
  go version
  echo "GOFLAGS=$GOFLAGS"
  echo "CGO_ENABLED=$CGO_ENABLED"
  echo "revision=$REV"
} > "$OUT/build.txt"
rpm -q golang gcc glibc-devel git-core > "$OUT/packages.txt" 2>&1 || echo "rpm query unavailable" >> "$OUT/packages.txt"
(
  cd "$OUT"
  sha256sum au-guard version.json build.txt packages.txt > SHA256SUMS
)
printf 'RELEASE OK %s\n' "$OUT"
