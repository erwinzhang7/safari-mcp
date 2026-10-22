import CoreGraphics
import Foundation

/// Builds the wave-1 tool set on top of a SafariController. Every tool drives Safari
/// natively via AppleScript + injected JS — no extension, no bridge required.
enum Tools {

    static func makeRegistry(
        safari: SafariController, logBuffer: LogBuffer, bridge: BridgeCoordinator,
        permissions: Permissions, status: @escaping () -> [String: JSONValue] = { [:] }
    ) -> ToolRegistry {
        let r = ToolRegistry()

        // Resolve the tab a tool acts on, and adopt it as this session's tab. An explicit tabId
        // (from list_tabs) binds the session to that tab; with no tabId we fall back to the
        // session's already-bound tab, and only then to the frontmost document. This is what
        // stops concurrent Claude sessions from clobbering each other's front tab — once a
        // session has opened or addressed a tab, its no-tabId calls stay on that tab.
        let tabFor: (Args) -> Int? = { a in
            let explicit = a.int("tabId")
            safari.bind(tabId: explicit)
            return safari.resolve(explicit)
        }

        // Per-site action gate. Tools that act on a page or run JS call this first; it resolves
        // the target tab's origin and, if not yet allowed, pops a native Allow/Deny dialog (the
        // ONLY way to grant from here — Claude can't self-authorize). Read-only tools skip it.
        // Non-web schemes (about:, data:, …) and unresolvable origins are not gated.
        let requireAuth: (Args) throws -> Void = { a in
            let tabId = tabFor(a)
            guard let url = try? safari.tabURL(tabId: tabId),
                let origin = Permissions.origin(of: url)
            else { return }
            if permissions.isAllowed(origin) { return }
            if Self.promptGrant(origin: origin) {
                permissions.grant(origin)
                return
            }
            throw ToolError(
                "Not authorized to act on \(origin) — the permission prompt was denied or "
                + "dismissed. Read-only tools (screenshot, read_page, read_console/network, etc.) "
                + "still work; ask the user to Allow this site (or grant it in the extension popup).")
        }

        // Stable tabId from safari_list_tabs / safari_new_tab. Passing one also binds this
        // session to that tab; omit it to reuse the session's bound tab (the one it opened or
        // last addressed), falling back to the frontmost document only if none is bound.
        let tabIdProp: JSONValue = [
            "type": "integer",
            "description": .string(
                "Stable tab id from safari_list_tabs or safari_new_tab. Passing it also makes this "
                + "session target that tab from now on. Omit to reuse this session's tab (the one it "
                + "opened or last used); only if none has been set does it fall back to the active tab. "
                + "Prefer opening your own tab with safari_new_tab so concurrent sessions don't collide."),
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
                // Friendly per-window ordinal for display (tabId stays the stable id-based value).
                var winOrdinal: [Int: Int] = [:]
                for t in tabs where winOrdinal[t.windowId] == nil {
                    winOrdinal[t.windowId] = winOrdinal.count + 1
                }
                let lines = tabs.map { t -> String in
                    let active = t.isActive ? " *" : "  "
                    let win = winOrdinal[t.windowId] ?? 1
                    return "[tabId \(t.tabId)]\(active) \(t.title.isEmpty ? "(untitled)" : t.title)\n      \(t.url)"
                        + (win > 1 ? "  (window \(win))" : "")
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
                try requireAuth(a)
                let url = try a.requiredString("url")
                let final = try safari.navigate(to: url, tabId: tabFor(a))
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
                    SafariJS.pageText(maxChars: maxChars), tabId: tabFor(a))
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
                    SafariJS.snapshot(maxElements: max), tabId: tabFor(a))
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
                    SafariJS.find(query: query, max: 50), tabId: tabFor(a))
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
                try requireAuth(a)
                try requireLocator(a)
                let json = try safari.runJavaScript(
                    SafariJS.click(ref: a.string("ref"), selector: a.string("selector"), text: a.string("text")),
                    tabId: tabFor(a))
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
                try requireAuth(a)
                let value = try a.requiredString("text")
                guard a.string("ref") != nil || a.string("selector") != nil || a.string("locatorText") != nil
                else {
                    throw ToolError("Provide one of: ref, selector, or locatorText to locate the field.")
                }
                let json = try safari.runJavaScript(
                    SafariJS.type(
                        text: value, ref: a.string("ref"), selector: a.string("selector"),
                        locatorText: a.string("locatorText"), submit: a.bool("submit") ?? false),
                    tabId: tabFor(a))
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
                try requireAuth(a)
                let code = try a.requiredString("code")
                // Wrap in an IIFE so the caller's `return` works. Safari's `do JavaScript`
                // evaluates like eval(), where a top-level `return` is a syntax error.
                let wrapped = "(function(){\n\(code)\n})()"
                let result = try safari.runJavaScript(wrapped, tabId: tabFor(a))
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
                let tabId = tabFor(a)
                let raise = a.bool("bringToFront") ?? false
                let bounds = try? safari.windowBoundsForCapture(tabId: tabId, raise: raise)
                if raise { usleep(150_000) }  // let the compositor settle after raising
                // A Safari window's id == its CGWindowID; raise mode wants the now-front window.
                let winId = (raise || tabId == nil || tabId! < 1000) ? nil : tabId! / 1000
                do {
                    let png = try ScreenCapture.capturePNG(windowId: winId, matchingBounds: bounds)
                    return ToolResult(content: [
                        .image(base64: png.base64EncodedString(), mimeType: "image/png")
                    ])
                } catch let e as ScreenCapture.Failure {
                    return .failure(e.description)
                }
            })

        // safari_new_tab -----------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_new_tab",
                description: "Open a new Safari tab, optionally at a URL.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "Optional absolute URL to open."]
                    ],
                ]
            ) { args in
                let url = Args(args).string("url")
                let tabId = try safari.newTab(url: url)
                safari.bind(tabId: tabId)  // this session now owns the tab it just opened
                return .text(
                    "Opened a new background tab (tabId \(tabId))\(url.map { " at \($0)" } ?? "") "
                    + "and bound this session to it — later tools default to this tab.")
            })

        // safari_close_tab ---------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_close_tab",
                description: "Close a tab (default: the current tab of the front window).",
                inputSchema: ["type": "object", "properties": ["tabId": tabIdProp]]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                let target = tabFor(a)
                let result = try safari.closeTab(tabId: target)
                safari.unbindIfBound(tabId: target)  // don't keep pointing at a closed tab
                return .text(result)
            })

        // safari_activate_tab ------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_activate_tab",
                description: "Make a tab the active tab and raise its window to the front.",
                inputSchema: [
                    "type": "object", "properties": ["tabId": tabIdProp], "required": ["tabId"],
                ]
            ) { args in
                .text(try safari.activateTab(tabId: tabFor(Args(args))))
            })

        // safari_reload ------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_reload",
                description: "Reload the page in a tab.",
                inputSchema: ["type": "object", "properties": ["tabId": tabIdProp]]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                _ = try safari.runJavaScript("location.reload()", tabId: tabFor(a))
                return .text("Reloaded.")
            })

        // safari_back / safari_forward ---------------------------------------
        r.register(
            ToolSpec(
                name: "safari_back",
                description: "Go back one entry in the tab's history.",
                inputSchema: ["type": "object", "properties": ["tabId": tabIdProp]]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                _ = try safari.runJavaScript("history.back()", tabId: tabFor(a))
                return .text("Went back.")
            })
        r.register(
            ToolSpec(
                name: "safari_forward",
                description: "Go forward one entry in the tab's history.",
                inputSchema: ["type": "object", "properties": ["tabId": tabIdProp]]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                _ = try safari.runJavaScript("history.forward()", tabId: tabFor(a))
                return .text("Went forward.")
            })

        // safari_resize_window -----------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_resize_window",
                description:
                    "Resize the window owning a tab (keeps its top-left origin). Useful for "
                    + "testing responsive layouts.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "width": ["type": "integer", "description": "Target window width in pixels."],
                        "height": ["type": "integer", "description": "Target window height in pixels."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["width", "height"],
                ]
            ) { args in
                let a = Args(args)
                guard let w = a.int("width"), let h = a.int("height") else {
                    throw ToolError("Provide width and height.")
                }
                return .text(try safari.setWindowSize(width: w, height: h, tabId: tabFor(a)))
            })

        // safari_scroll ------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_scroll",
                description:
                    "Scroll the page. Provide a ref/selector to scroll that element into view, or "
                    + "a direction (+ optional amount in px) to scroll the window.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "direction": [
                            "type": "string", "enum": ["up", "down", "left", "right"],
                            "description": "Scroll direction (when no ref/selector given).",
                        ],
                        "amount": ["type": "integer", "description": "Pixels to scroll (default 600)."],
                        "ref": ["type": "string", "description": "A ref to scroll into view."],
                        "selector": ["type": "string", "description": "A CSS selector to scroll into view."],
                        "tabId": tabIdProp,
                    ],
                ]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                let json = try safari.runJavaScript(
                    SafariJS.scroll(
                        ref: a.string("ref"), selector: a.string("selector"),
                        direction: a.string("direction") ?? "down", amount: a.int("amount") ?? 600),
                    tabId: tabFor(a))
                return .text(json)
            })

        // safari_set_value ---------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_set_value",
                description:
                    "Set a form control's value or checked state (checkbox/radio, select, input, "
                    + "textarea, contenteditable). Locate by 'ref' or 'selector'. For checkboxes "
                    + "pass \"true\"/\"false\"; for selects pass the option value or visible text.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "value": ["type": "string", "description": "Value to set (or true/false for checkboxes)."],
                        "ref": ["type": "string", "description": "A ref from safari_read_page or safari_find."],
                        "selector": ["type": "string", "description": "A CSS selector."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["value"],
                ]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                let value = try a.requiredString("value")
                guard a.string("ref") != nil || a.string("selector") != nil else {
                    throw ToolError("Provide a ref or selector to locate the control.")
                }
                let json = try safari.runJavaScript(
                    SafariJS.setValue(value: value, ref: a.string("ref"), selector: a.string("selector")),
                    tabId: tabFor(a))
                return .text(json)
            })

        // safari_inspect -----------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_inspect",
                description:
                    "Inspect an element: computed styles, bounding box, attributes, and outerHTML. "
                    + "Locate by 'ref', 'selector', or 'text'.",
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
                    SafariJS.inspect(ref: a.string("ref"), selector: a.string("selector"), text: a.string("text")),
                    tabId: tabFor(a))
                return .text(json)
            })

        // safari_storage -----------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_storage",
                description:
                    "Read or write the page's localStorage, sessionStorage, or cookies. "
                    + "Useful for debugging auth/session state. (Non-httpOnly cookies only.)",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "area": [
                            "type": "string", "enum": ["local", "session", "cookie"],
                            "description": "Which store to act on.",
                        ],
                        "action": [
                            "type": "string", "enum": ["get", "set", "remove", "clear", "all"],
                            "description": "get/set/remove a key, clear all, or list all (cookie: get/all/set/remove).",
                        ],
                        "key": ["type": "string", "description": "Key (for get/set/remove)."],
                        "value": ["type": "string", "description": "Value (for set)."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["area", "action"],
                ]
            ) { args in
                let a = Args(args)
                let area = try a.requiredString("area")
                let action = try a.requiredString("action")
                if ["set", "remove", "clear"].contains(action) { try requireAuth(a) }
                let json = try safari.runJavaScript(
                    SafariJS.storage(area: area, action: action, key: a.string("key"), value: a.string("value")),
                    tabId: tabFor(a))
                return .text(json)
            })

        // safari_wait_for ----------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_wait_for",
                description:
                    "Block until a condition holds, or timeout. Modes: 'selector' (element present), "
                    + "'text' (visible text present), or 'network_idle' (no new network events for a "
                    + "quiet period). Returns whether the condition was met.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "selector": ["type": "string", "description": "Wait until this CSS selector matches an element."],
                        "text": ["type": "string", "description": "Wait until this text appears in the page."],
                        "networkIdle": ["type": "boolean", "description": "Wait until no network events arrive for idleMs."],
                        "timeoutMs": ["type": "integer", "description": "Max wait in ms (default 10000)."],
                        "idleMs": ["type": "integer", "description": "Quiet period for network_idle (default 1000)."],
                        "tabId": tabIdProp,
                    ],
                ]
            ) { args in
                let a = Args(args)
                let tabId = tabFor(a)
                let timeoutMs = a.int("timeoutMs") ?? 10000
                let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)

                if let sel = a.string("selector") {
                    let probe = "(function(){return !!document.querySelector(\(SafariJS.literal(sel)))})()"
                    return .text(pollUntilTrue(probe, safari, tabId, deadline, "selector \(sel)"))
                }
                if let text = a.string("text") {
                    let probe =
                        "(function(){return (document.body?document.body.innerText:'').indexOf(\(SafariJS.literal(text)))>=0})()"
                    return .text(pollUntilTrue(probe, safari, tabId, deadline, "text \"\(text)\""))
                }
                if a.bool("networkIdle") == true {
                    let idleMs = a.int("idleMs") ?? 1000
                    var lastCount = logBuffer.counts().network
                    var lastChange = Date()
                    while Date() < deadline {
                        usleep(150_000)
                        let c = logBuffer.counts().network
                        if c != lastCount { lastCount = c; lastChange = Date() }
                        if Date().timeIntervalSince(lastChange) * 1000 >= Double(idleMs) {
                            return .text("Network idle for \(idleMs)ms.")
                        }
                    }
                    return .text("Timed out waiting for network idle.")
                }
                throw ToolError("Provide one of: selector, text, or networkIdle.")
            })

        // safari_computer ----------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_computer",
                description:
                    "Screenshot-driven control of Safari, like Claude-in-Chrome's computer tool. "
                    + "Coordinates are VIEWPORT pixels in the image returned by the 'screenshot' "
                    + "action. Actions: screenshot, zoom, left_click, right_click, double_click, "
                    + "triple_click, hover, scroll, left_click_drag, key, type, wait, scroll_to. "
                    + "By default actions are dispatched INSIDE the target tab (works in the "
                    + "background — the tab needn't be focused — and shows a cursor/click overlay). "
                    + "Set real:true for true OS-level input (needs the window frontmost + the "
                    + "Accessibility permission) for sites that reject synthetic events.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": [
                                "screenshot", "zoom", "left_click", "right_click", "double_click",
                                "triple_click", "hover", "scroll", "left_click_drag", "key", "type",
                                "wait", "scroll_to",
                            ],
                            "description": "The action to perform.",
                        ],
                        "coordinate": [
                            "type": "array", "items": ["type": "number"],
                            "description": "[x, y] viewport-pixel target for click/hover/scroll (and drag end).",
                        ],
                        "start_coordinate": [
                            "type": "array", "items": ["type": "number"],
                            "description": "[x, y] start point for left_click_drag.",
                        ],
                        "region": [
                            "type": "array", "items": ["type": "number"],
                            "description": "[x0,y0,x1,y1] viewport-pixel rect to crop for 'zoom'.",
                        ],
                        "text": ["type": "string", "description": "Text to type, or key combo for 'key' (e.g. \"cmd+a\", \"Enter\")."],
                        "scroll_direction": ["type": "string", "enum": ["up", "down", "left", "right"], "description": "Direction for 'scroll'."],
                        "scroll_amount": ["type": "integer", "description": "Scroll amount in wheel ticks (~100px each; default 3)."],
                        "modifiers": ["type": "string", "description": "Modifier keys for clicks, e.g. \"cmd\", \"shift+alt\"."],
                        "repeat": ["type": "integer", "description": "Repeat count for 'key' (default 1)."],
                        "duration": ["type": "number", "description": "Seconds to wait for 'wait' (max 10)."],
                        "ref": ["type": "string", "description": "Element ref (from read_page/find) — for clicks and scroll_to (most reliable)."],
                        "real": ["type": "boolean", "description": "Use true OS-level input via CGEvent (needs window focus + Accessibility). Default false (in-tab synthetic events)."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["action"],
                ]
            ) { args in
                let a = Args(args)
                let action = try a.requiredString("action")
                let tabId = tabFor(a)
                let real = a.bool("real") == true
                let mods = a.string("modifiers")
                func coord(_ key: String) -> (x: Int, y: Int)? {
                    guard let arr = a.raw[key]?.arrayValue, arr.count >= 2,
                        let x = arr[0].doubleValue, let y = arr[1].doubleValue
                    else { return nil }
                    return (Int(x.rounded()), Int(y.rounded()))
                }
                // Capture the viewport (CSS-px) image so coordinates match elementFromPoint.
                func viewportShot() throws -> Data {
                    try? safari.activateTabInWindowNoRaise(tabId: tabId)
                    let bounds = try? safari.windowBoundsForCapture(tabId: tabId, raise: false)
                    let winId = (tabId != nil && tabId! >= 1000) ? tabId! / 1000 : nil
                    let png = try ScreenCapture.capturePNG(windowId: winId, matchingBounds: bounds)
                    if let vp = safari.viewportSize(tabId: tabId),
                        let cropped = try? ScreenCapture.cropToViewport(
                            pngData: png, innerW: vp.w, innerH: vp.h)
                    { return cropped }
                    return png
                }
                func img(_ d: Data) -> ToolResult {
                    ToolResult(content: [.image(base64: d.base64EncodedString(), mimeType: "image/png")])
                }
                // For real (CGEvent) mode: raise the window so it receives input, then map.
                func realScreen(_ c: (x: Int, y: Int)) throws -> CGPoint {
                    if tabId != nil { _ = try? safari.activateTab(tabId: tabId); usleep(120_000) }
                    return try safari.viewportPointToScreen(vx: c.x, vy: c.y, tabId: tabId)
                }
                let buttonInt = action == "right_click" ? 2 : 0
                let clicks = action == "double_click" ? 2 : action == "triple_click" ? 3 : 1
                // Gate the acting sub-actions; screenshot/zoom/wait are read-only.
                if !["screenshot", "zoom", "wait"].contains(action) { try requireAuth(a) }

                do {
                    switch action {
                    case "screenshot":
                        return img(try viewportShot())

                    case "zoom":
                        guard let arr = a.raw["region"]?.arrayValue, arr.count >= 4,
                            let x0 = arr[0].doubleValue, let y0 = arr[1].doubleValue,
                            let x1 = arr[2].doubleValue, let y1 = arr[3].doubleValue
                        else { throw ToolError("zoom requires region [x0,y0,x1,y1].") }
                        let vp = try viewportShot()
                        let rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                        return img(try ScreenCapture.crop(pngData: vp, region: rect, scale: 1.0))

                    case "left_click", "right_click", "double_click", "triple_click":
                        if let ref = a.string("ref") {
                            return .text(try safari.runJavaScript(
                                SafariJS.click(ref: ref, selector: nil, text: nil), tabId: tabId))
                        }
                        guard let c = coord("coordinate") else {
                            throw ToolError("\(action) requires coordinate [x,y] or a ref.")
                        }
                        if real {
                            try InputControl.ensureTrusted()
                            let p = try realScreen(c)
                            InputControl.click(
                                at: p, button: buttonInt == 2 ? .right : .left, clicks: clicks,
                                flags: parseFlags(mods))
                            return .text("\(action) at viewport (\(c.x),\(c.y)) [real].")
                        }
                        return .text(try safari.runJavaScript(
                            SafariJS.computerClick(x: c.x, y: c.y, button: buttonInt, clicks: clicks, modifiers: mods),
                            tabId: tabId))

                    case "hover":
                        guard let c = coord("coordinate") else { throw ToolError("hover requires coordinate [x,y].") }
                        if real {
                            try InputControl.ensureTrusted()
                            InputControl.move(to: try realScreen(c))
                            return .text("Moved to viewport (\(c.x),\(c.y)) [real].")
                        }
                        return .text(try safari.runJavaScript(
                            SafariJS.computerHover(x: c.x, y: c.y), tabId: tabId))

                    case "scroll":
                        let ticks = a.int("scroll_amount") ?? 3
                        let dir = a.string("scroll_direction") ?? "down"
                        let c = coord("coordinate")
                        if real {
                            try InputControl.ensureTrusted()
                            var dx = 0, dy = 0
                            switch dir {
                            case "down": dy = ticks; case "up": dy = -ticks
                            case "right": dx = ticks; case "left": dx = -ticks; default: break
                            }
                            let p =
                                try (c.map { try realScreen($0) })
                                ?? (try safari.windowBoundsForCapture(tabId: tabId, raise: false)).map {
                                    CGPoint(x: $0.midX, y: $0.midY)
                                } ?? CGPoint(x: 400, y: 400)
                            InputControl.scroll(at: p, dx: dx, dy: dy)
                            return .text("Scrolled \(dir) [real].")
                        }
                        let px = ticks * 100  // ~100px per tick for the in-page scroll
                        var dx = 0, dy = 0
                        switch dir {
                        case "down": dy = px; case "up": dy = -px
                        case "right": dx = px; case "left": dx = -px; default: break
                        }
                        return .text(try safari.runJavaScript(
                            SafariJS.computerScroll(x: c?.x, y: c?.y, dx: dx, dy: dy), tabId: tabId))

                    case "left_click_drag":
                        guard let s = coord("start_coordinate"), let e = coord("coordinate") else {
                            throw ToolError("left_click_drag requires start_coordinate and coordinate.")
                        }
                        if real {
                            try InputControl.ensureTrusted()
                            InputControl.drag(from: try realScreen(s), to: try realScreen(e), flags: parseFlags(mods))
                            return .text("Dragged [real].")
                        }
                        return .text(try safari.runJavaScript(
                            SafariJS.computerDrag(x1: s.x, y1: s.y, x2: e.x, y2: e.y, modifiers: mods),
                            tabId: tabId))

                    case "key":
                        let combo = try a.requiredString("text")
                        if real {
                            try InputControl.ensureTrusted()
                            try InputControl.pressKey(combo, repeatCount: a.int("repeat") ?? 1)
                            return .text("Pressed \(combo) [real].")
                        }
                        let n = max(1, a.int("repeat") ?? 1)
                        var last = ""
                        for _ in 0..<n { last = try safari.runJavaScript(SafariJS.computerKey(combo: combo), tabId: tabId) }
                        return .text(last)

                    case "type":
                        let text = try a.requiredString("text")
                        if real {
                            try InputControl.ensureTrusted()
                            InputControl.typeText(text)
                            return .text("Typed \(text.count) characters [real].")
                        }
                        return .text(try safari.runJavaScript(SafariJS.computerType(text: text), tabId: tabId))

                    case "wait":
                        let secs = min(max(a.raw["duration"]?.doubleValue ?? 1, 0), 10)
                        usleep(useconds_t(secs * 1_000_000))
                        return .text("Waited \(secs)s.")

                    case "scroll_to":
                        guard let ref = a.string("ref") else { throw ToolError("scroll_to requires a ref.") }
                        return .text(try safari.runJavaScript(
                            SafariJS.scroll(ref: ref, selector: nil, direction: "down", amount: 0), tabId: tabId))

                    default:
                        throw ToolError("Unknown action '\(action)'.")
                    }
                } catch let e as ScreenCapture.Failure {
                    return .failure(e.description)
                } catch let e as InputControl.Failure {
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
                var fields: [String: JSONValue] = [
                    "role": .string(bridge.role),
                    "extensionConnected": .bool(bridge.isConnected),
                    "connections": .int(bridge.connectionCount),
                    "consoleBuffered": .int(counts.console),
                    "networkBuffered": .int(counts.network),
                    "session": .string(safari.sessionId),
                ]
                if let tab = safari.sessionTabId { fields["boundTabId"] = .int(tab) }
                fields.merge(status()) { a, _ in a }
                return .text(jsonText(.object(fields)))
            })

        // safari_upload ------------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_upload",
                description:
                    "Upload a local file to the page without the native file picker. Locate the "
                    + "file <input> (or a drop zone) by 'ref' or 'selector'; the driver reads the "
                    + "file and injects it via a DataTransfer. Files up to 5MB.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "filePath": ["type": "string", "description": "Absolute path to the local file."],
                        "ref": ["type": "string", "description": "A ref (from read_page/find) for the file input or drop zone."],
                        "selector": ["type": "string", "description": "A CSS selector for the file input or drop zone."],
                        "tabId": tabIdProp,
                    ],
                    "required": ["filePath"],
                ]
            ) { args in
                let a = Args(args)
                try requireAuth(a)
                let path = try a.requiredString("filePath")
                guard a.string("ref") != nil || a.string("selector") != nil else {
                    throw ToolError("Provide a ref or selector for the file input / drop zone.")
                }
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                    throw ToolError("Could not read file at \(path).")
                }
                guard data.count <= 5_000_000 else {
                    throw ToolError("File is \(data.count) bytes; the 5MB upload cap was exceeded.")
                }
                let name = (path as NSString).lastPathComponent
                let json = try safari.runJavaScript(
                    SafariJS.uploadFile(
                        ref: a.string("ref"), selector: a.string("selector"),
                        base64: data.base64EncodedString(), filename: name,
                        mime: mimeType(forPath: path)),
                    tabId: tabFor(a))
                return .text(json)
            })

        // safari_clipboard ---------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_clipboard",
                description:
                    "Read or write the macOS system clipboard (for copy/paste workflows). "
                    + "'get' returns the clipboard text; 'set' replaces it. To paste into a field, "
                    + "'get' then safari_type the text; to copy from a page, select text and read it.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["get", "set"], "description": "get or set the clipboard."],
                        "text": ["type": "string", "description": "Text to put on the clipboard (for 'set')."],
                    ],
                    "required": ["action"],
                ]
            ) { args in
                let a = Args(args)
                switch try a.requiredString("action") {
                case "get":
                    return .text(Clipboard.readString() ?? "")
                case "set":
                    Clipboard.writeString(try a.requiredString("text"))
                    return .text("Clipboard set.")
                default:
                    throw ToolError("action must be 'get' or 'set'.")
                }
            })

        // safari_permissions -------------------------------------------------
        r.register(
            ToolSpec(
                name: "safari_permissions",
                description:
                    "List or revoke per-site action permissions. Actions and run_js are gated by "
                    + "an origin allowlist; granting only happens via the user (the Allow dialog "
                    + "shown when Claude first acts on a site, or the extension popup). This tool "
                    + "can 'list' the allowed origins or 'revoke' one — it cannot grant.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string", "enum": ["list", "revoke"],
                            "description": "list allowed origins, or revoke one.",
                        ],
                        "origin": ["type": "string", "description": "Origin to revoke (e.g. https://example.com)."],
                    ],
                    "required": ["action"],
                ]
            ) { args in
                let a = Args(args)
                switch try a.requiredString("action") {
                case "list":
                    return .text(jsonText(["allowed": .array(permissions.all().map { .string($0) })]))
                case "revoke":
                    let o = try a.requiredString("origin")
                    permissions.revoke(o)
                    return .text("Revoked \(o).")
                default:
                    throw ToolError("action must be 'list' or 'revoke'.")
                }
            })

        return r
    }

    /// Best-effort MIME type from a file extension (for safari_upload).
    private static func mimeType(forPath path: String) -> String {
        let map: [String: String] = [
            "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
            "webp": "image/webp", "svg": "image/svg+xml", "heic": "image/heic", "pdf": "application/pdf",
            "txt": "text/plain", "csv": "text/csv", "json": "application/json", "html": "text/html",
            "xml": "text/xml", "zip": "application/zip", "mp4": "video/mp4", "mov": "video/quicktime",
            "webm": "video/webm", "mp3": "audio/mpeg", "doc": "application/msword",
            "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        ]
        return map[(path as NSString).pathExtension.lowercased()] ?? "application/octet-stream"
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
    private static func bridgeResult(entries: [JSONValue], bridge: BridgeCoordinator, emptyHint: String)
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

    /// Pop a native Allow/Deny dialog (via Safari) asking the user to authorize actions on an
    /// origin. Returns true only if the user explicitly clicks Allow. Times out → false.
    private static func promptGrant(origin: String) -> Bool {
        let msg =
            "Allow Claude to act on \(origin)?\n\nThis lets the Safari-MCP driver click, type, "
            + "and run scripts on this site. You can revoke it anytime in the extension popup."
        let source = """
        tell application "Safari"
            activate
            set r to display dialog "\(AppleScript.escape(msg))" with title "Safari MCP — Permission" buttons {"Deny", "Allow"} default button "Allow" cancel button "Deny" giving up after 120
            return button returned of r
        end tell
        """
        let result = try? AppleScript.run(source)
        return result == "Allow"
    }

    /// Parse a "cmd+shift" style modifier string into CGEventFlags for click/drag.
    private static func parseFlags(_ s: String?) -> CGEventFlags {
        guard let s else { return [] }
        var f: CGEventFlags = []
        for m in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch m {
            case "cmd", "command", "meta", "win": f.insert(.maskCommand)
            case "shift": f.insert(.maskShift)
            case "alt", "option", "opt": f.insert(.maskAlternate)
            case "ctrl", "control": f.insert(.maskControl)
            default: break
            }
        }
        return f
    }

    /// Poll a boolean JS probe until it returns true or the deadline passes. The probe must be
    /// an expression evaluating to a JS boolean (runJavaScript coerces it to "true"/"false").
    private static func pollUntilTrue(
        _ probe: String, _ safari: SafariController, _ tabId: Int?, _ deadline: Date,
        _ what: String
    ) -> String {
        while Date() < deadline {
            if let r = try? safari.runJavaScript(probe, tabId: tabId), r == "true" {
                return "Condition met: \(what)."
            }
            usleep(150_000)
        }
        return "Timed out waiting for \(what)."
    }
}
