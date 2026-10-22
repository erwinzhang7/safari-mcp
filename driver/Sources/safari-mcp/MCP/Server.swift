import Foundation

/// Write all bytes to a POSIX file descriptor, retrying short writes and EINTR. Returns
/// false on a broken pipe / closed fd instead of raising.
///
/// This exists because `FileHandle.write(_:)` raises an *uncatchable* Objective-C
/// exception (NSFileHandleOperationException) on EPIPE — i.e. the moment the MCP client
/// closes the stdio pipe, the next log/response write would abort the whole process
/// (SIGABRT). Going straight to write(2) turns that into a graceful, handleable condition.
@discardableResult
func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
        guard var ptr = raw.baseAddress else { return true }
        var remaining = raw.count
        while remaining > 0 {
            let n = Darwin.write(fd, ptr, remaining)
            if n > 0 {
                ptr = ptr.advanced(by: n)
                remaining -= n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false  // EPIPE / EBADF / 0 bytes — peer is gone
            }
        }
        return true
    }
}

/// Log to stderr. stdout is reserved for the JSON-RPC channel — never write logs there.
func log(_ message: String) {
    _ = writeAll(2, Data(("[safari-mcp] " + message + "\n").utf8))
}

/// The JSON-RPC 2.0 / MCP lifecycle (initialize / tools/list / tools/call / ping), separated
/// from any transport so the stdio driver, the auto-mode shim and the shared server all share
/// it. `toolsCall` gets the whole tools/call request and returns the whole response: the local
/// backend runs the tool, the shim forwards the request to the server.
final class MCPDispatcher {
    private let name: String
    private let version: String
    private let toolList: () -> [ToolSpec]
    private let toolsCall: (JSONValue) -> JSONValue

    /// Default protocol version advertised if the client doesn't pin one.
    private let defaultProtocolVersion = "2025-06-18"

    init(name: String, version: String, toolList: @escaping () -> [ToolSpec],
         toolsCall: @escaping (JSONValue) -> JSONValue) {
        self.name = name
        self.version = version
        self.toolList = toolList
        self.toolsCall = toolsCall
    }

    /// Handle one raw line. Returns the response to send, or nil (notification / garbage).
    func handle(line: String) -> JSONValue? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard let message = try? JSONValue.decode(Data(trimmed.utf8)) else {
            log("dropping unparseable line")
            return nil
        }
        return handle(message)
    }

    func handle(_ message: JSONValue) -> JSONValue? {
        let id = message["id"]  // may be .int, .string, or absent (notification)
        guard let method = message["method"]?.stringValue else {
            return nil  // not a request/notification we understand
        }
        let params = message["params"] ?? .object([:])

        switch method {
        case "initialize":
            return Self.response(id, result: initializeResult(params))
        case "notifications/initialized", "initialized":
            return nil  // notification — no response
        case "ping":
            return Self.response(id, result: .object([:]))
        case "tools/list":
            return Self.response(id, result: toolsListResult())
        case "tools/call":
            guard id != nil else { return nil }
            return toolsCall(message)
        default:
            return id == nil ? nil : Self.error(id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func initializeResult(_ params: JSONValue) -> JSONValue {
        let proto = params["protocolVersion"]?.stringValue ?? defaultProtocolVersion
        return [
            "protocolVersion": .string(proto),
            "capabilities": ["tools": .object([:])],
            "serverInfo": ["name": .string(name), "version": .string(version)],
        ]
    }

    private func toolsListResult() -> JSONValue {
        let tools = toolList().map { spec -> JSONValue in
            [
                "name": .string(spec.name),
                "description": .string(spec.description),
                "inputSchema": spec.inputSchema,
            ]
        }
        return ["tools": .array(tools)]
    }

    /// Run a tools/call request against `registry` and build its response.
    static func runToolCall(_ message: JSONValue, registry: ToolRegistry) -> JSONValue {
        let id = message["id"]
        let params = message["params"] ?? .object([:])
        guard let name = params["name"]?.stringValue else {
            return error(id, code: -32602, message: "tools/call missing 'name'")
        }
        guard let tool = registry.tool(named: name) else {
            return error(id, code: -32602, message: "Unknown tool: \(name)")
        }
        let arguments = params["arguments"] ?? .object([:])
        do {
            let result = try tool.handler(arguments)
            return response(id, result: result.toJSON())
        } catch {
            // Tool failures are reported as a result with isError:true (not a protocol
            // error) so the model sees the message and can react. Our error types conform
            // to CustomStringConvertible, so String(describing:) yields their message.
            return response(
                id, result: ToolResult.failure("\(name) failed: \(String(describing: error))").toJSON())
        }
    }

    static func response(_ id: JSONValue?, result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id ?? .null, "result": result]
    }

    static func error(_ id: JSONValue?, code: Int, message: String) -> JSONValue {
        [
            "jsonrpc": "2.0",
            "id": id ?? .null,
            "error": ["code": .int(code), "message": .string(message)],
        ]
    }
}

/// Newline-delimited JSON-RPC over stdin/stdout.
///
/// Lines are read on a background thread and handled IN ORDER on one serial worker, each in
/// its own autorelease pool. The main thread stays free to run AppleScript (see
/// AppleScript.run), and the reader notices EOF even while a long tool call is running.
final class StdioTransport {
    private let writeLock = NSLock()
    private let worker = DispatchQueue(label: "smcp.stdio.worker", autoreleaseFrequency: .workItem)

    /// Seconds a tool call already in flight may keep running after the client closes stdin.
    static let eofGraceSeconds: Double = 5

    func write(_ value: JSONValue) {
        guard var data = try? value.encoded() else {
            log("failed to encode response")
            return
        }
        data.append(0x0A)  // newline-delimited framing
        writeLock.lock()
        let ok = writeAll(1, data)
        writeLock.unlock()
        if !ok {
            // Client closed the stdio pipe — exit cleanly rather than abort on a broken pipe.
            log("stdout closed — exiting")
            exit(0)
        }
    }

    /// Start serving `dispatcher` on stdio. Returns immediately; the caller then parks the
    /// main thread in RunLoop.main.run().
    func serve(_ dispatcher: MCPDispatcher) {
        let worker = self.worker
        let thread = Thread { [self] in
            while let line = readLine(strippingNewline: true) {
                worker.async {
                    autoreleasepool {
                        if let response = dispatcher.handle(line: line) { self.write(response) }
                    }
                }
            }
            // EOF: answer what was already read, then exit. A call that is still running
            // gets a short grace period, so a dead client can't keep the process around.
            worker.async {
                log("stdin closed — exiting")
                exit(0)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.eofGraceSeconds) {
                log("stdin closed and a tool call is still running — exiting anyway")
                exit(0)
            }
        }
        thread.name = "smcp.stdio.reader"
        thread.start()
    }
}

/// Ends a stdio-attached process when the client that spawned it goes away, even if stdin
/// stays open (a grandchild holding the pipe, a client that died without closing it).
enum Lifetime {
    private static var sources: [DispatchSourceProtocol] = []

    /// Exit when the parent process exits or we get reparented. No-op when already parented by
    /// launchd (pid 1), which is the shared server's normal state.
    static func exitWhenParentDies() {
        let ppid = getppid()
        guard ppid > 1 else { return }
        let q = DispatchQueue.global(qos: .utility)

        let proc = DispatchSource.makeProcessSource(identifier: ppid, eventMask: .exit, queue: q)
        proc.setEventHandler {
            log("parent \(ppid) exited — exiting")
            exit(0)
        }
        proc.resume()

        // Backstop for a parent that died before the source was armed (kqueue NOTE_EXIT on a
        // pid that is already gone never fires): poll for reparenting.
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler {
            if getppid() != ppid {
                log("reparented (parent \(ppid) gone) — exiting")
                exit(0)
            }
        }
        timer.resume()
        sources = [proc, timer]
    }
}
