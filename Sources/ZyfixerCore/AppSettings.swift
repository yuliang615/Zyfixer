import Foundation

public enum AppSettings {
    public static let fileName = "設定.json"
    public static let diagnosticLogKey = "診斷紀錄"
    public static let diagnosticLogChanged = Notification.Name("app.zyfixer.Zyfixer.diagnosticLogChanged")

    public static func filePath(in runDir: String) -> String {
        (runDir as NSString).appendingPathComponent(fileName)
    }

    public static func readAll(runDir: String) -> [String: Any] {
        let path = filePath(in: runDir)
        guard let data = FileManager.default.contents(atPath: path),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    @discardableResult
    public static func update(runDir: String, mutate: (inout [String: Any]) -> Void) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        var all = readAll(runDir: runDir)
        mutate(&all)
        guard let data = try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]) else {
            return false
        }
        let path = filePath(in: runDir)
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            return true
        } catch {
            return false
        }
    }

    public static func isDiagnosticLogEnabled(runDir: String) -> Bool {
        let all = readAll(runDir: runDir)
        return (all[diagnosticLogKey] as? Bool) ?? true
    }

    @discardableResult
    public static func setDiagnosticLogEnabled(_ enabled: Bool, runDir: String) -> Bool {
        let ok = update(runDir: runDir) { $0[diagnosticLogKey] = enabled }
        if ok {
            DistributedNotificationCenter.default().postNotificationName(
                diagnosticLogChanged, object: runDir, userInfo: nil, deliverImmediately: true
            )
        }
        return ok
    }
}
