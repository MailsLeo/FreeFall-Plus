import Foundation

/// What `open "name"` means on this Mac: a plain folder or an app.
///
/// Pure: the file system is injected, so tests need no real apps. Paths
/// resolve only to existing plain folders (never a file, a package or a
/// program); names resolve to a well-known home folder ("downloads",
/// "desktop") or to `<name>.app` in the usual application folders,
/// then to an exact name declared by a single bundle. The client opens folders in Finder and apps with
/// NSWorkspace; nothing here launches anything.
public enum OpenTarget: Equatable, Sendable {
    case folder(path: String)
    case app(path: String)

    /// Spoken folder names -> path under the home folder ("" = home itself),
    /// or an absolute path.
    public static let folders: [String: String] = [
        "home": "", "home folder": "", "desktop": "Desktop", "documents": "Documents", "downloads": "Downloads",
        "pictures": "Pictures", "music": "Music", "movies": "Movies", "public": "Public",
        "applications": "/Applications",
    ]

    public static func appDirectories(home: String) -> [String] {
        ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
         home + "/Applications"]
    }

    /// - Parameters:
    ///   - isFolder: true when `path` is an existing plain folder (not a package).
    ///   - list: the entry names of a directory.
    ///   - names: additional names declared by an application at a given path.
    public static func resolve(_ name: String, home: String, isFolder: (String) -> Bool,
                               list: (String) -> [String], names: (String) -> [String] = { _ in [] }) -> OpenTarget? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("\0") else { return nil }
        if n.hasPrefix("/") || n == "~" || n.hasPrefix("~/") {
            let raw = n.hasPrefix("~") ? home + n.dropFirst() : n
            let path = (raw as NSString).standardizingPath
            return isFolder(path) ? .folder(path: path) : nil
        }
        let low = n.lowercased()
        if let sub = folders[low] {
            let path = sub.hasPrefix("/") ? sub : sub.isEmpty ? home : home + "/" + sub
            if isFolder(path) { return .folder(path: path) }
        }
        guard !n.contains("/") else { return nil }
        let want = low.hasSuffix(".app") ? low : low + ".app"
        var candidates: [String] = []
        for dir in appDirectories(home: home) {
            for entry in list(dir) where entry.lowercased().hasSuffix(".app") && !entry.contains("/") {
                let path = dir + "/" + entry
                if entry.lowercased() == want { return .app(path: path) }
                candidates.append(path)
            }
        }
        // Prefer a literal filename in any search directory over an alias.
        // Never guess between apps claiming the same name.
        let stem = String(want.dropLast(4))
        guard !stem.isEmpty else { return nil }
        var match: OpenTarget?
        for path in candidates where names(path).contains(where: { $0.lowercased() == stem }) {
            guard match == nil else { return nil }
            match = .app(path: path)
        }
        return match
    }
}
