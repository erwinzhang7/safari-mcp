// Status panel for the Safari MCP extension. No Anthropic API, no chat — the extension's
// only job is to capture console/network on allowed sites and stream it to the native
// driver over the local WebSocket bridge. This popup reports that pipeline's health:
//   1) is the native driver's bridge reachable,
//   2) is capture active on the current tab, and how many events it has seen,
// and holds the driver's auto/local switch (relayed through the background to the driver).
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
    modeSeg: document.getElementById("modeSeg"),
    modeAuto: document.getElementById("modeAuto"),
    modeLocal: document.getElementById("modeLocal"),
    modeInfo: document.getElementById("modeInfo"),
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

  // ---- Driver mode (auto / local). The background relays getMode / setMode to whichever
  // process owns the bridge; see ModeBridge.swift in the driver.

  function ask(msg) {
    return new Promise(function (res) {
      try {
        if (typeof browser !== "undefined") {
          browser.runtime.sendMessage(msg).then(res, function () { res(null); });
        } else {
          chrome.runtime.sendMessage(msg, function (r) { void chrome.runtime.lastError; res(r || null); });
        }
      } catch (e) { res(null); }
    });
  }

  function esc(t) {
    return String(t).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; });
  }

  var CLI = "<code>safari-mcp mode auto</code> or <code>safari-mcp mode local</code>";
  var modeState = { current: null, busy: false };

  function setSeg(mode, enabled, locked) {
    [["auto", els.modeAuto], ["local", els.modeLocal]].forEach(function (pair) {
      var on = pair[0] === mode;
      pair[1].className = on ? "on" : "";
      pair[1].setAttribute("aria-checked", on ? "true" : "false");
      pair[1].disabled = !enabled;
    });
    els.modeSeg.className = "seg" + (locked ? " locked" : "");
  }

  function hostText(h) {
    if (!h) return "";
    var who = h.role === "server" ? "the shared server"
      : h.role === "stdio" ? "a local session"
      : h.role || "a driver";
    return who + (h.pid ? " (pid " + h.pid + ")" : "");
  }

  // r: the background's answer to getMode. note: optional extra line (after a switch).
  function renderMode(r, note) {
    var extra = note ? "<br>" + note : "";
    if (!r || r.error) {
      modeState.current = null;
      setSeg(null, false, false);
      els.modeInfo.innerHTML = "Can't reach the extension background" + (r && r.error ? " (" + esc(r.error) + ")" : "") + ". From Terminal: " + CLI + "." + extra;
      return;
    }
    if (r.bridge === false) {
      modeState.current = null;
      setSeg(null, false, false);
      els.modeInfo.innerHTML = "<span class=\"warn\">Driver not running</span>, so the switch is unavailable here. From Terminal: " + CLI + "." + extra;
      return;
    }
    var m = r.reply;
    if (!m || m.type !== "mode") {
      modeState.current = null;
      setSeg(null, false, false);
      els.modeInfo.innerHTML = "The running driver is too old to switch from here. From Terminal: " + CLI + "." + extra;
      return;
    }
    modeState.current = m.mode;
    var what = m.mode === "auto" ? "<b>Auto</b>: every Claude session uses one shared server."
      : m.mode === "local" ? "<b>Local</b>: every Claude session runs its own driver."
      : "<b>" + esc(m.mode) + "</b>";
    var server = "Shared server " + (m.serverRunning ? "running" : "not running") + ". Answered by " + hostText(m.host) + ", v" + esc(m.version || "?") + ".";
    if (m.locked) {
      setSeg(m.mode, false, true);
      els.modeInfo.innerHTML = what + "<br><span class=\"warn\">Read-only:</span> <code>SAFARI_MCP_MODE=" + esc(m.envValue || m.mode)
        + "</code> is set in the driver's environment and overrides this switch"
        + (m.fileMode ? " (the mode file says " + esc(m.fileMode) + ")" : "")
        + ". Remove it from the MCP server's env to use the switch.<br>" + server + extra;
      return;
    }
    setSeg(m.mode, !modeState.busy, false);
    els.modeInfo.innerHTML = what + " Applies to sessions started after a switch.<br>" + server + extra;
  }

  function refreshMode(note) {
    return ask({ smcp: "getMode" }).then(function (r) { renderMode(r, note); return r; });
  }

  function remember(target) {
    try { if (api.storage && api.storage.local) api.storage.local.set({ lastModeSwitch: { mode: target, at: Date.now() } }); } catch (e) {}
  }

  function recentSwitchNote() {
    return new Promise(function (res) {
      try {
        if (!api.storage || !api.storage.local) return res("");
        api.storage.local.get(["lastModeSwitch"], function (v) {
          var s = v && v.lastModeSwitch;
          if (!s || Date.now() - s.at > 10 * 60 * 1000) return res("");
          var t = new Date(s.at).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
          res("You switched to " + esc(s.mode) + " at " + t + ".");
        });
      } catch (e) { res(""); }
    });
  }

  function switchTo(target) {
    if (modeState.busy || !modeState.current || target === modeState.current) return;
    modeState.busy = true;
    setSeg(target, false, false);
    els.modeInfo.innerHTML = "Switching to <b>" + target + "</b>…";
    ask({ smcp: "setMode", mode: target }).then(function (r) {
      var m = r && r.reply;
      if (!m || m.type !== "modeSet" || !m.ok) {
        modeState.busy = false;
        var why = (m && m.error) || (r && r.error) || (r && r.bridge === false ? "driver not running" : "no answer from the driver");
        return refreshMode("<span class=\"warn\">Switch failed:</span> " + esc(why));
      }
      remember(target);
      // The driver switches after replying. Poll until it reports the new mode; switching to
      // local stops the shared server, which may have been the one answering.
      var tries = 0;
      var wait = (m.delayMs || 500) + 700;
      (function poll() {
        setTimeout(function () {
          ask({ smcp: "getMode" }).then(function (g) {
            tries++;
            var gm = g && g.reply;
            if (gm && gm.type === "mode" && gm.mode === target) {
              modeState.busy = false;
              var after = target === "local"
                ? "Switched. Sessions on the shared server fall back to in-process."
                : "Switched. New sessions use the shared server.";
              return renderMode(g, after);
            }
            if (g && g.bridge === false && target === "local") {
              modeState.busy = false;
              return renderMode(g, "Switched to local: the shared server stopped, and the next tool call starts an in-process driver.");
            }
            if (tries >= 10) {
              modeState.busy = false;
              return renderMode(g, "<span class=\"warn\">The driver has not reported " + target + " yet.</span> Check with <code>safari-mcp mode</code>.");
            }
            wait = 800;
            poll();
          });
        }, wait);
      })();
    });
  }

  els.modeAuto.addEventListener("click", function () { switchTo("auto"); });
  els.modeLocal.addEventListener("click", function () { switchTo("local"); });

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
    recentSwitchNote().then(function (note) { refreshMode(note); });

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
