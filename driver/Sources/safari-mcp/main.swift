import Foundation

// Entry point. Three modes:
//
//   safari-mcp            stdio MCP server, tools run in this process (the default)
//   safari-mcp --auto     stdio shim that forwards tool calls to the shared server,
//                         starting it on demand; falls back to in-process if it can't
//   safari-mcp --server   the shared server itself (run by launchd, see README)
//
// SAFARI_MCP_MODE=stdio|auto|server selects the same thing; a flag wins over the variable.

enum Mode: String { case stdio, auto, server }

func parseMode() -> Mode {
    var mode = Mode(rawValue: ProcessInfo.processInfo.environment["SAFARI_MCP_MODE"] ?? "") ?? .stdio
    for arg in CommandLine.arguments.dropFirst() {
        switch arg {
        case "--auto": mode = .auto
        case "--server": mode = .server
        case "--stdio": mode = .stdio
        case "--version":
            print("safari-mcp \(safariMCPVersion)")
            exit(0)
        case "-h", "--help":
            print("usage: safari-mcp [--stdio | --auto | --server]   (or SAFARI_MCP_MODE=...)")
            exit(0)
        default:
            log("ignoring unknown argument \(arg)")
        }
    }
    return mode
}

// A broken pipe or socket must surface as EPIPE from write(2), not a process-killing SIGPIPE.
signal(SIGPIPE, SIG_IGN)

switch parseMode() {
case .server:
    AutoServer(config: .fromEnvironment()).run()

case .auto:
    AutoShim(config: .fromEnvironment()).run()

case .stdio:
    Lifetime.exitWhenParentDies()
    let sessionId = makeSessionId()
    let runtime = Runtime(mode: "stdio", helloSession: sessionId)
    let session = Session(id: sessionId, runtime: runtime)
    runtime.add(session)
    let dispatcher = MCPDispatcher(
        name: "safari-mcp", version: safariMCPVersion,
        toolList: { session.registry.all },
        toolsCall: { session.call($0, runtime: runtime) })
    StdioTransport().serve(dispatcher)
    log("session \(sessionId) ready on stdio — \(session.registry.all.count) tools; bridge starts on first tool call")
    RunLoop.main.run()  // AppleScript runs here (AppleScript.run hops to the main thread)
}
