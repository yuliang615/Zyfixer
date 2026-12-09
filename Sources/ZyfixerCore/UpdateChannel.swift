import Foundation

/// What the menu bar, the settings page and the long-running program (`--app`) agree on about updates.
///
/// Updates go through Sparkle, which the long-running program hosts (it is the one process there from start to quit).
/// The menu bar (collector process) and the settings page (window process) ask it to act through the command file,
/// like every other request they send it.
public enum UpdateChannel {
    /// The long-running program checks for updates now and shows the result (Sparkle's window, or a short notice).
    public static let checkCommand = "check-update"
    /// Turn Sparkle's scheduled background check on or off (it remembers the choice itself).
    public static let automaticOnCommand = "auto-update-on"
    public static let automaticOffCommand = "auto-update-off"

    /// The user default (in app.zyfixer.Zyfixer's domain, shared by every process of the app) where Sparkle keeps the
    /// scheduled-check choice; the Info.plist value of the same key is the default before anyone changes it.
    public static let automaticChecksKey = "SUEnableAutomaticChecks"

    /// Updates are offered only to the app people install: this process runs from inside Zyfixer.app and the app says
    /// where updates come from and which key signs them. Run from the project folder (.build/release) or from the
    /// terminal, there is nothing to update in place, so the menu item and the settings rows are not shown.
    public static var isAvailable: Bool {
        let main = Bundle.main
        guard main.bundleURL.pathExtension == "app" else { return false }
        let feed = main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        let key = main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        return !feed.isEmpty && !key.isEmpty
    }

    public static var automaticChecksEnabled: Bool {
        if let chosen = UserDefaults.standard.object(forKey: automaticChecksKey) as? Bool { return chosen }
        return Bundle.main.object(forInfoDictionaryKey: automaticChecksKey) as? Bool ?? false
    }

    /// Posted (object: the run folder) when availableUpdate changes, for the menu bar; the window watches the run folder.
    public static let availableUpdateChanged = Notification.Name("app.zyfixer.Zyfixer.availableUpdateChanged")

    /// A new version the scheduled background check found. Sparkle's window is not brought up for it, because it would
    /// come in front of whatever the user is typing in; the menu bar and the window show it quietly instead, until the
    /// user asks for updates and sees the newest version, or a later check finds nothing newer. Written only by the
    /// long-running program.
    public static func availableUpdate(runDir: String) -> String? {
        let file = (runDir as NSString).appendingPathComponent(Phase2Files.availableUpdate)
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return version.isEmpty ? nil : version
    }

    public static func setAvailableUpdate(_ version: String?, runDir: String) {
        let file = (runDir as NSString).appendingPathComponent(Phase2Files.availableUpdate)
        if let version {
            _ = IPCStore.writeText(version, to: file)
        } else {
            guard FileManager.default.fileExists(atPath: file) else { return }
            try? FileManager.default.removeItem(atPath: file)
        }
        DistributedNotificationCenter.default().postNotificationName(
            availableUpdateChanged, object: runDir, userInfo: nil, deliverImmediately: true)
    }

    /// The version people see (CFBundleShortVersionString), e.g. "1.0.0".
    public static var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}
