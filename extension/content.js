// Isolated-world content script. Two jobs:
//   1) inject inject.js into the page's MAIN world (so it can wrap console/fetch/XHR),
//   2) relay the events that script postMessages back, up to the background SW via a
//      long-lived Port (Safari's one-shot sendMessage async reply is unreliable).
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;

  // 1) inject the page-context capture script as early as possible.
  try {
    var s = document.createElement("script");
    s.src = api.runtime.getURL("inject.js");
    s.async = false;
    (document.head || document.documentElement).appendChild(s);
    s.remove();
  } catch (e) {}

  // 2) relay to the background over a reconnecting Port.
  var port = null;
  function connect() {
    try {
      port = api.runtime.connect({ name: "smcp-telemetry" });
      port.onDisconnect.addListener(function () { port = null; });
    } catch (e) {
      port = null;
    }
  }
  connect();

  window.addEventListener("message", function (ev) {
    if (ev.source !== window) return;
    var d = ev.data;
    if (!d || d.__smcp !== true || !d.payload) return;
    if (!port) connect();
    try {
      port && port.postMessage(d.payload);
    } catch (e) {
      connect();
      try { port && port.postMessage(d.payload); } catch (_) {}
    }
  });
})();
