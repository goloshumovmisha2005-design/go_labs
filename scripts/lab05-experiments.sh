#!/bin/bash
# Негативные эксперименты ЛР5 выполняются ТОЛЬКО во временных копиях.
# Исправленный рабочий вариант не изменяется и не коммитится сломанным.
set -eu
cd "$(dirname "$0")/.."
src="$PWD"
ev="$src/evidence/lab05"
mkdir -p "$ev"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

copy_tree() {
  dst=$1
  mkdir -p "$dst"
  tar -cf - --exclude=./bin --exclude=./.git --exclude=./evidence . | (cd "$dst" && tar -xf -)
}

# 1. Гонка данных: общий счётчик без синхронизации.
copy_tree "$work/race"
python3 - "$work/race/internal/pipeline/pool.go" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace("var ErrInvalidPoolConfig", "var raceProbe int\n\nvar ErrInvalidPoolConfig", 1)
s = s.replace("cur := atomic.AddInt64(&active, 1)",
              "raceProbe++\n\t\t\t\t\tcur := atomic.AddInt64(&active, 1)", 1)
p.write_text(s)
PY
set +e
(cd "$work/race" && CGO_ENABLED=1 GOFLAGS= go test -race ./internal/pipeline \
   -run TestPoolStats -count=20) > "$ev/race-before.txt" 2>&1
echo "race exit=$?" >> "$ev/race-before.txt"
set -e
grep -c 'WARNING: DATA RACE' "$ev/race-before.txt" || true

# 2. Взаимная блокировка: results не закрывается после WaitGroup.
copy_tree "$work/deadlock"
python3 - "$work/deadlock/internal/pipeline/pool.go" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace("\t\twg.Wait()\n\t\tclose(results)", "\t\twg.Wait()", 1)
p.write_text(s)
PY
set +e
(cd "$work/deadlock" && GOFLAGS= go test ./internal/pipeline \
   -run TestPoolTenFast -timeout 2s) > "$ev/deadlock-before.txt" 2>&1
echo "deadlock exit=$?" >> "$ev/deadlock-before.txt"
set -e

# 3. Исправленный вариант: 20 повторов стабильности.
CGO_ENABLED=1 go test -race ./internal/pipeline -run TestPoolStats -count=20 \
  > "$ev/race-after.txt" 2>&1
echo 'EXPERIMENTS OK'
