// Isolated-world content script. Two jobs:
//   1) inject inject.js into the page's MAIN world (so it can wrap console/fetch/XHR),
//   2) relay the events that script postMessages back, up to the background SW via a
//      long-lived Port (Safari's one-shot sendMessage async reply is unreliable), connected
//      only once there is something to send.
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

  // 2) relay to the background over a Port, connected lazily: on the first event, and again
  //    when the page becomes visible or is shown from the back/forward cache. Safari refuses
  //    runtime.connect() ("Invalid call to runtime.connect(). Tab not found.") in tabs it has
  //    not registered: a prerendering page, a tab that is closing. That error is reported by
  //    Safari even when the call is wrapped in try/catch, so the guard is not to call it then:
  //    never while prerendering or after pagehide, and after a failure (a throw, or a port that
  //    disconnects at once) only after a backoff of 1 s doubling to 60 s. A small buffer keeps
  //    events until a port exists.
  var port = null;
  var buffer = [];
  // Disconnect-window buffer only. Kept small because events can carry ~16KB bodies.
  var MAX_BUFFER = 64;
  var failures = 0;
  var nextTry = 0;
  var leaving = false;
  var MIN_BACKOFF = 1000;
  var MAX_BACKOFF = 60000;

  function canConnect() {
    if (leaving || document.prerendering) return false;
    return Date.now() >= nextTry;
  }

  function failed() {
    port = null;
    failures++;
    nextTry = Date.now() + Math.min(MIN_BACKOFF * Math.pow(2, failures - 1), MAX_BACKOFF);
  }

  function connect() {
    if (port || !canConnect()) return;
    var p;
    try {
      p = api.runtime.connect({ name: "smcp-telemetry" });
    } catch (e) {
      failed();
      return;
    }
    if (!p) { failed(); return; }
    var openedAt = Date.now();
    port = p;
    p.onDisconnect.addListener(function () {
      void api.runtime.lastError; // read to clear "Unchecked runtime.lastError"
      if (port !== p) return;
      port = null;
      // Dropped straight away: the tab wasn't registered. Otherwise the background went to
      // sleep, which is normal; the next event reconnects without waiting.
      if (Date.now() - openedAt < 1000) failed(); else nextTry = 0;
    });
    failures = 0;
    nextTry = 0;
    flushBuffer();
  }

  function flushBuffer() {
    while (port && buffer.length) {
      var payload = buffer.shift();
      try { port.postMessage(payload); } catch (e) { buffer.unshift(payload); port = null; break; }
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

  // A page that becomes visible, finishes prerendering or is restored from the back/forward
  // cache is registered by then: try now, skipping any backoff, if events are waiting.
  function retrySoon() {
    if (port || leaving || !buffer.length) return;
    nextTry = 0;
    connect();
  }
  document.addEventListener("visibilitychange", function () {
    if (document.visibilityState === "visible") retrySoon();
  });
  document.addEventListener("prerenderingchange", retrySoon);
  window.addEventListener("pageshow", function () { leaving = false; retrySoon(); });
  window.addEventListener("pagehide", function () { leaving = true; });

  window.addEventListener("message", function (ev) {
    if (ev.source !== window) return;
    var d = ev.data;
    if (!d || d.__smcp !== true || !d.payload) return;
    relay(d.payload);
  });
})();
