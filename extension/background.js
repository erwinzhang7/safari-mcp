// Background (service worker on Chrome / non-persistent background page on Safari).
// Maintains a reconnecting WebSocket to the native driver's bridge and forwards the
// console/network telemetry that content scripts relay up.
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
  // Lowered from 500: events can now include ~16KB request/response bodies, so we bound the
  // queue by count to keep the (non-persistent) SW's memory in check during bridge outages.
  var MAX_OUTBOX = 200;

  function connect() {
    // 0=CONNECTING, 1=OPEN, 2=CLOSING — all "busy"; don't open a second socket.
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

  api.runtime.onConnect.addListener(function (port) {
    if (port.name !== "smcp-telemetry") return;
    connect(); // a tab is active — make sure we're linked to the driver
    port.onMessage.addListener(function (msg) {
      if (msg && msg.type) sendEvent(msg);
    });
  });

  connect();
})();
