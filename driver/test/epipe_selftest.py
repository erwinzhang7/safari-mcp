#!/usr/bin/env python3
"""Regression test for the broken-pipe crash.

The driver used to abort (SIGABRT) when its stdio pipe broke, because FileHandle.write
raises an uncatchable Objective-C exception on EPIPE. After the fix (POSIX write(2) +
SIGPIPE ignored + clean exit), breaking the pipe must make the driver exit cleanly.

This reproduces the exact crash condition: close the driver's stdout read end, then make
it try to write a response. Pass = exits without SIGABRT.
"""
import json
import subprocess
import sys

BIN = ".build/debug/safari-mcp"


def send(p, obj):
    p.stdin.write((json.dumps(obj) + "\n").encode())
    p.stdin.flush()


def main():
    p = subprocess.Popen(
        [BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    )
    # Confirm it's alive and responding.
    send(p, {"jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": {"protocolVersion": "2025-06-18", "capabilities": {}}})
    if not p.stdout.readline():
        print("[FAIL] no initialize response"); p.kill(); return 1

    # Break the pipe: close the read end so the driver's next stdout write hits EPIPE.
    p.stdout.close()
    try:
        send(p, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})  # forces a write
        p.stdin.close()
    except BrokenPipeError:
        pass

    try:
        rc = p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        p.kill()
        print("[FAIL] driver hung after the pipe broke"); return 1

    # In Python, a process killed by signal N reports returncode -N. SIGABRT == 6.
    if rc == -6:
        print("[FAIL] driver SIGABRT'd on broken pipe — the original bug"); return 1
    if rc < 0:
        print(f"[FAIL] driver killed by signal {-rc} on broken pipe"); return 1
    print(f"[PASS] driver exited cleanly (rc={rc}) when the stdio pipe broke")
    return 0


if __name__ == "__main__":
    sys.exit(main())
