import Foundation

/// The auto/local switch in the extension popup, answered by whichever process owns the bridge
/// (a local session, an auto-mode shim running in-process, or the shared server).
///
///   extension → {"type":"getMode","id":…}
///   broker    → {"type":"mode","id":…,"mode":"auto"|"local","source":"file"|"environment"|"default",
///                "locked":bool,"fileMode":…,"envValue":…,"serverRunning":bool,"agentInstalled":bool,
///                "version":…,"host":{"role":…,"pid":…}}
///   extension → {"type":"setMode","id":…,"mode":"auto"|"local"}
///   broker    → {"type":"modeSet","id":…,"ok":true,"mode":…,"delayMs":…}
///               or {"type":"modeSet","id":…,"ok":false,"error":…}
///
/// setMode answers first and switches afterwards, by running `safari-mcp mode <word>` as a
/// detached child: in auto mode the broker is the shared server, and `mode local` boots that
/// same server out. The child is in its own session and process group, so launchd tearing
/// the server's job down does not take it along, and it finishes deleting the plist.
enum ModeBridge {
    static let switchDelay: TimeInterval = 0.5

    private static let lock = NSLock()
    private static var switching = false

    /// `hostRole` is the owning Runtime's mode ("stdio", "server", "auto (in-process fallback)").
    static func handle(_ msg: JSONValue, hostRole: String) -> JSONValue? {
        let idValue: JSONValue
        if let id = msg["id"]?.stringValue, id.count <= 64 { idValue = .string(id) } else { idValue = .null }
        switch msg["type"]?.stringValue {
        case "getMode":
            return status(id: idValue, hostRole: hostRole)
        case "setMode":
            return set(msg["mode"]?.stringValue, id: idValue)
        default:
            return nil
        }
    }

    static func status(id: JSONValue, hostRole: String) -> JSONValue {
        let config = AutoConfig.fromEnvironment()
        let (mode, source) = ModeControl.resolve()
        let env = ProcessInfo.processInfo.environment["SAFARI_MCP_MODE"] ?? ""
        let file = ModeControl.readFile()
        let serverRunning: Bool
        if hostRole == "server" {
            serverRunning = true
        } else {
            serverRunning = LineSocket.connect(port: config.port).map { s -> Bool in s.close(); return true } ?? false
        }
        let agentInstalled = !config.launchdLabel.isEmpty
            && FileManager.default.fileExists(atPath: ModeControl.plistPath(label: config.launchdLabel))
        let sourceWord: String
        switch source {
        case .environment: sourceWord = "environment"
        case .file: sourceWord = "file"
        case .fallback: sourceWord = "default"
        }
        return [
            "type": "mode", "id": id,
            "mode": .string(ModeControl.word(mode)),
            "source": .string(sourceWord),
            "locked": .bool(source == .environment),
            "fileMode": file.map { .string(ModeControl.word($0)) } ?? .null,
            "envValue": source == .environment ? .string(env) : .null,
            "serverRunning": .bool(serverRunning),
            "agentInstalled": .bool(agentInstalled),
            "version": .string(safariMCPVersion),
            "host": ["role": .string(hostRole), "pid": .int(Int(getpid()))],
        ]
    }

    static func set(_ requested: String?, id: JSONValue) -> JSONValue {
        func refuse(_ why: String) -> JSONValue {
            ["type": "modeSet", "id": id, "ok": false, "error": .string(why)]
        }
        guard let word = requested, word == "auto" || word == "local" else {
            return refuse("mode must be \"auto\" or \"local\"")
        }
        if ModeControl.resolve().1 == .environment {
            return refuse("SAFARI_MCP_MODE is set in the driver's environment and overrides the switch")
        }
        lock.lock()
        if switching {
            lock.unlock()
            return refuse("a switch is already in progress")
        }
        switching = true
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + switchDelay) {
            runModeCommand(word)
        }
        return ["type": "modeSet", "id": id, "ok": true, "mode": .string(word),
                "delayMs": .int(Int(switchDelay * 1000))]
    }

    /// Run `<this executable> mode <word>`: stdin from /dev/null, stdout and stderr to our
    /// stderr (stdout is the MCP channel in a stdio driver), no other descriptors inherited (a
    /// leaked listening socket would keep the bridge port bound), new session.
    private static func runModeCommand(_ word: String) {
        defer { lock.lock(); switching = false; lock.unlock() }
        let exe = ModeControl.executablePath()
        log("bridge: popup asked for mode \(word); running \(exe) mode \(word)")

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addinherit_np(&actions, 2)
        posix_spawn_file_actions_adddup2(&actions, 2, 1)

        let args = [exe, "mode", word]
        var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { for p in argv { free(p) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, &actions, &attr, &argv, environ)
        guard rc == 0 else {
            log("bridge: could not run mode \(word): \(String(cString: strerror(rc)))")
            return
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
        log("bridge: mode \(word) finished (exit \(code))")
    }
}
