#!/usr/bin/env python3
"""Restore unknown-field classification (LR3 requirement) in lab heredocs and live tree."""
import argparse
import re
import subprocess
import sys
from pathlib import Path

MARK = "json: unknown field"
ANCHOR = re.compile(r"errors\.As\(err,\s*&typeErr\)")
HEREDOC = re.compile(r"(cat > internal/cli/run\.go <<'EOF'\n)(.*?)(\nEOF\n)", re.S)
INJECT = ' ||\n\t\tstrings.Contains(err.Error(), "json: unknown field")'


def patch_text(text):
    if MARK in text:
        return text, "already"
    m = ANCHOR.search(text)
    if not m:
        return text, "NO-ANCHOR"
    b = text.find("{", m.end())
    if b < 0:
        return text, "NO-BRACE"
    out = text[:b] + INJECT + text[b:]
    if '"strings"' not in out:
        out = re.sub(r"(import \(\n)", r'\1\t"strings"\n', out, count=1)
    return out, "patched"


def fix_heredocs():
    files = sorted(Path("scripts").glob("lab*.sh"))
    if not files:
        sys.exit("нет scripts/lab*.sh")
    bad = []
    for f in files:
        raw = f.read_text(encoding="utf-8")
        states = []

        def repl(m):
            new, st = patch_text(m.group(2))
            states.append(st)
            return m.group(1) + new + m.group(3)

        out = HEREDOC.sub(repl, raw)
        if not states:
            print(f"{f.name:<14} нет heredoc run.go")
            continue
        changed = out != raw
        if changed:
            f.write_text(out, encoding="utf-8", newline="\n")
        tag = ",".join(states)
        print(f"{f.name:<14} {tag}{'  -> записан' if changed else ''}")
        if any(s.startswith("NO-") for s in states):
            bad.append(f.name)
    return bad


def fix_live(root):
    target = Path(root) / "internal" / "cli" / "run.go"
    if not target.exists():
        print("SKIP: нет internal/cli/run.go")
        return []
    raw = target.read_text(encoding="utf-8")
    out, st = patch_text(raw)
    print(f"run.go: {st}")
    if out != raw:
        target.write_text(out, encoding="utf-8", newline="\n")
        subprocess.run(["gofmt", "-w", str(target)], check=False)
    r = subprocess.run(["go", "test", "./internal/cli", "-run", "TestUnknownField",
                        "-count=1"], cwd=root)
    return [] if r.returncode == 0 else ["test-failed"]


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--live", metavar="ROOT",
                    help="patch actual run.go in ROOT and run TestUnknownField")
    a = ap.parse_args()
    problems = fix_live(a.live) if a.live else fix_heredocs()
    sys.exit(1 if problems else 0)
