import Foundation

public enum BackupStore {
    public static let defaultKeepRecent = 15

    public static func defaultRoot(realHome: String) -> String {
        (realHome as NSString).appendingPathComponent("Library/Application Support/Zyfixer/Backups")
    }

    public static func resolveBackupPath(named name: String, primaryRoot: String) -> String? {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        let primary = (primaryRoot as NSString).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: primary) ? primary : nil
    }

    @discardableResult
    public static func pruneBackups(in root: String, keepRecent: Int = defaultKeepRecent) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        let managed = entries
            .filter { $0.hasPrefix("phase2-") }
            .filter { name in
                var isDir: ObjCBool = false
                let full = (root as NSString).appendingPathComponent(name)
                return fm.fileExists(atPath: full, isDirectory: &isDir) && isDir.boolValue
            }
            .sorted { a, b in
                let ta = timestampKey(of: a)
                let tb = timestampKey(of: b)
                if ta != tb { return ta < tb }
                return a < b
            }

        let keepCount = max(1, keepRecent)
        guard managed.count > keepCount + 1 else { return [] }

        var keep = Set<String>()
        if let earliest = managed.first { keep.insert(earliest) }
        for recent in managed.suffix(keepCount) { keep.insert(recent) }

        var removed: [String] = []
        for name in managed where !keep.contains(name) {
            let full = (root as NSString).appendingPathComponent(name)
            if (try? fm.removeItem(atPath: full)) != nil {
                removed.append(name)
            }
        }
        return removed
    }

    private static func timestampKey(of folderName: String) -> TimeInterval {
        let parts = folderName.split(separator: "-")
        for part in parts.reversed() {
            if part.count >= 9, let unix = TimeInterval(part) {
                return unix
            }
        }
        return 0
    }
}
