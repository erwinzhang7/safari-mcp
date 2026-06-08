import Foundation

/// One Safari tab, identified by 1-based window/tab indices (Safari's AppleScript model).
struct TabInfo {
    let windowIndex: Int
    let tabIndex: Int
    let isActive: Bool
    let url: String
    let title: String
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
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let f = line.split(
                separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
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

    /// Navigate the target tab (default: front document) and optionally wait for load.
    @discardableResult
    func navigate(to url: String, tabId: Int? = nil, waitForLoad: Bool = true) throws -> String {
        let source = """
        tell application "Safari"
            set URL of \(targetClause(tabId)) to "\(AppleScript.escape(url))"
        end tell
        """
        _ = try AppleScript.run(source)
        if waitForLoad { waitForReadyState(tabId: tabId, timeoutMs: 15000) }
        return (try? runJavaScript("(function(){return location.href})()", tabId: tabId)) ?? url
    }

    /// Current URL of the target document.
    func currentURL(tabId: Int? = nil) throws -> String {
        try runJavaScript("(function(){return location.href})()", tabId: tabId)
    }

    // MARK: - Internals

    private func targetClause(_ tabId: Int?) -> String {
        if let tabId { return "tab \(tabId) of front window" }
        return "front document"
    }

    /// Poll document.readyState until "complete" or timeout (best effort; ignores errors
    /// such as the JS gate not yet being granted).
    private func waitForReadyState(tabId: Int?, timeoutMs: Int) {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if let state = try? runJavaScript(
                "(function(){return document.readyState})()", tabId: tabId),
                state == "complete"
            {
                return
            }
            usleep(200_000)  // 200ms
        }
    }

    /// AppleScript that emits one tab-separated line per tab:
    /// `windowIndex \t tabIndex \t isActive \t url \t title`. Non-browser windows and
    /// tabs missing a URL/title are tolerated.
    private static let listTabsSource = """
        tell application "Safari"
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
                        set output to output & windowIndex & tab & tabIndex & tab & activeFlag & tab & theURL & tab & theTitle & linefeed
                    end repeat
                end try
            end repeat
            return output
        end tell
        """
}
