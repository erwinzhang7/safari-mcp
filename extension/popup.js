// In-browser Claude, scoped to the current site. Talks to the Anthropic API directly from
// the extension (no server) using the direct-browser-access header. The API key lives only
// in this extension's local storage. Vanilla JS, no dependencies.
(function () {
  var api = typeof browser !== "undefined" ? browser : chrome;

  var els = {
    log: document.getElementById("log"),
    input: document.getElementById("input"),
    send: document.getElementById("send"),
    settings: document.getElementById("settings"),
    settingsBtn: document.getElementById("settingsBtn"),
    saveSettings: document.getElementById("saveSettings"),
    clearBtn: document.getElementById("clearBtn"),
    apiKey: document.getElementById("apiKey"),
    model: document.getElementById("model"),
    includePage: document.getElementById("includePage"),
    includeConsole: document.getElementById("includeConsole"),
    siteTitle: document.getElementById("siteTitle"),
    bridgeDot: document.getElementById("bridgeDot"),
  };

  var state = { apiKey: "", model: "claude-sonnet-4-6", messages: [], tab: null, busy: false };

  // ---- persistence ----
  function load() {
    return new Promise(function (res) {
      api.storage.local.get(["apiKey", "model"], function (v) {
        state.apiKey = v.apiKey || "";
        state.model = v.model || "claude-sonnet-4-6";
        els.apiKey.value = state.apiKey;
        els.model.value = state.model;
        res();
      });
    });
  }
  function save() {
    state.apiKey = els.apiKey.value.trim();
    state.model = els.model.value;
    api.storage.local.set({ apiKey: state.apiKey, model: state.model });
    els.settings.classList.remove("open");
    addSystem(state.apiKey ? "Settings saved." : "API key cleared.");
  }

  // ---- UI helpers ----
  function addMsg(role, text) {
    var div = document.createElement("div");
    div.className = "msg " + role;
    div.textContent = text;
    els.log.appendChild(div);
    els.log.scrollTop = els.log.scrollHeight;
    return div;
  }
  function addSystem(t) { addMsg("system", t); }

  // ---- active tab + page context ----
  function getActiveTab() {
    return new Promise(function (res) {
      api.tabs.query({ active: true, currentWindow: true }, function (tabs) {
        res(tabs && tabs[0] ? tabs[0] : null);
      });
    });
  }
  function getPageText(tabId) {
    return new Promise(function (res) {
      try {
        api.scripting.executeScript(
          { target: { tabId: tabId }, func: function () {
              return { title: document.title, url: location.href,
                       text: (document.body ? document.body.innerText : "").slice(0, 8000) };
          } },
          function (results) {
            if (api.runtime.lastError || !results || !results[0]) return res(null);
            res(results[0].result);
          }
        );
      } catch (e) { res(null); }
    });
  }
  function getConsoleErrors(tabId) {
    return new Promise(function (res) {
      try {
        api.scripting.executeScript(
          { target: { tabId: tabId }, world: "MAIN", func: function () {
              // null (not []) signals "capture not present on this tab" vs. "no errors".
              return Array.isArray(window.__smcpErrors) ? window.__smcpErrors.slice(-20) : null;
          } },
          function (results) {
            if (api.runtime.lastError || !results || !results[0]) return res(null);
            res(results[0].result);
          }
        );
      } catch (e) { res([]); }
    });
  }

  // ---- Anthropic call ----
  async function ask(userText) {
    if (!state.apiKey) {
      addMsg("error", "Set your Anthropic API key first (⚙).");
      els.settings.classList.add("open");
      return;
    }
    state.busy = true; els.send.disabled = true;
    addMsg("user", userText);
    // Don't commit to history until we get a good reply. Otherwise a failed request leaves
    // an orphan user turn and the API rejects every later request (roles must alternate).
    var sendMessages = state.messages.concat([{ role: "user", content: userText }]);

    var systemParts = ["You are Claude, embedded in a Safari extension, helping the user with the web page they're viewing. Be concise."];
    if (state.tab) systemParts.push("Current page: " + (state.tab.title || "") + " — " + (state.tab.url || ""));

    if (els.includePage.checked && state.tab) {
      var ctx = await getPageText(state.tab.id);
      if (ctx && ctx.text) systemParts.push("Page text (truncated):\n" + ctx.text);
    }
    if (els.includeConsole.checked && state.tab) {
      var errs = await getConsoleErrors(state.tab.id);
      if (errs === null) addSystem("Console capture not active on this tab — reload the page to enable it.");
      else if (errs.length) systemParts.push("Recent console errors:\n" + errs.join("\n"));
    }

    var thinking = addMsg("assistant", "…");
    try {
      var resp = await fetch("https://api.anthropic.com/v1/messages", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          "x-api-key": state.apiKey,
          "anthropic-version": "2023-06-01",
          "anthropic-dangerous-direct-browser-access": "true",
        },
        body: JSON.stringify({
          model: state.model,
          max_tokens: 1024,
          system: systemParts.join("\n\n"),
          messages: sendMessages,
        }),
      });
      if (!resp.ok) {
        var errText = await resp.text();
        thinking.remove();
        addMsg("error", "API error " + resp.status + ": " + errText.slice(0, 400));
      } else {
        var data = await resp.json();
        var text = (data.content || []).filter(function (b) { return b.type === "text"; })
          .map(function (b) { return b.text; }).join("\n").trim();
        if (text) {
          thinking.textContent = text;
          // Commit both turns only on a real reply, keeping roles strictly alternating.
          state.messages = sendMessages.concat([{ role: "assistant", content: text }]);
        } else {
          thinking.textContent = "(empty response)";
          // Leave history untouched so the next request stays valid.
        }
      }
    } catch (e) {
      thinking.remove();
      addMsg("error", "Request failed: " + String(e) +
        "\n(If this is a CORS/network error, the extension target needs the network.client entitlement and an ATS exception for api.anthropic.com.)");
    } finally {
      state.busy = false; els.send.disabled = false; els.input.focus();
    }
  }

  // ---- events ----
  function autosize() { els.input.style.height = "auto"; els.input.style.height = Math.min(els.input.scrollHeight, 120) + "px"; }
  function submit() {
    var t = els.input.value.trim();
    if (!t || state.busy) return;
    els.input.value = ""; autosize();
    ask(t);
  }

  els.send.addEventListener("click", submit);
  els.input.addEventListener("input", autosize);
  els.input.addEventListener("keydown", function (e) {
    if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); submit(); }
  });
  els.settingsBtn.addEventListener("click", function () { els.settings.classList.toggle("open"); });
  els.saveSettings.addEventListener("click", save);
  els.clearBtn.addEventListener("click", function () {
    state.messages = []; els.log.innerHTML = ""; addSystem("Conversation cleared.");
  });

  // ---- init ----
  (async function init() {
    await load();
    state.tab = await getActiveTab();
    if (state.tab) {
      var host = "";
      try { host = new URL(state.tab.url).host; } catch (e) {}
      els.siteTitle.textContent = host || "Claude for this site";
      els.siteTitle.title = state.tab.url || "";
    }
    // bridge status: a successful WS open means the native driver is running.
    try {
      var probe = new WebSocket("ws://127.0.0.1:8787");
      probe.onopen = function () { els.bridgeDot.classList.add("on"); els.bridgeDot.title = "driver bridge connected"; probe.close(); };
      probe.onerror = function () { els.bridgeDot.title = "driver bridge offline"; };
    } catch (e) {}
    if (!state.apiKey) { addSystem("Welcome. Add your Anthropic API key via ⚙ to start."); els.settings.classList.add("open"); }
    else { addSystem("Ask Claude about " + (els.siteTitle.textContent) + "."); }
    els.input.focus();
  })();
})();
