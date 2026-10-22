import Foundation
import Network

/// The CLIENT role of the bridge. A driver that couldn't bind the port connects here, to the
/// broker driver that did. It announces itself with a driver-hello, then receives the telemetry
/// the broker forwards and hands them to its `sink`, which keeps the events stamped with a
/// session this process hosts.
///
/// On disconnect (e.g. the broker's process exited) it calls `onDisconnect`, which the
/// coordinator uses to re-run the election — a surviving client then becomes the new broker.
final class BridgeClient {
    private let port: UInt16
    private let sessionId: String
    private let sink: (JSONValue) -> Void
    private let queue = DispatchQueue(label: "smcp.bridge.client", autoreleaseFrequency: .workItem)
    private var connection: NWConnection?
    private var ready = false
    private var stopped = false

    /// Called once when the connection drops (not after an explicit stop()).
    var onDisconnect: (() -> Void)?

    init(port: UInt16, sessionId: String, sink: @escaping (JSONValue) -> Void) {
        self.port = port
        self.sessionId = sessionId
        self.sink = sink
    }

    var isConnected: Bool {
        queueSyncReady()
    }

    private func queueSyncReady() -> Bool {
        // `ready` is only mutated on `queue`; read it there for a consistent value.
        var r = false
        queue.sync { r = self.ready }
        return r
    }

    func start() {
        // A .url endpoint (not host:port) is required so Network.framework performs the actual
        // WebSocket HTTP upgrade handshake as a client.
        guard let url = URL(string: "ws://127.0.0.1:\(port)/") else { return }
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let conn = NWConnection(to: .url(url), using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.ready = true
                self.sendHello()
                self.receive(on: conn)
            case .failed, .cancelled:
                self.handleDrop()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func stop() {
        stopped = true
        connection?.cancel()
        connection = nil
    }

    private func handleDrop() {
        if ready { ready = false }
        let cb = onDisconnect
        onDisconnect = nil  // fire at most once
        if !stopped { cb?() }
    }

    private func sendHello() {
        let hello: JSONValue = ["type": .string("driver-hello"), "session": .string(sessionId)]
        send(hello)
    }

    private func send(_ value: JSONValue) {
        guard let conn = connection, let data = try? value.encoded() else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "send", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let data, !data.isEmpty,
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata
            {
                switch meta.opcode {
                case .text, .binary: self.ingest(data)
                case .close: conn.cancel(); return
                default: break
                }
            }
            if error == nil { self.receive(on: conn) } else { conn.cancel() }
        }
    }

    private func ingest(_ data: Data) {
        guard let value = try? JSONValue.decode(data) else { return }
        route(value)
    }

    private func route(_ value: JSONValue) {
        if let arr = value.arrayValue {
            for v in arr { route(v) }
            return
        }
        // Telemetry only; ignore allowlist/other broker chatter. The sink filters by session.
        guard let type = value["type"]?.stringValue, type == "console" || type == "network" else {
            return
        }
        sink(value)
    }
}
