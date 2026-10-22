// Background (service worker on Chrome / non-persistent background page on Safari).
// Single reconnecting WebSocket to the driver's bridge (the multi-port fan-out regressed the
// connection in Safari, so we're back to the known-good single bridge). Forwards console/
// network telemetry for ALLOWED origins only; the driver owns the allowlist and pushes it to
// us, and the popup grants/revokes through us. Capture is folded into that auth. The popup's
// auto/local switch also goes through us (getMode / setMode, answered by the driver).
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
      try {
        var m = JSON.parse(e.data);
        if (m && m.type === "allowlist") setAllowed(m.origins);
        else if (m && m.id != null && pending[m.id]) { var p = pending[m.id]; delete pending[m.id]; p(m); }
      } catch (_) {}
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

  // Request/response to the driver, matched by id: getMode / setMode for the popup's switch.
  // Resolves {reply} when the driver answers, {bridge:false} if it can't be reached, or
  // {bridge:true, reply:null} if it is connected but doesn't answer (a driver older than the
  // switch).
  var pending = {};
  var reqSeq = 0;
  function waitOpen(ms) {
    return new Promise(function (res) {
      connect();
      var t0 = Date.now();
      (function poll() {
        if (ws && ws.readyState === 1) return res(true);
        if (Date.now() - t0 >= ms) return res(false);
        if (!ws && !reconnectTimer) connect();
        setTimeout(poll, 100);
      })();
    });
  }
  function request(obj, ms) {
    return waitOpen(1500).then(function (open) {
      if (!open) return { bridge: false };
      return new Promise(function (res) {
        var id = "p" + (++reqSeq) + "-" + Date.now();
        var timer = setTimeout(function () { delete pending[id]; res({ bridge: true, reply: null }); }, ms);
        pending[id] = function (m) { clearTimeout(timer); res({ bridge: true, reply: m }); };
        try { ws.send(JSON.stringify(Object.assign({}, obj, { id: id }))); }
        catch (e) { clearTimeout(timer); delete pending[id]; res({ bridge: false }); }
      });
    });
  }

  // Control messages are taken only from the extension's own pages (the popup), never from a
  // content script running in a web page.
  function fromExtensionPage(sender) {
    if (!sender || sender.tab) return false;
    if (sender.id && api.runtime.id && sender.id !== api.runtime.id) return false;
    // A content script's sender always carries .tab; a URL, when given, must be ours.
    if (typeof sender.url === "string" && sender.url.indexOf(api.runtime.getURL("")) !== 0) return false;
    return true;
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
    if (msg.smcp === "getMode" || msg.smcp === "setMode") {
      var work;
      if (!fromExtensionPage(sender)) work = Promise.resolve({ error: "not allowed from this context" });
      else if (msg.smcp === "getMode") work = request({ type: "getMode" }, 2000);
      else if (msg.mode !== "auto" && msg.mode !== "local") work = Promise.resolve({ error: "mode must be auto or local" });
      else work = request({ type: "setMode", mode: msg.mode }, 3000);
      // Safari and Firefox take a returned Promise as the reply; Chrome needs sendResponse.
      if (typeof browser !== "undefined") return work;
      work.then(sendResponse);
      return true;
    }
    if (!fromExtensionPage(sender) && (msg.smcp === "grant" || msg.smcp === "revoke")) return;
    if (msg.smcp === "grant" && msg.origin) { sendControl({ type: "grant", origin: msg.origin }); sendResponse({ ok: true }); return true; }
    if (msg.smcp === "revoke" && msg.origin) { sendControl({ type: "revoke", origin: msg.origin }); sendResponse({ ok: true }); return true; }
  });

  connect();
})();
