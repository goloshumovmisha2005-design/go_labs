#!/usr/bin/env python3
import shlex, subprocess, sys
from pathlib import Path
SSH = "user@10.0.0.2"
labs = sys.argv[1:] or [f"{n:02d}" for n in range(2, 18)]
for lab in labs:
    man = Path(f"labs/lab{lab}/shots.txt")
    if not man.exists(): print(f"lab{lab}: НЕТ МАНИФЕСТА"); continue
    dst = Path(f"labs/lab{lab}/evidence"); dst.mkdir(parents=True, exist_ok=True)
    print(f"=== lab{lab} ===")
    for line in man.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"): continue
        p = line.split("|", 3)
        if len(p) != 4: print("ПРОПУСК:", line[:50]); continue
        name, want, must, cmd = (x.strip() for x in p)
        r = subprocess.run(["ssh", SSH, f"bash ~/orch/tshot.sh {name} {want} {shlex.quote(cmd)}"],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        head = r.stdout.strip().splitlines()[-1] if r.stdout.strip() else "NO OUTPUT"
        extra = ""
        if must != "-":
            t = subprocess.run(["ssh", SSH, f"cat ~/orch/shots/{name}.txt"],
                               capture_output=True, text=True, encoding="utf-8", errors="replace").stdout
            if must not in t: extra = " NO-TEXT"
        print(head + extra)
        subprocess.run(["scp", f"{SSH}:~/orch/shots/{name}.png", str(dst / f"{name}.png")], capture_output=True)
