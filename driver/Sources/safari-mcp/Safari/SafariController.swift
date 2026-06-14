import CoreGraphics
import Foundation

/// One Safari tab. `tabId` encodes the window's STABLE id + the tab's index
/// (windowId*1000 + tabIndex), so a tab keeps the same address across focus/z-order changes
/// and tabs in non-front windows can be targeted reliably.
struct TabInfo {
    let windowId: Int
    let tabIndex: Int
    let isActive: Bool
    let url: String
    let title: String

    var tabId: Int { windowId * 1000 + tabIndex }
}

/// Drives Safari through its AppleScript dictionary. `runJavaScript` is the workhorse:
/// it evaluates JS in a tab's document (requires Develop ▸ "Allow JavaScript from Apple
/// Events"), which is how every DOM-level tool reads and acts on the page.
final class SafariController {

    /// This driver's session token. It's injected into every page the session touches so the
    /// extension can stamp that tab's console/network telemetry with it; the bridge broker then
    /// routes each event to the session that owns the tab.
    let sessionId: String
    init(sessionId: String) { self.sessionId = sessionId }

    /// The tab THIS MCP session has adopted. Once set — by `safari_new_tab`, or by passing an
    /// explicit `tabId` to any tool — tools called with no `tabId` target this tab instead of
    /// whatever Safari window happens to be frontmost. That's what keeps concurrent Claude
    /// sessions from fighting over the front tab: each driver process is one session, and the
    /// MCP server handles requests serially, so a plain var needs no locking.
    private(set) var sessionTabId: Int?

    /// Adopt `tabId` as the session's tab. nil is ignored so a tool call without a tabId never
    /// accidentally clears an existing binding.
    func bind(tabId: Int?) { if let tabId { sessionTabId = tabId } }

    /// Drop the session binding if it points at `tabId` (e.g. that tab was just closed), so the
    /// next no-tabId call falls back to the frontmost document rather than a dead tab.
    func unbindIfBound(tabId: Int?) { if let tabId, sessionTabId == tabId { sessionTabId = nil } }

    /// The tab a tool should act on: the explicit `tabId` if given, else the session's bound
    /// tab, else nil (the frontmost document). Pass the result anywhere a tabId is expected.
    func resolve(_ explicit: Int?) -> Int? { explicit ?? sessionTabId }

    /// Run JS in the target document and return its result coerced to text.
    /// Callers that want structured data should have the JS return a JSON string.
    @discardableResult
    func runJavaScript(_ js: String, tabId: Int? = nil) throws -> String {
        // Stamp the session token first (guarded, so non-HTML docs like PDFs can't break the
        // command) so the extension tags this tab's telemetry to this session. It piggybacks
        // on the existing call — no extra AppleScript round-trip.
        let stamped = "try{window.__smcpSession=\(SafariJS.literal(sessionId))}catch(e){};\n" + js
        let source = """
        tell application "Safari"
            do JavaScript "\(AppleScript.escape(stamped))" in \(targetClause(tabId))
        end tell
        """
        return try AppleScript.run(source)
    }

    /// Enumerate all tabs across all Safari windows.
    func listTabs() throws -> [TabInfo] {
        let raw = try AppleScript.run(Self.listTabsSource)
        var tabs: [TabInfo] = []
        // Rows are RS-delimited (0x1e), fields US-delimited (0x1f) — control chars that
        // can't appear in page titles/URLs, so titles with tabs/newlines parse correctly.
        for row in raw.split(separator: "\u{1e}", omittingEmptySubsequences: true) {
            let f = row.split(separator: "\u{1f}", maxSplits: 4, omittingEmptySubsequences: false)
            guard f.count >= 5 else { continue }
            tabs.append(
                TabInfo(
                    windowId: Int(f[0]) ?? 0,
                    tabIndex: Int(f[1]) ?? 0,
                    isActive: f[2] == "1",
                    url: String(f[3]),
                    title: String(f[4])
                ))
        }
        return tabs
    }

    /// Navigate the target tab (default: front document) and optionally wait for the NEW
    /// document to load. Uses a navigation stamp so we don't falsely report "complete" while
    /// the OLD page is still up.
    @discardableResult
    func navigate(to url: String, tabId: Int? = nil, waitForLoad: Bool = true) throws -> String {
        // Stamp the current document; the new document won't have this marker. Best-effort
        // (silently a no-op if the JS gate is off — waitForNavigation then bails on code 8).
        _ = try? runJavaScript("(function(){window.__smcpNav=1;return 1})()", tabId: tabId)

        let source = """
        tell application "Safari"
            set URL of \(targetClause(tabId)) to "\(AppleScript.escape(url))"
        end tell
        """
        _ = try AppleScript.run(source)

        if waitForLoad { waitForNavigation(to: url, tabId: tabId, timeoutMs: 15000) }
        return (try? currentURL(tabId: tabId)) ?? url
    }

    /// Current URL of the target document.
    func currentURL(tabId: Int? = nil) throws -> String {
        try runJavaScript("(function(){return location.href})()", tabId: tabId)
    }

    /// Screen bounds (top-left origin, points) of the window owning `tabId`, for screenshot
    /// correlation. When `raise` is true the window is brought to the front of Safari first
    /// (and Safari activated). nil tabId / front window returns the front window's bounds.
    /// Returns nil if Safari can't report bounds (e.g. no windows).
    func windowBoundsForCapture(tabId: Int?, raise: Bool) throws -> CGRect? {
        let winClause: String
        if let tabId, tabId >= 1000 {
            winClause = "window id \(tabId / 1000)"
        } else {
            winClause = "front window"
        }
        let raiseLines = raise ? "set index of \(winClause) to 1\n    activate\n    " : ""
        let source = """
        tell application "Safari"
            \(raiseLines)set b to bounds of \(winClause)
            set AppleScript's text item delimiters to ","
            return b as text
        end tell
        """
        let raw = try AppleScript.run(source)
        let n = raw.split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard n.count == 4 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2] - n[0], height: n[3] - n[1])
    }

    /// The window's current z-order position (1 = frontmost), used to pick the matching window
    /// out of CGWindowList's front-to-back ordering — the only reliable discriminator when
    /// several Safari windows are stacked at identical bounds. nil tabId → 1 (front window).
    func windowZIndex(tabId: Int?) -> Int? {
        let clause = (tabId != nil && tabId! >= 1000) ? "window id \(tabId! / 1000)" : "front window"
        guard let raw = try? AppleScript.run("tell application \"Safari\" to return index of \(clause)"),
            let i = Int(raw.trimmingCharacters(in: .whitespaces))
        else { return nil }
        return i
    }

    /// Current URL of a tab via AppleScript (`URL of tab`) — no page JS, so it can be used to
    /// resolve a tab's origin for permission checks without tripping the gate it guards.
    func tabURL(tabId: Int?) throws -> String {
        try AppleScript.run("tell application \"Safari\" to return (URL of \(tabClause(tabId)) as text)")
    }

    /// Make `tabId`'s tab the active tab of its window WITHOUT raising the window — so a
    /// background tab can be screenshotted while the user stays in another app/window. No-op
    /// for nil tabId (already the front window's active tab).
    func activateTabInWindowNoRaise(tabId: Int?) throws {
        guard let tabId, tabId >= 1000 else { return }
        let w = tabId / 1000, t = tabId % 1000
        let source = """
        tell application "Safari" to set current tab of window id \(w) to tab \(t) of window id \(w)
        """
        _ = try? AppleScript.run(source)
    }

    /// Viewport size (CSS px) of the target document, via innerWidth/innerHeight (the values
    /// Safari reports reliably). Returns nil if unavailable.
    func viewportSize(tabId: Int?) -> (w: Int, h: Int)? {
        guard let raw = try? runJavaScript("(function(){return innerWidth+','+innerHeight})()", tabId: tabId)
        else { return nil }
        let n = raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard n.count == 2 else { return nil }
        return (n[0], n[1])
    }

    /// Map a VIEWPORT coordinate (CSS px) to a global screen point, for real-CGEvent mode. Uses
    /// the window's screen bounds + the chrome height derived from innerHeight (chrome at top).
    func viewportPointToScreen(vx: Int, vy: Int, tabId: Int?) throws -> CGPoint {
        guard let b = try windowBoundsForCapture(tabId: tabId, raise: false) else {
            throw ToolError("Could not locate the Safari window to map coordinates.")
        }
        let chromeTop = (viewportSize(tabId: tabId).map { b.height - CGFloat($0.h) }) ?? 0
        return CGPoint(x: b.minX + CGFloat(vx), y: b.minY + max(0, chromeTop) + CGFloat(vy))
    }

    /// Map a pixel coordinate in a full-window screenshot to a global screen point (top-left
    /// origin, points) suitable for CGEvent. Uses the window's origin + the display backing
    /// scale (screenshots are physical px; px / scale = points offset). Independent of page zoom.
    func imagePointToScreen(imageX: Double, imageY: Double, tabId: Int?) throws -> CGPoint {
        guard let b = try windowBoundsForCapture(tabId: tabId, raise: false) else {
            throw ToolError("Could not locate the Safari window to map coordinates.")
        }
        let scale = InputControl.backingScale(forTopLeftPoint: b.origin)
        return CGPoint(x: b.minX + imageX / scale, y: b.minY + imageY / scale)
    }

    // MARK: - Tabs & window (AppleScript)

    /// Open a new tab (in the front window, or a new document if none), optionally at `url`.
    /// Returns the new tab's stable `tabId` so the session can bind to it.
    @discardableResult
    func newTab(url: String?) throws -> Int {
        let props = url.map { " with properties {URL:\"\(AppleScript.escape($0))\"}" } ?? ""
        // No `activate`: the tab is created and made current in its window (so it renders for
        // screenshots and is drivable by id) WITHOUT pulling Safari to the foreground — so it
        // won't interrupt whatever app/window the user is in. We then read back the owning
        // window's stable id + the new tab's index to form its tabId.
        let source = """
        tell application "Safari"
            if (count of windows) is 0 then
                make new document\(props)
                set w to window 1
            else
                tell front window to set current tab to (make new tab\(props))
                set w to front window
            end if
            return ((id of w) as text) & "," & ((index of current tab of w) as text)
        end tell
        """
        let raw = try AppleScript.run(source)
        let f = raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard f.count == 2 else {
            throw ToolError("Opened a new tab but could not resolve its id.")
        }
        return f[0] * 1000 + f[1]
    }

    /// Close the tab addressed by `tabId` (default: current tab of the front window).
    @discardableResult
    func closeTab(tabId: Int?) throws -> String {
        _ = try AppleScript.run("tell application \"Safari\" to close \(tabClause(tabId))")
        return "Closed tab."
    }

    /// Make `tabId`'s tab current and raise its window.
    @discardableResult
    func activateTab(tabId: Int?) throws -> String {
        let source = """
        tell application "Safari"
            set index of \(windowClause(tabId)) to 1
            set current tab of \(windowClause(tabId)) to \(tabClause(tabId))
            activate
        end tell
        """
        _ = try AppleScript.run(source)
        return "Activated tab."
    }

    /// Resize the window owning `tabId`, keeping its top-left origin.
    @discardableResult
    func setWindowSize(width: Int, height: Int, tabId: Int?) throws -> String {
        let win = windowClause(tabId)
        let source = """
        tell application "Safari"
            set b to bounds of \(win)
            set bounds of \(win) to {item 1 of b, item 2 of b, (item 1 of b) + \(width), (item 2 of b) + \(height)}
        end tell
        """
        _ = try AppleScript.run(source)
        return "Resized window to \(width)×\(height)."
    }

    // MARK: - Internals

    /// AppleScript reference to a *tab* for tabId (vs. targetClause's *document*).
    /// nil → the current tab of the front window.
    private func tabClause(_ tabId: Int?) -> String {
        guard let tabId else { return "current tab of front window" }
        if tabId >= 1000 { return "tab \(tabId % 1000) of window id \(tabId / 1000)" }
        return "tab \(tabId) of front window"
    }

    /// AppleScript reference to the window owning tabId (by stable id). nil / front-window
    /// tabIds → front window.
    private func windowClause(_ tabId: Int?) -> String {
        guard let tabId, tabId >= 1000 else { return "front window" }
        return "window id \(tabId / 1000)"
    }

    /// Resolve a tabId to an AppleScript document reference. tabId >= 1000 encodes
    /// windowId*1000+tab (window addressed by its stable id); smaller values are a tab index in
    /// the front window; nil targets the front document.
    private func targetClause(_ tabId: Int?) -> String {
        guard let tabId else { return "front document" }
        if tabId >= 1000 {
            let wid = tabId / 1000
            let t = tabId % 1000
            return "tab \(t) of window id \(wid)"
        }
        return "tab \(tabId) of front window"
    }

    /// Poll until the NEW document has finished loading (no stamp + readyState complete),
    /// or — for same-document navigations where the stamp survives — until readyState is
    /// complete and the URL matches the target. Bails immediately if the JS gate is off.
    private func waitForNavigation(to target: String, tabId: Int?, timeoutMs: Int) {
        let probe =
            "(function(){return JSON.stringify({nav: !!window.__smcpNav, ready: document.readyState, href: location.href})})()"
        let wanted = Self.normalize(target)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            do {
                let raw = try runJavaScript(probe, tabId: tabId)
                if let v = try? JSONValue.decode(Data(raw.utf8)) {
                    let nav = v["nav"]?.boolValue ?? false
                    let ready = v["ready"]?.stringValue ?? ""
                    let href = v["href"]?.stringValue ?? ""
                    if ready == "complete" && (!nav || Self.normalize(href) == wanted) { return }
                }
            } catch let e as AppleScript.Failure where e.code == 8 {
                return  // JS gate disabled — don't hang for the full timeout
            } catch {
                // Transient error while the document swaps out — keep polling.
            }
            usleep(200_000)  // 200ms
        }
    }

    /// Normalize a URL for comparison: drop the fragment and a trailing slash.
    private static func normalize(_ s: String) -> String {
        var t = s
        if let h = t.firstIndex(of: "#") { t = String(t[..<h]) }
        if t.hasSuffix("/") { t.removeLast() }
        return t
    }

    /// AppleScript that emits one record per tab, fields separated by US (0x1f) and rows by
    /// RS (0x1e): `windowIndex ␟ tabIndex ␟ isActive ␟ url ␟ title ␞`. Non-browser windows
    /// and tabs missing a URL/title are tolerated.
    private static let listTabsSource = """
        tell application "Safari"
            set fieldSep to (character id 31)
            set rowSep to (character id 30)
            set output to ""
            repeat with w in windows
                try
                    set winId to (id of w)
                on error
                    set winId to -1
                end try
                try
                    set activeTabIndex to (index of current tab of w)
                on error
                    set activeTabIndex to -1
                end try
                set tabIndex to 0
                try
                    repeat with t in tabs of w
                        set tabIndex to tabIndex + 1
                        set activeFlag to "0"
                        if tabIndex is activeTabIndex then set activeFlag to "1"
                        set theURL to ""
                        try
                            set theURL to (URL of t) as text
                        end try
                        set theTitle to ""
                        try
                            set theTitle to (name of t) as text
                        end try
                        set output to output & winId & fieldSep & tabIndex & fieldSep & activeFlag & fieldSep & theURL & fieldSep & theTitle & rowSep
                    end repeat
                end try
            end repeat
            return output
        end tell
        """
}
