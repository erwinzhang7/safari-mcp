#!/usr/bin/env python3
"""A driver must not outlive the client that spawned it. No Safari needed.

1. stdin EOF -> the process exits (after answering what it already read).
2. Parent death with stdin still open -> the process exits within a few seconds. This is the
   case that left instances running for days: the pipe's write end survives in another
   process, so EOF never arrives, and only watching the parent catches it.

Runs both the default stdio mode and --auto (the shim, with no server to talk to).

    python3 test/lifetime_selftest.py [BIN]
"""
import json
import os
import signal
import subprocess
import sys
import time

BIN = sys.argv[1] if len(sys.argv) > 1 else ".build/debug/safari-mcp"
ENV = dict(os.environ, SAFARI_MCP_BRIDGE_PORT="8831", SAFARI_MCP_SERVER_PORT="8832",
           SAFARI_MCP_LAUNCHD_LABEL="", SAFARI_MCP_TOKEN_FILE="/nonexistent/smcp-token")
INIT = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                   "params": {"protocolVersion": "2025-06-18", "capabilities": {}}}) + "\n"

checks = []


def check(name, cond, detail=""):
    checks.append((name, cond, detail))


def alive(pid):
    try:
        os.kill(pid, 0)  # signal 0: existence probe only, delivers nothing
        return True
    except ProcessLookupError:
        return False


def wait_gone(pid, seconds):
    t = time.time()
    while time.time() - t < seconds:
        if not alive(pid):
            return time.time() - t
        time.sleep(0.05)
    return None


def stdin_eof(args, label):
    p = subprocess.Popen([BIN] + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, env=ENV)
    p.stdin.write(INIT.encode())
    p.stdin.flush()
    got = p.stdout.readline()
    p.stdin.close()
    try:
        p.wait(timeout=5)
        t_ok = True
    except subprocess.TimeoutExpired:
        p.kill()
        t_ok = False
    check(f"{label}: answers, then exits on stdin EOF", bool(got) and t_ok and p.returncode == 0,
          f"rc={p.returncode} got={got[:60]!r}")


def parent_death(args, label):
    # The test keeps the write end of the driver's stdin, so EOF never comes. An intermediate
    # parent spawns the driver and is then SIGKILLed: only the parent watch can notice.
    r, w = os.pipe()
    out_r, out_w = os.pipe()
    code = (
        "import os,subprocess,sys,time\n"
        f"p=subprocess.Popen({[BIN] + args!r},stdin={r},stdout={out_w},stderr=subprocess.DEVNULL,"
        f"pass_fds=({r},{out_w}))\n"
        "print(p.pid,flush=True)\n"
        "time.sleep(600)\n"
    )
    parent = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, env=ENV,
                              pass_fds=(r, out_w))
    os.close(r)
    os.close(out_w)
    child = int(parent.stdout.readline())
    os.write(w, INIT.encode())
    reply = os.read(out_r, 65536)
    parent.kill()  # SIGKILL: no chance to clean up
    parent.wait()
    took = wait_gone(child, 8)
    if took is None:
        os.kill(child, signal.SIGKILL)  # our own test instance
    os.close(w)
    os.close(out_r)
    check(f"{label}: exits within 8 s of its parent dying (stdin still open)",
          bool(reply) and took is not None,
          "still running after 8 s" if took is None else f"took {took:.1f}s")
    if took is not None:
        print(f"    {label}: gone {took:.2f} s after the parent was killed")


for args, label in (([], "stdio"), (["--auto"], "auto shim")):
    stdin_eof(args, label)
    parent_death(args, label)

passed = sum(1 for _, c, _ in checks if c)
for name, cond, detail in checks:
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f"  -- {detail}" if not cond and detail else ""))
print(f"\n{passed}/{len(checks)} checks passed")
sys.exit(0 if passed == len(checks) else 1)
