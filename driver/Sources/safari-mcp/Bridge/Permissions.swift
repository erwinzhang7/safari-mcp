import Foundation

/// Per-site action allowlist. The driver is authoritative and persists the set to disk, so
/// gating works even when the Safari extension is asleep. The extension popup is the
/// management UI: it grants/revokes over the bridge, and the driver broadcasts the current
/// list back so the popup stays in sync. Claude can never self-grant — grants come only from
/// the user (the native dialog at action time, or the popup toggle).
final class Permissions {
    private let lock = NSLock()
    private var origins: Set<String> = []
    private let fileURL: URL

    /// Called (outside the lock) with the full sorted list after any change, so the bridge can
    /// broadcast it to the extension.
    var onChange: (([String]) -> Void)?

    init() {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/safari-mcp", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("allowed-origins.json")
        load()
    }

    func isAllowed(_ origin: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return origins.contains(origin)
    }

    func all() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return origins.sorted()
    }

    func grant(_ origin: String) { mutate { origins.insert(origin) } }
    func revoke(_ origin: String) { mutate { origins.remove(origin) } }

    private func mutate(_ change: () -> Void) {
        lock.lock()
        // Merge grants other driver instances persisted since our last write, so concurrent
        // sessions don't clobber each other's allowlist.
        if let disk = readFile() { origins.formUnion(disk) }
        change()
        save()
        let snapshot = origins.sorted()
        lock.unlock()
        onChange?(snapshot)
    }

    private func readFile() -> Set<String>? {
        guard let data = try? Data(contentsOf: fileURL),
            let arr = try? JSONDecoder().decode([String].self, from: data)
        else { return nil }
        return Set(arr)
    }

    private func load() {
        if let disk = readFile() { origins = disk }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(origins.sorted()) else { return }
        try? data.write(to: fileURL, options: .atomic)  // temp + rename — no torn reads
    }

    /// Re-read the on-disk allowlist (the shared source of truth across driver instances) into
    /// memory. Returns true if it changed. The broker calls this to pick up grants/revokes made
    /// by other sessions and re-push the union to the extension.
    func refreshFromDisk() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let disk = readFile(), disk != origins else { return false }
        origins = disk
        return true
    }

    /// Normalize a page URL to an origin key (scheme://host[:port], lowercased). Returns nil for
    /// non-web schemes (about:, safari-*, data:, etc.) which are never gated.
    static func origin(of url: String) -> String? {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased(),
            scheme == "http" || scheme == "https" || scheme == "file",
            let host = u.host
        else { return nil }
        if let port = u.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }
}
