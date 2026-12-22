#!/bin/bash
# Gate не должен проходить при недоступной базе уязвимостей.
set -eu
cd "$(dirname "$0")/.."

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=-mod=vendor
export CGO_ENABLED=1
export GOPROXY=off
export GOTELEMETRY=off
unset GOROOT GOEXPERIMENT

expected=$(cat toolchain.txt)
actual=$(go version)
if [ "$actual" != "$expected" ]; then
  printf 'Toolchain mismatch: expected [%s], got [%s]\n' "$expected" "$actual" >&2
  exit 1
fi

[ -d vendor ] || { echo "vendor/ отсутствует: выполните go mod vendor" >&2; exit 1; }
[ -x tools/bin/golangci-lint ] || { echo "golangci-lint не установлен" >&2; exit 1; }
[ -x tools/bin/govulncheck ] || { echo "govulncheck не установлен" >&2; exit 1; }

cache=$(mktemp -d)
trap 'rm -rf -- "$cache"' EXIT
export GOCACHE="$cache"

unformatted=$(gofmt -l cmd internal)
if [ -n "$unformatted" ]; then
  printf 'Run gofmt for:\n%s\n' "$unformatted" >&2
  exit 1
fi

go vet ./...
go test -count=1 ./...
go test -race -count=1 ./...
tools/bin/golangci-lint run
tools/bin/govulncheck ./...
printf 'GATE OK\n'
