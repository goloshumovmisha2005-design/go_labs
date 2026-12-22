#!/bin/bash
# Канал B: набор команд в графический терминал + scrot.
# Префикс "true; " обходит баг старого xdotool: первый "/" в строке портится в "|".
set -u
MAN=${1:?manifest}
export DISPLAY=:1
export XAUTHORITY=/run/user/1000/gdm/Xauthority
OUT=$HOME/orch/shots
mkdir -p "$OUT"
W=$(xdotool search --onlyvisible --name alt-workstation | head -1)
[ -n "$W" ] || { echo "WINDOW NOT FOUND"; exit 1; }
echo "window=$W"
SEEN=""
while IFS='|' read -r name want cmd; do
  case "$name" in ''|\#*) continue;; esac
  xdotool windowactivate --sync "$W"
  xdotool key ctrl+u
  sleep 0.3
  xdotool type --clearmodifiers --delay 20 -- 'clear'
  xdotool key Return
  sleep 0.6
  rm -f /tmp/orch_base.png
  scrot /tmp/orch_base.png 2>/dev/null
  BASE=$(sha256sum /tmp/orch_base.png 2>/dev/null | cut -c1-12)
  rm -f /tmp/orch_done /tmp/orch_rc
  xdotool windowactivate --sync "$W"
  xdotool type --clearmodifiers --delay 20 -- "true; $cmd"
  xdotool key Return
  END=$((SECONDS+900))
  while [ ! -f /tmp/orch_done ]; do
    [ "$SECONDS" -lt "$END" ] || break
    sleep 0.4
  done
  rc=$(cat /tmp/orch_rc 2>/dev/null || echo '?')
  # ожидание стабилизации рендера: два совпавших кадра, отличные от baseline
  prev=""
  h=""
  for i in $(seq 1 36); do
    rm -f "$OUT/$name.png"
    scrot "$OUT/$name.png" 2>/dev/null
    h=$(sha256sum "$OUT/$name.png" 2>/dev/null | cut -c1-12)
    if [ "$h" != "$BASE" ] && [ "$h" = "$prev" ]; then break; fi
    prev=$h
    sleep 5
  done
  sz=$(stat -c %s "$OUT/$name.png" 2>/dev/null || echo 0)
  ok=OK
  [ "$want" != any ] && [ "$rc" != "$want" ] && ok="RC($rc!=$want)"
  [ "$sz" -lt 60000 ] && ok="$ok SMALL"
  case "$SEEN" in *"|$h|"*) ok="$ok DUP";; esac
  SEEN="$SEEN|$h|"
  printf '%-14s %-24s rc=%-3s %8s B  %s\n' "$ok" "$name" "$rc" "$sz" "$h"
done < "$MAN"
