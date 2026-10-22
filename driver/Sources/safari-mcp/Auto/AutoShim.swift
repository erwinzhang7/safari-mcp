import Foundation

/// Auto mode (`safari-mcp mode auto`, or `--auto`): the stdio process a Claude session spawns becomes a thin shim.
///
/// initialize / ping / tools/list are answered locally (no server needed, nothing started).
/// The first tools/call connects to the shared server, kickstarting its LaunchAgent if it isn't
/// running, and every tools/call after that is forwarded over the same connection. If the
/// server can't be reached the shim falls back to running the tool in-process, exactly as the
/// plain stdio mode does, and stays in-process for the rest of the session.
///
/// The session's bound tab is mirrored here from each response, so a reconnect to a restarted
/// server or a fallback keeps targeting the same tab instead of the frontmost one.
final class AutoShim {
    private let config: AutoConfig
    private let sessionId = makeSessionId()
    private let noFallback = ProcessInfo.processInfo.environment["SAFARI_MCP_NO_FALLBACK"] == "1"
    private let localRuntime: Runtime
    private let localSession: Session
    private var link: LineSocket?
    private var fallback = false
    private var boundTab: Int?

    init(config: AutoConfig) {
        self.config = config
        localRuntime = Runtime(mode: "auto (in-process fallback)", helloSession: sessionId)
        localSession = Session(id: sessionId, runtime: localRuntime)
        localRuntime.add(localSession)
    }

    func run() -> Never {
        Lifetime.exitWhenParentDies()
        let dispatcher = MCPDispatcher(
            name: "safari-mcp", version: safariMCPVersion,
            toolList: { [localSession] in localSession.registry.all },
            toolsCall: { [self] in self.toolsCall($0) })
        StdioTransport().serve(dispatcher)
        log("auto mode: session \(sessionId); server 127.0.0.1:\(config.port) on first tool call")
        RunLoop.main.run()
        exit(0)
    }

    private enum Exchange {
        case response(JSONValue)
        case bye  // server is exiting and did not run the request
        case lost  // connection dropped; the request may or may not have run
    }

    /// Called serially by the stdio worker.
    private func toolsCall(_ message: JSONValue) -> JSONValue {
        if !fallback {
            for _ in 0..<2 {
                guard let sock = link ?? connect() else { break }
                link = sock
                switch exchange(sock, message) {
                case .response(let r):
                    return strip(r)
                case .bye:
                    link = nil
                    continue  // not run: safe to resend on a fresh connection
                case .lost:
                    link = nil
                    return MCPDispatcher.response(
                        message["id"],
                        result: ToolResult.failure(
                            "Lost the connection to the safari-mcp server during this call; it may or "
                                + "may not have taken effect. Check the page state, then retry."
                        ).toJSON())
                }
            }
            if noFallback {
                return MCPDispatcher.response(
                    message["id"],
                    result: ToolResult.failure(
                        "safari-mcp server unavailable on 127.0.0.1:\(config.port) (fallback disabled)."
                    ).toJSON())
            }
            fallback = true
            log("auto mode: server unavailable — running tools in-process for this session")
            if let tab = boundTab { localSession.safari.bind(tabId: tab) }
        }
        return localSession.call(message, runtime: localRuntime)
    }

    private func exchange(_ sock: LineSocket, _ message: JSONValue) -> Exchange {
        // A link that died while idle: nothing was delivered, so reconnecting is safe.
        if sock.peerClosed { return .bye }
        guard sock.send(message) else { return .bye }
        let id = message["id"]
        while let reply = sock.readJSON() {
            if reply["type"]?.stringValue == "bye" { return .bye }
            if reply["id"] == id { return .response(reply) }
        }
        return .lost
    }

    /// Record the session's bound tab and drop the server-only field.
    private func strip(_ response: JSONValue) -> JSONValue {
        guard case .object(var o) = response, let meta = o.removeValue(forKey: "smcp") else {
            return response
        }
        if let tab = meta["tab"]?.intValue { boundTab = tab } else if meta["tab"] == .null { boundTab = nil }
        return .object(o)
    }

    // MARK: - Connecting

    private func connect() -> LineSocket? {
        if let s = handshake() { return s }
        if config.launchdLabel.isEmpty { return nil }
        guard kickstart() else { return nil }
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            usleep(100_000)
            if let s = handshake() { return s }
        }
        log("auto mode: server did not come up within 6 s of kickstart")
        return nil
    }

    private func handshake() -> LineSocket? {
        guard let token = config.readToken(), let sock = LineSocket.connect(port: config.port) else {
            return nil
        }
        sock.setReadTimeout(3)
        var hello: [String: JSONValue] = [
            "type": "hello", "token": .string(token), "session": .string(sessionId),
            "pid": .int(Int(getpid())), "version": .string(safariMCPVersion),
        ]
        if let tab = boundTab { hello["tab"] = .int(tab) }
        guard sock.send(.object(hello)), let reply = sock.readJSON() else { return nil }
        guard reply["type"]?.stringValue == "welcome" else {
            log("auto mode: server refused the connection: \(reply["error"]?.stringValue ?? "?")")
            return nil
        }
        if let v = reply["version"]?.stringValue, v != safariMCPVersion {
            log("auto mode: server is \(v), this shim is \(safariMCPVersion)")
        }
        sock.setReadTimeout(0)
        return sock
    }

    /// `launchctl kickstart gui/<uid>/<label>`: starts the LaunchAgent if it isn't running.
    /// False when the job isn't loaded, so an uninstalled server costs no waiting.
    private func kickstart() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "gui/\(getuid())/\(config.launchdLabel)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            log("auto mode: launchctl kickstart \(config.launchdLabel) failed (status \(p.terminationStatus))")
            return false
        }
        return true
    }
}
