#!/bin/bash
set -u
bash ~/orch/shot.sh 01-module 'cd ~/go-course/au_guard && cat go.mod && cat toolchain.txt; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 120 || exit 1
bash ~/orch/shot.sh 02-events-tests 'cd ~/go-course/au_guard && GOMAXPROCS=2 go test ./internal/events -v 2>&1 | tail -28; echo ${PIPESTATUS[0]} > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 03-pipeline-tests 'cd ~/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -v 2>&1 | tail -28; echo ${PIPESTATUS[0]} > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 04-check-run 'cd ~/go-course/au_guard && GOMAXPROCS=2 bash scripts/check.sh && ./bin/au-guard; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 600 || exit 1
echo RESHOOT_DONE
