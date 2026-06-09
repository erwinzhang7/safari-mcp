import AppKit
import CoreGraphics
import Foundation

/// Captures the rendered pixels of a Safari window and returns them as PNG data. Native: a
/// CoreGraphics window lookup picks the right Safari window, then `/usr/sbin/screencapture
/// -l <windowID>` grabs it (works even if the window isn't frontmost). No third-party deps.
///
/// Requires the macOS **Screen Recording** permission for the launching process (terminal /
/// Claude Code). We detect that up front with `CGPreflightScreenCaptureAccess()` so we can
/// return an actionable error instead of a silently-blank image.
enum ScreenCapture {

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let permissionHint =
        "Screen Recording permission is required to screenshot Safari, and it isn't granted "
        + "to the app running this driver. A system prompt may have just appeared — otherwise "
        + "enable it manually in System Settings ▸ Privacy & Security ▸ Screen Recording "
        + "(turn on the entry for your terminal / Claude Code), then fully quit and reopen "
        + "that app and retry. The grant persists afterward."

    // MARK: - Public

    /// Capture a Safari window's pixels. `zIndex` (1 = frontmost) selects the window from
    /// CGWindowList's front-to-back order — reliable even when windows are stacked at identical
    /// bounds; `wantBounds` is a fallback discriminator. Returns PNG bytes.
    static func capturePNG(zIndex: Int? = nil, matchingBounds wantBounds: CGRect?) throws -> Data {
        // Detect permission first. CGRequestScreenCaptureAccess() also surfaces the system
        // prompt the first time, so the user gets a one-click path.
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            throw Failure(description: permissionHint)
        }
        let windowID = try safariWindowID(zIndex: zIndex, matchingBounds: wantBounds)

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("smcp-shot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // -x: silent (no shutter sound). -o: omit window shadow. -l: capture this window id.
        p.arguments = ["-x", "-o", "-l", String(windowID), tmp.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        do {
            try p.run()
        } catch {
            throw Failure(description: "Could not launch screencapture: \(error)")
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let err =
                String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
                ?? ""
            throw Failure(
                description: "screencapture failed (status \(p.terminationStatus)): \(err)")
        }
        guard let data = try? Data(contentsOf: tmp), !data.isEmpty else {
            throw Failure(description: permissionHint)
        }
        return data
    }

    /// Crop a PNG to `region` (viewport-pixel rect, top-left origin) and return PNG bytes.
    /// Used by the `zoom` action. `scale` maps viewport points → image pixels (devicePixelRatio).
    static func crop(pngData: Data, region: CGRect, scale: CGFloat) throws -> Data {
        guard let src = NSBitmapImageRep(data: pngData), let cg = src.cgImage else {
            throw Failure(description: "Could not decode screenshot for cropping.")
        }
        let r = CGRect(
            x: region.origin.x * scale, y: region.origin.y * scale,
            width: region.width * scale, height: region.height * scale
        ).integral
        let clamped = r.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1,
            let cropped = cg.cropping(to: clamped)
        else {
            throw Failure(description: "Zoom region is outside the captured image.")
        }
        let rep = NSBitmapImageRep(cgImage: cropped)
        guard let out = rep.representation(using: .png, properties: [:]) else {
            throw Failure(description: "Could not re-encode cropped screenshot.")
        }
        return out
    }

    /// Crop a full-window capture to just the web viewport and downscale to CSS-pixel
    /// resolution (innerW × innerH), so coordinates in the returned image map 1:1 to
    /// document.elementFromPoint. Safari only reliably reports innerWidth/innerHeight, so we
    /// derive the device scale from the image width vs innerW and assume chrome only at the top.
    static func cropToViewport(pngData: Data, innerW: Int, innerH: Int) throws -> Data {
        guard innerW > 0, innerH > 0, let rep = NSBitmapImageRep(data: pngData), let cg = rep.cgImage
        else { throw Failure(description: "Could not decode capture for viewport crop.") }
        let imgW = CGFloat(cg.width), imgH = CGFloat(cg.height)
        let scale = imgW / CGFloat(innerW)  // device px per CSS px
        let vpHpx = CGFloat(innerH) * scale
        let chromeTop = max(0, imgH - vpHpx)  // toolbar+tabbar height in px
        let cropRect = CGRect(x: 0, y: chromeTop, width: imgW, height: imgH - chromeTop).integral
        guard let cropped = cg.cropping(to: cropRect) else {
            throw Failure(description: "Viewport crop failed.")
        }
        // Downscale to CSS px so returned-image coordinates equal viewport coordinates.
        let out = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: innerW, pixelsHigh: innerH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        out.size = NSSize(width: innerW, height: innerH)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        let croppedRep = NSBitmapImageRep(cgImage: cropped)
        croppedRep.draw(in: NSRect(x: 0, y: 0, width: innerW, height: innerH))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = out.representation(using: .png, properties: [:]) else {
            throw Failure(description: "Could not encode viewport image.")
        }
        return data
    }

    // MARK: - Window lookup

    /// Find the on-screen Safari window's CGWindowID. Filters to normal (layer 0) windows owned
    /// by "Safari", kept in CGWindowList's front-to-back order. `zIndex` (1 = frontmost, matching
    /// AppleScript's window index) is the primary selector; `wantBounds` is a fallback.
    static func safariWindowID(zIndex: Int? = nil, matchingBounds wantBounds: CGRect?) throws
        -> CGWindowID
    {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard
            let infos = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]
        else {
            throw Failure(description: "Could not enumerate windows (CGWindowList returned nil).")
        }
        // Preserves z-order (front to back), same order as AppleScript window indices.
        let candidates = infos.filter {
            ($0[kCGWindowOwnerName as String] as? String) == "Safari"
                && (($0[kCGWindowLayer as String] as? Int) ?? -1) == 0
        }
        guard !candidates.isEmpty else {
            throw Failure(
                description:
                    "No on-screen Safari window found. Make sure Safari is open and not minimized.")
        }
        // z-order index is the reliable discriminator for stacked windows.
        if let z = zIndex, z >= 1, z <= candidates.count,
            let id = candidates[z - 1][kCGWindowNumber as String] as? CGWindowID
        {
            return id
        }
        let chosen: [String: Any]
        if let want = wantBounds {
            // Prefer an EXACT bounds match (AppleScript window bounds == CGWindow bounds, both
            // top-left points) so stacked/overlapping windows don't get confused; fall back to
            // closest only if nothing matches.
            if let exact = candidates.first(where: { boundsMatch(boundsOf($0), want, tol: 4) }) {
                chosen = exact
            } else {
                chosen =
                    candidates.min {
                        centerDistance(boundsOf($0), want) < centerDistance(boundsOf($1), want)
                    } ?? candidates[0]
            }
        } else {
            chosen = candidates.max { area(boundsOf($0)) < area(boundsOf($1)) } ?? candidates[0]
        }
        guard let id = chosen[kCGWindowNumber as String] as? CGWindowID else {
            throw Failure(description: "Safari window had no window number.")
        }
        return id
    }

    // MARK: - Geometry helpers

    private static func boundsOf(_ info: [String: Any]) -> CGRect {
        guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
            let r = CGRect(dictionaryRepresentation: dict)
        else { return .zero }
        return r
    }
    private static func area(_ r: CGRect) -> CGFloat { r.width * r.height }
    private static func boundsMatch(_ a: CGRect, _ b: CGRect, tol: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= tol && abs(a.minY - b.minY) <= tol
            && abs(a.width - b.width) <= tol && abs(a.height - b.height) <= tol
    }
    private static func centerDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let dx = a.midX - b.midX
        let dy = a.midY - b.midY
        // Add a size term so two windows sharing a center but differing in size disambiguate.
        let ds = abs(a.width - b.width) + abs(a.height - b.height)
        return (dx * dx + dy * dy).squareRoot() + ds
    }
}
