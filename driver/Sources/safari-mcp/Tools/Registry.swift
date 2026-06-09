import Foundation

/// Builds the wave-1 tool set on top of a SafariController. Every tool drives Safari
/// natively via AppleScript + injected JS — no extension, no bridge required.
enum Tools {

    static func makeRegistry(safari: SafariController, logBuffer: LogBuffer, bridge: BridgeServer)
        -> ToolRegistry
    {
        let r = ToolRegistry()

        // Optional integer tabId targets `tab N of front window` (1-based, from list_tabs);
        // omit it to act on the frontmost document.
        let tabIdProp: JSONValue = [
            "type": "integer",
            "description": "1-based tab index in the front window (from safari_list_tabs). Omit for the active tab.",
        ]

        // safari_list_tabs ---------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_list_tabs",
                description: "List all open Safari tabs across all windows, with their URLs and titles.",
                inputSchema: ["type": "object", "properties": .object([:])]
            ) { _ in
                let tabs = try safari.listTabs()
                if tabs.isEmpty { return .text("No Safari tabs open.") }
                let lines = tabs.map { t in
                    let active = t.isActive ? " *" : "  "
                    return "[tabId \(t.tabId)]\(active) \(t.title.isEmpty ? "(untitled)" : t.title)\n      \(t.url)"
                        + (t.windowIndex > 1 ? "  (window \(t.windowIndex))" : "")
                }
                return .text(
                    "\(tabs.count) tab(s). '*' marks the active tab; pass the tabId to other tools:\n\n"
                        + lines.joined(separator: "\n"))
            })

        // safari_navigate ----------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_navigate",
                description: "Navigate a Safari tab to a URL and wait for it to load.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "Absolute URL to open."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["url"],
                ]
            ) { args in
                let a = Args(args)
                let url = try a.requiredString("url")
                let final = try safari.navigate(to: url, tabId: a.int("tabId"))
                return .text("Navigated to \(final)")
            })

        // safari_get_page_text ----------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_get_page_text",
                description: "Return the visible text (innerText) of the page, truncated.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "tabId": tabIdProp,
                        "maxChars": [
                            "type": "integer",
                            "description": "Max characters to return (default 20000).",
                        ],
                    ],
                ]
            ) { args in
                let a = Args(args)
                let maxChars = a.int("maxChars") ?? 20000
                let text = try safari.runJavaScript(
                    SafariJS.pageText(maxChars: maxChars), tabId: a.int("tabId"))
                return .text(text.isEmpty ? "(page has no visible text)" : text)
            })

        // safari_read_page ---------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_read_page",
                description:
                    "Snapshot the page's visible interactive elements (links, buttons, inputs). "
                    + "Each gets a stable 'ref' you can pass to safari_click / safari_type.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "tabId": tabIdProp,
                        "maxElements": [
                            "type": "integer",
                            "description": "Max elements to include (default 200).",
                        ],
                    ],
                ]
            ) { args in
                let a = Args(args)
                let max = a.int("maxElements") ?? 200
                let json = try safari.runJavaScript(
                    SafariJS.snapshot(maxElements: max), tabId: a.int("tabId"))
                return .text(json.isEmpty ? "{}" : json)
            })

        // safari_find --------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_find",
                description:
                    "Find elements by CSS selector, or by visible text if the query isn't a selector. "
                    + "Returns matches with stable refs.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "query": [
                            "type": "string",
                            "description": "A CSS selector, or text to search for.",
                        ],
                        "tabId": tabIdProp,
                    ],
                    "required": ["query"],
                ]
            ) { args in
                let a = Args(args)
                let query = try a.requiredString("query")
                let json = try safari.runJavaScript(
                    SafariJS.find(query: query, max: 50), tabId: a.int("tabId"))
                return .text(json.isEmpty ? "{}" : json)
            })

        // safari_click -------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_click",
                description:
                    "Click an element. Locate it by 'ref' (from read_page/find), 'selector' (CSS), "
                    + "or 'text' (visible text contains).",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "ref": ["type": "string", "description": "A ref from safari_read_page or safari_find."],
                        "selector": ["type": "string", "description": "A CSS selector."],
                        "text": ["type": "string", "description": "Visible text the element contains."],
                        "tabId": tabIdProp,
                    ],
                ]
            ) { args in
                let a = Args(args)
                try requireLocator(a)
                let json = try safari.runJavaScript(
                    SafariJS.click(ref: a.string("ref"), selector: a.string("selector"), text: a.string("text")),
                    tabId: a.int("tabId"))
                return .text(json)
            })

        // safari_type --------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_type",
                description:
                    "Type text into an input/textarea/contenteditable. Locate it by 'ref', 'selector', "
                    + "or 'text'. Set submit=true to submit the form afterward.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "The text to enter."],
                        "ref": ["type": "string", "description": "A ref from safari_read_page or safari_find."],
                        "selector": ["type": "string", "description": "A CSS selector."],
                        "locatorText": ["type": "string", "description": "Visible text/label to locate the field by."],
                        "submit": ["type": "boolean", "description": "Submit the form after typing (default false)."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["text"],
                ]
            ) { args in
                let a = Args(args)
                let value = try a.requiredString("text")
                guard a.string("ref") != nil || a.string("selector") != nil || a.string("locatorText") != nil
                else {
                    throw ToolError("Provide one of: ref, selector, or locatorText to locate the field.")
                }
                let json = try safari.runJavaScript(
                    SafariJS.type(
                        text: value, ref: a.string("ref"), selector: a.string("selector"),
                        locatorText: a.string("locatorText"), submit: a.bool("submit") ?? false),
                    tabId: a.int("tabId"))
                return .text(json)
            })

        // safari_run_js ------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_run_js",
                description:
                    "Run arbitrary JavaScript in the page and return its result as text. The all-purpose "
                    + "escape hatch. Your code runs inside a function body, so use `return` to produce a "
                    + "value (JSON.stringify objects). Example: `return document.title`.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "code": ["type": "string", "description": "JavaScript to evaluate; use `return` to yield a value."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["code"],
                ]
            ) { args in
                let a = Args(args)
                let code = try a.requiredString("code")
                // Wrap in an IIFE so the caller's `return` works. Safari's `do JavaScript`
                // evaluates like eval(), where a top-level `return` is a syntax error.
                let wrapped = "(function(){\n\(code)\n})()"
                let result = try safari.runJavaScript(wrapped, tabId: a.int("tabId"))
                return .text(result.isEmpty ? "(no result / undefined)" : result)
            })

        // safari_screenshot --------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_screenshot",
                description:
                    "Capture a PNG screenshot of a Safari window's rendered pixels and return it "
                    + "as an image. Requires the macOS Screen Recording permission for the app "
                    + "running this driver the first time (a prompt appears; grant it and retry).",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "tabId": tabIdProp,
                        "bringToFront": [
                            "type": "boolean",
                            "description":
                                "Raise the target tab's window before capturing (default false).",
                        ],
                    ],
                ]
            ) { args in
                let a = Args(args)
                let tabId = a.int("tabId")
                let raise = a.bool("bringToFront") ?? false
                let bounds = try? safari.windowBoundsForCapture(tabId: tabId, raise: raise)
                if raise { usleep(150_000) }  // let the compositor settle after raising
                do {
                    let png = try ScreenCapture.capturePNG(matchingBounds: bounds)
                    return ToolResult(content: [
                        .image(base64: png.base64EncodedString(), mimeType: "image/png")
                    ])
                } catch let e as ScreenCapture.Failure {
                    return .failure(e.description)
                }
            })

        // safari_read_console ------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_read_console",
                description:
                    "Return recent browser console messages captured by the Safari extension "
                    + "(requires the extension to be connected to the bridge). Optional filters "
                    + "narrow by level/substring/time.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "limit": ["type": "integer", "description": "Max messages to return (default 100)."],
                        "clear": ["type": "boolean", "description": "Clear the buffer after reading (default false)."],
                        "level": ["type": "string", "description": "Only this console level, e.g. \"error\"."],
                        "contains": ["type": "string", "description": "Only messages whose text contains this substring (case-insensitive)."],
                        "since": ["type": "integer", "description": "Only events with ts (epoch ms) >= this."],
                    ],
                ]
            ) { args in
                let a = Args(args)
                let filter = ConsoleFilter(
                    level: a.string("level"), contains: a.string("contains"), since: a.int("since"))
                let entries = logBuffer.consoleEntries(limit: a.int("limit") ?? 100, filter: filter)
                if a.bool("clear") == true { logBuffer.clearConsole() }
                return bridgeResult(
                    entries: entries, bridge: bridge,
                    emptyHint: "No console messages buffered.")
            })

        // safari_read_network ------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_read_network",
                description:
                    "Return recent network requests captured by the Safari extension (requires "
                    + "the extension to be connected). Entries include method/url/status/timing "
                    + "and, for JSON/text responses, request/response headers and bodies (bodies "
                    + "capped ~16KB). Sensitive headers (Authorization, Cookie, …) are redacted "
                    + "unless includeSecrets is true. Optional filters narrow the results.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "limit": ["type": "integer", "description": "Max requests to return (default 100)."],
                        "clear": ["type": "boolean", "description": "Clear the buffer after reading (default false)."],
                        "urlContains": ["type": "string", "description": "Only requests whose URL contains this substring (case-insensitive)."],
                        "status": ["type": "string", "description": "Status filter: exact (\"404\") or comparison (\">=400\", \"<500\")."],
                        "method": ["type": "string", "description": "HTTP method, case-insensitive (e.g. POST)."],
                        "kind": ["type": "string", "description": "\"fetch\" or \"xhr\"."],
                        "since": ["type": "integer", "description": "Only events with ts (epoch ms) >= this."],
                        "includeSecrets": ["type": "boolean", "description": "Show Authorization/Cookie/etc. header values instead of redacting (default false)."],
                    ],
                ]
            ) { args in
                let a = Args(args)
                let filter = NetworkFilter(
                    urlContains: a.string("urlContains"), statusExpr: a.string("status"),
                    method: a.string("method"), kind: a.string("kind"), since: a.int("since"))
                var entries = logBuffer.networkEntries(limit: a.int("limit") ?? 100, filter: filter)
                if a.bool("includeSecrets") != true {
                    entries = entries.map { redactSecretHeaders($0) }
                }
                if a.bool("clear") == true { logBuffer.clearNetwork() }
                return bridgeResult(
                    entries: entries, bridge: bridge,
                    emptyHint: "No network requests buffered.")
            })

        // safari_bridge_status -----------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_bridge_status",
                description:
                    "Report whether the Safari extension is connected to the driver's bridge and "
                    + "how many console/network events are buffered.",
                inputSchema: ["type": "object", "properties": .object([:])]
            ) { _ in
                let counts = logBuffer.counts()
                let status: JSONValue = [
                    "extensionConnected": .bool(bridge.isConnected),
                    "connections": .int(bridge.connectionCount),
                    "consoleBuffered": .int(counts.console),
                    "networkBuffered": .int(counts.network),
                ]
                return .text(jsonText(status))
            })

        return r
    }

    /// Header keys whose values are redacted in read_network output unless includeSecrets.
    private static let secretHeaderKeys: Set<String> = [
        "authorization", "cookie", "set-cookie", "x-api-key", "proxy-authorization",
    ]

    /// Return a copy of a network entry with sensitive request/response header values masked.
    private static func redactSecretHeaders(_ e: JSONValue) -> JSONValue {
        guard var obj = e.objectValue else { return e }
        for key in ["reqHeaders", "resHeaders"] {
            guard let headers = obj[key]?.objectValue else { continue }
            var redacted: [String: JSONValue] = [:]
            for (k, v) in headers {
                redacted[k] = secretHeaderKeys.contains(k.lowercased()) ? .string("<redacted>") : v
            }
            obj[key] = .object(redacted)
        }
        return .object(obj)
    }

    /// Encode a JSONValue to compact text, or "{}" on failure.
    private static func jsonText(_ v: JSONValue) -> String {
        if let data = try? v.encoded(), let s = String(data: data, encoding: .utf8) { return s }
        return "{}"
    }

    /// Format buffered telemetry as a JSON text block, with a hint if empty and the
    /// extension isn't connected.
    private static func bridgeResult(entries: [JSONValue], bridge: BridgeServer, emptyHint: String)
        -> ToolResult
    {
        if entries.isEmpty {
            let suffix = bridge.isConnected ? "" : " (the Safari extension is not connected to the bridge)"
            return .text(emptyHint + suffix)
        }
        let payload: JSONValue = ["count": .int(entries.count), "entries": .array(entries)]
        return .text(jsonText(payload))
    }

    private static func requireLocator(_ a: Args) throws {
        guard a.string("ref") != nil || a.string("selector") != nil || a.string("text") != nil else {
            throw ToolError("Provide one of: ref, selector, or text to locate the element.")
        }
    }
}
