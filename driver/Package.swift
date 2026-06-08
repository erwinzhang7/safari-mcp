// swift-tools-version: 6.0
import PackageDescription

// Native, dependency-free MCP driver for Safari. No external packages — only the macOS
// system frameworks (Foundation, AppKit, CoreGraphics, ApplicationServices).
let package = Package(
    name: "safari-mcp",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "safari-mcp",
            path: "Sources/safari-mcp",
            swiftSettings: [
                // Synchronous, single-threaded stdio loop — v5 mode avoids needless
                // Sendable ceremony for a CLI that never shares state across threads.
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
