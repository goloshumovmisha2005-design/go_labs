#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p evidence/lab08

CGO_ENABLED=0 go test ./internal/httpapi -run TestServerLiveCodes -v \
  > evidence/lab08/http-live.txt 2>&1

if command -v curl >/dev/null 2>&1; then
  PORT=18080
  ./bin/au-guard serve --addr "127.0.0.1:$PORT" \
    >/dev/null 2>evidence/lab08/serve.stderr &
  pid=$!
  trap 'kill $pid 2>/dev/null || true' EXIT

  for _ in $(seq 1 50); do
    if curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done

  code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
  {
    echo "healthz=$(code "http://127.0.0.1:$PORT/healthz")"
    echo "readyz=$(code "http://127.0.0.1:$PORT/readyz")"
    echo "post_valid=$(code -X POST --data-binary @testdata/events-single.json -H 'Content-Type: application/json' "http://127.0.0.1:$PORT/v1/events")"
    echo "post_unknown_field=$(code -X POST --data-binary '{"id":"a","kind":"auth","severity":1,"message":"m","role":"x"}' "http://127.0.0.1:$PORT/v1/events")"
    echo "post_broken_json=$(code -X POST --data-binary '{bad' "http://127.0.0.1:$PORT/v1/events")"
    echo "post_validation=$(code -X POST --data-binary '{"id":"a","kind":"auth","severity":11,"message":"m"}' "http://127.0.0.1:$PORT/v1/events")"
    echo "method_not_allowed=$(code -X PUT --data-binary '{}' "http://127.0.0.1:$PORT/v1/events")"
    echo "not_found=$(code "http://127.0.0.1:$PORT/nope")"
  } > evidence/lab08/http-curl.txt

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
else
  echo "curl unavailable; live-server codes recorded in http-live.txt" \
    > evidence/lab08/http-curl.txt
fi
echo "EVIDENCE OK"
