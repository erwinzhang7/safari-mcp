import AppKit
import Foundation

/// The macOS system clipboard (NSPasteboard) — native, no deps. Powers copy/paste workflows:
/// read what the user (or a page's Cmd+C) put on the clipboard, or stage text to paste.
enum Clipboard {
    static func readString() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    static func writeString(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}
