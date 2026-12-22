#!/bin/bash
export DISPLAY=:1 XAUTHORITY=/run/user/1000/gdm/Xauthority
xset dpms force on; xset s off; xset dpms 0 0 0
tmux send-keys -t lab -l 'clear'; tmux send-keys -t lab Enter; sleep 0.5
tmux clear-history -t lab
tmux send-keys -t lab -l 'cd /home/user/go-course/au_guard && go test ./internal/cli -run TestServe -v; echo __ORCH_DONE_$?__'
tmux send-keys -t lab Enter
for i in $(seq 1 60); do tmux capture-pane -t lab -p | grep -q __ORCH_DONE_ && break; sleep 0.5; done
sleep 8
tmux refresh-client -t lab 2>/dev/null; sleep 2
rm -f /home/user/orch/shots/04-mandatory.png
scrot /home/user/orch/shots/04-mandatory.png
stat -c %s /home/user/orch/shots/04-mandatory.png
