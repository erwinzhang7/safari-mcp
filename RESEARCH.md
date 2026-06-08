# Research findings — verified against current docs (Xcode 26.5, Safari 18+, MCP SDK 1.29)

Distilled from a 5-agent verification pass. Each section ends with the load-bearing
conclusion for our design. **Confidence: high across all five topics.**

## 1. MCP TypeScript SDK (`@modelcontextprotocol/sdk` v1.29.0)

- Package: `@modelcontextprotocol/sdk` (NOT `@modelcontextprotocol/server` — that's a
  hallucinated name). ESM-first, Node >=18.
- Use the high-level **`McpServer`** + **`registerTool(name, config, handler)`**.
  - Import `McpServer` from `@modelcontextprotocol/sdk/server/mcp.js` (the `.js` is
    required under NodeNext resolution, even from TS).
  - Import `StdioServerTransport` from `@modelcontextprotocol/sdk/server/stdio.js`.
- `config.inputSchema` is a **Zod raw shape** — `{ name: z.string() }`, NOT
  `z.object({...})`. The SDK wraps it.
- Handler `(args, extra) => CallToolResult`. Result is
  `{ content: [{type:'text', text}], isError?, structuredContent? }`.
- `zod` is a peer dep (`^3.25 || ^4.0`) — install it explicitly.
- **Never write to stdout** in a stdio server — it's the JSON-RPC channel. Log to stderr.

## 2. Safari native messaging — the two hard constraints

- **`connectNative` is not a Chrome-style bidirectional port.** In Safari its documented
  purpose is for the **containing macOS app** to *push* messages *into* JS (via
  `SFSafariApplication.dispatchMessage(withName:toExtensionWithIdentifier:userInfo:)`),
  received through `port.onMessage`. It is **not** a JS→native streaming channel.
- **JS→native is one-shot `sendNativeMessage`**, handled by the bundled
  `SafariWebExtensionHandler.beginRequest(with:)`, replied to via
  `context.completeRequest(returningItems:)` with the payload under `SFExtensionMessageKey`.
- The **application identifier is ignored** — messages always route to *your own*
  extension's handler. There is no host manifest, no `allowed_extensions`, no stdio host.
- Only the **background script** can do native messaging; content scripts must relay.
- Size: message *from* app capped ~1 MB; *to* app up to 4 GB. Keep replies modest; use
  App Group shared container for bulk data.
- `browser.*` namespace is native (promise-based). `webextension-polyfill` is a no-op on
  Safari — only needed for Chrome's `chrome.*`.

**Conclusion:** native messaging gives us a reliable **request/response** primitive
(`sendNativeMessage` → handler), but **no push and no streaming port**. A server-push
design must either (a) **long-poll** via `sendNativeMessage`, or (b) route pushes through
the **containing app** + `dispatchMessage`.

## 3. The sandbox kills arbitrary unix sockets (load-bearing)

- A sandboxed app/extension (Safari handlers are always sandboxed) **cannot connect to an
  arbitrary unix domain socket.** Apple DTS (Quinn): unix sockets are "blocked by the
  sandbox as part of its general policy of blocking unmediated IPC between code from
  different teams." (forums thread 788364)
- The **only** supported path: socket lives **inside an App Group container**
  (`com.apple.security.application-groups` on *both* targets), created by your own
  same-team code. `com.apple.security.network.client` does **not** help (that's TCP/UDP).
  No file-exception entitlement grants socket access either.
- `sockaddr_un.sun_path` ≈ **104 bytes** on Darwin. App Group container paths are long, so
  the group id + socket filename must be **short**, or `chdir()` into the container and
  bind/connect with a relative path.
- macOS App Group id format: **`<TeamID>.<reverse-dns>`** (the iOS `group.` prefix prompts
  on macOS 15+/26).
- In Swift, `close(fd)` resolves to a method, not the C function — use **`Darwin.close`**.
  SOCK_STREAM has no framing — split on `\n` yourself.

**Conclusion (the big risk):** our Node MCP server is **unsigned / not same-team**. Even
inside the App Group container, the sandbox's "different team" policy *may* refuse the
Node↔extension socket. This is **unverified and only testable inside the real .appex under
Safari.** It is the single biggest risk to the native-messaging bridge.

## 4. The converter & packaging (Xcode 26.5)

- `xcrun safari-web-extension-converter [opts] /path/to/ext-dir`. Real flags:
  `--macos-only`, `--swift`, `--copy-resources` (self-contained vs. referencing originals),
  `--app-name`, `--bundle-identifier`, `--project-location <dir>` (not `--project-path`),
  `--no-open`, `--no-prompt`, `--force`, `--rebuild-project <proj>`. Unknown flag → exit 64.
- Output: one `.xcodeproj`, **App target** (thin wrapper) + **Extension target** (`.appex`,
  `NSExtensionPointIdentifier=com.apple.Safari.web-extension`,
  principal class `SafariWebExtensionHandler`). Each target has its own `Info.plist` +
  `.entitlements` (App Sandbox on by default; extension is *forced* sandboxed).
- Dev loading: Safari → Settings → Advanced → "Show features for web developers" → Develop
  menu → **"Allow Unsigned Extensions"** (resets every Safari quit) → enable in Settings →
  Extensions. Signing with a dev cert avoids the reset.

## 5. MV3 on Safari — automation-hostile by design

- MV3 supported since Safari 15.4. Background: Safari accepts **both**
  `service_worker` and `scripts`; use `preferred_environment` to disambiguate. MV3
  background is **non-persistent** — killed when idle, re-woken on events. **Persist state
  to `storage`**, don't hold it in memory. `persistent:true` is a hard error in MV3.
- Bundle the background into **one file** — Safari doesn't reliably support
  `"type":"module"` service workers.
- **Host access is per-site, time-of-use, user-prompted.** Declaring `host_permissions` /
  content-script matches only makes the extension *eligible*; the user must click "Allow
  for One Day" / "Always Allow on Every Website". Until granted: `tabs.query` returns tabs
  with `url`/`title` **stripped**, content scripts don't inject, `executeScript` /
  `captureVisibleTab` fail. **No manifest flag pre-grants this.**
- `activeTab` grants the current tab on explicit user invocation (toolbar/command/menu) —
  good for interaction-triggered automation, but not silent cross-tab automation.
- `tabs.captureVisibleTab`: supported, call from **background** (fails from a
  `safari-web-extension://` page), needs granted access to the target tab.
- `scripting.executeScript`: supported; `func` return values were null on Safari ≤16 (fixed
  17.0) — **target Safari 17+** or use `files`.
- **Messaging:** one-shot `sendMessage` + `return true` async `sendResponse` is **buggy in
  Safari** (response often never arrives). Prefer the **long-lived `runtime.connect` Port
  API** for background↔content request/response.

**Conclusion:** design for (a) the user granting host access (one-time "Always Allow" or
per-site), (b) graceful handling of stripped tab metadata before grant, (c) **Port-based**
background↔content messaging, (d) target **Safari 17+**, (e) no reliance on silent
unattended automation.

---

## Net architectural impact (why the plan changed)

The original plan assumed a Chrome-like long-lived native-messaging port and a plain
`/tmp` unix socket between Node and the Swift handler. **Both are wrong on Safari.** See
`PLAN.md` for the corrected design and the bridge decision it forces.
