import Foundation

/// Thin wrapper over NSAppleScript. We use AppleScript to talk to Safari because Safari
/// exposes a rich scripting dictionary (navigate, enumerate tabs, and crucially
/// `do JavaScript ... in <document>`), all natively — no extension required for driving.
enum AppleScript {

    struct Failure: Error, CustomStringConvertible {
        let message: String
        let code: Int?
        var description: String {
            if let code { return "AppleScript error \(code): \(message)" }
            return "AppleScript error: \(message)"
        }
    }

    /// Compile and run an AppleScript source string, returning its result as text.
    ///
    /// NSAppleScript is main-thread-only, so a call from a session worker hops to the main
    /// queue (the main thread sits in RunLoop.main.run() in every mode). That also serializes
    /// Apple Events across the sessions a shared server hosts, while their sleeps and polling
    /// stay on their own threads.
    static func run(_ source: String) throws -> String {
        if Thread.isMainThread { return try runHere(source) }
        var result: Result<String, Error> = .success("")
        DispatchQueue.main.sync { result = Result { try runHere(source) } }
        return try result.get()
    }

    /// The pool matters: the descriptor, the compiled script and the bridged result strings are
    /// autoreleased, and nothing else drains the main thread's pool between calls.
    private static func runHere(_ source: String) throws -> String {
        try autoreleasepool { try execute(source) }
    }

    private static func execute(_ source: String) throws -> String {
        guard let script = NSAppleScript(source: source) else {
            throw Failure(message: "could not compile script", code: nil)
        }
        var errorInfo: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "unknown"
            let code = errorInfo[NSAppleScript.errorNumber] as? Int
            throw Failure(message: friendlyMessage(message: message, code: code), code: code)
        }
        if let s = descriptor.stringValue { return s }
        // Non-string results (e.g. an AppleScript list) coerce to "" via stringValue;
        // try a text coercion before giving up so data isn't silently lost.
        let typeUnicodeText: DescType = 0x7574_7874  // 'utxt'
        if let coerced = descriptor.coerce(toDescriptorType: typeUnicodeText)?.stringValue {
            return coerced
        }
        return ""
    }

    /// Turn the most common, opaque AppleScript/TCC errors into actionable guidance.
    private static func friendlyMessage(message: String, code: Int?) -> String {
        switch code {
        case -1743:
            return
                "Not authorized to control Safari. Grant Automation access: System Settings ▸ "
                + "Privacy & Security ▸ Automation ▸ (this tool) ▸ enable Safari. (\(message))"
        case -2741, -2740:
            return "AppleScript syntax error: \(message)"
        case 8:  // common 'do JavaScript' gate
            return
                "Safari refused 'do JavaScript'. Enable Safari ▸ Settings ▸ Advanced ▸ 'Show "
                + "features for web developers', then Develop ▸ 'Allow JavaScript from Apple "
                + "Events'. (\(message))"
        default:
            return message
        }
    }

    /// Escape an arbitrary string for embedding inside an AppleScript double-quoted literal.
    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 16)
        for ch in s.unicodeScalars {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}
