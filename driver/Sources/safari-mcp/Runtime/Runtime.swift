import Foundation

let safariMCPVersion = "0.2.0"

/// Bridge base port: SAFARI_MCP_BRIDGE_PORT or 8787. The extension connects to ws://127.0.0.1:<port>.
func bridgePort() -> UInt16 {
    if let raw = ProcessInfo.processInfo.environment["SAFARI_MCP_BRIDGE_PORT"], let p = UInt16(raw) {
        return p
    }
    return 8787
}

/// Per-session id. Stamped into the pages a session drives so the broker can route each tab's
/// telemetry back to the right session. Overridable via SAFARI_MCP_SESSION (tests).
func makeSessionId() -> String {
    if let s = ProcessInfo.processInfo.environment["SAFARI_MCP_SESSION"], !s.isEmpty { return s }
    return "s-" + UUID().uuidString.prefix(8).lowercased()
}

/// One MCP client: its tab binding (inside SafariController), its own console/network buffer
/// and a tool registry bound to both. A stdio driver hosts one; the shared server one per
/// connected shim.
final class Session {
    let id: String
    let safari: SafariController
    let logBuffer = LogBuffer()
    private(set) var registry: ToolRegistry!

    init(id: String, runtime: Runtime) {
        self.id = id
        self.safari = SafariController(sessionId: id)
        self.registry = Tools.makeRegistry(
            safari: safari, logBuffer: logBuffer, bridge: runtime.bridge,
            permissions: runtime.permissions, status: { [weak runtime] in runtime?.status() ?? [:] })
    }

    /// Run one tools/call request. Starts the shared bridge on first use.
    func call(_ message: JSONValue, runtime: Runtime) -> JSONValue {
        runtime.startBridge()
        return MCPDispatcher.runToolCall(message, registry: registry)
    }
}

/// What a process shares between its sessions: the allowlist and the one bridge connection
/// to the Safari extension. Nothing here touches Safari, the network or the disk until the
/// first tool call.
final class Runtime {
    let mode: String
    let permissions = Permissions()
    private(set) var bridge: BridgeCoordinator!
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]

    init(mode: String, helloSession: String) {
        self.mode = mode
        bridge = BridgeCoordinator(
            port: bridgePort(), sessionId: helloSession, permissions: permissions,
            sink: { [weak self] event in self?.route(event) },
            control: { ModeBridge.handle($0, hostRole: mode) })
    }

    func startBridge() { bridge.start() }

    func add(_ session: Session) {
        lock.lock(); sessions[session.id] = session; lock.unlock()
    }

    func remove(_ id: String) {
        lock.lock(); sessions.removeValue(forKey: id); lock.unlock()
    }

    func session(_ id: String) -> Session? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]
    }

    var sessionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    /// Telemetry from the bridge: keep it only if one of our sessions owns the tab.
    private func route(_ event: JSONValue) {
        guard let sid = event["session"]?.stringValue, let s = session(sid) else { return }
        s.logBuffer.ingest(event)
    }

    /// Extra fields for safari_bridge_status.
    func status() -> [String: JSONValue] {
        ["mode": .string(mode), "sessions": .int(sessionCount), "pid": .int(Int(getpid())),
         "version": .string(safariMCPVersion)]
    }
}
