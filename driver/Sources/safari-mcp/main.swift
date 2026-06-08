import Foundation

// Entry point. Wire the Safari controller → tool registry → MCP stdio server, then run.
let safari = SafariController()
let registry = Tools.makeRegistry(safari: safari)
let server = MCPServer(name: "safari-mcp", version: "0.1.0", registry: registry)
server.run()
