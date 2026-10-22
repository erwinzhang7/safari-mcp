import Foundation
import Security

/// Settings shared by the auto-mode shim and the server it talks to.
struct AutoConfig {
    /// Loopback TCP port of the shared server (SAFARI_MCP_SERVER_PORT, default 8790).
    let port: UInt16
    /// Bearer token file; the server creates it (0600) on first start if missing.
    let tokenFile: String
    /// launchd label to kickstart when the server isn't up; empty disables auto-start.
    let launchdLabel: String
    /// Seconds without any connected session before the server exits (0 = never).
    let idleExitSeconds: Double

    static let defaultLabel = "dev.safari-mcp.server"

    static func fromEnvironment() -> AutoConfig {
        let env = ProcessInfo.processInfo.environment
        let support = NSHomeDirectory() + "/Library/Application Support/safari-mcp"
        return AutoConfig(
            port: env["SAFARI_MCP_SERVER_PORT"].flatMap { UInt16($0) } ?? 8790,
            tokenFile: env["SAFARI_MCP_TOKEN_FILE"] ?? support + "/server.token",
            launchdLabel: env["SAFARI_MCP_LAUNCHD_LABEL"] ?? defaultLabel,
            idleExitSeconds: env["SAFARI_MCP_IDLE_EXIT"].flatMap { Double($0) } ?? 1800)
    }

    func readToken() -> String? {
        guard let s = try? String(contentsOfFile: tokenFile, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Create the token file (0600, 32 random bytes as hex) if it doesn't exist yet.
    func ensureToken() -> String? {
        if let t = readToken() { return t }
        let dir = (tokenFile as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let fd = open(tokenFile, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if fd < 0 { return readToken() }  // lost a race with another creator
        _ = writeAll(fd, Data((token + "\n").utf8))
        close(fd)
        return token
    }
}

func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    guard x.count == y.count else { return false }
    var d: UInt8 = 0
    for i in 0..<x.count { d |= x[i] ^ y[i] }
    return d == 0
}

/// A blocking, newline-delimited JSON connection over a loopback TCP socket.
final class LineSocket {
    let fd: Int32
    private var buffer = Data()
    private var closed = false
    private let writeLock = NSLock()

    init(fd: Int32) {
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    /// Connect to 127.0.0.1:port. nil if nothing is listening.
    static func connect(port: UInt16) -> LineSocket? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            Darwin.close(fd)
            return nil
        }
        return LineSocket(fd: fd)
    }

    /// Receive timeout for subsequent reads; 0 = wait forever.
    func setReadTimeout(_ seconds: Double) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func send(_ value: JSONValue) -> Bool {
        guard var data = try? value.encoded() else { return false }
        data.append(0x0A)
        writeLock.lock(); defer { writeLock.unlock() }
        return !closed && writeAll(fd, data)
    }

    /// Next line, or nil on EOF, error or timeout.
    func readLine(maxBytes: Int = 256 << 20) -> String? {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return String(decoding: line, as: UTF8.self)
            }
            if buffer.count > maxBytes { return nil }
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    func readJSON() -> JSONValue? {
        guard let line = readLine() else { return nil }
        return try? JSONValue.decode(Data(line.utf8))
    }

    /// True when the peer has already closed: readable, nothing buffered by us, and a peek reads
    /// EOF. Lets the shim reconnect before sending on a link whose server went away while idle.
    var peerClosed: Bool {
        if !buffer.isEmpty { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 0) > 0 else { return false }
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0
    }

    /// Wake a reader blocked in recv on another thread, then release the descriptor.
    func shutdownBoth() { Darwin.shutdown(fd, SHUT_RDWR) }

    func close() {
        writeLock.lock(); defer { writeLock.unlock() }
        if closed { return }
        closed = true
        Darwin.close(fd)
    }
}
