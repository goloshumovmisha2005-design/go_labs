#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Снимки через tmux + scrot. Проверка по тексту, без картинок в чат."""
import argparse
import hashlib
import json
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

CFG = {
    "ssh": "user@10.0.0.2",
    "session": "lab",
    "display": ":1",
    "xauth": "/run/user/1000/gdm/Xauthority",
    "shots": "/home/user/orch/shots",
}
SENT = re.compile(r"__ORCH_DONE_(\d+)__")
LAST_SHA = None


def ssh(cmd, timeout=180):
    r = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", CFG["ssh"], cmd],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=timeout)
    return r.returncode, r.stdout, r.stderr


def pane():
    return ssh(f"tmux capture-pane -t {CFG['session']} -p -S -400")[1]


def send(text):
    ssh(f"tmux send-keys -t {CFG['session']} -l {shlex.quote(text)}")
    ssh(f"tmux send-keys -t {CFG['session']} Enter")


def preflight():
    rc, out, _ = ssh("hostname; systemd-detect-virt; command -v tmux scrot")
    if "vmware" not in out:
        raise SystemExit(f"НЕ ТА МАШИНА:\n{out}")
    if "tmux" not in out or "scrot" not in out:
        raise SystemExit(f"нет tmux/scrot:\n{out}")
    rc, out, err = ssh(f"tmux has-session -t {CFG['session']} 2>&1 && echo OK")
    if "OK" not in out:
        raise SystemExit("нет tmux-сессии 'lab'. Открой терминал окном и выполни: tmux new -s lab")
    print("среда OK:", out.strip().replace("\n", " / "))


def shot(name, want_rc, must, cmd, timeout):
    ssh(f"tmux send-keys -t {CFG['session']} -l 'clear'")
    ssh(f"tmux send-keys -t {CFG['session']} Enter")
    time.sleep(0.4)
    ssh(f"tmux clear-history -t {CFG['session']}")
    send(cmd + "; echo __ORCH_DONE_$?__")

    deadline = time.monotonic() + timeout
    got, text = None, ""
    while time.monotonic() < deadline:
        text = pane()
        m = SENT.search(text)
        if m:
            got = int(m.group(1))
            break
        time.sleep(0.5)
    if got is None:
        return {"name": name, "ok": False, "why": f"таймаут {timeout}с"}

    problems = []
    if want_rc != "any" and got != int(want_rc):
        problems.append(f"rc={got}, ожидался {want_rc}")
    if must != "-" and must not in text:
        problems.append(f"нет текста «{must}»")

    # дать композитору дорисовать вывод терминала до снимка (иначе дубли кадров)
    time.sleep(4)
    for _ in range(20):
        _, lo, _ = ssh("cut -d' ' -f1 /proc/loadavg")
        try:
            if float(lo.strip()) < 0.8:
                break
        except ValueError:
            pass
        time.sleep(1)
    time.sleep(2)
    ssh(f"tmux refresh-client -t {CFG['session']}")
    time.sleep(1)

    png = f"{CFG['shots']}/{name}.png"
    ssh(f"rm -f {png}; DISPLAY={CFG['display']} XAUTHORITY={CFG['xauth']} scrot {png}")
    rc, out, _ = ssh(f"stat -c %s {png}; sha256sum {png}")
    lines = out.split()
    size = int(lines[0]) if lines and lines[0].isdigit() else 0
    digest = lines[1] if len(lines) > 1 else ""

    global LAST_SHA
    tries = 0
    while digest and digest == LAST_SHA and tries < 3:
        time.sleep(6)
        ssh(f"rm -f {png}; DISPLAY={CFG['display']} XAUTHORITY={CFG['xauth']} scrot {png}")
        rc, out, _ = ssh(f"stat -c %s {png}; sha256sum {png}")
        lines = out.split()
        size = int(lines[0]) if lines and lines[0].isdigit() else 0
        digest = lines[1] if len(lines) > 1 else ""
        tries += 1
    LAST_SHA = digest

    if size < 60000:
        problems.append(f"малый файл {size}Б — вероятно пустой стол")

    return {"name": name, "ok": not problems, "rc": got, "size": size,
            "sha256": digest[:16], "why": "; ".join(problems) or "—",
            "remote": png}


def run_lab(lab, timeout, pull=True):
    n = f"{lab:02d}"
    man = Path(f"labs/lab{n}/shots.txt")
    if not man.exists():
        raise SystemExit(f"нет манифеста {man}")
    rows = [l for l in man.read_text(encoding="utf-8").splitlines()
            if l.strip() and not l.startswith("#")]
    dst = Path(f"labs/lab{n}/evidence")
    dst.mkdir(parents=True, exist_ok=True)

    results, seen = [], {}
    for line in rows:
        parts = line.split("|", 3)
        if len(parts) != 4:
            print("ПРОПУСК (формат):", line[:60])
            continue
        name, want, must, cmd = (p.strip() for p in parts)
        r = shot(name, want, must, cmd, timeout)
        if r.get("sha256"):
            if r["sha256"] in seen:
                r["ok"] = False
                r["why"] += f"; дубль кадра {seen[r['sha256']]}"
            seen[r["sha256"]] = name
        if r["ok"] and pull:
            subprocess.run(["scp", f"{CFG['ssh']}:{r['remote']}", str(dst / f"{name}.png")],
                           capture_output=True)
        results.append(r)
        flag = "OK  " if r["ok"] else "ПЛОХО"
        print(f"{flag} {name:22} rc={r.get('rc','?')} {r.get('size',0):>7}Б  {r['why']}")

    Path(f"labs/lab{n}/shots.json").write_text(
        json.dumps(results, ensure_ascii=False, indent=2), encoding="utf-8")
    bad = [r["name"] for r in results if not r["ok"]]
    print(f"\nитог: {len(results)-len(bad)}/{len(results)}годно")
    if bad:
        print("ПЕРЕДЕЛАТЬ:", ", ".join(bad))
    return bad


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--lab", type=int)
    ap.add_argument("--preflight", action="store_true")
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--no-pull", action="store_true")
    a = ap.parse_args()
    preflight()
    if a.preflight:
        sys.exit(0)
    if a.lab is None:
        ap.error("нужен --lab N")
    sys.exit(1 if run_lab(a.lab, a.timeout, not a.no_pull) else 0)
