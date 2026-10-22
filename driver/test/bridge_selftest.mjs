// End-to-end self-test of the multi-session broker bridge — no Safari required.
//
// Spawns TWO real driver processes sharing one bridge port (so one elects broker, the other
// client), connects a fake "extension" WebSocket to the broker, streams console/network events
// tagged with each session's token, and asserts each session's MCP tools return ONLY its own
// telemetry. Sessions are pinned via SAFARI_MCP_SESSION so the fake extension can tag correctly.
import { spawn } from "node:child_process";
import net from "node:net";

const BIN = ".build/debug/safari-mcp";
const PORT = 8799;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function startDriver(session) {
  const p = spawn(BIN, [], {
    env: { ...process.env, SAFARI_MCP_BRIDGE_PORT: String(PORT), SAFARI_MCP_SESSION: session },
    stdio: ["pipe", "pipe", "pipe"],
  });
  p._session = session;
  p._buf = "";
  p._resp = new Map();
  p.stdout.on("data", (d) => {
    p._buf += d.toString();
    let i;
    while ((i = p._buf.indexOf("\n")) >= 0) {
      const line = p._buf.slice(0, i).trim();
      p._buf = p._buf.slice(i + 1);
      if (line) {
        const o = JSON.parse(line);
        if (o.id != null) p._resp.set(o.id, o);
      }
    }
  });
  return p;
}

const send = (p, o) => p.stdin.write(JSON.stringify(o) + "\n");
async function waitFor(p, id, ms = 4000) {
  const t = Date.now();
  while (Date.now() - t < ms) {
    if (p._resp.has(id)) return p._resp.get(id);
    await sleep(20);
  }
  throw new Error(`timeout waiting id=${id} on ${p._session}`);
}
async function init(p) {
  send(p, { jsonrpc: "2.0", id: 1, method: "initialize",
    params: { protocolVersion: "2025-06-18", capabilities: {} } });
  send(p, { jsonrpc: "2.0", method: "notifications/initialized" });
  await waitFor(p, 1);
}
const callText = async (p, id, name, args = {}) => {
  send(p, { jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args } });
  return (await waitFor(p, id)).result.content[0].text;
};

// True if something accepts TCP connections on 127.0.0.1:port.
const listening = (port) => new Promise((res) => {
  const s = net.connect({ host: "127.0.0.1", port }, () => { s.destroy(); res(true); });
  s.on("error", () => res(false));
});

const checks = [];
const check = (n, c, d = "") => checks.push([n, !!c, d]);

let A, B, ws;
try {
  A = startDriver("sessA");
  await init(A);
  await sleep(300);
  // Lazy start: initialize alone must not bind the bridge port.
  const A2 = startDriver("sessIdle");
  await init(A2);
  send(A2, { jsonrpc: "2.0", id: 91, method: "tools/list" });
  await waitFor(A2, 91);
  await sleep(300);
  check("no bridge before the first tool call (port still free)", !(await listening(PORT)));
  A2.stdin.end();

  await callText(A, 10, "safari_bridge_status"); // first tool call: A binds the port → broker
  await sleep(300);

  B = startDriver("sessB");
  await init(B);
  await callText(B, 10, "safari_bridge_status"); // B fails to bind → client, sends driver-hello
  await sleep(600);

  ws = new WebSocket(`ws://127.0.0.1:${PORT}`);
  await new Promise((res, rej) => {
    ws.addEventListener("open", res, { once: true });
    ws.addEventListener("error", () => rej(new Error("fake-extension WS failed")), { once: true });
    setTimeout(() => rej(new Error("WS open timeout")), 3000);
  });

  // Telemetry tagged per session, plus one orphan with no session (must reach nobody).
  ws.send(JSON.stringify({ type: "console", level: "error", text: "A error", url: "https://a.com", ts: 1, session: "sessA" }));
  ws.send(JSON.stringify({ type: "console", level: "log", text: "B log", url: "https://b.com", ts: 2, session: "sessB" }));
  ws.send(JSON.stringify({ type: "network", method: "GET", url: "https://a.com/x", status: 200, ts: 3, session: "sessA" }));
  ws.send(JSON.stringify({ type: "network", method: "POST", url: "https://b.com/y", status: 500, ts: 4, session: "sessB" }));
  ws.send(JSON.stringify({ type: "console", level: "warn", text: "ORPHAN", url: "https://c.com", ts: 5 }));
  await sleep(600); // let the broker forward + each driver filter/ingest

  const aStatus = JSON.parse(await callText(A, 2, "safari_bridge_status"));
  const bStatus = JSON.parse(await callText(B, 2, "safari_bridge_status"));
  check("A elected broker", aStatus.role === "broker", JSON.stringify(aStatus));
  check("B elected client", bStatus.role === "client", JSON.stringify(bStatus));
  check("A sees the extension connected", aStatus.extensionConnected === true, JSON.stringify(aStatus));
  check("B connected to the broker", bStatus.extensionConnected === true, JSON.stringify(bStatus));

  const aCon = JSON.parse(await callText(A, 3, "safari_read_console"));
  const bCon = JSON.parse(await callText(B, 3, "safari_read_console"));
  const aNet = JSON.parse(await callText(A, 4, "safari_read_network"));
  const bNet = JSON.parse(await callText(B, 4, "safari_read_network"));

  check("A console = only its own (1, 'A error')",
    aCon.count === 1 && aCon.entries[0].text === "A error", JSON.stringify(aCon));
  check("B console = only its own (1, 'B log')",
    bCon.count === 1 && bCon.entries[0].text === "B log", JSON.stringify(bCon));
  check("A network = only its own (1, status 200)",
    aNet.count === 1 && aNet.entries[0].status === 200, JSON.stringify(aNet));
  check("B network = only its own (1, status 500)",
    bNet.count === 1 && bNet.entries[0].status === 500, JSON.stringify(bNet));
  const sawOrphan = JSON.stringify([aCon, bCon]).includes("ORPHAN");
  check("orphan (no session) routed to nobody", !sawOrphan, "orphan leaked");

  // Failover: kill the broker (A) — the client (B) must re-elect itself as the new broker,
  // so closing one Claude window never strands the others.
  try { ws.close(); } catch {}
  A.kill("SIGKILL");
  await sleep(2000);
  const bStatus2 = JSON.parse(await callText(B, 5, "safari_bridge_status"));
  check("B re-elected as broker after the broker process died",
    bStatus2.role === "broker", JSON.stringify(bStatus2));
} catch (e) {
  check(`harness error: ${e.message}`, false);
} finally {
  try { ws && ws.close(); } catch {}
  for (const p of [A, B]) { if (p) { try { p.stdin.end(); p.kill("SIGTERM"); } catch {} } }
}

let passed = 0;
for (const [n, ok, d] of checks) {
  console.log(`[${ok ? "PASS" : "FAIL"}] ${n}${!ok && d ? `  -- ${d}` : ""}`);
  if (ok) passed++;
}
console.log(`\n${passed}/${checks.length} checks passed`);
process.exit(passed === checks.length && checks.length > 0 ? 0 : 1);
