#!/bin/bash
set -u
NAME=${1:?name}
CMD=${2:?cmd}
TIMEOUT=${3:-900}
export DISPLAY=:1
export XAUTHORITY=/run/user/1000/gdm/Xauthority

W=${ORCH_W:-$(xdotool search --onlyvisible --name alt-workstation | head -1)}
[ -n "$W" ] || { echo "WINDOW NOT FOUND"; exit 1; }

focus() {
  xdotool windowactivate --sync "$W" 2>/dev/null
  A=$(xdotool getactivewindow 2>/dev/null)
  if [ "$A" != "$W" ]; then
    xdotool windowfocus --sync "$W" 2>/dev/null
    xdotool windowraise "$W"
  fi
}

focus
xdotool key ctrl+u
xdotool type --clearmodifiers --delay 25 -- 'clear'
xdotool key Return
sleep 0.5

rm -f /tmp/orch_done /tmp/orch_rc /tmp/orch_base.png /tmp/orch_cur.png
scrot /tmp/orch_base.png
focus
xdotool type --clearmodifiers --delay 25 -- "$CMD"
xdotool key Return

END=$((SECONDS + TIMEOUT))
while [ ! -f /tmp/orch_done ]; do
  [ "$SECONDS" -lt "$END" ] || { echo "TIMEOUT ${TIMEOUT}s"; exit 1; }
  sleep 0.4
done
RC=$(cat /tmp/orch_rc 2>/dev/null || echo '?')

BASE=$(md5sum /tmp/orch_base.png | cut -d' ' -f1)
LAST=""
OK=""
for i in $(seq 1 36); do
  sleep 5
  rm -f /tmp/orch_cur.png
  scrot /tmp/orch_cur.png
  CUR=$(md5sum /tmp/orch_cur.png | cut -d' ' -f1)
  if [ "$CUR" != "$BASE" ] && [ "$CUR" = "$LAST" ]; then OK=1; break; fi
  LAST=$CUR
done
[ -n "$OK" ] || { echo "STALE $NAME"; exit 1; }
rm -f ~/orch/shots/"$NAME".png
cp /tmp/orch_cur.png ~/orch/shots/"$NAME".png
echo "SHOT $NAME rc=$RC"
