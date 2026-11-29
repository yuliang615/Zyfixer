import Foundation

public final class DetailLog {
    public static let defaultMaxFiles = 5
    public static let defaultMaxAgeSeconds: TimeInterval = 24 * 3600
    public static let defaultMaxFileBytes: Int64 = 10 * 1024 * 1024

    private let dir: String
    private let runDir: String?
    private let maxFiles: Int
    private let maxAgeSeconds: TimeInterval
    private let maxFileBytes: Int64
    private let lock = NSLock()

    private var descriptor: Int32 = -1
    private var currentPath: String = ""
    private var bytesWritten: Int64 = 0
    private var enabled: Bool
    private var saidWriteFailed = false
    private let fmt: DateFormatter
    private var settingsObserver: NSObjectProtocol?

    public var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    public var path: String {
        lock.lock()
        defer { lock.unlock() }
        return currentPath
    }

    public init(
        dir: String,
        runDir: String? = nil,
        enabled: Bool? = nil,
        maxFiles: Int = DetailLog.defaultMaxFiles,
        maxAgeSeconds: TimeInterval = DetailLog.defaultMaxAgeSeconds,
        maxFileBytes: Int64 = DetailLog.defaultMaxFileBytes,
        now: Date = Date()
    ) {
        self.dir = dir
        self.runDir = runDir
        self.maxFiles = max(1, maxFiles)
        self.maxAgeSeconds = max(0, maxAgeSeconds)
        self.maxFileBytes = max(1, maxFileBytes)
        self.fmt = DateFormatter()
        self.fmt.dateFormat = "HH:mm:ss.SSS"

        let initialEnabled: Bool
        if let enabled {
            initialEnabled = enabled
        } else if let runDir {
            initialEnabled = AppSettings.isDiagnosticLogEnabled(runDir: runDir)
        } else {
            initialEnabled = true
        }
        self.enabled = initialEnabled

        Self.pruneOldLogs(in: dir, maxFiles: self.maxFiles, maxAgeSeconds: self.maxAgeSeconds, now: now)

        if initialEnabled {
            openNewFileLocked(now: now)
        }

        if let runDir {
            settingsObserver = DistributedNotificationCenter.default().addObserver(
                forName: AppSettings.diagnosticLogChanged, object: nil, queue: nil
            ) { [weak self] note in
                guard let self, (note.object as? String) == runDir else { return }
                let nowEnabled = AppSettings.isDiagnosticLogEnabled(runDir: runDir)
                self.setEnabled(nowEnabled)
            }
            if enabled == nil {
                let nowEnabled = AppSettings.isDiagnosticLogEnabled(runDir: runDir)
                if nowEnabled != initialEnabled { setEnabled(nowEnabled) }
            }
        }
    }

    deinit {
        if let observer = settingsObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        lock.lock()
        if descriptor >= 0 { close(descriptor); descriptor = -1 }
        lock.unlock()
    }

    public func setEnabled(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard newValue != enabled else { return }
        enabled = newValue
        if newValue {
            saidWriteFailed = false
            openNewFileLocked(now: Date())
        } else {
            if descriptor >= 0 { close(descriptor); descriptor = -1 }
            currentPath = ""
            bytesWritten = 0
        }
    }

    public func write(_ kind: String, _ fields: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        if descriptor < 0 {
            openNewFileLocked(now: Date())
            guard descriptor >= 0 else { return }
        }
        if Self.openFileWasDeleted(descriptor) {
            close(descriptor)
            descriptor = -1
            openNewFileLocked(now: Date())
            guard descriptor >= 0 else { return }
        }
        var obj: [String: Any] = ["時間": fmt.string(from: Date()), "事件": kind]
        for (k, v) in fields { obj[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: obj,
                                                     options: [.withoutEscapingSlashes]) else { return }
        let line = String(decoding: data, as: UTF8.self) + "\n"
        let lineBytes = Int64(line.utf8.count)
        if bytesWritten > 0 && bytesWritten + lineBytes > maxFileBytes {
            close(descriptor)
            descriptor = -1
            openNewFileLocked(now: Date())
            guard descriptor >= 0 else { return }
        }
        if writeQuietly(line, to: descriptor) {
            bytesWritten += lineBytes
        } else if !saidWriteFailed {
            saidWriteFailed = true
            writeQuietly("⚠ 明細紀錄寫不進去（\(currentPath)：\(String(cString: strerror(errno)))），之後的明細可能不完整；抓字照常。\n", to: STDERR_FILENO)
        }
    }

    private static func openFileWasDeleted(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_nlink == 0
    }

    private func openNewFileLocked(now: Date) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        Self.pruneOldLogs(in: dir, maxFiles: maxFiles - 1, maxAgeSeconds: maxAgeSeconds, now: now)

        var candidate = (dir as NSString).appendingPathComponent("detail-\(f.string(from: now)).jsonl")
        var suffix = 2
        while fm.fileExists(atPath: candidate) {
            candidate = (dir as NSString).appendingPathComponent("detail-\(f.string(from: now))-\(suffix).jsonl")
            suffix += 1
        }
        let fd = open(candidate, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if fd < 0 {
            currentPath = ""
            bytesWritten = 0
            if !saidWriteFailed {
                saidWriteFailed = true
                writeQuietly("⚠ 明細紀錄檔開不了（\(candidate)：\(String(cString: strerror(errno)))），這一次不寫明細紀錄；抓字照常。\n", to: STDERR_FILENO)
            }
            return
        }
        fchmod(fd, 0o600)
        descriptor = fd
        currentPath = candidate
        bytesWritten = 0
    }

    @discardableResult
    public static func pruneOldLogs(
        in dir: String,
        maxFiles: Int = defaultMaxFiles,
        maxAgeSeconds: TimeInterval = defaultMaxAgeSeconds,
        now: Date = Date()
    ) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        let logFiles = entries.filter { $0.hasPrefix("detail-") && $0.hasSuffix(".jsonl") }
        guard !logFiles.isEmpty else { return [] }

        struct Entry {
            let name: String
            let path: String
            let modified: Date
        }

        var items: [Entry] = logFiles.map { name in
            let full = (dir as NSString).appendingPathComponent(name)
            let mod = (try? fm.attributesOfItem(atPath: full)[.modificationDate] as? Date) ?? .distantPast
            return Entry(name: name, path: full, modified: mod)
        }
        items.sort { a, b in
            if a.modified != b.modified { return a.modified > b.modified }
            return a.name > b.name
        }

        let cutoff = now.addingTimeInterval(-maxAgeSeconds)
        var removed: [String] = []
        for (idx, item) in items.enumerated() {
            if idx >= maxFiles || item.modified < cutoff {
                if (try? fm.removeItem(atPath: item.path)) != nil {
                    removed.append(item.name)
                }
            }
        }
        return removed
    }

    @discardableResult
    public static func clearAll(in dir: String) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return 0 }
        var removed = 0
        for name in entries where name.hasPrefix("detail-") && name.hasSuffix(".jsonl") {
            let full = (dir as NSString).appendingPathComponent(name)
            if (try? fm.removeItem(atPath: full)) != nil { removed += 1 }
        }
        return removed
    }

    public static func summary(in dir: String) -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return (0, 0) }
        var count = 0
        var total: Int64 = 0
        for name in entries where name.hasPrefix("detail-") && name.hasSuffix(".jsonl") {
            let full = (dir as NSString).appendingPathComponent(name)
            if let size = (try? fm.attributesOfItem(atPath: full)[.size] as? NSNumber)?.int64Value {
                count += 1
                total += size
            }
        }
        return (count, total)
    }
}
