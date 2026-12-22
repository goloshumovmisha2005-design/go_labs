#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
ev="evidence/lab12"
mkdir -p "$ev"
go test ./internal/httpapi -run '^$' -fuzz FuzzEventDecode -fuzztime=15s \
  > "$ev/fuzz-event-decode.txt" 2>&1
go test ./internal/tools -run '^$' -fuzz FuzzMarkReviewedArgs -fuzztime=15s \
  > "$ev/fuzz-mark-reviewed.txt" 2>&1
go test ./internal/tools -run '^$' -fuzz FuzzReadArtifactPath -fuzztime=15s \
  > "$ev/fuzz-artifact-path.txt" 2>&1
grep -h -E 'elapsed|execs|new interesting' "$ev"/fuzz-*.txt | tail -n 20 || true
echo "FUZZ OK"
