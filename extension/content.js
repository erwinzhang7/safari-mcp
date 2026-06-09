// Isolated-world content script. Two jobs:
//   1) inject inject.js into the page's MAIN world (so it can wrap console/fetch/XHR),
//   2) relay the events that script postMessages back, up to the background SW via a
//      long-lived Port (Safari's one-shot sendMessage async reply is unreliable).
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;

  // Re-entry guard: Safari re-injects document_start content scripts on some navigations.
  // Without this, each re-injection stacks another message listener + relay port, so every
  // captured event would be forwarded twice (the inject.js page wrapper is already guarded,
  // so it emits once — the duplication was purely extra relays here). The isolated-world
  // `window` persists for the life of the document, so this dedupes within a document while
  // still letting a genuine new-document load wire up fresh.
  if (window.__smcpContentLoaded) return;
  window.__smcpContentLoaded = true;

  // 1) inject the page-context capture script as early as possible.
  try {
    var s = document.createElement("script");
    s.src = api.runtime.getURL("inject.js");
    s.async = false;
    (document.head || document.documentElement).appendChild(s);
    s.remove();
  } catch (e) {}

  // 2) relay to the background over a reconnecting Port, with a throttle (so a dead
  //    background doesn't hot-loop reconnects) and a small buffer (so events aren't
  //    dropped between disconnect and the next successful connect).
  var port = null;
  var connecting = false;
  var lastAttempt = 0;
  var buffer = [];
  // Disconnect-window buffer only. Kept small because events can now carry ~16KB bodies;
  // it rarely fills while the background SW is alive.
  var MAX_BUFFER = 64;

  function connect() {
    if (connecting || port) return;
    var nowt = Date.now();
    if (nowt - lastAttempt < 500) return; // throttle reconnect storms
    connecting = true;
    lastAttempt = nowt;
    try {
      port = api.runtime.connect({ name: "smcp-telemetry" });
      port.onDisconnect.addListener(function () {
        void api.runtime.lastError; // read to clear "Unchecked runtime.lastError"
        port = null;
      });
      flushBuffer();
    } catch (e) {
      port = null;
    }
    connecting = false;
  }

  function flushBuffer() {
    while (port && buffer.length) {
      var p = buffer.shift();
      try { port.postMessage(p); } catch (e) { buffer.unshift(p); port = null; break; }
    }
  }

  function relay(payload) {
    if (port) {
      try { port.postMessage(payload); return; } catch (e) { port = null; }
    }
    buffer.push(payload);
    if (buffer.length > MAX_BUFFER) buffer.shift(); // drop oldest under backpressure
    connect();
  }

  connect();

  window.addEventListener("message", function (ev) {
    if (ev.source !== window) return;
    var d = ev.data;
    if (!d || d.__smcp !== true || !d.payload) return;
    relay(d.payload);
  });
})();
