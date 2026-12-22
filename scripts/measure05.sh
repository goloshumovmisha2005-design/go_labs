#!/bin/bash
cd /home/user/go-course/au_guard || exit 1
B=./bin/au-guard
s=$(date +%s%3N); $B ingest --input - --timeout 100ms < <(sleep 3) >/dev/null 2>&1; rc=$?; e=$(date +%s%3N); echo "deadline_ms=$((e-s)) deadline_code=$rc"
$B ingest --input - --workers 1 --queue 1 < <(sleep 5) >/dev/null 2>&1 & p=$!; sleep 0.4; s=$(date +%s%3N); kill -INT $p; wait $p; rc=$?; e=$(date +%s%3N); echo "stdin_exit=$rc stdin_ms=$((e-s))"
{ for i in $(seq 1 2000); do printf '{"id":"e%04d","kind":"auth","severity":1,"message":"x"}\n' "$i"; done; } | $B ingest --input - --workers 1 --queue 1 > >(sleep 6) 2>/dev/null & p=$!; sleep 1.5; s=$(date +%s%3N); kill -INT $p; wait $p; rc=$?; e=$(date +%s%3N); echo "stdout_exit=$rc stdout_ms=$((e-s))"
echo MEASURE_DONE
