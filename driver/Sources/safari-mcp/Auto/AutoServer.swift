import Foundation

/// `safari-mcp --server`: the one long-lived process that owns Safari for every Claude
/// session. Meant to run as a LaunchAgent in the Aqua session (Apple Events and screen capture
/// need the user's GUI session); loopback only, bearer token required.
///
/// Wire protocol, newline-delimited JSON over 127.0.0.1:<port>:
///   shim → {"type":"hello","token":…,"session":"s-…","tab":<bound tab, optional>,"pid":…}
///   server → {"type":"welcome","version":…,"pid":…}   or {"type":"error","error":…} and close
///   then JSON-RPC requests from the shim, each answered by its response. A tools/call response
///   carries an extra top-level "smcp":{"tab":…} (the session's bound tab) that the shim strips.
///   server → {"type":"bye"} in place of a response means the request was NOT run (the server is
///   exiting); the shim reconnects and resends it.
///
/// Each connection is one session: its own tab binding and telemetry, its requests handled in
/// order on its own thread. Sessions run concurrently; AppleScript calls are serialized on the
/// main thread (AppleScript.run). A session survives a reconnect (same session id) for
/// `detachedTTL`, so a shim that lost its socket keeps its tab.
final class AutoServer {
    private let config: AutoConfig
    private let runtime = Runtime(mode: "server", helloSession: "server-\(getpid())")
    private let lock = NSLock()
    private var conns: [ObjectIdentifier: (sock: LineSocket, session: String)] = [:]
    private var detachedAt: [String: Date] = [:]
    private var inFlight = 0
    private var draining = false
    private var idleSince = Date()
    private var exeStamp: (ino: UInt64, mtime: Int)?
    private var maintenance: DispatchSourceTimer?
    private var sigterm: DispatchSourceSignal?

    static let detachedTTL: TimeInterval = 600

    init(config: AutoConfig) { self.config = config }

    func run() -> Never {
        guard let token = config.ensureToken() else {
            log("server: cannot create token file \(config.tokenFile)")
            exit(1)
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = config.port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let err = errno
            log("server: cannot listen on 127.0.0.1:\(config.port): \(String(cString: strerror(err)))")
            // Another server already has the port: exiting 0 keeps launchd from respawning us.
            exit(err == EADDRINUSE ? 0 : 1)
        }
        exeStamp = Self.stamp(Self.executablePath())
        log("server \(safariMCPVersion) listening on 127.0.0.1:\(config.port) (pid \(getpid()))")

        let acceptor = Thread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                let sock = LineSocket(fd: c)
                let t = Thread { [self] in self.serve(sock, token: token) }
                t.name = "smcp.server.conn"
                t.start()
            }
        }
        acceptor.name = "smcp.server.accept"
        acceptor.start()

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        maintenance = timer

        // `launchctl bootout` (safari-mcp mode local) and logout send SIGTERM: stop taking
        // requests, let running calls finish, then tell every shim "bye" and exit.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        term.setEventHandler { [weak self] in self?.terminate() }
        term.resume()
        sigterm = term

        RunLoop.main.run()  // AppleScript runs on the main thread
        exit(0)
    }

    // MARK: - Connections

    private func serve(_ sock: LineSocket, token: String) {
        sock.setReadTimeout(5)
        guard let hello = sock.readJSON(), hello["type"]?.stringValue == "hello",
            let given = hello["token"]?.stringValue, constantTimeEqual(given, token),
            let sid = hello["session"]?.stringValue, !sid.isEmpty
        else {
            _ = sock.send(["type": "error", "error": "bad hello or token"])
            sock.close()
            return
        }
        sock.setReadTimeout(0)

        let session: Session
        if let s = runtime.session(sid) {
            session = s
        } else {
            session = Session(id: sid, runtime: runtime)
            runtime.add(session)
        }
        if session.safari.sessionTabId == nil, let tab = hello["tab"]?.intValue {
            session.safari.bind(tabId: tab)
        }
        let key = ObjectIdentifier(sock)
        lock.lock()
        let isDraining = draining
        if !isDraining {
            conns[key] = (sock, sid)
            detachedAt.removeValue(forKey: sid)
        }
        lock.unlock()
        if isDraining {
            _ = sock.send(["type": "bye", "reason": "server exiting"])
            sock.close()
            return
        }
        _ = sock.send([
            "type": "welcome", "version": .string(safariMCPVersion), "pid": .int(Int(getpid())),
        ])
        log("server: session \(sid) attached (pid \(hello["pid"]?.intValue ?? 0))")

        let runtime = self.runtime
        let dispatcher = MCPDispatcher(
            name: "safari-mcp", version: safariMCPVersion,
            toolList: { session.registry.all },
            toolsCall: { session.call($0, runtime: runtime) })

        while let line = sock.readLine() {
            let keepGoing: Bool = autoreleasepool {
                guard let msg = try? JSONValue.decode(Data(line.utf8)) else { return true }
                lock.lock()
                if draining {
                    lock.unlock()
                    _ = sock.send(["type": "bye", "reason": "server exiting"])
                    return false
                }
                inFlight += 1
                lock.unlock()
                var response = dispatcher.handle(msg)
                lock.lock(); inFlight -= 1; lock.unlock()
                if msg["method"]?.stringValue == "tools/call", case .object(var o)? = response {
                    o["smcp"] = ["tab": session.safari.sessionTabId.map { .int($0) } ?? .null]
                    response = .object(o)
                }
                if let response, !sock.send(response) { return false }
                return true
            }
            if !keepGoing { break }
        }

        lock.lock()
        conns.removeValue(forKey: key)
        if !conns.values.contains(where: { $0.session == sid }) { detachedAt[sid] = Date() }
        if conns.isEmpty { idleSince = Date() }
        lock.unlock()
        sock.close()
        log("server: session \(sid) detached")
    }

    // MARK: - Maintenance

    private func tick() {
        let now = Date()
        lock.lock()
        let expired = detachedAt.filter { now.timeIntervalSince($0.value) > Self.detachedTTL }.map { $0.key }
        for sid in expired { detachedAt.removeValue(forKey: sid) }
        let idle = conns.isEmpty && config.idleExitSeconds > 0
            && now.timeIntervalSince(idleSince) > config.idleExitSeconds
        let updated = exeStamp != nil && Self.stamp(Self.executablePath()).map { $0 != exeStamp! } ?? false
        var exitReason: String?
        if inFlight == 0 && (idle || updated) {
            draining = true
            exitReason = updated ? "executable replaced on disk" : "idle for \(Int(config.idleExitSeconds)) s"
        }
        let live = conns.values.map { $0.sock }
        lock.unlock()
        for sid in expired { runtime.remove(sid) }

        guard let exitReason else { return }
        sayByeAndExit(live, reason: exitReason)
    }

    /// SIGTERM. Requests that arrive from now on get "bye" (the shim resends them elsewhere);
    /// calls already running get up to 15 s to finish and answer, inside launchd's 20 s
    /// ExitTimeOut.
    private func terminate() {
        lock.lock(); draining = true; lock.unlock()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            lock.lock(); let busy = inFlight; lock.unlock()
            if busy == 0 { break }
            usleep(50_000)
        }
        lock.lock(); let live = conns.values.map { $0.sock }; lock.unlock()
        sayByeAndExit(live, reason: "server stopped (SIGTERM)")
    }

    private func sayByeAndExit(_ live: [LineSocket], reason: String) {
        log("server: exiting (\(reason)); shims reconnect on their next call")
        for s in live {
            _ = s.send(["type": "bye", "reason": .string(reason)])
            s.shutdownBoth()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { exit(0) }
    }

    private static func executablePath() -> String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    private static func stamp(_ path: String) -> (ino: UInt64, mtime: Int)? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return (UInt64(st.st_ino), st.st_mtimespec.tv_sec * 1_000_000_000 + st.st_mtimespec.tv_nsec)
    }
}
