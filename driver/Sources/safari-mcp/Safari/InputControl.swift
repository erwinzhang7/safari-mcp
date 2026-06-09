import AppKit
import CoreGraphics
import Foundation

/// Native mouse + keyboard injection via CGEvent (no deps). This is what powers the
/// screenshot-driven `safari_computer` tool: clicks/drags/scrolls at screen points and key /
/// text input. Posting synthetic events requires the **Accessibility** TCC permission for the
/// launching process; `ensureTrusted()` checks it and surfaces the system prompt + a hint.
enum InputControl {

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let permissionHint =
        "Accessibility permission is required to control the mouse/keyboard, and it isn't "
        + "granted to the app running this driver. A system prompt may have appeared — otherwise "
        + "enable it in System Settings ▸ Privacy & Security ▸ Accessibility (turn on the entry "
        + "for your terminal / Claude Code), then fully quit and reopen that app and retry."

    static func ensureTrusted() throws {
        if AXIsProcessTrusted() { return }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        throw Failure(description: permissionHint)
    }

    private static let source = CGEventSource(stateID: .combinedSessionState)

    // MARK: - Mouse

    static func move(to p: CGPoint) {
        post(.mouseMoved, at: p, button: .left)
    }

    /// Click (or multi-click) at a screen point. `clicks` 1/2/3 → single/double/triple.
    static func click(
        at p: CGPoint, button: CGMouseButton = .left, clicks: Int = 1, flags: CGEventFlags = []
    ) {
        let (down, up): (CGEventType, CGEventType) =
            button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        for n in 1...max(1, clicks) {
            emit(down, at: p, button: button, flags: flags, clickState: n)
            emit(up, at: p, button: button, flags: flags, clickState: n)
        }
    }

    static func drag(from a: CGPoint, to b: CGPoint, flags: CGEventFlags = []) {
        emit(.leftMouseDown, at: a, button: .left, flags: flags, clickState: 1)
        // A few interpolated drag steps so drop targets register the movement.
        let steps = 12
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            emit(.leftMouseDragged, at: p, button: .left, flags: flags, clickState: 1)
            usleep(8000)
        }
        emit(.leftMouseUp, at: b, button: .left, flags: flags, clickState: 1)
    }

    /// Scroll wheel at a point. Positive dy scrolls down, positive dx scrolls right (in lines).
    static func scroll(at p: CGPoint, dx: Int, dy: Int) {
        move(to: p)
        if let e = CGEvent(
            scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
            wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
        {
            e.location = p
            e.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Keyboard

    /// Type arbitrary text by posting per-character unicode key events (layout-independent).
    static func typeText(_ s: String) {
        for ch in s {
            let str = String(ch)
            for keyDown in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                else { continue }
                let utf16 = Array(str.utf16)
                e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                e.post(tap: .cghidEventTap)
            }
            usleep(1500)
        }
    }

    /// Press a key combo like "Enter", "cmd+a", "shift+Tab", "ArrowDown", `repeatCount` times.
    static func pressKey(_ combo: String, repeatCount: Int = 1) throws {
        let parts = combo.split(separator: "+").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard let baseName = parts.last else { return }
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "win": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        guard let code = keyCode(for: baseName) else {
            throw Failure(description: "Unknown key '\(baseName)' in '\(combo)'.")
        }
        for _ in 0..<max(1, repeatCount) {
            for keyDown in [true, false] {
                if let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: keyDown) {
                    e.flags = flags
                    e.post(tap: .cghidEventTap)
                }
            }
            usleep(3000)
        }
    }

    // MARK: - Internals

    private static func emit(
        _ type: CGEventType, at p: CGPoint, button: CGMouseButton, flags: CGEventFlags,
        clickState: Int
    ) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        else { return }
        if !flags.isEmpty { e.flags = flags }
        if clickState > 1 { e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        e.post(tap: .cghidEventTap)
    }

    private static func post(_ type: CGEventType, at p: CGPoint, button: CGMouseButton) {
        emit(type, at: p, button: button, flags: [], clickState: 0)
    }

    /// US-layout virtual key codes for named keys, single letters, and digits — enough for
    /// navigation and common shortcuts (cmd+a/c/v, Enter, Tab, arrows, …).
    private static func keyCode(for name: String) -> CGKeyCode? {
        if let named = namedKeys[name] { return named }
        if name.count == 1, let c = name.first { return charKeys[c] }
        return nil
    }

    private static let namedKeys: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "spacebar": 49,
        "delete": 51, "backspace": 51, "forwarddelete": 117, "escape": 53, "esc": 53,
        "left": 123, "arrowleft": 123, "right": 124, "arrowright": 124,
        "down": 125, "arrowdown": 125, "up": 126, "arrowup": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    ]

    private static let charKeys: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "`": 50,
    ]

    // MARK: - Coordinate mapping

    /// Backing scale (physical px per point) of the display containing a screen point given in
    /// top-left global coordinates (the same space AppleScript window bounds and CGEvent use).
    /// `screencapture` images are at this scale, so image-px / scale = offset in points.
    static func backingScale(forTopLeftPoint p: CGPoint) -> CGFloat {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return 2.0 }
        let primaryTop = primary.frame.maxY  // cocoa (bottom-left) Y of the primary's top edge
        let cocoa = NSPoint(x: p.x, y: primaryTop - p.y)  // top-left → bottom-left
        for s in screens where NSMouseInRect(cocoa, s.frame, false) {
            return s.backingScaleFactor
        }
        return (NSScreen.main ?? primary).backingScaleFactor
    }
}
