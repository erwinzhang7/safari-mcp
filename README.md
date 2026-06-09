# Safari MCP

Claude-in-Chrome, for Safari — built native, no runtime dependencies.

Two complementary halves:

- **Native driver** (`driver/`) — a single Swift binary that speaks MCP over stdio and
  drives Safari via AppleScript (`do JavaScript`), so **Claude Code** can navigate, read,
  click, type, run JS, and read console/network across pages. Zero dependencies: hand-rolled
  JSON-RPC, no SDK, no `ws`, no `zod`, no Node.
- **Safari extension** (`extension/`) — a vanilla-JS MV3 extension whose only job is to
  capture the current site's **console + network** and stream it to the driver over a
  loopback WebSocket. Its popup is a small **status panel** (bridge health, capture state,
  event counts) — no API key, no embedded chat, no Anthropic API. All the reasoning happens
  in Claude Code via the driver.

```
Claude Code ──stdio(MCP)──▶ safari-mcp (Swift) ──AppleScript──▶ Safari ──▶ pages
                                  ▲
                                  │ ws://127.0.0.1:8787 (console/network telemetry)
                                  │
                       Safari extension (MV3) ──▶ status popup (capture health)
```

## Why this shape

Safari's extension model is hostile to silent automation (per-site prompts, sandbox,
unsigned-resets). So the **heavy lifting is native** (AppleScript + the driver), which needs
only a one-time Automation grant — and the **extension stays tiny**, doing the one thing
native automation can't easily do: capture console/network from inside the page.
See `RESEARCH.md` for the verified platform constraints and `PLAN.md` for the design.

## Repo layout

```
driver/        Swift package — the native MCP driver (the part Claude Code talks to)
extension/     MV3 Safari extension source (the single source of truth)
scripts/       build-driver.sh, build-extension.sh, patch-xcodeproj.py, make-icons.py
app/           generated Xcode project (gitignored build artifact)
PLAN.md        architecture;  RESEARCH.md  verified platform findings
```

## Build & install

### 1. The driver (I can build this fully)

```sh
./scripts/build-driver.sh release        # builds + signs with your "NotchApp Dev" identity
claude mcp add safari -- "$(pwd)/driver/.build/arm64-apple-macosx/release/safari-mcp"
```

Then, **one-time** macOS grants (these are yours to click — I can't):
- Approve the **Automation** prompt for Safari the first time a tool runs
  (System Settings ▸ Privacy & Security ▸ Automation).
- Safari ▸ Settings ▸ Advanced ▸ **Show features for web developers**, then
  Develop ▸ **Allow JavaScript from Apple Events**.

### 2. The extension (I generate + patch; you build/run in Xcode)

```sh
./scripts/build-extension.sh             # converter + patches; prints the next steps
open app/SafariMCP/SafariMCP.xcodeproj
```

In Xcode: set a signing identity on both targets → Product ▸ Run → enable in
Safari ▸ Settings ▸ Extensions → on a site, **Always Allow on This Website**.
The popup then shows capture status for that site; no API key or sign-in needed.

## MCP tools (driver)

| Tool | What it does |
|---|---|
| `safari_list_tabs` | List all tabs across windows |
| `safari_navigate` | Open a URL (waits for load) |
| `safari_get_page_text` | Visible page text (innerText) |
| `safari_read_page` | Snapshot interactive elements with stable `ref`s |
| `safari_find` | Find by CSS selector or visible text |
| `safari_click` | Click by `ref` / `selector` / `text` |
| `safari_type` | Type into a field by `ref` / `selector` / `locatorText`; optional submit |
| `safari_run_js` | Run arbitrary JS, return its result (escape hatch) |
| `safari_screenshot` | PNG of a Safari window (needs Screen Recording permission) |
| `safari_new_tab` / `safari_close_tab` / `safari_activate_tab` | Tab management |
| `safari_reload` / `safari_back` / `safari_forward` | History navigation |
| `safari_resize_window` | Resize a window (responsive testing) |
| `safari_scroll` | Scroll by direction/amount, or a `ref`/`selector` into view |
| `safari_set_value` | Set checkbox/radio/select/input value (`form_input` parity) |
| `safari_inspect` | Computed styles, bounding box, attributes, `outerHTML` |
| `safari_storage` | Read/write localStorage, sessionStorage, cookies |
| `safari_wait_for` | Wait for a selector / text / network-idle (with timeout) |
| `safari_computer` | Screenshot-driven mouse/keyboard (needs Accessibility permission) |
| `safari_read_console` | Recent console messages, filterable (needs the extension) |
| `safari_read_network` | Recent requests + headers/bodies, filterable (needs the extension) |
| `safari_bridge_status` | Is the extension connected? how much is buffered? |

Most tools take an optional `tabId` (1-based, from `safari_list_tabs`); omit for the active tab.

`safari_read_network` captures request/response headers and (for JSON/text responses) bodies up
to 16KB; sensitive headers are redacted unless `includeSecrets: true`. `safari_screenshot` and
`safari_computer` each need a one-time macOS permission grant (Screen Recording / Accessibility)
for the app running the driver — prompted on first use, and persistent thereafter.

## Tests

```sh
make test          # runs both self-tests
# or individually:
cd driver && swift build && python3 test/protocol_selftest.py && node test/bridge_selftest.mjs
```

- `protocol_selftest.py` — MCP protocol layer (initialize, tools/list, tools/call, errors).
- `bridge_selftest.mjs` — the console/network bridge, with a Node WS client standing in for
  the extension. Neither needs Safari.

## What only you can verify (I can't, from here)

Everything above the Safari boundary is self-tested. These cross the boundary into the GUI /
TCC / Safari runtime and need you:

1. **Automation grant** for Safari (TCC prompt) + **Allow JavaScript from Apple Events** —
   then the driver's page tools actually drive Safari.
2. **Extension run in Safari** — enable it, and confirm `background.js` connects to
   `ws://127.0.0.1:8787` (watch `safari_bridge_status`). If it doesn't connect, the suspect
   is ATS/sandbox around the loopback WebSocket (see Known risks).
3. **Per-site permission** — "Always Allow on This Website"; nothing automates this.
4. **Status popup** — open it on an allowed site and confirm it shows the bridge as
   connected and capture as active, with console/network counts ticking up.

## Known risks / open questions

- **Self-signed cert vs. Safari:** "NotchApp Dev" isn't Apple-issued, so Safari may still
  treat the extension as unsigned (needs Develop ▸ Allow Unsigned Extensions each launch).
  A free Apple Development cert would make it stick.
- **Loopback WebSocket from the sandbox:** the extension has `network.client` + an ATS
  local-networking exception, but whether Safari's extension networking honors the
  extension Info.plist ATS for `ws://127.0.0.1` is unverified — first real test will tell.
- **AppleScript from a CLI:** `NSAppleScript` Apple Events from a non-GUI process usually
  work but can be finicky; if a tool hangs, that's the area to look at.
