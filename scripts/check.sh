#!/bin/bash
set -eu

cd "$(dirname "$0")/.."

export GOENV=off
export GOTOOLCHAIN=local
export GOWORK=off
export GOFLAGS=-mod=vendor
export GOOS=linux
export GOARCH=amd64
export GOAMD64=v1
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

lab_cache=$(mktemp -d)
trap 'rm -rf -- "$lab_cache"' 0
export GOCACHE="$lab_cache"

unformatted=$(gofmt -l cmd internal)
if [ -n "$unformatted" ]; then
  printf 'Run gofmt for:\n%s\n' "$unformatted" >&2
  exit 1
fi

go vet ./...
go test -count=1 ./...
go test -race -count=1 ./...

mkdir -p bin
go build -trimpath -buildvcs=false -o bin/au-guard ./cmd/au-guard
go build -trimpath -buildvcs=false -o bin/artifact-demo ./cmd/artifact-demo
go build -trimpath -buildvcs=false -o bin/au-guard-mcp ./cmd/au-guard-mcp
go build -trimpath -buildvcs=false -o bin/au-guard-mcp-client ./cmd/au-guard-mcp-client

expected_output=$(printf '%s\n%s' \
  '{"event_id":"demo_1","action":"observe","reason":"low_severity"}' \
  '{"event_id":"demo_2","action":"review","reason":"high_severity"}')
actual_output=$(./bin/au-guard ingest --input testdata/events.jsonl)
if [ "$actual_output" != "$expected_output" ]; then
  printf 'Unexpected program output:\n%s\n' "$actual_output" >&2
  exit 1
fi
printf '%s\n' "$actual_output"
printf 'CHECK OK\n'
