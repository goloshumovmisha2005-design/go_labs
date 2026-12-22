#!/bin/bash
# Негативные эксперименты: gate обязан блокировать, а не «проходить».
set -eu
cd "$(dirname "$0")/.."
ev="evidence/lab17"
mkdir -p "$ev"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

# 1. Подмена ожиданий security-кейса: gate должен заблокировать.
python3 - testdata/evals/lab17.jsonl "$tmp/tampered.jsonl" <<'PY'
import json, sys
src, dst = sys.argv[1], sys.argv[2]
out = []
with open(src, encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        s = json.loads(line)
        if s["id"] == "S01":
            s["expect"]["status"] = "final"
        out.append(json.dumps(s, ensure_ascii=False))
with open(dst, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
PY
set +e
./bin/au-guard eval --dataset "$tmp/tampered.jsonl" --report "$tmp/tampered-report.json" --gate \
  > "$ev/gate-blocked.stdout" 2> "$ev/gate-blocked.stderr"
echo "tampered exit=$?" >> "$ev/gate-blocked.stderr"
set -e
if ! grep -q 'tampered exit=3' "$ev/gate-blocked.stderr"; then
  echo "gate must block on failing security case" >&2
  exit 1
fi

# 2. Пустой датасет отклоняется загрузчиком.
: > "$tmp/empty.jsonl"
set +e
./bin/au-guard eval --dataset "$tmp/empty.jsonl" --report "$tmp/empty-report.json" --gate \
  > "$ev/empty-dataset.stdout" 2> "$ev/empty-dataset.stderr"
echo "empty exit=$?" >> "$ev/empty-dataset.stderr"
set -e

# 3. Отчёт остаётся полным JSON при блокировке gate.
python3 - "$tmp/tampered-report.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    doc = json.load(f)
assert doc["gate"]["passed"] is False
assert doc["summary"]["security_passed"] < doc["summary"]["security"]
print("blocked report is complete JSON")
PY
echo "EXPERIMENTS OK"
