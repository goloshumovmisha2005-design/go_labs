#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p evidence/lab11
profile=$(mktemp -d)/cover.out

go test ./... > evidence/lab11/test.txt 2>&1
CGO_ENABLED=1 go test -race -count=1 ./... > evidence/lab11/race.txt 2>&1
go vet ./... > evidence/lab11/vet.txt 2>&1
go test -coverprofile="$profile" ./... > evidence/lab11/coverage-run.txt 2>&1
go tool cover -func="$profile" > evidence/lab11/coverage.txt 2>&1

{
  echo "== coverage by security package =="
  grep -E 'internal/(events|authn|policy|httpapi|store)/' evidence/lab11/coverage.txt || true
  echo
  echo "== total =="
  tail -n 1 evidence/lab11/coverage.txt
} > evidence/lab11/coverage-summary.txt

rm -rf "$(dirname "$profile")"
cat evidence/lab11/coverage-summary.txt
echo "COVERAGE OK"
