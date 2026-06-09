// Page-context (MAIN world) capture. Injected by content.js so it runs in the page's own
// world, where it can wrap console.*, fetch, and XHR. Captured events are posted to the
// isolated content script via window.postMessage; it forwards them to the background SW,
// which streams them to the native driver's WebSocket bridge.
(function () {
  if (window.__smcpInjected) return;
  window.__smcpInjected = true;

  // Recent errors + running counts are kept on window for the popup to read synchronously
  // (the popup uses scripting.executeScript in the MAIN world to fetch these).
  window.__smcpErrors = window.__smcpErrors || [];
  window.__smcpStats = window.__smcpStats || { console: 0, network: 0 };
  var recordError = function (text) {
    try {
      window.__smcpErrors.push(text);
      if (window.__smcpErrors.length > 50) window.__smcpErrors.shift();
    } catch (e) {}
  };

  var emit = function (ev) {
    try {
      if (ev.type === "console") {
        window.__smcpStats.console++;
        if (ev.level === "error") recordError(ev.text);
      } else if (ev.type === "network") {
        window.__smcpStats.network++;
      }
      window.postMessage({ __smcp: true, payload: ev }, "*");
    } catch (e) {}
  };
  var now = function () { return Date.now(); };
  var clip = function (s, n) { s = String(s); return s.length > n ? s.slice(0, n) + "…" : s; };

  // ---- console.* ----
  ["log", "info", "warn", "error", "debug"].forEach(function (level) {
    var orig = console[level];
    if (typeof orig !== "function") return;
    console[level] = function () {
      try {
        var parts = Array.prototype.map.call(arguments, function (a) {
          if (typeof a === "string") return a;
          try { return JSON.stringify(a); } catch (e) { return String(a); }
        });
        emit({ type: "console", level: level, text: clip(parts.join(" "), 4000),
               url: location.href, ts: now() });
      } catch (e) {}
      return orig.apply(console, arguments);
    };
  });

  // ---- uncaught errors / rejections ----
  window.addEventListener("error", function (e) {
    var where = e.filename ? " @ " + e.filename + ":" + e.lineno + ":" + e.colno : "";
    emit({ type: "console", level: "error",
           text: clip("Uncaught " + (e.message || "error") + where, 4000),
           url: location.href, ts: now() });
  });
  window.addEventListener("unhandledrejection", function (e) {
    var r = e.reason, msg;
    try { msg = typeof r === "string" ? r : (r && r.message) || JSON.stringify(r); }
    catch (_) { msg = String(r); }
    emit({ type: "console", level: "error",
           text: clip("Unhandled promise rejection: " + msg, 4000),
           url: location.href, ts: now() });
  });

  // ---- fetch ----
  var origFetch = window.fetch;
  if (typeof origFetch === "function") {
    window.fetch = function (input, init) {
      var start = now();
      var method = (init && init.method) || (input && input.method) || "GET";
      var url = typeof input === "string" ? input : (input && input.url) || String(input);
      return origFetch.apply(this, arguments).then(
        function (res) {
          emit({ type: "network", kind: "fetch", method: method, url: clip(url, 1000),
                 status: res.status, ms: now() - start, ts: now() });
          return res;
        },
        function (err) {
          emit({ type: "network", kind: "fetch", method: method, url: clip(url, 1000),
                 status: 0, error: clip(String(err), 300), ms: now() - start, ts: now() });
          throw err;
        }
      );
    };
  }

  // ---- XMLHttpRequest ----
  var XHR = window.XMLHttpRequest;
  if (XHR) {
    var open = XHR.prototype.open;
    XHR.prototype.open = function (method, url) {
      this.__smcp = { method: method, url: url, start: now() };
      // Attach the listener exactly once per XHR instance — reused XHRs (open+send
      // multiple times) would otherwise accumulate listeners and double-emit.
      if (!this.__smcpHooked) {
        this.__smcpHooked = true;
        this.addEventListener("loadend", function () {
          if (!this.__smcp) return;
          emit({ type: "network", kind: "xhr", method: this.__smcp.method,
                 url: clip(String(this.__smcp.url), 1000), status: this.status,
                 ms: now() - this.__smcp.start, ts: now() });
        });
      }
      return open.apply(this, arguments);
    };
  }
})();
