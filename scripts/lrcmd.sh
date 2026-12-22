#!/bin/bash
case "$1" in
01)
  cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -run TestPoolBackpressurePermits -v
  ;;
03)
  cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./internal/pipeline -run "TestPoolCancelled|TestPoolHandlerCancels|TestPoolSinkError" -v 2>&1 | tail -28
  ;;
esac
rc=$?
echo $rc > /tmp/orch_rc
touch /tmp/orch_done
