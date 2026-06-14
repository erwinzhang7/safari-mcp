import Foundation

// Entry point. Wire Safari control + the console/network bridge → tool registry → MCP
// stdio server, then run the blocking stdio loop.

/// Bridge base port: SAFARI_MCP_BRIDGE_PORT or 8787. The extension connects to ws://127.0.0.1:<port>.
func bridgePort() -> UInt16 {
    if let raw = ProcessInfo.processInfo.environment["SAFARI_MCP_BRIDGE_PORT"], let p = UInt16(raw) {
        return p
    }
    return 8787
}

/// Per-driver session id. Stamped into the pages this session drives so the broker can route
/// each tab's telemetry back to the right session. Overridable via SAFARI_MCP_SESSION (tests).
func makeSessionId() -> String {
    if let s = ProcessInfo.processInfo.environment["SAFARI_MCP_SESSION"], !s.isEmpty { return s }
    return "s-" + UUID().uuidString.prefix(8).lowercased()
}

let sessionId = makeSessionId()
let safari = SafariController(sessionId: sessionId)
let logBuffer = LogBuffer()
let permissions = Permissions()

// The bridge coordinator elects this session as broker (binds the port) or client (connects to
// whoever did), and re-elects on failover. Several Claude sessions can run at once; each gets
// its own console/network capture, routed by the per-session token.
let bridge = BridgeCoordinator(
    port: bridgePort(), sessionId: sessionId, logBuffer: logBuffer, permissions: permissions)
bridge.start()
log("session \(sessionId) starting (bridge base port \(bridgePort()))")

let registry = Tools.makeRegistry(
    safari: safari, logBuffer: logBuffer, bridge: bridge, permissions: permissions)
let server = MCPServer(name: "safari-mcp", version: "0.1.0", registry: registry)
server.run()
