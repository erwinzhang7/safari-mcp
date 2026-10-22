// The popup's auto/local switch over the bridge, no Safari required. A fake extension
// WebSocket sends getMode/setMode to whichever process owns the bridge:
//
//   1. a local session (private mode file, no LaunchAgent): status fields, validation, the
//      delayed switch writing the mode file, one switch at a time, driver connections ignored,
//      web-origin handshakes refused;
//   2. a session with SAFARI_MCP_MODE set: reported as locked, setMode refused;
//   3. the shared server under a test-only launchd label: setMode local answers, then boots
//      out that same server, and the switch still completes (plist removed, job unloaded).
//
// Part 3 loads a real LaunchAgent into the GUI domain under a label of its own and always
// boots it out.
import { spawn, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const SRC_BIN = ".build/debug/safari-mcp";
const BRIDGE1 = 8871, BRIDGE2 = 8873, BRIDGE3 = 8875, SERVER_PORT = 8877, UNUSED_SERVER = 8879;
const LABEL = `dev.safari-mcp.modetest-${process.pid}`;
const UID = os.userInfo().uid;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const dir = mkdtempSync(path.join(os.tmpdir(), "smcp-mode-"));
const BIN = path.join(dir, "safari-mcp");
copyFileSync(SRC_BIN, BIN);
const MODE_FILE = path.join(dir, "support", "mode");
const AGENTS = path.join(dir, "LaunchAgents");
const PLIST = path.join(AGENTS, `${LABEL}.plist`);
const TOKEN = path.join(dir, "server.token");
const SERVER_LOG = path.join(dir, "server.log");
writeFileSync(TOKEN, "mode-token\n", { mode: 0o600 });

const baseEnv = { ...process.env };
for (const k of Object.keys(baseEnv)) if (k.startsWith("SAFARI_MCP_")) delete baseEnv[k];
Object.assign(baseEnv, {
  SAFARI_MCP_MODE_FILE: MODE_FILE, SAFARI_MCP_LAUNCHAGENTS_DIR: AGENTS, SAFARI_MCP_LAUNCHD_LABEL: "",
  SAFARI_MCP_SERVER_PORT: String(UNUSED_SERVER), SAFARI_MCP_TOKEN_FILE: TOKEN,
  SAFARI_MCP_SERVER_LOG: SERVER_LOG, SAFARI_MCP_IDLE_EXIT: "0",
});
const readMode = () => (existsSync(MODE_FILE) ? readFileSync(MODE_FILE, "utf8").trim() : null);
const jobLoaded = () => spawnSync("/bin/launchctl", ["print", `gui/${UID}/${LABEL}`]).status === 0;

const procs = [];
function start(session, extra = {}) {
  const p = spawn(BIN, [], { env: { ...baseEnv, SAFARI_MCP_SESSION: session, ...extra }, stdio: ["pipe", "pipe", "pipe"] });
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
async function waitFor(p, id, ms = 10000) {
  const t = Date.now();
  while (Date.now() - t < ms) { if (p._resp.has(id)) return p._resp.get(id); await sleep(10); }
  throw new Error(`timeout waiting id=${id} on ${p._session}: ${p._log.slice(-300)}`);
}
let nextId = 100;
async function status(p) {
  const id = nextId++;
  send(p, { jsonrpc: "2.0", id, method: "tools/call", params: { name: "safari_bridge_status", arguments: {} } });
  const r = (await waitFor(p, id)).result;
  return r.isError ? { error: r.content[0].text } : JSON.parse(r.content[0].text);
}
async function init(p) {
  send(p, { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {} } });
  send(p, { jsonrpc: "2.0", method: "notifications/initialized" });
  return waitFor(p, 1);
}
const listening = (port) => new Promise((res) => {
  const s = net.connect({ host: "127.0.0.1", port }, () => { s.destroy(); res(true); });
  s.on("error", () => res(false));
});

// A fake extension: a WebSocket with request/response by id.
async function openExt(port) {
  const ws = new WebSocket(`ws://127.0.0.1:${port}`);
  ws._replies = new Map();
  ws._closed = false;
  ws.addEventListener("message", (e) => {
    try { const m = JSON.parse(e.data); if (m && m.id != null) ws._replies.set(m.id, m); } catch {}
  });
  ws.addEventListener("close", () => (ws._closed = true));
  await new Promise((res, rej) => {
    ws.addEventListener("open", res, { once: true });
    ws.addEventListener("error", () => rej(new Error(`fake extension WS to ${port} failed`)), { once: true });
    setTimeout(() => rej(new Error("WS open timeout")), 3000);
  });
  return ws;
}
let reqN = 0;
async function ask(ws, msg, ms = 2000) {
  const id = `t${++reqN}`;
  ws.send(JSON.stringify({ ...msg, id }));
  const t = Date.now();
  while (Date.now() - t < ms) { if (ws._replies.has(id)) return ws._replies.get(id); await sleep(10); }
  return null;
}
const until = async (fn, ms) => {
  const t = Date.now();
  while (Date.now() - t < ms) { if (await fn()) return true; await sleep(100); }
  return !!(await fn());
};

// Raw WebSocket handshake with a chosen Origin; resolves to the HTTP status code (0 = closed).
const handshake = (port, origin) => new Promise((res) => {
  const s = net.connect({ host: "127.0.0.1", port }, () => {
    s.write(`GET / HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n`
      + `Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n`
      + (origin == null ? "" : `Origin: ${origin}\r\n`) + `\r\n`);
  });
  let buf = "";
  const done = (code) => { s.destroy(); res(code); };
  s.on("data", (d) => {
    buf += d.toString("latin1");
    const m = /^HTTP\/1\.1 (\d{3})/.exec(buf);
    if (m) done(Number(m[1]));
  });
  s.on("error", () => done(0));
  s.on("close", () => done(0));
  setTimeout(() => done(0), 2000);
});

const checks = [];
const check = (n, c, d = "") => checks.push([n, !!c, d]);

let ext1, ext2, ext3, drv;
try {
  // ---- 1. Local session owns the bridge.
  const L = start("sessL", { SAFARI_MCP_BRIDGE_PORT: String(BRIDGE1) });
  await init(L);
  const l0 = await status(L);
  check("local session is the broker", l0.role === "broker" && l0.mode === "stdio", JSON.stringify(l0));

  check("handshake with Origin https://evil.example refused", (await handshake(BRIDGE1, "https://evil.example")) !== 101);
  check("handshake with Origin http://localhost:3000 refused", (await handshake(BRIDGE1, "http://localhost:3000")) !== 101);
  check("handshake with Origin null refused", (await handshake(BRIDGE1, "null")) !== 101);
  check("handshake with a Safari extension origin accepted",
    (await handshake(BRIDGE1, "safari-web-extension://4A6B1C2D-0000-4000-8000-000000000000")) === 101);
  check("handshake with no Origin (native client) accepted", (await handshake(BRIDGE1, null)) === 101);

  ext1 = await openExt(BRIDGE1);
  const g0 = await ask(ext1, { type: "getMode" });
  check("getMode answers with the id echoed", g0 && g0.type === "mode" && g0.id === `t${reqN}`, JSON.stringify(g0));
  check("getMode: local, default source, not locked",
    g0 && g0.mode === "local" && g0.source === "default" && g0.locked === false && g0.fileMode === null, JSON.stringify(g0));
  check("getMode: host is this local session, version reported",
    g0 && g0.host && g0.host.role === "stdio" && g0.host.pid === L.pid && typeof g0.version === "string", JSON.stringify(g0));
  check("getMode: no server running, no agent", g0 && g0.serverRunning === false && g0.agentInstalled === false, JSON.stringify(g0));

  for (const bad of ["server", "stdio", "LOCAL", "", 1, null]) {
    const r = await ask(ext1, { type: "setMode", mode: bad });
    check(`setMode ${JSON.stringify(bad)} refused`, r && r.type === "modeSet" && r.ok === false && /auto.*local/.test(r.error), JSON.stringify(r));
  }
  check("refused setModes wrote no mode file", readMode() === null, String(readMode()));

  const s1 = await ask(ext1, { type: "setMode", mode: "auto" });
  check("setMode auto accepted", s1 && s1.ok === true && s1.mode === "auto" && s1.delayMs > 0, JSON.stringify(s1));
  const s1b = await ask(ext1, { type: "setMode", mode: "local" });
  check("a second setMode during the switch is refused", s1b && s1b.ok === false && /in progress/.test(s1b.error), JSON.stringify(s1b));
  check("the reply comes before the switch (file not yet written)", readMode() === null, String(readMode()));
  check("the switch then writes the mode file", await until(() => readMode() === "auto", 5000), String(readMode()));
  await sleep(200);
  const g1 = await ask(ext1, { type: "getMode" });
  check("getMode after the switch: auto from the file", g1 && g1.mode === "auto" && g1.source === "file", JSON.stringify(g1));
  check("the switch ran `safari-mcp mode auto` (its output went to the driver's stderr)",
    /mode: auto/.test(L._log) && /mode auto finished \(exit 0\)/.test(L._log), L._log.slice(-500));
  check("the local session itself stays local", (await status(L)).mode === "stdio");

  const s2 = await ask(ext1, { type: "setMode", mode: "local" });
  check("setMode local accepted", s2 && s2.ok === true, JSON.stringify(s2));
  check("mode file back to local", await until(() => readMode() === "local", 5000), String(readMode()));

  // A connection that announced itself as a driver gets no answer.
  drv = await openExt(BRIDGE1);
  drv.send(JSON.stringify({ type: "driver-hello", session: "fake-driver" }));
  await sleep(200);
  check("getMode from a driver connection is ignored", (await ask(drv, { type: "getMode" }, 800)) === null);
  check("setMode from a driver connection is ignored", (await ask(drv, { type: "setMode", mode: "auto" }, 800)) === null);
  await sleep(1000);
  check("…and did not switch", readMode() === "local", String(readMode()));

  // ---- 2. SAFARI_MCP_MODE in the broker's environment: read-only.
  const E = start("sessE", { SAFARI_MCP_BRIDGE_PORT: String(BRIDGE2), SAFARI_MCP_MODE: "local" });
  await init(E);
  await status(E);
  ext2 = await openExt(BRIDGE2);
  writeFileSync(MODE_FILE, "auto\n");
  const ge = await ask(ext2, { type: "getMode" });
  check("env override reported as locked, with the env value and what the file says",
    ge && ge.locked === true && ge.source === "environment" && ge.envValue === "local" && ge.mode === "local" && ge.fileMode === "auto",
    JSON.stringify(ge));
  const se = await ask(ext2, { type: "setMode", mode: "local" });
  check("setMode refused while SAFARI_MCP_MODE is set", se && se.ok === false && /SAFARI_MCP_MODE/.test(se.error), JSON.stringify(se));
  await sleep(1000);
  check("…and the mode file is untouched", readMode() === "auto", String(readMode()));
  writeFileSync(MODE_FILE, "local\n");

  // ---- 3. The shared server owns the bridge; setMode local boots it out.
  const env3 = { SAFARI_MCP_LAUNCHD_LABEL: LABEL, SAFARI_MCP_SERVER_PORT: String(SERVER_PORT), SAFARI_MCP_BRIDGE_PORT: String(BRIDGE3) };
  const on = spawnSync(BIN, ["mode", "auto"], { env: { ...baseEnv, ...env3 }, encoding: "utf8", timeout: 30000 });
  check("`mode auto` with the test label", on.status === 0 && jobLoaded(), (on.stdout || "") + (on.stderr || ""));
  const S = start("sessS", { ...env3, SAFARI_MCP_NO_FALLBACK: "1" });
  await init(S);
  const s0 = await status(S);
  check("shim is served by the shared server", s0.mode === "server", JSON.stringify(s0));
  ext3 = await openExt(BRIDGE3);
  const gs = await ask(ext3, { type: "getMode" });
  check("getMode answered by the shared server: auto, server running, agent installed",
    gs && gs.host && gs.host.role === "server" && gs.host.pid === s0.pid && gs.mode === "auto"
      && gs.serverRunning === true && gs.agentInstalled === true, JSON.stringify(gs));
  const ss = await ask(ext3, { type: "setMode", mode: "local" });
  check("setMode local answered by the server it is about to stop", ss && ss.ok === true && ss.mode === "local", JSON.stringify(ss));
  check("the server's bridge closes once it is booted out", await until(() => ext3._closed, 25000));
  check("LaunchAgent unloaded and plist removed", await until(() => !jobLoaded() && !existsSync(PLIST), 25000),
    `loaded=${jobLoaded()} plist=${existsSync(PLIST)}`);
  check("mode file says local", readMode() === "local", String(readMode()));
  check("server no longer listening", !(await listening(SERVER_PORT)));
  const slog = existsSync(SERVER_LOG) ? readFileSync(SERVER_LOG, "utf8") : "";
  check("server drained on SIGTERM; the detached `mode local` outlived it and finished",
    /exiting \(server stopped \(SIGTERM\)\)/.test(slog) && /mode: local\. New sessions run in-process/.test(slog), slog.slice(-600));
} catch (e) {
  check(`harness error: ${e.message}`, false);
} finally {
  for (const w of [ext1, ext2, ext3, drv]) { try { w && w.close(); } catch {} }
  spawnSync("/bin/launchctl", ["bootout", `gui/${UID}/${LABEL}`]);
  for (const p of procs) { try { p.stdin.end(); } catch {} }
  await sleep(300);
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
