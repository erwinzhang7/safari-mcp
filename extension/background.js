// Background (service worker on Chrome / non-persistent background page on Safari).
// Single reconnecting WebSocket to the driver's bridge (the multi-port fan-out regressed the
// connection in Safari, so we're back to the known-good single bridge). Forwards console/
// network telemetry for ALLOWED origins only; the driver owns the allowlist and pushes it to
// us, and the popup grants/revokes through us. Capture is folded into that auth.
//
// Note: MV3 background is non-persistent — it sleeps when idle. An open Port from a content
// script keeps it alive while a monitored tab is in use; on wake we reconnect.
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;

  var BRIDGE_PORT = 8787; // must match the driver's base SAFARI_MCP_BRIDGE_PORT
  var BRIDGE_URL = "ws://127.0.0.1:" + BRIDGE_PORT;

  var ws = null;
  var reconnectTimer = null;
  var backoff = 1000;
  var MAX_BACKOFF = 15000;
  var outbox = [];
  var MAX_OUTBOX = 200;

  // Storage is only a cache for the popup; the driver re-pushes the authoritative allowlist on
  // connect. Guard it so a missing "storage" permission can never crash the whole worker (which
  // would kill the bridge connection too).
  var store = (api.storage && api.storage.local) ? api.storage.local : null;

  var allowed = {};
  if (store) {
    store.get(["allowedOrigins"], function (v) {
      (v && v.allowedOrigins ? v.allowedOrigins : []).forEach(function (o) { allowed[o] = true; });
    });
  }

  function originOf(url) { try { return new URL(url).origin; } catch (e) { return null; } }
  function isAllowed(url) { var o = originOf(url); return o ? !!allowed[o] : false; }
  function setAllowed(origins) {
    allowed = {};
    (origins || []).forEach(function (o) { allowed[o] = true; });
    if (store) store.set({ allowedOrigins: origins || [] });
    try { api.runtime.sendMessage({ smcp: "allowlist", origins: origins || [] }); } catch (e) {}
  }

  function connect() {
    if (ws && (ws.readyState === 0 || ws.readyState === 1 || ws.readyState === 2)) return;
    var sock;
    try { sock = new WebSocket(BRIDGE_URL); } catch (e) { scheduleReconnect(); return; }
    ws = sock;
    sock.addEventListener("open", function () { if (ws !== sock) return; backoff = 1000; flush(); });
    sock.addEventListener("message", function (e) {
      try { var m = JSON.parse(e.data); if (m && m.type === "allowlist") setAllowed(m.origins); } catch (_) {}
    });
    sock.addEventListener("close", function () { if (ws !== sock) return; ws = null; scheduleReconnect(); });
    sock.addEventListener("error", function () { try { sock.close(); } catch (_) {} });
  }

  function scheduleReconnect() {
    if (reconnectTimer) return;
    reconnectTimer = setTimeout(function () { reconnectTimer = null; connect(); }, backoff);
    backoff = Math.min(backoff * 2, MAX_BACKOFF);
  }

  function flush() {
    if (!ws || ws.readyState !== 1) return;
    while (outbox.length) {
      var ev = outbox.shift();
      try { ws.send(JSON.stringify(ev)); } catch (e) { outbox.unshift(ev); break; }
    }
  }

  function sendEvent(ev) {
    outbox.push(ev);
    if (outbox.length > MAX_OUTBOX) outbox.shift();
    flush();
  }

  function sendControl(obj) {
    connect();
    if (ws && ws.readyState === 1) { try { ws.send(JSON.stringify(obj)); return; } catch (e) {} }
    setTimeout(function () { if (ws && ws.readyState === 1) { try { ws.send(JSON.stringify(obj)); } catch (e) {} } }, 600);
  }

  api.runtime.onConnect.addListener(function (port) {
    if (port.name !== "smcp-telemetry") return;
    connect();
    port.onMessage.addListener(function (msg) {
      if (msg && msg.type && isAllowed(msg.url)) sendEvent(msg);
    });
  });

  api.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
    if (!msg || !msg.smcp) return;
    if (msg.smcp === "getAllowed") {
      sendResponse({ origins: Object.keys(allowed), bridge: !!(ws && ws.readyState === 1) });
      return true;
    }
    if (msg.smcp === "grant" && msg.origin) { sendControl({ type: "grant", origin: msg.origin }); sendResponse({ ok: true }); return true; }
    if (msg.smcp === "revoke" && msg.origin) { sendControl({ type: "revoke", origin: msg.origin }); sendResponse({ ok: true }); return true; }
  });

  connect();
})();
