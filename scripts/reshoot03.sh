#!/bin/bash
set -u
bash ~/orch/shot.sh 01-line-boundary 'cd ~/go-course/au_guard && GOMAXPROCS=2 go test ./internal/cli -run LineBoundary -v; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 02-cli-tests 'cd ~/go-course/au_guard && GOMAXPROCS=2 go test ./internal/cli -v 2>&1 | tail -28; echo ${PIPESTATUS[0]} > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 03-bad-fixture 'cd ~/go-course/au_guard && ./bin/au-guard ingest --input testdata/bad.jsonl; echo "exit=$?"; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 120 || exit 1
bash ~/orch/shot.sh 04-max-events 'cd ~/go-course/au_guard && ./bin/au-guard ingest --input testdata/events.jsonl --max-events 1; echo "exit=$?"; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 120 || exit 1
echo RESHOOT_DONE
