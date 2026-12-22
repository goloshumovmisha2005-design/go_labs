#!/bin/bash
set -u
export ORCH_W=41943051
for i in 1 2 3 4; do
  OUT=$(bash ~/orch/shot.sh 03-cancel-sink 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -run "TestPoolCancelled|TestPoolHandlerCancels|TestPoolSinkError" -v; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300)
  echo "$OUT"
  case "$OUT" in *"rc=0"*) echo OK03; exit 0;; esac
  sleep 3
done
exit 1
