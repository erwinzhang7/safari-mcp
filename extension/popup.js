// Status panel for the Safari MCP extension. No Anthropic API, no chat — the extension's
// only job is to capture console/network on allowed sites and stream it to the native
// driver over the local WebSocket bridge. This popup just reports that pipeline's health:
//   1) is the native driver's bridge reachable,
//   2) is capture active on the current tab, and how many events it has seen.
// Vanilla JS, no dependencies.
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;
  var BRIDGE_URL = "ws://127.0.0.1:8787"; // must match background.js / the driver

  var els = {
    ver: document.getElementById("ver"),
    bridgeDot: document.getElementById("bridgeDot"),
    bridgeSub: document.getElementById("bridgeSub"),
    bridgeVal: document.getElementById("bridgeVal"),
    captureDot: document.getElementById("captureDot"),
    siteSub: document.getElementById("siteSub"),
    consoleN: document.getElementById("consoleN"),
    networkN: document.getElementById("networkN"),
    hint: document.getElementById("hint"),
    permSite: document.getElementById("permSite"),
    permState: document.getElementById("permState"),
    permBtn: document.getElementById("permBtn"),
    allowList: document.getElementById("allowList"),
  };

  var curOrigin = "";

  function renderPerms(origins) {
    var allowed = origins.indexOf(curOrigin) >= 0;
    els.permState.textContent = curOrigin ? (allowed ? "allowed" : "not allowed") : "";
    els.permBtn.textContent = allowed ? "Revoke" : "Allow";
    els.permBtn.className = "btn " + (allowed ? "revoke" : "allow");
    els.permBtn.disabled = !curOrigin;
    // Allowed-sites list with per-row revoke.
    els.allowList.innerHTML = "";
    if (!origins.length) {
      els.allowList.innerHTML = '<div class="empty">None yet.</div>';
    } else {
      origins.forEach(function (o) {
        var row = document.createElement("div"); row.className = "allowItem";
        var s = document.createElement("span"); s.className = "o"; s.textContent = o;
        var b = document.createElement("button"); b.textContent = "revoke";
        b.addEventListener("click", function () { api.runtime.sendMessage({ smcp: "revoke", origin: o }); });
        row.appendChild(s); row.appendChild(b); els.allowList.appendChild(row);
      });
    }
  }

  function refreshPerms() {
    api.runtime.sendMessage({ smcp: "getAllowed" }, function (resp) {
      renderPerms((resp && resp.origins) || []);
      // The background knows about all driver ports; trust it for bridge status.
      if (resp && typeof resp.bridge === "boolean") bridgeState(resp.bridge);
    });
  }

  function getActiveTab() {
    return new Promise(function (res) {
      api.tabs.query({ active: true, currentWindow: true }, function (tabs) {
        res(tabs && tabs[0] ? tabs[0] : null);
      });
    });
  }

  // Read the capture state the page-context script (inject.js) keeps on window. Returns
  // null when the script isn't present (e.g. capture not granted / page not reloaded yet),
  // which is distinct from "present but zero events".
  function getCaptureState(tabId) {
    return new Promise(function (res) {
      try {
        api.scripting.executeScript(
          { target: { tabId: tabId }, world: "MAIN", func: function () {
              if (!window.__smcpInjected) return null;
              var s = window.__smcpStats || { console: 0, network: 0 };
              return { console: s.console || 0, network: s.network || 0 };
          } },
          function (results) {
            if (api.runtime.lastError || !results || !results[0]) return res(null);
            res(results[0].result);
          }
        );
      } catch (e) { res(null); }
    });
  }

  function setHint(html) { els.hint.innerHTML = html; }

  // bridge probe: a successful WS open means the native driver is running.
  function probeBridge() {
    try {
      var ws = new WebSocket(BRIDGE_URL);
      var settled = false;
      var done = function (ok) {
        if (settled) return; settled = true;
        try { ws.close(); } catch (_) {}
        bridgeState(ok);
      };
      ws.onopen = function () { done(true); };
      ws.onerror = function () { done(false); };
      setTimeout(function () { done(false); }, 1500);
    } catch (e) { bridgeState(false); }
  }

  function bridgeState(ok) {
    view.bridge = ok;
    els.bridgeDot.className = "dot" + (ok ? " ok" : "");
    els.bridgeSub.textContent = ok ? "connected — driver is running" : "offline — start the MCP driver";
    els.bridgeVal.textContent = ok ? "127.0.0.1:8787" : "";
    refreshHint();
  }

  var view = { bridge: null, capture: undefined, host: "" };

  function refreshHint() {
    if (view.bridge === false) {
      setHint("The driver isn't running. It starts automatically when <b>Claude Code</b> uses the <code>safari</code> MCP server.");
    } else if (view.capture === null) {
      setHint("Capture isn't active here yet. Click the toolbar icon ▸ <b>Always Allow on This Website</b>, then reload the page.");
    } else if (view.capture) {
      setHint("Streaming console & network from <b>" + (view.host || "this site") + "</b> to the driver.");
    } else {
      setHint("");
    }
  }

  (async function init() {
    try { els.ver.textContent = "v" + (api.runtime.getManifest().version || ""); } catch (e) {}

    var tab = await getActiveTab();
    var host = "";
    if (tab && tab.url) {
      try { host = new URL(tab.url).host; curOrigin = new URL(tab.url).origin; } catch (e) {}
    }
    view.host = host;

    // Site-permission UI.
    els.permSite.textContent = host || "this site";
    els.permBtn.addEventListener("click", function () {
      if (!curOrigin) return;
      var allowing = els.permBtn.textContent === "Allow";
      api.runtime.sendMessage({ smcp: allowing ? "grant" : "revoke", origin: curOrigin });
    });
    // Live updates when the driver pushes a new allowlist.
    api.runtime.onMessage.addListener(function (m) {
      if (m && m.smcp === "allowlist") renderPerms(m.origins || []);
    });
    refreshPerms();

    probeBridge(); // async — updates the bridge row + hint when it resolves

    if (tab && /^https?:|^file:/.test(tab.url || "")) {
      var cap = await getCaptureState(tab.id);
      view.capture = cap; // object | null
      if (cap) {
        els.captureDot.className = "dot ok";
        els.siteSub.textContent = host || "active";
        els.consoleN.textContent = cap.console;
        els.networkN.textContent = cap.network;
      } else {
        els.captureDot.className = "dot warn";
        els.siteSub.textContent = host ? "not active on " + host : "not active — reload page";
      }
    } else {
      view.capture = false;
      els.captureDot.className = "dot";
      els.siteSub.textContent = "not available on this page";
    }

    refreshHint();
  })();
})();
