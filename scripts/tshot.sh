#!/bin/bash
NAME=${1:?}; WANT=${2:?}; CMD=${3:?}
export DISPLAY=:1
export XAUTHORITY=/run/user/1000/gdm/Xauthority
S=lab; OUT=$HOME/orch/shots
mkdir -p "$OUT"
tmux has-session -t $S 2>/dev/null || { echo "FAIL $NAME NO_TMUX_SESSION"; exit 1; }
SENT="__RC_${NAME}_$$_"
tmux send-keys -t $S C-c 2>/dev/null
tmux send-keys -t $S clear Enter
sleep 0.3
tmux clear-history -t $S 2>/dev/null
tmux send-keys -t $S "$CMD; echo ${SENT}\$?" Enter
RC=""; P=""
for i in $(seq 1 240); do
  sleep 0.5
  P=$(tmux capture-pane -t $S -p -S -300)
  if printf '%s' "$P" | grep -qE "${SENT}[0-9]"; then
    RC=$(printf '%s' "$P" | grep -E "${SENT}[0-9]" | head -1 | sed -E "s/.*${SENT}([0-9]+).*/\1/")
    break
  fi
done
[ -z "$RC" ] && { echo "FAIL $NAME TIMEOUT"; exit 1; }
rm -f "$OUT/$NAME.png" "$OUT/$NAME.txt"
scrot "$OUT/$NAME.png"
printf '%s' "$P" > "$OUT/$NAME.txt"
SZ=$(stat -c %s "$OUT/$NAME.png")
H=$(sha256sum "$OUT/$NAME.png" | cut -c1-12)
OK=OK
[ "$WANT" != any ] && [ "$RC" != "$WANT" ] && OK="RC($RC!=$WANT)"
[ "$SZ" -lt 60000 ] && OK="$OK SMALL"
echo "$OK $NAME rc=$RC size=$SZ sha=$H"
