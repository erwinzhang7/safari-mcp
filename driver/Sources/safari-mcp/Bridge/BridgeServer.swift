import Foundation
import Network

/// Native WebSocket server (Network.framework, no third-party deps) that the Safari
/// extension connects to. The extension streams console/network telemetry up; the server
/// ingests it into the LogBuffer. Bound to loopback only.
///
/// Bidirectional-capable: `broadcast` can push JSON to connected clients, reserved for
/// future driver→extension command routing.
final class BridgeServer {
    private let port: UInt16
    private let logBuffer: LogBuffer
    private let permissions: Permissions
    private let queue = DispatchQueue(label: "smcp.bridge")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let connLock = NSLock()

    init(port: UInt16, logBuffer: LogBuffer, permissions: Permissions) {
        self.port = port
        self.logBuffer = logBuffer
        self.permissions = permissions
    }

    /// JSON message announcing the current allowlist to the extension.
    private func allowlistMessage() -> JSONValue {
        ["type": .string("allowlist"), "origins": .array(permissions.all().map { .string($0) })]
    }

    var connectionCount: Int {
        connLock.lock(); defer { connLock.unlock() }
        return connections.count
    }
    var isConnected: Bool { connectionCount > 0 }

    func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw BridgeError.badPort
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)  // loopback only
        // No endpoint reuse: a port already held by another driver instance must fail to bind so
        // the caller can try the next port (one distinct bridge per session).
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }

        // Wait synchronously for the listener to become ready so the caller's port-scan loop can
        // move on quickly. A taken port goes to `.waiting` (retrying) rather than `.failed`, so
        // we treat anything that isn't a prompt `.ready` as "try the next port."
        let sem = DispatchSemaphore(value: 0)
        var ready = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready = true; sem.signal()
            case .failed, .waiting: sem.signal()  // port in use / unavailable → not ours
            default: break
            }
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + 0.6)
        guard ready else {
            listener.cancel()
            throw BridgeError.bindFailed
        }
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        connLock.lock()
        for (_, c) in connections { c.cancel() }
        connections.removeAll()
        connLock.unlock()
    }

    // MARK: - Connections

    private func accept(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        connLock.lock(); connections[key] = conn; connLock.unlock()

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                log("bridge: extension connected")
                // Push the current allowlist so the popup reflects authoritative state.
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
        if connections.removeValue(forKey: key) != nil {
            log("bridge: extension disconnected")
        }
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
                case .text, .binary:
                    self.handleInbound(data)
                case .close:
                    conn.cancel()
                    return
                default:
                    break
                }
            }
            if error == nil {
                self.receive(on: conn)  // keep reading
            } else {
                conn.cancel()
            }
        }
    }

    /// One WS message may carry a single event object, or an array of them, or
    /// `{ events: [...] }`. Newline-batched payloads are also tolerated.
    private func handleInbound(_ data: Data) {
        guard let value = try? JSONValue.decode(data) else {
            // try newline-delimited batch
            if let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    if let v = try? JSONValue.decode(Data(line.utf8)) { ingestOne(v) }
                }
            }
            return
        }
        ingestOne(value)
    }

    private func ingestOne(_ value: JSONValue) {
        if let arr = value.arrayValue {
            for v in arr { ingestOne(v) }
        } else if let events = value["events"]?.arrayValue {
            for v in events { ingestOne(v) }
        } else if let type = value["type"]?.stringValue,
            type == "grant" || type == "revoke"
        {
            // Allowlist control from the extension popup (user-initiated).
            guard let origin = value["origin"]?.stringValue, !origin.isEmpty else { return }
            if type == "grant" { permissions.grant(origin) } else { permissions.revoke(origin) }
        } else {
            logBuffer.ingest(value)
        }
    }

    /// Send one JSON message to a specific connection.
    private func send(_ value: JSONValue?, on conn: NWConnection) {
        guard let value, let data = try? value.encoded() else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "send", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    // MARK: - Broadcast (reserved for driver→extension commands)

    func broadcast(_ value: JSONValue) {
        guard let data = try? value.encoded() else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "send", metadata: [meta])
        connLock.lock()
        let conns = Array(connections.values)
        connLock.unlock()
        for c in conns {
            c.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
        }
    }

    enum BridgeError: Error, CustomStringConvertible {
        case badPort
        case bindFailed
        var description: String {
            switch self {
            case .badPort: return "invalid bridge port"
            case .bindFailed: return "could not bind port (in use)"
            }
        }
    }
}
