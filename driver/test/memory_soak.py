#!/usr/bin/env python3
"""Memory soak: drive a real Safari window through a loop of tool calls and sample the
driver's physical footprint as it goes. Needs Safari, the Automation grant, Develop ▸
"Allow JavaScript from Apple Events" and (for screenshots) Screen Recording, so it is not
part of `make test`.

It opens its OWN Safari window, works only in that window, and closes it at the end; other
windows and tabs are never addressed. The driver gets a private bridge port so it can't join
a live session's broker.

    python3 test/memory_soak.py [--bin PATH] [--iters 300] [--every 25] [--shot-every 5]
    python3 test/memory_soak.py --bin ... --auto   # through the shim + a private server

Exit status is 0 when the footprint growth over the second half of the run is under
--max-growth-mb (default 8), so the same script doubles as a leak regression test.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time

PAGE = "data:text/html," + (
    "<title>smcp soak</title><h1>soak</h1>"
    + "".join(f"<p>para {i} <a href='#a{i}'>link {i}</a> <button>b{i}</button></p>" for i in range(150))
)


def osa(src):
    return subprocess.run(["osascript", "-e", src], capture_output=True, text=True, check=True).stdout.strip()


def window_ids():
    out = osa('tell application "Safari" to get id of every window')
    return {int(x) for x in out.replace(" ", "").split(",") if x.strip().lstrip("-").isdigit()}


def open_window():
    before = window_ids()
    osa('tell application "Safari" to make new document with properties {URL:"about:blank"}')
    for _ in range(50):
        new = window_ids() - before
        if new:
            return new.pop()
        time.sleep(0.1)
    raise RuntimeError("could not find the new Safari window")


def close_window(wid):
    subprocess.run(["osascript", "-e", f'tell application "Safari" to close window id {wid}'],
                   capture_output=True)


def footprint_mb(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    m = re.search(r"Footprint:\s*([\d.]+)\s*([KMG]B)", out)
    if not m:
        return None
    v = float(m.group(1))
    return v / 1024 if m.group(2) == "KB" else v * 1024 if m.group(2) == "GB" else v


def rss_mb(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout
    return int(out.strip() or 0) / 1024


def nfds(pid):
    out = subprocess.run(["lsof", "-p", str(pid)], capture_output=True, text=True).stdout
    return max(0, len(out.splitlines()) - 1)


class Driver:
    def __init__(self, bin_path, env):
        self.p = subprocess.Popen([bin_path] + env.pop("_ARGS", []), stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
        self.next_id = 1

    def call(self, method, params=None):
        i = self.next_id
        self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": i, "method": method}
        if params is not None:
            msg["params"] = params
        self.p.stdin.write((json.dumps(msg) + "\n").encode())
        self.p.stdin.flush()
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError("driver closed stdout")
            o = json.loads(line)
            if o.get("id") == i:
                return o

    def tool(self, name, **args):
        r = self.call("tools/call", {"name": name, "arguments": args})
        res = r.get("result", {})
        if res.get("isError"):
            raise RuntimeError(f"{name}: {res['content'][0].get('text')}")
        return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=".build/debug/safari-mcp")
    ap.add_argument("--iters", type=int, default=300)
    ap.add_argument("--every", type=int, default=25)
    ap.add_argument("--shot-every", type=int, default=5)
    ap.add_argument("--max-growth-mb", type=float, default=8.0)
    ap.add_argument("--auto", action="store_true", help="run through --auto against a private server")
    ap.add_argument("--json", help="write the samples here")
    a = ap.parse_args()

    env = dict(os.environ, SAFARI_MCP_BRIDGE_PORT="8811", SAFARI_MCP_SESSION="s-soak")
    server = None
    target_pid = None
    if a.auto:
        tmp = tempfile.mkdtemp(prefix="smcp-soak-")
        tok = os.path.join(tmp, "token")
        with open(tok, "w") as f:
            f.write("soak-token\n")
        env.update(SAFARI_MCP_SERVER_PORT="8812", SAFARI_MCP_TOKEN_FILE=tok,
                   SAFARI_MCP_LAUNCHD_LABEL="", SAFARI_MCP_NO_FALLBACK="1")
        server = subprocess.Popen([a.bin, "--server"], env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.5)
        target_pid = server.pid
        env["_ARGS"] = ["--auto"]

    wid = open_window()
    tab = wid * 1000 + 1
    d = Driver(a.bin, env)
    target_pid = target_pid or d.p.pid
    samples = []
    try:
        d.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}})
        d.tool("safari_navigate", url=PAGE, tabId=tab)
        t0 = time.time()
        for it in range(1, a.iters + 1):
            d.tool("safari_run_js", code="return document.title + ':' + 'x'.repeat(20000).length", tabId=tab)
            d.tool("safari_get_page_text", tabId=tab)
            d.tool("safari_read_page", tabId=tab)
            if a.shot_every and it % a.shot_every == 0:
                d.tool("safari_screenshot", tabId=tab)
            if it == 1 or it % a.every == 0:
                s = {"iter": it, "t": round(time.time() - t0, 1), "footprint_mb": footprint_mb(target_pid),
                     "rss_mb": round(rss_mb(target_pid), 1), "fds": nfds(target_pid)}
                if server:
                    s["shim_footprint_mb"] = footprint_mb(d.p.pid)
                samples.append(s)
                print(json.dumps(s), flush=True)
    finally:
        try:
            d.p.stdin.close()
            d.p.wait(timeout=10)
        except Exception:
            d.p.kill()
        if server:
            server.terminate()
            server.wait(timeout=5)
        close_window(wid)

    if a.json:
        with open(a.json, "w") as f:
            json.dump(samples, f, indent=1)
    half = [s for s in samples if s["iter"] >= a.iters // 2 and s["footprint_mb"] is not None]
    growth = (half[-1]["footprint_mb"] - half[0]["footprint_mb"]) if len(half) >= 2 else 0.0
    ok = growth < a.max_growth_mb
    print(f"[{'PASS' if ok else 'FAIL'}] footprint growth over 2nd half: {growth:.1f} MB "
          f"(limit {a.max_growth_mb} MB); fds {samples[0]['fds']} -> {samples[-1]['fds']}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
