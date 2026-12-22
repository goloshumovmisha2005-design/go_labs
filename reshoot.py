#!/usr/bin/env python3
"""Пересъёмка кадров по манифестам с перезаписью evidence."""
import subprocess
import sys
from pathlib import Path

SSH = "user@10.0.0.2"
labs = sys.argv[1:] or [f"{n:02d}" for n in range(2, 18)]

for lab in labs:
    man = Path(f"labs/lab{lab}/shots.txt")
    if not man.exists():
        print(f"lab{lab}: НЕТ МАНИФЕСТА")
        continue
    dst = Path(f"labs/lab{lab}/evidence")
    dst.mkdir(parents=True, exist_ok=True)
    subprocess.run(["scp", str(man), f"{SSH}:/tmp/shots.txt"],
                   capture_output=True, check=True)
    r = subprocess.run(["ssh", SSH, f"bash ~/orch/reshoot.sh /tmp/shots.txt {lab}"],
                       capture_output=True, text=True, encoding="utf-8",
                       errors="replace")
    print(f"=== lab{lab} ===")
    print(r.stdout.strip())
    if r.stderr.strip():
        print("stderr:", r.stderr.strip()[:200])
    subprocess.run(["scp", f"{SSH}:~/orch/shots/lab{lab}/*.png", str(dst) + "/"],
                   capture_output=True)
    rows = sum(1 for ln in r.stdout.splitlines() if ln.split()[:1] == ["OK"])
    print(f"lab{lab}: rows={rows}")
