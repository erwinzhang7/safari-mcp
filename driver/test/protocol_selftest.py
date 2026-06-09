#!/usr/bin/env python3
"""Self-test the MCP protocol layer of the safari-mcp driver.

Pipes JSON-RPC messages at the built binary and checks the responses. Deliberately avoids
Safari-touching tools (those need TCC/Automation grants) — it exercises initialize,
tools/list, tools/call dispatch, arg validation, unknown-tool errors, and ping.
"""
import json
import subprocess
import sys

BIN = ".build/debug/safari-mcp"

REQUESTS = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize",
     "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                "clientInfo": {"name": "selftest", "version": "0"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},  # notification: no reply
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
     "params": {"name": "safari_navigate", "arguments": {}}},      # missing url -> isError
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
     "params": {"name": "does_not_exist", "arguments": {}}},       # unknown -> JSON-RPC error
    {"jsonrpc": "2.0", "id": 5, "method": "ping"},
]

stdin = "".join(json.dumps(r) + "\n" for r in REQUESTS)
proc = subprocess.run([BIN], input=stdin, capture_output=True, text=True, timeout=15)

responses = {}
for line in proc.stdout.splitlines():
    line = line.strip()
    if not line:
        continue
    o = json.loads(line)
    responses[o.get("id")] = o

checks = []

def check(name, cond, detail=""):
    checks.append((name, cond, detail))

# 1) initialize
r1 = responses.get(1, {}).get("result", {})
check("initialize serverInfo.name == safari-mcp",
      r1.get("serverInfo", {}).get("name") == "safari-mcp", str(r1.get("serverInfo")))
check("initialize echoes protocolVersion",
      r1.get("protocolVersion") == "2025-06-18", str(r1.get("protocolVersion")))
check("initialize advertises tools capability",
      "tools" in r1.get("capabilities", {}), str(r1.get("capabilities")))

# notification must NOT get a response (no id, and we never assigned one)
check("notification produced no spurious response",
      None not in responses or "method" not in responses.get(None, {}), "")

# 2) tools/list
tools = responses.get(2, {}).get("result", {}).get("tools", [])
names = [t["name"] for t in tools]
expected = {"safari_list_tabs", "safari_navigate", "safari_get_page_text", "safari_read_page",
            "safari_find", "safari_click", "safari_type", "safari_run_js", "safari_screenshot",
            "safari_new_tab", "safari_close_tab", "safari_activate_tab", "safari_reload",
            "safari_back", "safari_forward", "safari_resize_window", "safari_scroll",
            "safari_set_value", "safari_inspect", "safari_storage", "safari_wait_for",
            "safari_computer", "safari_read_console", "safari_read_network", "safari_bridge_status",
            "safari_permissions", "safari_upload", "safari_clipboard"}
check(f"tools/list returns all {len(expected)} tools", set(names) == expected, str(names))
check("every tool has an object inputSchema",
      all(t.get("inputSchema", {}).get("type") == "object" for t in tools), "")
check("every tool has a non-empty description",
      all(t.get("description") for t in tools), "")

# 3) tools/call with missing required arg -> isError result (not a protocol error)
r3 = responses.get(3, {}).get("result", {})
check("missing-arg tool call -> isError result",
      r3.get("isError") is True and "url" in r3.get("content", [{}])[0].get("text", ""),
      str(r3))

# 4) unknown tool -> JSON-RPC error
e4 = responses.get(4, {}).get("error", {})
check("unknown tool -> JSON-RPC error -32602",
      e4.get("code") == -32602 and "Unknown tool" in e4.get("message", ""), str(e4))

# 5) ping
check("ping -> empty result object", responses.get(5, {}).get("result") == {}, str(responses.get(5)))

passed = sum(1 for _, c, _ in checks if c)
for name, cond, detail in checks:
    mark = "PASS" if cond else "FAIL"
    line = f"[{mark}] {name}"
    if not cond and detail:
        line += f"  -- got: {detail}"
    print(line)

print(f"\n{passed}/{len(checks)} checks passed")
sys.exit(0 if passed == len(checks) else 1)
