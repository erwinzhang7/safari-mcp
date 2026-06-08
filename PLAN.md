# Safari MCP — Plan

A Safari equivalent of "Claude in Chrome": an MCP server + Safari Web Extension that
lets Claude Code drive Safari (read pages, click, type, screenshot, etc.).

**Decisions locked in:**
- Bridge: **native messaging** (via the containing app's `SafariWebExtensionHandler`)
- MCP server stack: **TypeScript / Node**
- Status: planning only (no code yet)

---

## Up front: "native messaging" in Safari is not Chrome's native messaging

Safari does **not** support Chrome-style standalone native messaging hosts (a
`com.example.host.json` manifest in a well-known dir pointing at a binary). In Safari,
`browser.runtime.sendNativeMessage` / `connectNative` route **into your containing app's
`SafariWebExtensionHandler`** (an `NSExtension` Safari spawns). The "application
identifier" arg is effectively ignored — messages always go to your app's handler.

Consequence that shapes the whole design: the Node MCP server is a **separate process**
from the Swift handler, so we still need a local IPC hop between Swift and Node. The
bridge is really two hops:

```
Claude Code ──stdio──> Node MCP server ──unix socket──> Swift handler ──native port──> extension bg ──> content script ──> page
                                          (we build this)   (Apple's channel)
```

Native messaging buys Apple's sanctioned browser↔app channel and App-Store-friendliness,
at the cost of writing the Swift handler **and** the Swift↔Node socket. (Pure-WebSocket
would skip Swift entirely, but opens a localhost port the page connects to — which is
what we're avoiding.)

## Critical subtlety: use `connectNative`, not `sendNativeMessage`

`sendNativeMessage` is one-shot request/response and spawns a fresh, short-lived handler
per call — useless for a server that needs to **push** commands into the browser. Use
**`browser.runtime.connectNative(...)`**: a long-lived port that keeps the handler alive
for the port's lifetime. The extension opens the port once on startup; commands flow both
directions over it. Build around this from day one.

---

## Architecture / data path

```
┌─────────────┐  stdio (MCP)   ┌──────────────────┐  unix domain socket  ┌──────────────────────────┐  native port   ┌──────────────┐
│ Claude Code │ ─────────────> │ Node MCP server  │ <──────────────────> │ SafariWebExtensionHandler │ <───────────> │ background.js │
│             │ <───────────── │ (tools + bridge) │ /tmp/safari-mcp.sock │  (Swift, in the app)      │ connectNative  │              │
└─────────────┘                └──────────────────┘                      └──────────────────────────┘                └──────┬───────┘
                                                                                                                             │ tabs.sendMessage
                                                                                                                      ┌──────▼───────┐
                                                                                                                      │  content.js  │ → DOM/page
                                                                                                                      └──────────────┘
```

Every tool call gets a correlation `id`; responses match back to the pending promise at
the Node layer. All four hops are async → an id-keyed pending-request map (with timeouts)
is mandatory.

## Components & files

```
safari-mcp/
├── mcp-server/                        # TypeScript / Node
│   ├── src/
│   │   ├── index.ts                   # MCP stdio server (@modelcontextprotocol/sdk), registers tools
│   │   ├── bridge.ts                  # unix-socket server; framing + id→promise correlation, timeouts, reconnect
│   │   ├── protocol.ts                # shared message types (Command/Result/Event)
│   │   └── tools/
│   │       ├── navigate.ts  click.ts  type.ts  screenshot.ts
│   │       ├── getPageText.ts  readPage.ts  find.ts
│   │       └── tabs.ts  console.ts
│   ├── package.json   tsconfig.json
│
└── SafariMCPApp/                       # Xcode project (the mandatory containing macOS app)
    ├── App/                            # minimal SwiftUI: status + "enable in Safari" + socket health
    └── Extension/                      # the Safari Web Extension target
        ├── manifest.json               # MV3
        ├── background.js               # connectNative port ⇄ relay; routes commands to tabs; pushes events
        ├── content.js                  # DOM reads, element resolution, synthetic input, a11y snapshot
        ├── Resources/ (icons etc.)
        └── SafariWebExtensionHandler.swift  # native port endpoint ⇄ unix-socket client to Node
```

## The Swift handler is where most of the new risk lives

`SafariWebExtensionHandler` responsibilities:
- Implement `NSExtensionRequestHandling` + the messaging entry point; when the port opens,
  **connect out to the Node unix socket** (`/tmp/safari-mcp.sock` or an App-Group path).
- Relay frames both directions: native-port message → socket write; socket read → port send.
- Lifecycle: socket reconnect/backoff if Node isn't up yet; clean teardown when port closes.
- Swift↔Node IPC: **unix domain socket** is the path of least resistance — Node
  (`net.createServer` with a path) and Swift (`Network.framework` `NWConnection` to a
  `.unix` endpoint, or POSIX sockets). XPC is "more correct" but Node can't speak XPC
  without a shim — avoid.

Prototype this **first, in isolation** (Swift handler ↔ throwaway Node echo) before any
MCP or DOM code — highest-uncertainty hop, no Chrome analog.

## Message protocol (keep it dead simple)

Newline-delimited JSON over the socket and the native port:

```ts
// Command (Node → browser)
{ id: string, kind: "navigate"|"click"|"getPageText"|..., tabId?: number, args: {...} }
// Result (browser → Node)
{ id: string, ok: true, data: {...} } | { id: string, ok: false, error: string }
// Event (browser → Node, unsolicited: console line, navigation, tab close)
{ event: "console"|"navigated"|"tabClosed", ... }
```

Safari native messages have a **size cap** (~1MB, historically finicky) → `screenshot`
and big DOM dumps may need chunking, or pragmatically write the blob to a temp file the
Node side reads. Plan for chunking in `protocol.ts`.

## Tool surface (mirror Claude-in-Chrome, ship in waves)

- **Wave 1 (proves the pipe):** `tabs_list`, `navigate`, `get_page_text`
- **Wave 2 (interaction):** `read_page` (a11y/DOM snapshot w/ stable element refs), `find`, `click`, `type`, `form_input`
- **Wave 3 (observability):** `screenshot` (`tabs.captureVisibleTab`), `read_console`, `tabs_create`/`tabs_close`
- **Defer / verify early:** network inspection — Safari's `webRequest` is more restricted than Chrome's; confirm availability before promising `read_network`.

## Build order

1. **Swift↔Node socket spike.** Echo bytes both ways. No MCP, no DOM. De-risks the unknown hop.
2. **MCP server skeleton** with `get_page_text`, talking to a fake socket client (Node script pretending to be Swift). Proves the Claude Code ↔ server ↔ socket half independently.
3. **MV3 extension in Chrome first** (same code mostly runs both) using a stand-in messaging path, to nail `background.js`/`content.js` DOM logic fast.
4. **Wire native port** (`connectNative`) to the real Swift handler; run `xcrun safari-web-extension-converter ./Extension` to generate the Xcode project, enable via *Develop → Allow Unsigned Extensions*.
5. **End-to-end wave 1**, then expand tool waves; add id-correlation timeouts, chunking, reconnection.
6. **Register** the server in Claude Code's MCP config; harden.

## Distribution & signing (decide later, but be aware)

- Dev: *Develop → Allow Unsigned Extensions* must be re-enabled **every Safari launch**; or sign with an Apple Developer cert to make it stick.
- Ship: app must be **code-signed + notarized** (Developer ID) for sideloading, or go via App Store. The extension can't exist outside the app bundle.
- The unix socket path should ideally live in an **App Group** container if the app is sandboxed (a sandboxed extension can't write `/tmp` freely).

## Top risks to watch

1. **Swift handler ↔ Node socket** — highest uncertainty; spike it first.
2. **`connectNative` lifecycle** — if the port drops, the handler dies; need robust reconnect on both ends.
3. **Native message size cap** — chunk screenshots/large DOM, or temp-file them.
4. **Background page lifecycle** — Safari is stricter than Chrome about non-persistent backgrounds; keep the port owner alive.
5. **Permissions/prompts** — Safari gates host access per-site with prompts; the agent flow must tolerate "not yet granted."

---

## Next step

Start with the **Swift↔Node socket spike** (build order #1) — it's the one piece with no
Chrome analog to lean on.
