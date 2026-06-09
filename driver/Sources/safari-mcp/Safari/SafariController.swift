import CoreGraphics
import Foundation

/// One Safari tab. `tabId` is an opaque address encoding window + tab (windowIndex*1000 +
/// tabIndex) so a tab in a non-front window can still be targeted.
struct TabInfo {
    let windowIndex: Int
    let tabIndex: Int
    let isActive: Bool
    let url: String
    let title: String

    /// Stable-ish address passed to other tools' tabId.
    var tabId: Int { windowIndex * 1000 + tabIndex }
}

/// Drives Safari through its AppleScript dictionary. `runJavaScript` is the workhorse:
/// it evaluates JS in a tab's document (requires Develop ▸ "Allow JavaScript from Apple
/// Events"), which is how every DOM-level tool reads and acts on the page.
final class SafariController {

    /// Run JS in the target document and return its result coerced to text.
    /// Callers that want structured data should have the JS return a JSON string.
    @discardableResult
    func runJavaScript(_ js: String, tabId: Int? = nil) throws -> String {
        let source = """
        tell application "Safari"
            do JavaScript "\(AppleScript.escape(js))" in \(targetClause(tabId))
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
                    windowIndex: Int(f[0]) ?? 0,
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
            winClause = "window \(tabId / 1000)"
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

    // MARK: - Internals

    /// Resolve a tabId to an AppleScript element reference. tabId >= 1000 encodes
    /// window*1000+tab; smaller values are treated as a tab index in the front window;
    /// nil targets the front document.
    private func targetClause(_ tabId: Int?) -> String {
        guard let tabId else { return "front document" }
        if tabId >= 1000 {
            let w = tabId / 1000
            let t = tabId % 1000
            return "tab \(t) of window \(w)"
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
            set windowIndex to 0
            repeat with w in windows
                set windowIndex to windowIndex + 1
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
                        set output to output & windowIndex & fieldSep & tabIndex & fieldSep & activeFlag & fieldSep & theURL & fieldSep & theTitle & rowSep
                    end repeat
                end try
            end repeat
            return output
        end tell
        """
}
