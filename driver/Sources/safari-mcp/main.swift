import Foundation

// Entry point. Wire Safari control + the console/network bridge → tool registry → MCP
// stdio server, then run the blocking stdio loop.

/// Bridge port: SAFARI_MCP_BRIDGE_PORT or 8787. The extension connects to ws://127.0.0.1:<port>.
func bridgePort() -> UInt16 {
    if let raw = ProcessInfo.processInfo.environment["SAFARI_MCP_BRIDGE_PORT"],
        let p = UInt16(raw)
    {
        return p
    }
    return 8787
}

let safari = SafariController()
let logBuffer = LogBuffer()
let permissions = Permissions()

// Multi-instance: each driver binds its own port. Scan a small range from the base port so
// several Claude sessions can run at once; the extension connects to the whole range and fans
// telemetry out to every driver. The first free port wins.
let basePort = bridgePort()
var started: BridgeServer?
for candidate in basePort..<(basePort + 10) {
    let b = BridgeServer(port: candidate, logBuffer: logBuffer, permissions: permissions)
    do {
        try b.start()
        started = b
        log("bridge listening on ws://127.0.0.1:\(candidate) (waiting for the Safari extension)")
        break
    } catch {
        continue  // port in use (another driver) — try the next
    }
}
if started == nil {
    // Non-fatal: AppleScript-driven tools work without the bridge; only console/network capture
    // and the allowlist push need it.
    log("bridge could not bind any port in \(basePort)..<\(basePort + 10) — capture disabled")
}
// Always have an instance for the registry (unstarted fallback is inert: never connected).
let bridge = started ?? BridgeServer(port: basePort, logBuffer: logBuffer, permissions: permissions)
// When the allowlist changes (grant dialog, popup, revoke), push it to the extension.
permissions.onChange = { origins in
    bridge.broadcast([
        "type": .string("allowlist"), "origins": .array(origins.map { .string($0) }),
    ])
}

let registry = Tools.makeRegistry(
    safari: safari, logBuffer: logBuffer, bridge: bridge, permissions: permissions)
let server = MCPServer(name: "safari-mcp", version: "0.1.0", registry: registry)
server.run()
