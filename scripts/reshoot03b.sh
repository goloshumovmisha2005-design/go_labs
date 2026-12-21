#!/bin/bash
set -u
for i in 1 2 3; do
  OUT=$(bash ~/orch/shot.sh 04-max-events 'cd /home/user/go-course/au_guard && ./bin/au-guard ingest --input testdata/events.jsonl --max-events 1; rc=$?; echo "exit=$rc"; echo $rc > /tmp/orch_rc; touch /tmp/orch_done' 120)
  echo "$OUT"
  case "$OUT" in *"rc=3"*) echo OK04; exit 0;; esac
  sleep 3
done
exit 1
