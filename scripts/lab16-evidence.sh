#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
ev="evidence/lab16"
mkdir -p "$ev"

./bin/au-guard-mcp-client --server bin/au-guard-mcp --artifact-root var/artifacts \
  > "$ev/client.jsonl" 2> "$ev/client.stderr"
echo "client exit=$?" >> "$ev/client.stderr"

# stdout сервера должен содержать только JSON-RPC: проверяем на пустом вводе.
set +e
printf '' | ./bin/au-guard-mcp --artifact-root var/artifacts \
  > "$ev/server-stdout-empty.txt" 2> "$ev/server-stderr-empty.txt"
echo "server exit=$?" >> "$ev/server-stderr-empty.txt"
set -e
if [ -s "$ev/server-stdout-empty.txt" ]; then
  echo "server wrote to stdout without a request" >> "$ev/server-stderr-empty.txt"
  exit 1
fi

cat "$ev/client.jsonl"
echo "EVIDENCE OK"
