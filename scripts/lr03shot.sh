#!/bin/bash
cd /home/user/go-course/au_guard || exit 1
GOMAXPROCS=2 go test ./internal/pipeline -run "TestPoolCancelled|TestPoolHandlerCancels|TestPoolSinkError" -v > /tmp/lr03.out 2>&1
rc=$?
tail -28 /tmp/lr03.out
echo $rc > /tmp/orch_rc
touch /tmp/orch_done
