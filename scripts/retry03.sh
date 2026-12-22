#!/bin/bash
set -u
for i in 1 2 3 4; do
  OUT=$(bash ~/orch/shot.sh 03-cancel-sink 'bash .lr03.sh' 300)
  echo "$OUT"
  if [ -f /tmp/lr03.out ] && grep -q -- '--- PASS' /tmp/lr03.out; then
    case "$OUT" in *"rc=0"*) echo OK03; exit 0;; esac
  fi
  sleep 3
done
exit 1
