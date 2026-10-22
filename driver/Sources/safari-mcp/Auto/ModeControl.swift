import Foundation

/// The persistent auto/local switch and the `safari-mcp mode` subcommand.
///
/// The MCP client always starts plain `safari-mcp`. Which mode that process runs in is read at
/// startup, in this order: a flag (`--auto`, `--local`/`--stdio`, `--server`), then
/// `SAFARI_MCP_MODE`, then the mode file, then `local`. The mode file holds one word, `auto` or
/// `local`, in `~/Library/Application Support/safari-mcp/mode` (SAFARI_MCP_MODE_FILE overrides
/// the path). Changing it affects processes started afterwards; running ones keep their mode.
///
/// `safari-mcp mode auto` also writes and loads the shared server's LaunchAgent, and
/// `safari-mcp mode local` boots it out and deletes it. Booting it out sends the server SIGTERM;
/// it finishes the calls it is running, answers "bye", and exits, and the shims that were using
/// it find no LaunchAgent to kickstart and fall back to in-process.
enum ModeControl {
    enum Source { case environment, file, fallback }

    static var supportDir: String { NSHomeDirectory() + "/Library/Application Support/safari-mcp" }

    static var modeFile: String {
        let env = ProcessInfo.processInfo.environment["SAFARI_MCP_MODE_FILE"] ?? ""
        return env.isEmpty ? supportDir + "/mode" : env
    }

    static var launchAgentsDir: String {
        let env = ProcessInfo.processInfo.environment["SAFARI_MCP_LAUNCHAGENTS_DIR"] ?? ""
        return env.isEmpty ? NSHomeDirectory() + "/Library/LaunchAgents" : env
    }

    static var serverLog: String {
        let env = ProcessInfo.processInfo.environment["SAFARI_MCP_SERVER_LOG"] ?? ""
        return env.isEmpty ? NSHomeDirectory() + "/Library/Logs/safari-mcp-server.log" : env
    }

    static func plistPath(label: String) -> String { launchAgentsDir + "/\(label).plist" }

    /// Accepts the config words plus the older spellings: `stdio` is `local`.
    static func parse(_ raw: String) -> Mode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "local", "stdio": return .stdio
        case "auto": return .auto
        case "server": return .server
        default: return nil
        }
    }

    static func readFile() -> Mode? {
        guard let s = try? String(contentsOfFile: modeFile, encoding: .utf8), let m = parse(s), m != .server
        else { return nil }
        return m
    }

    /// The mode a plain `safari-mcp` started now would run in, ignoring flags.
    static func resolve() -> (Mode, Source) {
        if let raw = ProcessInfo.processInfo.environment["SAFARI_MCP_MODE"], !raw.isEmpty {
            if let m = parse(raw) { return (m, .environment) }
            log("ignoring SAFARI_MCP_MODE=\(raw) (expected auto, local or server)")
        }
        if let m = readFile() { return (m, .file) }
        return (.stdio, .fallback)
    }

    static func word(_ m: Mode) -> String { m == .stdio ? "local" : m.rawValue }

    // MARK: - `safari-mcp mode [auto|local]`

    static func command(_ args: [String]) -> Never {
        let config = AutoConfig.fromEnvironment()
        switch args.first {
        case nil:
            printStatus(config)
            exit(0)
        case "auto":
            do {
                try writeMode("auto")
                if config.launchdLabel.isEmpty {
                    print("mode: auto (SAFARI_MCP_LAUNCHD_LABEL is empty: no LaunchAgent; shims run in-process unless a server is up)")
                } else {
                    try installAgent(config)
                    print("mode: auto. New sessions use the shared server (\(config.launchdLabel)).")
                }
            } catch {
                fail("\(error)")
            }
            exit(0)
        case "local":
            do {
                try writeMode("local")
                if !config.launchdLabel.isEmpty { try removeAgent(config) }
                print("mode: local. New sessions run in-process; sessions already on the server fall back to in-process.")
            } catch {
                fail("\(error)")
            }
            exit(0)
        default:
            fail("usage: safari-mcp mode [auto | local]")
        }
    }

    private static func fail(_ message: String) -> Never {
        _ = writeAll(2, Data(("safari-mcp: " + message + "\n").utf8))
        exit(1)
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static func writeMode(_ word: String) throws {
        let dir = (modeFile as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = modeFile + ".tmp-\(getpid())"
        try Data((word + "\n").utf8).write(to: URL(fileURLWithPath: tmp))
        guard rename(tmp, modeFile) == 0 else {
            let err = String(cString: strerror(errno))
            unlink(tmp)
            throw Failure(description: "cannot write \(modeFile): \(err)")
        }
    }

    static func printStatus(_ config: AutoConfig) {
        let (mode, source) = resolve()
        var lines = ["mode: \(word(mode))  (\(sourceText(source)))"]
        if source == .environment, let file = readFile() {
            lines.append("      mode file says \(word(file)); SAFARI_MCP_MODE in this environment overrides it")
        }
        if config.launchdLabel.isEmpty {
            lines.append("server agent: none (SAFARI_MCP_LAUNCHD_LABEL is empty)")
        } else {
            let plist = plistPath(label: config.launchdLabel)
            let installed = FileManager.default.fileExists(atPath: plist)
            let job = jobState(config.launchdLabel)
            var agent = "server agent: \(config.launchdLabel) "
            agent += installed ? "installed" : "not installed"
            agent += job.loaded ? ", loaded" : ", not loaded"
            if let pid = job.pid { agent += ", running (pid \(pid))" } else if job.loaded { agent += ", not running (starts on the next tool call)" }
            lines.append(agent)
        }
        let up = LineSocket.connect(port: config.port).map { s -> Bool in s.close(); return true } ?? false
        lines.append("server: \(up ? "listening" : "not listening") on 127.0.0.1:\(config.port)")
        lines.append("version: \(safariMCPVersion) (\(executablePath()))")
        print(lines.joined(separator: "\n"))
    }

    private static func sourceText(_ s: Source) -> String {
        switch s {
        case .environment: return "from SAFARI_MCP_MODE"
        case .file: return "from \(modeFile)"
        case .fallback: return "default; no mode file at \(modeFile)"
        }
    }

    static func executablePath() -> String {
        let p = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return (p as NSString).resolvingSymlinksInPath
    }

    // MARK: - LaunchAgent

    /// The agent's plist. SAFARI_MCP_* settings in the environment of `mode auto` are passed to
    /// the server, so a non-default port or token file reaches it, and so a switch made from the
    /// extension popup while the server owns the bridge acts on the same mode file and agent.
    static func plist(_ config: AutoConfig) -> [String: Any] {
        let env = ProcessInfo.processInfo.environment
        var serverEnv: [String: String] = [:]
        for key in ["SAFARI_MCP_SERVER_PORT", "SAFARI_MCP_TOKEN_FILE", "SAFARI_MCP_BRIDGE_PORT", "SAFARI_MCP_IDLE_EXIT",
                    "SAFARI_MCP_MODE_FILE", "SAFARI_MCP_LAUNCHAGENTS_DIR", "SAFARI_MCP_LAUNCHD_LABEL", "SAFARI_MCP_SERVER_LOG"] {
            if let v = env[key], !v.isEmpty { serverEnv[key] = v }
        }
        var p: [String: Any] = [
            "Label": config.launchdLabel,
            "ProgramArguments": [executablePath(), "--server"],
            // Apple Events to Safari and window capture need the logged-in desktop session.
            "LimitLoadToSessionType": "Aqua",
            // launchd still runs it once at load (a SuccessfulExit=false job always gets a first
            // run). After that it is restarted only after a crash; a clean exit (idle, binary
            // replaced, SIGTERM) leaves it down until a shim kickstarts it.
            "RunAtLoad": false,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            "ProcessType": "Interactive",
            "StandardOutPath": serverLog,
            "StandardErrorPath": serverLog,
        ]
        if !serverEnv.isEmpty { p["EnvironmentVariables"] = serverEnv }
        return p
    }

    static func installAgent(_ config: AutoConfig) throws {
        let path = plistPath(label: config.launchdLabel)
        let data = try PropertyListSerialization.data(fromPropertyList: plist(config), format: .xml, options: 0)
        let existing = FileManager.default.contents(atPath: path)
        let changed = existing != data
        if changed {
            try FileManager.default.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                atPath: (serverLog as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        let loaded = jobState(config.launchdLabel).loaded
        if loaded && !changed { return }
        if loaded { _ = launchctl(["bootout", "gui/\(getuid())/\(config.launchdLabel)"]) }
        let r = launchctl(["bootstrap", "gui/\(getuid())", path])
        if r.status != 0 && !jobState(config.launchdLabel).loaded {
            throw Failure(description: "launchctl bootstrap \(path) failed (\(r.status)): \(r.output)")
        }
    }

    /// Boot the agent out (launchd sends SIGTERM and waits for the server to exit) and delete
    /// its plist so it does not come back at the next login.
    static func removeAgent(_ config: AutoConfig) throws {
        if jobState(config.launchdLabel).loaded {
            let r = launchctl(["bootout", "gui/\(getuid())/\(config.launchdLabel)"])
            // bootout can return while the job is still being torn down; the server takes up
            // to 15 s to finish running calls.
            let deadline = Date().addingTimeInterval(25)
            while jobState(config.launchdLabel).loaded && Date() < deadline { usleep(100_000) }
            if jobState(config.launchdLabel).loaded {
                throw Failure(description: "launchctl bootout \(config.launchdLabel) failed (\(r.status)): \(r.output)")
            }
        }
        let path = plistPath(label: config.launchdLabel)
        if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
    }

    static func jobState(_ label: String) -> (loaded: Bool, pid: Int?) {
        let r = launchctl(["print", "gui/\(getuid())/\(label)"])
        guard r.status == 0 else { return (false, nil) }
        for line in r.output.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("pid = "), let pid = Int(t.dropFirst(6)) { return (true, pid) }
        }
        return (true, nil)
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try? pipe.fileHandleForReading.close()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
