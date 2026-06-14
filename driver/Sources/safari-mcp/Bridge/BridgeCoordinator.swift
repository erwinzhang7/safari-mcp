import Foundation

/// Owns this driver's bridge role and the failover between roles. On start it tries to bind the
/// port: success → it's the BROKER (BridgeServer); failure → another driver already is, so it
/// joins as a CLIENT (BridgeClient). If the broker later goes away, the client's connection
/// drops and we re-elect — a surviving session becomes the new broker. This is what lets
/// several Claude sessions run at once and each still get its own console/network capture.
final class BridgeCoordinator {
    private let port: UInt16
    private let sessionId: String
    private let logBuffer: LogBuffer
    private let permissions: Permissions
    private let queue = DispatchQueue(label: "smcp.bridge.coord")
    private let lock = NSLock()
    private var server: BridgeServer?
    private var client: BridgeClient?
    private var _role = "starting"

    init(port: UInt16, sessionId: String, logBuffer: LogBuffer, permissions: Permissions) {
        self.port = port
        self.sessionId = sessionId
        self.logBuffer = logBuffer
        self.permissions = permissions
        // A local allowlist change (e.g. a native grant) is pushed to the extension only when we
        // are the broker. Client-session grants reach the extension via the broker's disk refresh.
        permissions.onChange = { [weak self] origins in
            self?.currentServer()?.pushAllowlist(origins)
        }
    }

    func start() { queue.async { [weak self] in self?.elect() } }

    private func elect() {
        lock.lock(); let s = server; let c = client; server = nil; client = nil; lock.unlock()
        s?.stop(); c?.stop()

        let srv = BridgeServer(
            port: port, logBuffer: logBuffer, permissions: permissions, sessionId: sessionId)
        do {
            try srv.start()
            lock.lock(); server = srv; _role = "broker"; lock.unlock()
            log("bridge: this session (\(sessionId)) is the BROKER on 127.0.0.1:\(port)")
        } catch {
            let cli = BridgeClient(port: port, sessionId: sessionId, logBuffer: logBuffer)
            cli.onDisconnect = { [weak self] in
                guard let self else { return }
                log("bridge: lost the broker — re-electing")
                self.queue.asyncAfter(deadline: .now() + 0.4) { self.elect() }
            }
            cli.start()
            lock.lock(); client = cli; _role = "client"; lock.unlock()
            log("bridge: this session (\(sessionId)) is a CLIENT of 127.0.0.1:\(port)")
        }
    }

    private func currentServer() -> BridgeServer? {
        lock.lock(); defer { lock.unlock() }; return server
    }

    // MARK: - Facade for the tool layer (bridge_status / read tools)

    var role: String { lock.lock(); defer { lock.unlock() }; return _role }

    /// True when telemetry can flow to this session: broker has the extension; client has the broker.
    var isConnected: Bool {
        lock.lock(); let s = server; let c = client; lock.unlock()
        if let s { return s.extensionConnected }
        if let c { return c.isConnected }
        return false
    }

    var connectionCount: Int {
        lock.lock(); let s = server; let c = client; lock.unlock()
        if let s { return s.connectionCount }
        if let c { return c.isConnected ? 1 : 0 }
        return 0
    }
}
