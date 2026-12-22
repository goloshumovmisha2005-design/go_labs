#!/bin/bash
set -u
export DISPLAY=:1 XAUTHORITY=/run/user/1000/gdm/Xauthority
ORCH_W=$(xdotool search --onlyvisible --name LRSHOT | head -1)
export ORCH_W
[ -n "$ORCH_W" ] || { echo NO_GNOME_TERMINAL; exit 1; }
bash ~/orch/shot.sh 01-race-before 'cd /home/user/go-course/au_guard && head -30 evidence/lab05/race-before.txt; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 120 || exit 1
bash ~/orch/shot.sh 02-race-after 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 CGO_ENABLED=1 go test -race ./internal/pipeline -run TestPoolStats -count=20; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 03-deadline 'cd /home/user/go-course/au_guard && head -6 evidence/lab05/deadlock-before.txt && GOMAXPROCS=2 go test ./internal/pipeline -run TestPoolTenFast -v; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
bash ~/orch/shot.sh 04-child-tests 'cd /home/user/go-course/au_guard && GOMAXPROCS=2 go test ./cmd/au-guard -run "TestShutdownBlockedStdin|TestShutdownBlockedStdout" -v; echo $? > /tmp/orch_rc; touch /tmp/orch_done' 300 || exit 1
echo RESHOOT_DONE
