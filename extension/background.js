// Background (service worker on Chrome / non-persistent background page on Safari).
// Connects to EVERY driver instance (each Claude session binds its own port in a small range)
// and fans console/network telemetry out to all of them — but only for origins the user has
// allowed. The drivers are the source of truth for the allowlist; the popup grants/revokes
// through us and we relay to every driver. Capture is folded into that auth: no allow → no
// capture.
//
// Note: MV3 background is non-persistent — it sleeps when idle. An open Port from a content
// script keeps it alive while a monitored tab is in use; on wake we reconnect to all ports.
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;

  // Port range must match the driver's scan range (basePort .. basePort+9).
  var BASE_PORT = 8787;
  var PORTS = [];
  for (var p = BASE_PORT; p < BASE_PORT + 10; p++) PORTS.push(p);

  var socks = {}; // port -> { ws, timer, backoff }
  var outbox = [];
  var MAX_OUTBOX = 200;

  // Allowed origins (authoritative copy comes from the drivers; cached in storage so the popup
  // can render a list even before any bridge connects).
  var allowed = {};
  api.storage.local.get(["allowedOrigins"], function (v) {
    (v && v.allowedOrigins ? v.allowedOrigins : []).forEach(function (o) { allowed[o] = true; });
  });

  function originOf(url) { try { return new URL(url).origin; } catch (e) { return null; } }
  function isAllowed(url) { var o = originOf(url); return o ? !!allowed[o] : false; }
  function setAllowed(origins) {
    allowed = {};
    (origins || []).forEach(function (o) { allowed[o] = true; });
    api.storage.local.set({ allowedOrigins: origins || [] });
    try { api.runtime.sendMessage({ smcp: "allowlist", origins: origins || [] }); } catch (e) {}
  }

  function anyOpen() {
    return PORTS.some(function (p) { return socks[p] && socks[p].ws && socks[p].ws.readyState === 1; });
  }
  function sendAll(obj) {
    var s = JSON.stringify(obj);
    PORTS.forEach(function (p) {
      var so = socks[p];
      if (so && so.ws && so.ws.readyState === 1) { try { so.ws.send(s); } catch (e) {} }
    });
  }
  function flushAll() {
    if (!anyOpen()) return;
    while (outbox.length) sendAll(outbox.shift());
  }
  function sendEvent(ev) {
    if (anyOpen()) { sendAll(ev); return; }
    outbox.push(ev);
    if (outbox.length > MAX_OUTBOX) outbox.shift();
  }
  function sendControl(obj) {
    connectAll();
    if (anyOpen()) { sendAll(obj); return; }
    setTimeout(function () { if (anyOpen()) sendAll(obj); }, 600);
  }

  function connectPort(port) {
    var s = socks[port] || (socks[port] = { ws: null, timer: null, backoff: 1000 });
    if (s.ws && (s.ws.readyState === 0 || s.ws.readyState === 1)) return;
    var ws;
    try { ws = new WebSocket("ws://127.0.0.1:" + port); } catch (e) { schedulePort(port); return; }
    s.ws = ws;
    ws.addEventListener("open", function () { if (s.ws !== ws) return; s.backoff = 1000; flushAll(); });
    ws.addEventListener("message", function (e) {
      try { var m = JSON.parse(e.data); if (m && m.type === "allowlist") setAllowed(m.origins); } catch (_) {}
    });
    ws.addEventListener("close", function () { if (s.ws !== ws) return; s.ws = null; schedulePort(port); });
    ws.addEventListener("error", function () { try { ws.close(); } catch (_) {} });
  }
  function schedulePort(port) {
    var s = socks[port];
    if (!s || s.timer) return;
    s.timer = setTimeout(function () { s.timer = null; connectPort(port); }, s.backoff);
    s.backoff = Math.min(s.backoff * 2, 15000);
  }
  function connectAll() { PORTS.forEach(connectPort); }

  api.runtime.onConnect.addListener(function (port) {
    if (port.name !== "smcp-telemetry") return;
    connectAll(); // a tab is active — make sure we're linked to the driver(s)
    port.onMessage.addListener(function (msg) {
      // Only stream telemetry from origins the user has allowed (auth gates capture).
      if (msg && msg.type && isAllowed(msg.url)) sendEvent(msg);
    });
  });

  // Popup ↔ background: report state and relay grant/revoke to ALL drivers.
  api.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
    if (!msg || !msg.smcp) return;
    if (msg.smcp === "getAllowed") {
      sendResponse({ origins: Object.keys(allowed), bridge: anyOpen() });
      return true;
    }
    if (msg.smcp === "grant" && msg.origin) { sendControl({ type: "grant", origin: msg.origin }); sendResponse({ ok: true }); return true; }
    if (msg.smcp === "revoke" && msg.origin) { sendControl({ type: "revoke", origin: msg.origin }); sendResponse({ ok: true }); return true; }
  });

  connectAll();
})();
