// Auto mode end to end, no Safari required: a private shared server, several --auto shims,
// a fake Safari extension on the server's bridge port, and a fake server for the mid-call case.
//
// Covers: lazy connect, one server for many sessions, per-session telemetry, token auth,
// concurrent sessions, fallback to in-process, reconnect after a restart, the "bye" handoff
// when the binary is replaced, idle exit, and shim exit while a call is still in flight.
import { spawn } from "node:child_process";
import { copyFileSync, mkdtempSync, writeFileSync, utimesSync, rmSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const SRC_BIN = ".build/debug/safari-mcp";
const SERVER_PORT = 8851, BRIDGE_PORT = 8852, FAKE_PORT = 8853, IDLE_PORT = 8854;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Run from a private copy so touching it (the "binary replaced" case) affects nothing else.
const dir = mkdtempSync(path.join(os.tmpdir(), "smcp-auto-"));
const BIN = path.join(dir, "safari-mcp");
copyFileSync(SRC_BIN, BIN);
const TOKEN = path.join(dir, "server.token");
writeFileSync(TOKEN, "test-token-123\n", { mode: 0o600 });

const baseEnv = {
  ...process.env, SAFARI_MCP_SERVER_PORT: String(SERVER_PORT), SAFARI_MCP_TOKEN_FILE: TOKEN,
  SAFARI_MCP_BRIDGE_PORT: String(BRIDGE_PORT), SAFARI_MCP_LAUNCHD_LABEL: "", SAFARI_MCP_IDLE_EXIT: "0",
};

const procs = [];
function startServer(extra = {}) {
  const p = spawn(BIN, ["--server"], { env: { ...baseEnv, ...extra }, stdio: ["ignore", "ignore", "pipe"] });
  p._log = "";
  p.stderr.on("data", (d) => (p._log += d.toString()));
  procs.push(p);
  return p;
}
function startShim(session, extra = {}) {
  const p = spawn(BIN, ["--auto"], {
    env: { ...baseEnv, SAFARI_MCP_SESSION: session, ...extra }, stdio: ["pipe", "pipe", "pipe"],
  });
  p._session = session; p._buf = ""; p._resp = new Map(); p._log = "";
  p.stderr.on("data", (d) => (p._log += d.toString()));
  p.stdout.on("data", (d) => {
    p._buf += d.toString();
    let i;
    while ((i = p._buf.indexOf("\n")) >= 0) {
      const line = p._buf.slice(0, i).trim();
      p._buf = p._buf.slice(i + 1);
      if (line) { const o = JSON.parse(line); if (o.id != null) p._resp.set(o.id, o); }
    }
  });
  procs.push(p);
  return p;
}
const send = (p, o) => p.stdin.write(JSON.stringify(o) + "\n");
async function waitFor(p, id, ms = 8000) {
  const t = Date.now();
  while (Date.now() - t < ms) { if (p._resp.has(id)) return p._resp.get(id); await sleep(10); }
  throw new Error(`timeout waiting id=${id} on ${p._session}`);
}
let nextId = 100;
async function call(p, name, args = {}) {
  const id = nextId++;
  send(p, { jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args } });
  return (await waitFor(p, id)).result;
}
const status = async (p) => JSON.parse((await call(p, "safari_bridge_status")).content[0].text);
async function init(p) {
  send(p, { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {} } });
  send(p, { jsonrpc: "2.0", method: "notifications/initialized" });
  return waitFor(p, 1);
}
const listening = (port) => new Promise((res) => {
  const s = net.connect({ host: "127.0.0.1", port }, () => { s.destroy(); res(true); });
  s.on("error", () => res(false));
});
async function waitListening(port, ms = 4000) {
  const t = Date.now();
  while (Date.now() - t < ms) { if (await listening(port)) return true; await sleep(50); }
  return false;
}
const exited = (p, ms) => new Promise((res) => {
  if (p.exitCode !== null || p.signalCode !== null) return res(true);
  const t = setTimeout(() => res(false), ms);
  p.once("exit", () => { clearTimeout(t); res(true); });
});
// One line exchange on a raw socket.
const rawExchange = (port, line) => new Promise((res) => {
  let buf = "";
  const s = net.connect({ host: "127.0.0.1", port }, () => s.write(line));
  s.on("data", (d) => { buf += d.toString(); });
  s.on("close", () => res(buf));
  s.on("error", () => res(buf));
  setTimeout(() => s.destroy(), 3000);
});

const checks = [];
const check = (n, c, d = "") => checks.push([n, !!c, d]);

try {
  // 1. Shims answer the MCP lifecycle with no server running, and don't connect until a call.
  const A = startShim("sessA", { SAFARI_MCP_NO_FALLBACK: "1" });
  const B = startShim("sessB", { SAFARI_MCP_NO_FALLBACK: "1" });
  const initA = await init(A); await init(B);
  send(A, { jsonrpc: "2.0", id: 2, method: "tools/list" });
  const list = await waitFor(A, 2);
  check("shim answers initialize without a server", initA.result?.serverInfo?.name === "safari-mcp");
  check("shim answers tools/list (28 tools) without a server", list.result?.tools?.length === 28,
    String(list.result?.tools?.length));
  const noServer = await call(A, "safari_bridge_status");
  check("no server + fallback disabled -> clear isError result",
    noServer.isError === true && /unavailable/.test(noServer.content[0].text), JSON.stringify(noServer));

  let S = startServer();
  check("server listening", await waitListening(SERVER_PORT));

  // 2. One server, one session per shim, connected lazily.
  const a1 = await status(A);
  check("A is served by the shared server", a1.mode === "server" && a1.session === "sessA", JSON.stringify(a1));
  check("only A attached so far (B has made no tool call)", a1.sessions === 1, JSON.stringify(a1));
  const b1 = await status(B);
  check("B shares the same server process", b1.pid === a1.pid && b1.session === "sessB", JSON.stringify(b1));
  check("server now hosts 2 sessions", b1.sessions === 2, JSON.stringify(b1));
  check("server is the bridge broker", a1.role === "broker", JSON.stringify(a1));

  // 3. Telemetry from the one extension connection is routed per session.
  const ws = new WebSocket(`ws://127.0.0.1:${BRIDGE_PORT}`);
  await new Promise((res, rej) => {
    ws.addEventListener("open", res, { once: true });
    ws.addEventListener("error", () => rej(new Error("fake-extension WS failed")), { once: true });
  });
  ws.send(JSON.stringify({ type: "console", level: "error", text: "A error", ts: 1, session: "sessA" }));
  ws.send(JSON.stringify({ type: "console", level: "log", text: "B log", ts: 2, session: "sessB" }));
  ws.send(JSON.stringify({ type: "console", level: "warn", text: "ORPHAN", ts: 3 }));
  await sleep(400);
  const aCon = JSON.parse((await call(A, "safari_read_console")).content[0].text);
  const bCon = JSON.parse((await call(B, "safari_read_console")).content[0].text);
  check("A console = only its own", aCon.count === 1 && aCon.entries[0].text === "A error", JSON.stringify(aCon));
  check("B console = only its own", bCon.count === 1 && bCon.entries[0].text === "B log", JSON.stringify(bCon));
  ws.close();

  // 4. Auth: wrong token and non-protocol traffic are refused; the server survives both.
  const bad = await rawExchange(SERVER_PORT, JSON.stringify({ type: "hello", token: "nope", session: "x" }) + "\n");
  check("wrong token refused", /"error"/.test(bad) && !/welcome/.test(bad), bad);
  const http = await rawExchange(SERVER_PORT, "POST /tools HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
  check("HTTP request refused (no welcome)", !/welcome/.test(http), http);

  // 5. Concurrent calls from two sessions all come back, each to its own session.
  const many = await Promise.all(Array.from({ length: 40 }, (_, i) => status(i % 2 ? A : B)));
  check("40 interleaved calls from 2 sessions all answered correctly",
    many.every((s, i) => s.session === (i % 2 ? "sessA" : "sessB") && s.pid === a1.pid));

  // 6. Server dies: fallback-disabled shim reports it; a normal shim falls back in-process.
  S.kill("SIGKILL"); await exited(S, 3000);
  const lost = await call(A, "safari_bridge_status");
  check("A after server death -> 'unavailable' (idle dead link detected, nothing sent)",
    lost.isError === true && /unavailable/.test(lost.content[0].text), JSON.stringify(lost));
  const C = startShim("sessC");
  await init(C);
  const c1 = await status(C);
  check("C falls back to in-process when no server", c1.mode === "auto (in-process fallback)", JSON.stringify(c1));
  C.stdin.end();
  await exited(C, 3000);

  // 7. Server restarts: A reconnects on its next call with the same session id.
  S = startServer();
  await waitListening(SERVER_PORT);
  const a2 = await status(A);
  check("A reconnects to the restarted server", a2.mode === "server" && a2.pid === S.pid && a2.session === "sessA",
    JSON.stringify(a2));

  // 8. Binary replaced: the idle server says bye and exits; the shim resends to the new one.
  const now = new Date();
  utimesSync(BIN, now, new Date(now.getTime() + 5000));
  check("server exits by itself once its binary is replaced", await exited(S, 9000), S._log.slice(-300));
  S = startServer();
  await waitListening(SERVER_PORT);
  const a3 = await status(A);
  check("after the bye, A's next call lands on the new server transparently",
    !a3.isError && a3.pid === S.pid, JSON.stringify(a3));

  // 9. Idle exit: a server with no sessions exits after SAFARI_MCP_IDLE_EXIT seconds.
  const idle = startServer({ SAFARI_MCP_SERVER_PORT: String(IDLE_PORT), SAFARI_MCP_IDLE_EXIT: "1" });
  await waitListening(IDLE_PORT);
  check("idle server exits on its own", await exited(idle, 9000));

  // 10. A shim whose call is stuck still exits soon after its client closes stdin.
  const fake = net.createServer((sock) => {
    sock.once("data", () => sock.write(JSON.stringify({ type: "welcome", version: "fake" }) + "\n"));
  });
  await new Promise((r) => fake.listen(FAKE_PORT, "127.0.0.1", r));
  const D = startShim("sessD", { SAFARI_MCP_SERVER_PORT: String(FAKE_PORT), SAFARI_MCP_NO_FALLBACK: "1" });
  await init(D);
  send(D, { jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "safari_bridge_status", arguments: {} } });
  await sleep(500);
  const t0 = Date.now();
  D.stdin.end();
  const dGone = await exited(D, 8000);
  check("shim exits within the EOF grace while a call hangs", dGone, `after ${Date.now() - t0} ms`);
  fake.close();

  A.stdin.end(); B.stdin.end();
  check("shims exit on stdin EOF", (await exited(A, 3000)) && (await exited(B, 3000)));
} catch (e) {
  check(`harness error: ${e.message}`, false);
} finally {
  for (const p of procs) { if (p.exitCode === null && p.signalCode === null) { try { p.kill("SIGKILL"); } catch {} } }
  rmSync(dir, { recursive: true, force: true });
}

let passed = 0;
for (const [n, ok, d] of checks) {
  console.log(`[${ok ? "PASS" : "FAIL"}] ${n}${!ok && d ? `  -- ${d}` : ""}`);
  if (ok) passed++;
}
console.log(`\n${passed}/${checks.length} checks passed`);
process.exit(passed === checks.length && checks.length > 0 ? 0 : 1);
