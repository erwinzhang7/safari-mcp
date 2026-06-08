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
let bridge = BridgeServer(port: bridgePort(), logBuffer: logBuffer)

do {
    try bridge.start()
    log("bridge listening on ws://127.0.0.1:\(bridgePort()) (waiting for the Safari extension)")
} catch {
    // Non-fatal: the AppleScript-driven tools work without the bridge; only console/network
    // capture needs it.
    log("bridge failed to start: \(String(describing: error)) — console/network tools disabled")
}

let registry = Tools.makeRegistry(safari: safari, logBuffer: logBuffer, bridge: bridge)
let server = MCPServer(name: "safari-mcp", version: "0.1.0", registry: registry)
server.run()
