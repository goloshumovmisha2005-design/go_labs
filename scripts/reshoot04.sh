#!/bin/bash
set -u
bash ~/orch/shot.sh 01-backpressure 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -run TestPoolBackpressurePermits -v; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 02-order 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -run TestPoolReverseCompletionKeepsOrder -v; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 03-cancel-sink 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -run "TestPoolCancelled|TestPoolHandlerCancels|TestPoolSinkError" -v 2>&1 | tail -28; echo ${PIPESTATUS[0]} > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 04-check 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 bash scripts/check.sh; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 600 || exit 1
echo RESHOOT_DONE
