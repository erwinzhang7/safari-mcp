// Background (service worker on Chrome / non-persistent background page on Safari).
// Maintains a reconnecting WebSocket to the native driver's bridge and forwards the
// console/network telemetry that content scripts relay up — but ONLY for origins the user
// has allowed. The driver is the source of truth for the allowlist and pushes it to us; the
// popup grants/revokes through us. Capture is folded into that auth: no allow → no capture.
//
// Note: MV3 background is non-persistent — it sleeps when idle. An open Port from a
// content script keeps it alive while a monitored tab is in use; on wake we reconnect.
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;

  var BRIDGE_PORT = 8787; // must match the driver's SAFARI_MCP_BRIDGE_PORT
  var BRIDGE_URL = "ws://127.0.0.1:" + BRIDGE_PORT;

  var ws = null;
  var reconnectTimer = null;
  var backoff = 1000;
  var MAX_BACKOFF = 15000;
  var outbox = [];
  var MAX_OUTBOX = 200;

  // Allowed origins (authoritative copy comes from the driver; cached in storage so the popup
  // can render a sensible list even before the bridge connects).
  var allowed = {};
  api.storage.local.get(["allowedOrigins"], function (v) {
    (v && v.allowedOrigins ? v.allowedOrigins : []).forEach(function (o) { allowed[o] = true; });
  });

  function originOf(url) {
    try { return new URL(url).origin; } catch (e) { return null; }
  }
  function isAllowed(url) {
    var o = originOf(url);
    return o ? !!allowed[o] : false;
  }
  function setAllowed(origins) {
    allowed = {};
    (origins || []).forEach(function (o) { allowed[o] = true; });
    api.storage.local.set({ allowedOrigins: origins || [] });
    // Let an open popup refresh.
    try { api.runtime.sendMessage({ smcp: "allowlist", origins: origins || [] }); } catch (e) {}
  }

  function connect() {
    if (ws && (ws.readyState === 0 || ws.readyState === 1 || ws.readyState === 2)) return;
    var sock;
    try {
      sock = new WebSocket(BRIDGE_URL);
    } catch (e) {
      scheduleReconnect();
      return;
    }
    ws = sock;
    sock.addEventListener("open", function () {
      if (ws !== sock) return;
      backoff = 1000;
      flush();
    });
    sock.addEventListener("message", function (e) {
      // Control messages from the driver — currently the authoritative allowlist.
      try {
        var msg = JSON.parse(e.data);
        if (msg && msg.type === "allowlist") setAllowed(msg.origins);
      } catch (_) {}
    });
    sock.addEventListener("close", function () {
      if (ws !== sock) return; // a newer socket superseded this one — ignore the stale close
      ws = null;
      scheduleReconnect();
    });
    sock.addEventListener("error", function () {
      try { sock.close(); } catch (_) {}
    });
  }

  function scheduleReconnect() {
    if (reconnectTimer) return; // collapse multiple triggers into a single pending attempt
    reconnectTimer = setTimeout(function () {
      reconnectTimer = null;
      connect();
    }, backoff);
    backoff = Math.min(backoff * 2, MAX_BACKOFF);
  }

  function flush() {
    if (!ws || ws.readyState !== 1) return;
    while (outbox.length) {
      var ev = outbox.shift();
      try {
        ws.send(JSON.stringify(ev));
      } catch (e) {
        outbox.unshift(ev);
        break;
      }
    }
  }

  function sendEvent(ev) {
    outbox.push(ev);
    if (outbox.length > MAX_OUTBOX) outbox.shift(); // drop oldest under backpressure
    flush();
  }

  /// Send a control message (grant/revoke) to the driver, connecting first if needed.
  function sendControl(obj) {
    connect();
    if (ws && ws.readyState === 1) {
      try { ws.send(JSON.stringify(obj)); return; } catch (e) {}
    }
    // Not connected yet — retry shortly (the driver will echo back the updated allowlist).
    setTimeout(function () { if (ws && ws.readyState === 1) { try { ws.send(JSON.stringify(obj)); } catch (e) {} } }, 600);
  }

  api.runtime.onConnect.addListener(function (port) {
    if (port.name !== "smcp-telemetry") return;
    connect(); // a tab is active — make sure we're linked to the driver
    port.onMessage.addListener(function (msg) {
      // Only stream telemetry from origins the user has allowed (auth gates capture).
      if (msg && msg.type && isAllowed(msg.url)) sendEvent(msg);
    });
  });

  // Popup ↔ background: report state and relay grant/revoke to the driver.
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
