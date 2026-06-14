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
      // Tag with the owning session: the driver sets window.__smcpSession on tabs it controls,
      // so the bridge broker can route this event to the Claude session that owns the tab.
      if (window.__smcpSession) ev.session = window.__smcpSession;
      window.postMessage({ __smcp: true, payload: ev }, "*");
    } catch (e) {}
  };
  var now = function () { return Date.now(); };
  var clip = function (s, n) { s = String(s); return s.length > n ? s.slice(0, n) + "…" : s; };

  // ---- request/response detail helpers ----
  // Headers are captured RAW here; the native driver redacts sensitive ones at read time
  // (so its includeSecrets flag can opt back in). Bodies are only captured for JSON/text
  // responses and capped, so we never buffer images, binaries, or unbounded streams.
  var BODY_CAP = 16384; // 16KB
  var clipBody = function (s) {
    s = String(s);
    return s.length > BODY_CAP
      ? s.slice(0, BODY_CAP) + "…[truncated " + (s.length - BODY_CAP) + " bytes]"
      : s;
  };
  var shouldCaptureBody = function (contentType) {
    if (!contentType) return false;
    var c = contentType.toLowerCase();
    if (c.indexOf("text/event-stream") === 0) return false; // never drain an SSE stream
    return c.indexOf("application/json") === 0
        || c.indexOf("text/") === 0
        || c.indexOf("application/x-www-form-urlencoded") === 0
        || c.indexOf("+json") !== -1; // application/ld+json, etc.
  };
  var headersToObj = function (headers) { // Headers instance
    var o = {};
    try { headers.forEach(function (v, k) { o[k] = v; }); } catch (e) {}
    return o;
  };
  var rawHeadersToObj = function (raw) { // XHR getAllResponseHeaders() string
    var o = {};
    String(raw || "").trim().split(/[\r\n]+/).forEach(function (line) {
      var i = line.indexOf(":");
      if (i < 0) return;
      o[line.slice(0, i).trim()] = line.slice(i + 1).trim();
    });
    return o;
  };
  var reqBodyOf = function (body) { // best-effort, synchronous
    if (body == null) return undefined;
    if (typeof body === "string") return clipBody(body);
    if (typeof URLSearchParams !== "undefined" && body instanceof URLSearchParams) return clipBody(body.toString());
    if (typeof FormData !== "undefined" && body instanceof FormData) {
      var parts = [];
      try { body.forEach(function (v, k) { parts.push(k + "=" + (typeof v === "string" ? v : "[file]")); }); } catch (e) {}
      return clipBody(parts.join("&"));
    }
    return undefined; // Blob / ArrayBuffer / ReadableStream → skip
  };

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
      var reqHeaders = headersToObj(new Headers((init && init.headers) || (input && input.headers) || {}));
      var reqBody = reqBodyOf(init && init.body);
      return origFetch.apply(this, arguments).then(
        function (res) {
          var ev = { type: "network", kind: "fetch", method: method, url: clip(url, 1000),
                     status: res.status, ms: now() - start, ts: now(),
                     reqHeaders: reqHeaders, resHeaders: headersToObj(res.headers) };
          if (reqBody !== undefined) ev.reqBody = reqBody;
          var ct = "";
          try { ct = res.headers.get("content-type") || ""; } catch (e) {}
          if (shouldCaptureBody(ct)) {
            // Read a CLONE so the page's own res.body stream stays intact, and emit after
            // we've already returned `res` below — never delay the caller.
            try {
              res.clone().text().then(
                function (t) { ev.resBody = clipBody(t); ev.resSize = t.length; emit(ev); },
                function () { emit(ev); }
              );
            } catch (e) { emit(ev); }
          } else {
            emit(ev);
          }
          return res;
        },
        function (err) {
          var ev = { type: "network", kind: "fetch", method: method, url: clip(url, 1000),
                     status: 0, error: clip(String(err), 300), ms: now() - start, ts: now(),
                     reqHeaders: reqHeaders };
          if (reqBody !== undefined) ev.reqBody = reqBody;
          emit(ev);
          throw err;
        }
      );
    };
  }

  // ---- XMLHttpRequest ----
  var XHR = window.XMLHttpRequest;
  if (XHR) {
    var open = XHR.prototype.open;
    var setHeader = XHR.prototype.setRequestHeader;
    var send = XHR.prototype.send;
    XHR.prototype.open = function (method, url) {
      this.__smcp = { method: method, url: url, start: now(), reqHeaders: {} };
      // Attach the listener exactly once per XHR instance — reused XHRs (open+send
      // multiple times) would otherwise accumulate listeners and double-emit.
      if (!this.__smcpHooked) {
        this.__smcpHooked = true;
        this.addEventListener("loadend", function () {
          if (!this.__smcp) return;
          var ev = { type: "network", kind: "xhr", method: this.__smcp.method,
                     url: clip(String(this.__smcp.url), 1000), status: this.status,
                     ms: now() - this.__smcp.start, ts: now(),
                     reqHeaders: this.__smcp.reqHeaders,
                     resHeaders: rawHeadersToObj(this.getAllResponseHeaders()) };
          if (this.__smcp.reqBody !== undefined) ev.reqBody = this.__smcp.reqBody;
          var ct = "";
          try { ct = (this.getResponseHeader && this.getResponseHeader("content-type")) || ""; } catch (e) {}
          if (shouldCaptureBody(ct) && (this.responseType === "" || this.responseType === "text")) {
            try { ev.resBody = clipBody(this.responseText); ev.resSize = (this.responseText || "").length; } catch (e) {}
          }
          emit(ev);
        });
      }
      return open.apply(this, arguments);
    };
    XHR.prototype.setRequestHeader = function (k, v) {
      try { if (this.__smcp) this.__smcp.reqHeaders[k] = v; } catch (e) {}
      return setHeader.apply(this, arguments);
    };
    XHR.prototype.send = function (body) {
      try { if (this.__smcp) this.__smcp.reqBody = reqBodyOf(body); } catch (e) {}
      return send.apply(this, arguments);
    };
  }
})();
