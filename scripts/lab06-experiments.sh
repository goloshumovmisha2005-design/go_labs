#!/bin/bash
# Негативный эксперимент ЛР6 выполняется только во временной копии.
set -eu
cd "$(dirname "$0")/.."
src="$PWD"
ev="$src/evidence/lab06"
mkdir -p "$ev"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

mkdir -p "$work/naive"
tar -cf - --exclude=./bin --exclude=./.git --exclude=./evidence . \
  | (cd "$work/naive" && tar -xf -)

python3 - "$work/naive/internal/tools/artifacts.go" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace('\t"os"\n', '\t"os"\n\t"path/filepath"\n', 1)
s = s.replace(
    'f, err := r.root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)',
    'f, err := os.Open(filepath.Join(r.root.Name(), name))', 1)
p.write_text(s)
PY

set +e
(cd "$work/naive" && GOFLAGS= go test ./internal/tools -run TestReadEscapeLinkRejected -count=1) \
  > "$ev/naive-join-escape.txt" 2>&1
echo "naive exit=$?" >> "$ev/naive-join-escape.txt"
set -e

GOFLAGS= go test ./internal/tools -run TestReadEscapeLinkRejected -count=1 \
  > "$ev/root-escape-blocked.txt" 2>&1
echo 'EXPERIMENT OK'
