import Foundation
import ServiceManagement

public enum LoginItemStore {
    public static let label = "app.zyfixer.Zyfixer.launcher"
    public static let plistName = "\(label).plist"
    static let appBundleIdentifier = "app.zyfixer.Zyfixer"
    static let legacyPlistName = "\(appBundleIdentifier).plist"

    public static func defaultLaunchAgentsDir(realHome: String) -> String {
        (realHome as NSString).appendingPathComponent("Library/LaunchAgents")
    }

    public static func plistPath(in launchAgentsDir: String) -> String {
        (launchAgentsDir as NSString).appendingPathComponent(plistName)
    }

    static func legacyPlistPath(in launchAgentsDir: String) -> String {
        (launchAgentsDir as NSString).appendingPathComponent(legacyPlistName)
    }

    static func bundlePath(fromTarget target: String) -> String {
        guard let range = target.range(of: ".app/Contents/MacOS/") else { return target }
        return String(target[..<range.lowerBound]) + ".app"
    }

    static func programArguments(atPath path: String) -> [String]? {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["ProgramArguments"] as? [String]
    }

    static func programArguments(in launchAgentsDir: String) -> [String]? {
        programArguments(atPath: plistPath(in: launchAgentsDir)) ?? programArguments(atPath: legacyPlistPath(in: launchAgentsDir))
    }

    static func bundleInfo(_ bundlePath: String) -> (executable: String, identifier: String) {
        let info = NSDictionary(contentsOfFile: (bundlePath as NSString).appendingPathComponent("Contents/Info.plist"))
        let name = (info?["CFBundleExecutable"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Zyfixer"
        let identifier = (info?["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? appBundleIdentifier
        return ((bundlePath as NSString).appendingPathComponent("Contents/MacOS/\(name)"), identifier)
    }

    public static func needsRewrite(in launchAgentsDir: String) -> Bool {
        if FileManager.default.fileExists(atPath: legacyPlistPath(in: launchAgentsDir)) { return true }
        guard let args = programArguments(atPath: plistPath(in: launchAgentsDir)), let first = args.first else { return false }
        return args != [bundleInfo(bundlePath(fromTarget: first)).executable]
    }

    public static func turnedOffInSystemSettings(in launchAgentsDir: String) -> Bool {
        guard #available(macOS 13, *) else { return false }
        let path = plistPath(in: launchAgentsDir)
        guard FileManager.default.fileExists(atPath: path) else { return false }
        return SMAppService.statusForLegacyPlist(at: URL(fileURLWithPath: path)) == .requiresApproval
    }

    public static func openLoginItemsSettings() {
        if #available(macOS 13, *) { SMAppService.openSystemSettingsLoginItems() }
    }

    public static func isEnabled(in launchAgentsDir: String, appBundlePath: String? = nil) -> Bool {
        let fm = FileManager.default
        if turnedOffInSystemSettings(in: launchAgentsDir) { return false }
        guard let args = programArguments(in: launchAgentsDir),
              let last = args.last, !last.isEmpty else {
            return false
        }
        let targetPath = bundlePath(fromTarget: last)
        guard fm.fileExists(atPath: targetPath) else { return false }
        if let appBundlePath, !appBundlePath.isEmpty {
            let expected = (appBundlePath as NSString).standardizingPath
            let actual = (targetPath as NSString).standardizingPath
            return expected == actual
        }
        return true
    }

    public static func setEnabled(_ enabled: Bool, appBundlePath: String?, in launchAgentsDir: String) -> Result<Void, LoginItemError> {
        let fm = FileManager.default
        let path = plistPath(in: launchAgentsDir)
        let legacy = legacyPlistPath(in: launchAgentsDir)
        if !enabled {
            for file in [path, legacy] where fm.fileExists(atPath: file) {
                do {
                    try fm.removeItem(atPath: file)
                } catch {
                    return .failure(.ioError(error.localizedDescription))
                }
            }
            return .success(())
        }

        guard let bundlePath = appBundlePath, !bundlePath.isEmpty, fm.fileExists(atPath: bundlePath) else {
            return .failure(.appBundleNotFound)
        }
        if isTranslocated(bundlePath) { return .failure(.translocated) }
        do {
            try fm.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
            let bundle = bundleInfo(bundlePath)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [bundle.executable],
                "EnvironmentVariables": ["ZYFIXER_START_QUIET": "1"],
                "AssociatedBundleIdentifiers": [bundle.identifier],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            if fm.fileExists(atPath: legacy) { try fm.removeItem(atPath: legacy) }
            return .success(())
        } catch {
            return .failure(.ioError(error.localizedDescription))
        }
    }

    public static func isTranslocated(_ appBundlePath: String) -> Bool {
        appBundlePath.contains("/AppTranslocation/")
    }

    public enum LoginItemError: Error, Equatable {
        case appBundleNotFound
        case translocated
        case ioError(String)

        public var userMessage: String {
            switch self {
            case .appBundleNotFound:
                return "請從 Zyfixer.app 開啟後再設定開機啟動。"
            case .translocated:
                return "請先將 Zyfixer 移到「應用程式」資料夾，重新開啟後再設定。"
            case .ioError(let msg):
                return "無法更新開機啟動設定（\(msg)）。"
            }
        }
    }
}
