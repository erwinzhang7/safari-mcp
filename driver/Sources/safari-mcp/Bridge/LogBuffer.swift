import Foundation

/// Thread-safe ring buffers for telemetry streamed from the Safari extension over the
/// WebSocket bridge. The bridge writes from its own dispatch queue; MCP tools read from
/// the main (stdio) thread — hence the lock.
final class LogBuffer {
    private let lock = NSLock()
    private var console: [JSONValue] = []
    private var network: [JSONValue] = []
    private let cap: Int

    init(cap: Int = 2000) { self.cap = cap }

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
        lock.lock()
        defer { lock.unlock() }
        return Array(console.suffix(limit))
    }

    func networkEntries(limit: Int) -> [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return Array(network.suffix(limit))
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
}
