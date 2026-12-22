#!/usr/bin/env python3
"""Заполняет repo.url / lrNN.commit / lrNN.tag в labs/labNN/facts.json из тегов GitHub."""
import argparse
import json
import pathlib
import subprocess

REPO = "https://github.com/goloshumovmisha2005-design/go_labs"

ap = argparse.ArgumentParser()
ap.add_argument("--lab", type=int, required=True)
a = ap.parse_args()
n = f"{a.lab:02d}"
cmd = ["git", "ls-remote", "--tags", REPO, f"refs/tags/lab{n}"]
out = subprocess.run(cmd, capture_output=True, text=True, check=True)
line = out.stdout.strip()
if not line:
    raise SystemExit(f"тег lab{n} не найден на GitHub")
sha = line.split()[0]
p = pathlib.Path(f"labs/lab{n}/facts.json")
d = json.loads(p.read_text(encoding="utf-8")) if p.exists() else {"facts": {}}
f = d.setdefault("facts", {})
src = "git ls-remote --tags " + REPO + f" refs/tags/lab{n}"
f["repo.url"] = {"value": REPO, "status": "measured", "cmd": "git ls-remote --tags " + REPO}
f[f"lr{n}.commit"] = {"value": sha, "status": "measured", "cmd": src}
f[f"lr{n}.tag"] = {"value": f"lab{n}", "status": "measured", "cmd": src}
p.write_text(json.dumps(d, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"lab{n}: commit={sha[:12]} tag=lab{n} repo.url записан")
