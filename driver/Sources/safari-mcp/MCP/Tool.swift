import Foundation

/// One content block of a tool result (mirrors MCP's content union).
enum ContentBlock {
    case text(String)
    case image(base64: String, mimeType: String)

    func toJSON() -> JSONValue {
        switch self {
        case .text(let t):
            return ["type": "text", "text": .string(t)]
        case .image(let data, let mime):
            return ["type": "image", "data": .string(data), "mimeType": .string(mime)]
        }
    }
}

/// The result of a tool call.
struct ToolResult {
    var content: [ContentBlock]
    var isError: Bool = false

    static func text(_ s: String) -> ToolResult { ToolResult(content: [.text(s)]) }
    static func failure(_ s: String) -> ToolResult { ToolResult(content: [.text(s)], isError: true) }

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = ["content": .array(content.map { $0.toJSON() })]
        if isError { obj["isError"] = .bool(true) }
        return .object(obj)
    }
}

/// Errors a tool handler may throw; surfaced to the client as an `isError` result.
struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

/// A registered tool: name, human description, JSON Schema for inputs, and a handler that
/// turns validated-ish arguments into a result. Handlers are synchronous because the
/// underlying Safari drivers (AppleScript, CGEvent, screencapture) are synchronous.
struct ToolSpec {
    let name: String
    let description: String
    let inputSchema: JSONValue
    let handler: (JSONValue) throws -> ToolResult
}

/// Small helpers for reading tool arguments out of a JSONValue object.
struct Args {
    let raw: JSONValue
    init(_ raw: JSONValue) { self.raw = raw }

    func string(_ key: String) -> String? { raw[key]?.stringValue }
    func requiredString(_ key: String) throws -> String {
        guard let v = raw[key]?.stringValue, !v.isEmpty else {
            throw ToolError("Missing required argument '\(key)'")
        }
        return v
    }
    func int(_ key: String) -> Int? { raw[key]?.intValue }
    func bool(_ key: String) -> Bool? { raw[key]?.boolValue }
}

/// The set of tools the server exposes. Order is preserved for `tools/list`.
final class ToolRegistry {
    private(set) var all: [ToolSpec] = []
    private var byName: [String: ToolSpec] = [:]

    func register(_ spec: ToolSpec) {
        all.append(spec)
        byName[spec.name] = spec
    }

    func tool(named name: String) -> ToolSpec? { byName[name] }
}
