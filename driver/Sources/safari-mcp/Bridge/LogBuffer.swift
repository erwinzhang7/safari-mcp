import Foundation

/// Filters applied (over the full buffer) before taking the last `limit` entries.
struct NetworkFilter {
    var urlContains: String?
    var statusExpr: String?  // "404", ">=400", "<500", ">399", "<=200"
    var method: String?  // case-insensitive
    var kind: String?  // "fetch" | "xhr"
    var since: Int?  // ts (epoch ms) lower bound, inclusive
}
struct ConsoleFilter {
    var level: String?  // "error", "warn", "log", ...
    var contains: String?  // substring of text (case-insensitive)
    var since: Int?  // ts (epoch ms) lower bound, inclusive
}

/// Thread-safe ring buffers for telemetry streamed from the Safari extension over the
/// WebSocket bridge. The bridge writes from its own dispatch queue; MCP tools read from
/// the main (stdio) thread — hence the lock.
final class LogBuffer {
    private let lock = NSLock()
    private var console: [JSONValue] = []
    private var network: [JSONValue] = []
    private let cap: Int

    // 500: network events can now carry up to ~16KB request/response bodies, so we keep
    // fewer of them than the old body-less 2000 to bound memory (~10MB worst case).
    init(cap: Int = 500) { self.cap = cap }

    /// Ingest one event from the extension. Routes by its "type" field.
    func ingest(_ event: JSONValue) {
        guard let type = event["type"]?.stringValue else { return }
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case "console":
            console.append(event)
            trim(&console)
        case "network":
            network.append(event)
            trim(&network)
        default:
            break
        }
    }

    func consoleEntries(limit: Int) -> [JSONValue] {
        consoleEntries(limit: limit, filter: ConsoleFilter())
    }

    func networkEntries(limit: Int) -> [JSONValue] {
        networkEntries(limit: limit, filter: NetworkFilter())
    }

    /// Filter the FULL buffer before taking the last `limit` — otherwise we'd only filter the
    /// tail and miss older matches.
    func consoleEntries(limit: Int, filter: ConsoleFilter) -> [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return Array(console.filter { Self.matches($0, filter) }.suffix(limit))
    }

    func networkEntries(limit: Int, filter: NetworkFilter) -> [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return Array(network.filter { Self.matches($0, filter) }.suffix(limit))
    }

    func counts() -> (console: Int, network: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (console.count, network.count)
    }

    func clearConsole() {
        lock.lock(); console.removeAll(); lock.unlock()
    }
    func clearNetwork() {
        lock.lock(); network.removeAll(); lock.unlock()
    }

    private func trim(_ arr: inout [JSONValue]) {
        if arr.count > cap { arr.removeFirst(arr.count - cap) }
    }

    // MARK: - Filter predicates

    private static func matches(_ e: JSONValue, _ f: NetworkFilter) -> Bool {
        if let u = f.urlContains,
            !(e["url"]?.stringValue ?? "").localizedCaseInsensitiveContains(u) { return false }
        if let m = f.method,
            (e["method"]?.stringValue ?? "").caseInsensitiveCompare(m) != .orderedSame { return false }
        if let k = f.kind, (e["kind"]?.stringValue ?? "") != k { return false }
        if let s = f.since, (e["ts"]?.intValue ?? 0) < s { return false }
        if let expr = f.statusExpr {
            guard let st = e["status"]?.intValue, statusMatches(st, expr) else { return false }
        }
        return true
    }

    private static func matches(_ e: JSONValue, _ f: ConsoleFilter) -> Bool {
        if let l = f.level,
            (e["level"]?.stringValue ?? "").caseInsensitiveCompare(l) != .orderedSame { return false }
        if let c = f.contains,
            !(e["text"]?.stringValue ?? "").localizedCaseInsensitiveContains(c) { return false }
        if let s = f.since, (e["ts"]?.intValue ?? 0) < s { return false }
        return true
    }

    /// Parse a status expression: a bare number is exact-match; a leading comparator
    /// (>=, <=, >, <, =) compares. Malformed expressions match nothing (return false).
    private static func statusMatches(_ status: Int, _ expr: String) -> Bool {
        let t = expr.trimmingCharacters(in: .whitespaces)
        func num(_ s: Substring) -> Int? { Int(s.trimmingCharacters(in: .whitespaces)) }
        if t.hasPrefix(">="), let n = num(t.dropFirst(2)) { return status >= n }
        if t.hasPrefix("<="), let n = num(t.dropFirst(2)) { return status <= n }
        if t.hasPrefix(">"), let n = num(t.dropFirst(1)) { return status > n }
        if t.hasPrefix("<"), let n = num(t.dropFirst(1)) { return status < n }
        if t.hasPrefix("="), let n = num(t.dropFirst(1)) { return status == n }
        if let n = Int(t) { return status == n }
        return false
    }
}
