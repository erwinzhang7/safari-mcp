#!/usr/bin/env python3
"""Auto mode against real Safari: the session's tab binding must survive a server restart and
a fallback to in-process, so a call without a tabId never lands on whatever tab is in front.
Needs Safari + the Automation grant + "Allow JavaScript from Apple Events"; not in `make test`.

Opens its own Safari window, addresses only that window, closes it at the end. The binding is
checked through safari_bridge_status (no Safari access) BEFORE any call that relies on it.

    python3 test/auto_integration.py [--bin PATH]
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(__file__))
from memory_soak import Driver, close_window, open_window  # noqa: E402

TITLE = "smcp-int"
PAGE = f"data:text/html,<title>{TITLE}</title><p>auto integration</p>"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=".build/debug/safari-mcp")
    a = ap.parse_args()

    tmp = tempfile.mkdtemp(prefix="smcp-int-")
    tok = os.path.join(tmp, "token")
    with open(tok, "w") as f:
        f.write("int-token\n")
    env = dict(os.environ, SAFARI_MCP_SERVER_PORT="8871", SAFARI_MCP_BRIDGE_PORT="8872",
               SAFARI_MCP_TOKEN_FILE=tok, SAFARI_MCP_LAUNCHD_LABEL="", SAFARI_MCP_IDLE_EXIT="0",
               SAFARI_MCP_SESSION="s-int")

    def server():
        p = subprocess.Popen([a.bin, "--server"], env=env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.5)
        return p

    checks = []

    def check(name, cond, detail=""):
        checks.append((name, bool(cond), detail))
        return bool(cond)

    def status(d):
        return json.loads(d.tool("safari_bridge_status")["content"][0]["text"])

    srv = server()
    wid = open_window()
    tab = wid * 1000 + 1
    d = Driver(a.bin, dict(env, _ARGS=["--auto"]))
    try:
        d.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
        d.tool("safari_navigate", url=PAGE, tabId=tab)
        s1 = status(d)
        check("served by the shared server, bound to our tab",
              s1["mode"] == "server" and s1.get("boundTabId") == tab, json.dumps(s1))
        t = d.tool("safari_run_js", code="return document.title", tabId=tab)["content"][0]["text"]
        check("run_js in our tab via the server", t == TITLE, t)

        # A second session in a second window, both hammering the server at once: every
        # answer must come from the caller's own tab.
        wid2 = open_window()
        tab2 = wid2 * 1000 + 1
        d2 = Driver(a.bin, dict(env, SAFARI_MCP_SESSION="s-int2", _ARGS=["--auto"]))
        try:
            d2.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
            d2.tool("safari_navigate", url=PAGE.replace(TITLE, TITLE + "-2"), tabId=tab2)
            results = {1: [], 2: []}

            def hammer(drv, tid, key):
                for _ in range(25):
                    results[key].append(drv.tool("safari_run_js", code="return document.title",
                                                 tabId=tid)["content"][0]["text"])
                    drv.tool("safari_get_page_text", tabId=tid)

            th = [threading.Thread(target=hammer, args=(d, tab, 1)),
                  threading.Thread(target=hammer, args=(d2, tab2, 2))]
            t0 = time.time()
            for x in th:
                x.start()
            for x in th:
                x.join()
            check("2 sessions x 50 concurrent calls, each answered from its own tab",
                  results[1] == [TITLE] * 25 and results[2] == [TITLE + "-2"] * 25,
                  json.dumps({k: sorted(set(v)) for k, v in results.items()}))
            print(f"    concurrent run: 100 calls in {time.time() - t0:.1f} s")
            s_b = status(d2)
            check("second session has its own binding on the same server",
                  s_b["pid"] == srv.pid and s_b.get("boundTabId") == tab2 and s_b["sessions"] == 2,
                  json.dumps(s_b))
        finally:
            try:
                d2.p.stdin.close(); d2.p.wait(timeout=10)
            except Exception:
                d2.p.kill()
            close_window(wid2)

        srv.terminate(); srv.wait(timeout=5)
        srv = server()
        s2 = status(d)
        check("after a server restart: new server, same binding",
              s2["mode"] == "server" and s2["pid"] == srv.pid and s2.get("boundTabId") == tab, json.dumps(s2))

        srv.terminate(); srv.wait(timeout=5)
        s3 = status(d)
        ok = check("server gone: falls back in-process with the same binding",
                   s3["mode"].startswith("auto (in-process") and s3.get("boundTabId") == tab, json.dumps(s3))
        if ok:  # only now is a no-tabId call known to target our own tab
            t = d.tool("safari_run_js", code="return document.title")["content"][0]["text"]
            check("no-tabId call after fallback still hits our tab", t == TITLE, t)
    finally:
        try:
            d.p.stdin.close(); d.p.wait(timeout=10)
        except Exception:
            d.p.kill()
        if srv.poll() is None:
            srv.terminate(); srv.wait(timeout=5)
        close_window(wid)

    passed = sum(1 for _, c, _ in checks if c)
    for name, cond, detail in checks:
        print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f"  -- {detail}" if not cond and detail else ""))
    print(f"\n{passed}/{len(checks)} checks passed")
    return 0 if passed == len(checks) else 1


if __name__ == "__main__":
    sys.exit(main())
