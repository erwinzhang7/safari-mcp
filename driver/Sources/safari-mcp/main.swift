import Foundation

// Entry point. The MCP client registers plain `safari-mcp`; the mode comes from (first match):
//
//   a flag        --local (alias --stdio), --auto, --server
//   SAFARI_MCP_MODE=local|auto|server   (stdio is accepted for local)
//   the mode file ~/Library/Application Support/safari-mcp/mode, written by `safari-mcp mode`
//   local
//
//   local    stdio MCP server, tools run in this process
//   auto     stdio shim that forwards tool calls to the shared server, starting it on demand;
//            falls back to in-process if it can't reach it
//   server   the shared server itself (run by launchd, see README)
//
// `safari-mcp mode [auto|local]` prints or flips the mode file (see ModeControl).

enum Mode: String { case stdio, auto, server }

func parseMode() -> Mode {
    var args = Array(CommandLine.arguments.dropFirst())
    if args.first == "mode" {
        args.removeFirst()
        ModeControl.command(args)
    }
    var mode = ModeControl.resolve().0
    for arg in args {
        switch arg {
        case "--auto": mode = .auto
        case "--server": mode = .server
        case "--stdio", "--local": mode = .stdio
        case "--version":
            print("safari-mcp \(safariMCPVersion)")
            exit(0)
        case "-h", "--help":
            print("""
                usage: safari-mcp [--local | --auto | --server]   run as an MCP server (stdio)
                       safari-mcp mode [auto | local]             show or switch the default mode
                """)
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
