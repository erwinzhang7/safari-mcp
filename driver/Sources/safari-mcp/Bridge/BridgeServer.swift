import Foundation
import Network

/// The BROKER role of the bridge. Whichever driver binds the port runs this. It owns the one
/// WebSocket the Safari extension connects to, and multiplexes it across every Claude session:
///
///   • The extension streams console/network telemetry here, each event stamped with the
///     `session` token of the tab's owning driver (the driver injects window.__smcpSession).
///   • The broker forwards every telemetry event to the connected driver-clients, and also
///     hands every event to its `sink`, which keeps the ones belonging to the sessions this
///     process hosts (one for a stdio driver, many for the shared server).
///   • Each driver-client filters the forwarded stream to its own session. Net effect: every
///     session sees exactly its own tabs' telemetry.
///   • Allowlist (driver→extension) and grant/revoke (extension popup→driver) keep working;
///     the allowlist is the disk-backed union across all sessions, re-pushed on a timer so
///     grants made by client sessions reach the extension.
///   • getMode/setMode from the extension go to `control` (ModeBridge), whose reply is sent back
///     on the same connection.
///
/// A web page can open a WebSocket to 127.0.0.1 too, so a handshake whose Origin is a web
/// origin (http, https, file, null…) is refused. The extension's background and popup send
/// their extension origin; the driver-clients send none.
///
/// Loopback only. Native Network.framework, no third-party deps.
final class BridgeServer {
    private let port: UInt16
    private let permissions: Permissions
    private let sink: (JSONValue) -> Void
    private let control: ((JSONValue) -> JSONValue?)?
    private let queue = DispatchQueue(label: "smcp.bridge", autoreleaseFrequency: .workItem)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var driverKeys: Set<ObjectIdentifier> = []  // connections that sent a driver-hello
    private let connLock = NSLock()
    private var refreshTimerRunning = false

    init(port: UInt16, permissions: Permissions, sink: @escaping (JSONValue) -> Void,
         control: ((JSONValue) -> JSONValue?)? = nil) {
        self.port = port
        self.permissions = permissions
        self.sink = sink
        self.control = control
    }

    /// Origins a web page can send. Anything else (an extension scheme) or no Origin at all
    /// (a native client) is let through.
    static func isWebOrigin(_ origin: String) -> Bool {
        let o = origin.trimmingCharacters(in: .whitespaces).lowercased()
        if o.isEmpty { return false }
        if o == "null" { return true }
        guard let colon = o.firstIndex(of: ":") else { return true }
        let scheme = o[o.startIndex..<colon]
        return ["http", "https", "file", "ws", "wss", "data", "blob", "about", "javascript"].contains(String(scheme))
    }

    private func allowlistMessage() -> JSONValue {
        ["type": .string("allowlist"), "origins": .array(permissions.all().map { .string($0) })]
    }

    /// Total live connections (extension + driver-clients).
    var connectionCount: Int {
        connLock.lock(); defer { connLock.unlock() }
        return connections.count
    }

    /// True when the Safari extension (a non-driver connection) is attached.
    var extensionConnected: Bool {
        connLock.lock(); defer { connLock.unlock() }
        return connections.keys.contains { !driverKeys.contains($0) }
    }

    var driverClientCount: Int {
        connLock.lock(); defer { connLock.unlock() }
        return driverKeys.count
    }

    func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw BridgeError.badPort }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)  // loopback only
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.setClientRequestHandler(queue) { _, headers in
            if let origin = headers.first(where: { $0.name.lowercased() == "origin" })?.value,
                Self.isWebOrigin(origin)
            {
                log("bridge: refused a WebSocket from origin \(origin)")
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil)
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }

        // Wait briefly for .ready so the caller's election can move on fast. A taken port goes
        // to .waiting/.failed → treat as "not ours".
        let sem = DispatchSemaphore(value: 0)
        var ready = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready = true; sem.signal()
            case .failed, .waiting: sem.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + 0.6)
        guard ready else { listener.cancel(); throw BridgeError.bindFailed }
        self.listener = listener
        startRefreshTimer()
    }

    func stop() {
        listener?.cancel()
        connLock.lock()
        for (_, c) in connections { c.cancel() }
        connections.removeAll()
        driverKeys.removeAll()
        connLock.unlock()
    }

    /// Push the current allowlist union to the extension connection(s) only.
    func pushAllowlist(_ origins: [String]) {
        let msg: JSONValue = [
            "type": .string("allowlist"), "origins": .array(origins.map { .string($0) }),
        ]
        connLock.lock()
        let extConns = connections.filter { !driverKeys.contains($0.key) }.map { $0.value }
        connLock.unlock()
        for c in extConns { send(msg, on: c) }
    }

    // MARK: - Connections

    private func accept(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        connLock.lock(); connections[key] = conn; connLock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                // Send the current allowlist; a driver-client simply ignores it.
                self?.send(self?.allowlistMessage(), on: conn)
                self?.receive(on: conn)
            case .failed, .cancelled:
                self?.remove(key)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func remove(_ key: ObjectIdentifier) {
        connLock.lock()
        connections.removeValue(forKey: key)
        driverKeys.remove(key)
        connLock.unlock()
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let data, !data.isEmpty,
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
            {
                switch meta.opcode {
                case .text, .binary: self.handleInbound(data, from: conn)
                case .close: conn.cancel(); return
                default: break
                }
            }
            if error == nil { self.receive(on: conn) } else { conn.cancel() }
        }
    }

    private func handleInbound(_ data: Data, from conn: NWConnection) {
        guard let value = try? JSONValue.decode(data) else {
            if let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    if let v = try? JSONValue.decode(Data(line.utf8)) { route(v, from: conn) }
                }
            }
            return
        }
        route(value, from: conn)
    }

    private func route(_ value: JSONValue, from conn: NWConnection) {
        if let arr = value.arrayValue {
            for v in arr { route(v, from: conn) }
            return
        }
        if let events = value["events"]?.arrayValue {
            for v in events { route(v, from: conn) }
            return
        }
        let type = value["type"]?.stringValue
        switch type {
        case "driver-hello":
            connLock.lock(); driverKeys.insert(ObjectIdentifier(conn)); connLock.unlock()
        case "grant", "revoke":
            guard let origin = value["origin"]?.stringValue, !origin.isEmpty else { return }
            if type == "grant" { permissions.grant(origin) } else { permissions.revoke(origin) }
        case "getMode", "setMode":
            connLock.lock(); let isDriver = driverKeys.contains(ObjectIdentifier(conn)); connLock.unlock()
            guard !isDriver, let reply = control?(value) else { return }
            send(reply, on: conn)
        case "console", "network":
            forwardToDrivers(value, except: ObjectIdentifier(conn))
            sink(value)
        default:
            break
        }
    }

    private func forwardToDrivers(_ value: JSONValue, except sender: ObjectIdentifier) {
        connLock.lock()
        let targets = connections.filter { driverKeys.contains($0.key) && $0.key != sender }
            .map { $0.value }
        connLock.unlock()
        guard !targets.isEmpty else { return }
        for c in targets { send(value, on: c) }
    }

    private func send(_ value: JSONValue?, on conn: NWConnection) {
        guard let value, let data = try? value.encoded() else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "send", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    /// Periodically fold in allowlist changes other sessions persisted to disk and re-push the
    /// union to the extension, so a grant made in a client session reaches capture quickly.
    private func startRefreshTimer() {
        if refreshTimerRunning { return }
        refreshTimerRunning = true
        func tick() {
            queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.listener != nil else { return }
                if self.permissions.refreshFromDisk() { self.pushAllowlist(self.permissions.all()) }
                tick()
            }
        }
        tick()
    }

    enum BridgeError: Error, CustomStringConvertible {
        case badPort, bindFailed
        var description: String {
            switch self {
            case .badPort: return "invalid bridge port"
            case .bindFailed: return "could not bind port (in use)"
            }
        }
    }
}
