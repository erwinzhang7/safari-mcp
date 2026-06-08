// End-to-end self-test of the console/network bridge, with a Node WebSocket client
// standing in for the Safari extension. Verifies: the native NWListener WS server accepts
// a connection, ingests console/network events, and that the MCP tools (bridge_status,
// read_console, read_network) return them. No Safari required.
import { spawn } from "node:child_process";

const BIN = ".build/debug/safari-mcp";
const PORT = 8799;

const proc = spawn(BIN, [], {
  env: { ...process.env, SAFARI_MCP_BRIDGE_PORT: String(PORT) },
  stdio: ["pipe", "pipe", "pipe"],
});

let stdoutBuf = "";
const responses = new Map();
proc.stdout.on("data", (d) => {
  stdoutBuf += d.toString();
  let i;
  while ((i = stdoutBuf.indexOf("\n")) >= 0) {
    const line = stdoutBuf.slice(0, i).trim();
    stdoutBuf = stdoutBuf.slice(i + 1);
    if (line) {
      const o = JSON.parse(line);
      if (o.id != null) responses.set(o.id, o);
    }
  }
});
let stderr = "";
proc.stderr.on("data", (d) => (stderr += d.toString()));

const send = (o) => proc.stdin.write(JSON.stringify(o) + "\n");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(id, ms = 4000) {
  const t = Date.now();
  while (Date.now() - t < ms) {
    if (responses.has(id)) return responses.get(id);
    await sleep(20);
  }
  throw new Error(`timeout waiting for response id=${id}`);
}

const checks = [];
const check = (name, cond, detail = "") => checks.push([name, !!cond, detail]);

try {
  // 1) MCP handshake
  send({ jsonrpc: "2.0", id: 1, method: "initialize",
    params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "bridge-test", version: "0" } } });
  send({ jsonrpc: "2.0", method: "notifications/initialized" });
  await waitFor(1);
  await sleep(300); // let the bridge bind

  // 2) connect as the "extension"
  const ws = new WebSocket(`ws://127.0.0.1:${PORT}`);
  await new Promise((res, rej) => {
    ws.addEventListener("open", res, { once: true });
    ws.addEventListener("error", () => rej(new Error("WS connection error")), { once: true });
    setTimeout(() => rej(new Error("WS open timeout — handshake failed")), 3000);
  });
  check("native WS server accepts a connection", true);

  // 3) stream telemetry: single objects + an array batch
  ws.send(JSON.stringify({ type: "console", level: "error", text: "Uncaught TypeError: x is not a function", url: "https://example.com", ts: 1 }));
  ws.send(JSON.stringify({ type: "console", level: "log", text: "hello from page", url: "https://example.com", ts: 2 }));
  ws.send(JSON.stringify([
    { type: "network", method: "GET", url: "https://example.com/api/a", status: 200, ts: 3 },
    { type: "network", method: "POST", url: "https://example.com/api/b", status: 500, ts: 4 },
  ]));
  await sleep(400); // let the driver ingest off its queue

  // 4) read back through MCP tools
  send({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "safari_bridge_status", arguments: {} } });
  send({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "safari_read_console", arguments: { limit: 10 } } });
  send({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "safari_read_network", arguments: { limit: 10 } } });

  const status = JSON.parse((await waitFor(2)).result.content[0].text);
  const consoleRes = JSON.parse((await waitFor(3)).result.content[0].text);
  const networkRes = JSON.parse((await waitFor(4)).result.content[0].text);

  check("bridge_status: extension connected", status.extensionConnected === true, JSON.stringify(status));
  check("bridge_status: 2 console + 2 network buffered",
    status.consoleBuffered === 2 && status.networkBuffered === 2, JSON.stringify(status));
  check("read_console returns 2 entries", consoleRes.count === 2, JSON.stringify(consoleRes));
  check("read_console preserved the error message",
    consoleRes.entries?.some((e) => e.text?.includes("TypeError")), JSON.stringify(consoleRes));
  check("read_network returns 2 entries", networkRes.count === 2, JSON.stringify(networkRes));
  check("read_network preserved the 500 status",
    networkRes.entries?.some((e) => e.status === 500), JSON.stringify(networkRes));

  ws.close();
} catch (e) {
  check(`harness error: ${e.message}`, false, stderr.split("\n").slice(-6).join("\n"));
} finally {
  proc.stdin.end();
  proc.kill("SIGTERM");
}

let passed = 0;
for (const [name, ok, detail] of checks) {
  console.log(`[${ok ? "PASS" : "FAIL"}] ${name}${!ok && detail ? `  -- ${detail}` : ""}`);
  if (ok) passed++;
}
console.log(`\n${passed}/${checks.length} checks passed`);
process.exit(passed === checks.length && checks.length > 0 ? 0 : 1);
