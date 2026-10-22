// The auto/local toggle, no Safari required. Runs `safari-mcp mode ...` against a private mode
// file, a private LaunchAgents directory and a test-only launchd label, then checks what a plain
// `safari-mcp` (no flags, as the MCP client starts it) does in each state.
//
// Covers: default local, `mode auto` (mode file + LaunchAgent written and loaded), plain start
// in auto mode going through the shared server, SAFARI_MCP_MODE overriding the file in both
// directions, `mode local` unloading the server while a shim is connected (the shim falls back
// in-process), a local session that started before `mode auto` staying local, flipping back to
// auto, and the status output.
//
// Loads a real LaunchAgent into the GUI domain under a label of its own and always boots it out.
import { spawn, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdtempSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";

const SRC_BIN = ".build/debug/safari-mcp";
const SERVER_PORT = 8861, BRIDGE_PORT = 8862;
const LABEL = `dev.safari-mcp.selftest-${process.pid}`;
const UID = os.userInfo().uid;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const dir = mkdtempSync(path.join(os.tmpdir(), "smcp-toggle-"));
const BIN = path.join(dir, "safari-mcp");
copyFileSync(SRC_BIN, BIN);
const MODE_FILE = path.join(dir, "support", "mode");
const AGENTS = path.join(dir, "LaunchAgents");
const PLIST = path.join(AGENTS, `${LABEL}.plist`);
const TOKEN = path.join(dir, "server.token");
writeFileSync(TOKEN, "toggle-token\n", { mode: 0o600 });

const baseEnv = { ...process.env };
for (const k of Object.keys(baseEnv)) if (k.startsWith("SAFARI_MCP_")) delete baseEnv[k];
Object.assign(baseEnv, {
  SAFARI_MCP_MODE_FILE: MODE_FILE, SAFARI_MCP_LAUNCHAGENTS_DIR: AGENTS, SAFARI_MCP_LAUNCHD_LABEL: LABEL,
  SAFARI_MCP_SERVER_PORT: String(SERVER_PORT), SAFARI_MCP_TOKEN_FILE: TOKEN,
  SAFARI_MCP_BRIDGE_PORT: String(BRIDGE_PORT), SAFARI_MCP_SERVER_LOG: path.join(dir, "server.log"),
  SAFARI_MCP_IDLE_EXIT: "0",
});

const mode = (args, extra = {}) => {
  const r = spawnSync(BIN, ["mode", ...args], { env: { ...baseEnv, ...extra }, encoding: "utf8", timeout: 30000 });
  return { status: r.status, out: (r.stdout || "") + (r.stderr || "") };
};
const jobLoaded = () => spawnSync("/bin/launchctl", ["print", `gui/${UID}/${LABEL}`]).status === 0;

const procs = [];
function startPlain(session, extra = {}) {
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
const exited = (p, ms) => new Promise((res) => {
  if (p.exitCode !== null || p.signalCode !== null) return res(true);
  const t = setTimeout(() => res(false), ms);
  p.once("exit", () => { clearTimeout(t); res(true); });
});

const checks = [];
const check = (n, c, d = "") => checks.push([n, !!c, d]);

try {
  // 1. No mode file: local.
  const st0 = mode([]);
  check("`mode` with no file reports local (default)", st0.status === 0 && /^mode: local\s+\(default/m.test(st0.out), st0.out);
  const L = startPlain("sessL");
  await init(L);
  const l1 = await status(L);
  check("plain start with no mode file runs in-process", l1.mode === "stdio", JSON.stringify(l1));

  // 2. mode auto: writes the file, the plist, and loads the agent.
  const on = mode(["auto"]);
  check("`mode auto` succeeds", on.status === 0, on.out);
  check("mode file says auto", existsSync(MODE_FILE) && readFileSync(MODE_FILE, "utf8").trim() === "auto");
  const plist = existsSync(PLIST) ? readFileSync(PLIST, "utf8") : "";
  check("LaunchAgent plist written with this binary and --server",
    plist.includes(`<string>${BIN}</string>`) && plist.includes("<string>--server</string>"), plist.slice(0, 400));
  check("plist passes the non-default port to the server", plist.includes(`<string>${SERVER_PORT}</string>`));
  check("LaunchAgent loaded", jobLoaded());
  const again = mode(["auto"]);
  check("`mode auto` again is a no-op success", again.status === 0, again.out);

  // 3. A plain start now goes through the shared server.
  const A = startPlain("sessA", { SAFARI_MCP_NO_FALLBACK: "1" });
  await init(A);
  const a1 = await status(A);
  check("plain start in auto mode is served by the shared server", a1.mode === "server" && a1.session === "sessA",
    JSON.stringify(a1) + A._log.slice(-300));
  const st1 = mode([]);
  check("`mode` reports auto from the file, agent loaded and running, server listening",
    /^mode: auto\s+\(from /m.test(st1.out) && /installed, loaded, running \(pid \d+\)/.test(st1.out)
      && /server: listening/.test(st1.out), st1.out);

  // 4. The local session started before the flip is still local.
  const l2 = await status(L);
  check("a session started in local mode stays local after `mode auto`", l2.mode === "stdio", JSON.stringify(l2));

  // 5. SAFARI_MCP_MODE overrides the file.
  const E = startPlain("sessE", { SAFARI_MCP_MODE: "local" });
  await init(E);
  const e1 = await status(E);
  check("SAFARI_MCP_MODE=local overrides mode file auto", e1.mode === "stdio", JSON.stringify(e1));
  const stE = mode([], { SAFARI_MCP_MODE: "local" });
  check("`mode` names the env override", /^mode: local\s+\(from SAFARI_MCP_MODE\)/m.test(stE.out) && /mode file says auto/.test(stE.out), stE.out);

  // 6. mode local while A is connected: the server is unloaded and A falls back in-process.
  const C = startPlain("sessC");  // fallback allowed: the normal configuration
  await init(C);
  const c1 = await status(C);
  check("second shim also on the server", c1.mode === "server" && c1.pid === a1.pid, JSON.stringify(c1));
  const off = mode(["local"]);
  check("`mode local` succeeds", off.status === 0, off.out);
  check("mode file says local", readFileSync(MODE_FILE, "utf8").trim() === "local");
  check("LaunchAgent unloaded and plist removed", !jobLoaded() && !existsSync(PLIST), `loaded=${jobLoaded()} plist=${existsSync(PLIST)} ${off.out}`);
  check("server no longer listening", !(await listening(SERVER_PORT)));
  const slog = existsSync(baseEnv.SAFARI_MCP_SERVER_LOG) ? readFileSync(baseEnv.SAFARI_MCP_SERVER_LOG, "utf8") : "";
  check("server shut down through its SIGTERM drain (said bye)", /exiting \(server stopped \(SIGTERM\)\)/.test(slog), slog.slice(-400));
  const c2 = await status(C);
  check("connected shim falls back in-process after the server is unloaded",
    c2.mode === "auto (in-process fallback)", JSON.stringify(c2));
  const a2 = await status(A);
  check("shim with fallback disabled reports the server unavailable (not a hang)",
    a2.error && /unavailable/.test(a2.error), JSON.stringify(a2));
  const N = startPlain("sessN");
  await init(N);
  const n1 = await status(N);
  check("new plain start after `mode local` runs in-process", n1.mode === "stdio", JSON.stringify(n1));

  // 7. SAFARI_MCP_MODE=auto with the file at local: a shim (no agent, so it falls back).
  const F = startPlain("sessF", { SAFARI_MCP_MODE: "auto" });
  await init(F);
  const f1 = await status(F);
  check("SAFARI_MCP_MODE=auto overrides mode file local", f1.mode === "auto (in-process fallback)", JSON.stringify(f1));

  // 8. Back to auto: a new session reaches a fresh server; the fallen-back shim stays in-process.
  const on2 = mode(["auto"]);
  check("`mode auto` again after local", on2.status === 0 && jobLoaded(), on2.out);
  const B = startPlain("sessB");
  await init(B);
  const b1 = await status(B);
  check("new session after re-enabling uses the server", b1.mode === "server" && b1.pid !== a1.pid, JSON.stringify(b1));
  const c3 = await status(C);
  check("a shim that fell back stays in-process for its session", c3.mode === "auto (in-process fallback)", JSON.stringify(c3));

  const bad = mode(["sideways"]);
  check("`mode sideways` is a usage error", bad.status !== 0 && /usage/.test(bad.out), bad.out);

  for (const p of [L, A, E, C, N, F, B]) p.stdin.end();
  const all = await Promise.all([L, A, E, C, N, F, B].map((p) => exited(p, 8000)));
  check("all sessions exit on stdin EOF", all.every(Boolean));
} catch (e) {
  check(`harness error: ${e.message}`, false);
} finally {
  spawnSync("/bin/launchctl", ["bootout", `gui/${UID}/${LABEL}`]);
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
