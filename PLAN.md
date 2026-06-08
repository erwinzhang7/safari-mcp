# Safari MCP — Plan (revised after research)

A Safari equivalent of "Claude in Chrome": an MCP server + Safari Web Extension that lets
Claude Code drive Safari (read pages, click, type, screenshot, etc.).

> **This revises the original plan.** Verified research (`RESEARCH.md`) invalidated two
> core assumptions: Safari's `connectNative` is *not* a Chrome-style bidirectional port,
> and a sandboxed extension *cannot* open a plain `/tmp` unix socket. The design below
> accounts for both. The original (pre-research) plan is preserved in git history.

## What changed and why

| Original assumption | Reality (see RESEARCH.md) | Consequence |
|---|---|---|
| `connectNative` = long-lived JS↔native port | Safari: app→JS push only; JS→native is one-shot `sendNativeMessage` | Server-push needs **long-poll** or the containing app |
| Node↔Swift over a `/tmp` unix socket | Sandbox blocks unix sockets unless in an **App Group container**; our unsigned Node peer may still be refused | Native bridge carries **real, untested sandbox risk** |
| One bridge choice up front | A localhost **WebSocket** from the SW sidesteps the sandbox entirely | Build a **transport seam**; support both |

## Architecture: a transport-agnostic core with two bridges

The 90% that matters — the MCP tool layer and the in-page DOM automation — is **identical
regardless of transport**. We isolate the transport behind a seam and implement two:

```
                          ┌──────────────────────── shared core (bridge-agnostic) ─────────────────────────┐
Claude Code ──stdio(MCP)──▶ Node MCP server ──▶ Transport ┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄ Transport ──▶ background.js ──Port──▶ content.js ──▶ page
                          │  (tools/*.ts)        (server side)                          (SW side)            (executor)   (DOM ops)        │
                          └────────────────────────────────────────────────────────────────────────────────────────────────────────────┘
                                                         ▲                                    ▲
                                          ┌──────────────┴───────────────┐      ┌─────────────┴──────────────┐
                                 Bridge B │ WebSocket (ws://127.0.0.1)   │      │ Native messaging (sendNative │ Bridge A
                                 (self-   │ SW connects out; Node = WS   │      │ Message long-poll → Swift    │ (user's
                                  testable)│ server. network.client ent. │      │ handler → unix sock in App   │  choice)
                                          └──────────────────────────────┘      │ Group container → Node)      │
                                                                                └──────────────────────────────┘
```

- **Bridge B — WebSocket** (primary for self-verification): the SW opens
  `ws://127.0.0.1:<port>`; Node runs the WS server. Needs `com.apple.security.network.client`
  on the extension. No Swift, no App Groups. **I can test the whole pipeline end-to-end
  with this** using a headless WS client, so everything except Safari-specific behavior is
  verified before you ever touch Xcode.
- **Bridge A — Native messaging** (what you asked for): SW runs a **long-poll** loop —
  `sendNativeMessage({type:"dequeue"})`; the **Swift handler** forwards each call over a
  unix socket in the **App Group container** to Node, which holds the response until a
  command is queued (or a timeout). Results flow back the same way. Stateless handler, so
  the non-persistent SW and short-lived handler are both fine. **Carries the unverified
  sandbox risk** (Node is an unsigned peer) — only testable inside the real `.appex`.

**Recommendation:** ship **Bridge B (WebSocket)** as the default and keep Bridge A behind
the seam. Given the research, WebSocket is simpler, has no sandbox-socket uncertainty, and
the "open port" objection doesn't apply (the *SW* dials out to loopback; no web page is
involved). We build both; you decide which to enable after testing.

## Protocol (transport-independent)

Newline-delimited JSON, identical over WS and over the native/socket hop:

```ts
// Command (server → SW)
{ id: string, kind: "navigate"|"click"|"type"|"getPageText"|"screenshot"|..., tabId?: number, args: {...} }
// Result (SW → server)
{ id: string, ok: true, data: {...} } | { id: string, ok: false, error: string }
// Event (SW → server, unsolicited): { event: "...", ... }
```

Node owns id↔promise correlation + timeouts. The SW owns the command queue / Port relay to
the content script. The Swift handler (Bridge A only) is a **pure stateless forwarder**.

## Repo layout

```
safari-mcp/
├── mcp-server/                 # TypeScript / Node — Claude Code connects here
│   └── src/
│       ├── index.ts            # McpServer + stdio, registers tools
│       ├── protocol.ts         # Command/Result/Event types + framing
│       ├── transport/
│       │   ├── types.ts        # Transport interface (send command, await result, events)
│       │   ├── websocket.ts    # Bridge B server
│       │   └── socket.ts       # Bridge A server (unix socket in App Group container)
│       ├── bridge.ts           # id↔promise correlation, timeouts, queueing
│       └── tools/              # navigate, click, type, getPageText, readPage, screenshot, tabs, ...
├── extension/                  # MV3 Safari web extension (source; converter ingests this)
│   ├── manifest.json
│   ├── background.js           # bundled SW: transport + command executor + Port relay
│   ├── content.js              # DOM ops, element resolution, a11y snapshot, synthetic input
│   ├── transport-ws.js         # Bridge B client
│   ├── transport-native.js     # Bridge A client (long-poll sendNativeMessage)
│   └── Resources/              # icons
├── spike/                      # standalone Swift socket spike (swiftc, runnable WITHOUT Xcode)
└── SafariMCPApp/               # generated Xcode project (converter output) + custom handler/entitlements
```

## Tool surface (ship in waves)

- **Wave 1 (proves the pipe):** `tabs_list`, `navigate`, `get_page_text`
- **Wave 2 (interaction):** `read_page` (a11y/DOM snapshot w/ stable refs), `find`, `click`, `type`, `form_input`
- **Wave 3 (observability):** `screenshot` (`captureVisibleTab`), `read_console`, `tabs_create`/`close`
- Defer `read_network` (Safari `webRequest` is limited — verify before promising).

## Build order (revised)

1. ✅ Scaffold + research.
2. **MCP server core** (protocol, transport seam, bridge, tools) — self-test with a mock client.
3. **Extension core** — manifest + content.js + background executor + Port relay.
4. **Bridge B (WebSocket)** both ends — **end-to-end self-test** with a headless WS driver.
5. **Bridge A (native)** — Swift handler + `transport-native.js` + the **swiftc socket spike** (I run the spike to prove the socket protocol; the *sandboxed* case needs you).
6. **Xcode project** via converter + App Group entitlements + build attempt.
7. Docs + Claude Code MCP registration.

## What only you can test (I'll flag each as I reach it)

- Enabling the unsigned extension (Develop → Allow Unsigned Extensions; resets per launch).
- Granting Safari's per-site host-access prompts (nothing automates this away).
- **The Bridge A sandbox question**: whether the `.appex` may connect to Node's unsigned
  socket in the App Group container. (Bridge B avoids this.)
- Anything needing your Apple Developer signing identity (stable dev install, notarization).

## Top risks

1. **Bridge A sandbox / cross-team socket refusal** — unverified; Bridge B is the hedge.
2. Per-site permission prompts gate *everything* — design tolerates "not yet granted".
3. Non-persistent SW loses state — persist to `storage`, re-hydrate on wake.
4. Safari async `sendResponse` is buggy — use Port messaging (done in core).
5. `captureVisibleTab` / large DOM vs. message-size limits — chunk or use shared container.
