#!/bin/bash
# usage: bash scripts/lab12-bench.sh before|after
set -eu
cd "$(dirname "$0")/.."
label=${1:?usage: bash scripts/lab12-bench.sh before|after}
ev="evidence/lab12"
mkdir -p "$ev"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

go test ./internal/httpapi -run '^$' -bench BenchmarkDecodeEvent -benchmem -count=5 \
  > "$ev/bench-$label.txt" 2>&1
go test ./internal/httpapi -run '^$' -bench BenchmarkDecodeEvent \
  -memprofile "$tmp/heap.out" > "$ev/bench-memprofile-$label.txt" 2>&1
go tool pprof -top -nodecount=15 "$tmp/heap.out" > "$ev/heap-top-$label.txt" 2>&1
go test ./internal/httpapi -run '^$' -bench BenchmarkDecodeEvent \
  -cpuprofile "$tmp/cpu.out" > "$ev/bench-cpuprofile-$label.txt" 2>&1
go tool pprof -top -nodecount=15 "$tmp/cpu.out" > "$ev/cpu-top-$label.txt" 2>&1

{
  echo "== $label: go version =="
  go version
  echo "== $label: median of 5 (ns/op, B/op, allocs/op) =="
  grep '^BenchmarkDecodeEvent' "$ev/bench-$label.txt"
} > "$ev/bench-summary-$label.txt"
cat "$ev/bench-summary-$label.txt"
