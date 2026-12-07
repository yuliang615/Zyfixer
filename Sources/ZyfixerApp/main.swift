import Cocoa

final class Launcher: NSObject, NSApplicationDelegate {
    var child: Process?
    var sources: [DispatchSourceSignal] = []
    var childReady = false
    static let reopenedFlag = "--reopened-by-zyfixer"
    private var runningAppsWatch: NSKeyValueObservation?
    private var yieldedTo: Set<pid_t> = []

    /// Launched by a person (Finder, or "Open Anyway" in System Settings), this process is the one macOS lets come
    /// forward, but the window belongs to a child process two levels down. Hand the activation down to every process
    /// of this app that appears in the next few seconds, so its window can come to the front. A start at login
    /// (ZYFIXER_START_QUIET) takes nothing.
    private func handActivationToOwnProcesses() {
        guard (ProcessInfo.processInfo.environment["ZYFIXER_START_QUIET"] ?? "").isEmpty else { return }
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        guard #available(macOS 14.0, *) else { return }
        let me = getpid()
        let bundlePath = Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/"
        runningAppsWatch = NSWorkspace.shared.observe(\.runningApplications, options: [.initial, .new]) { [weak self] workspace, _ in
            let apps = workspace.runningApplications
            DispatchQueue.main.async {
                guard let self, self.runningAppsWatch != nil else { return }
                for app in apps where app.processIdentifier != me && !self.yieldedTo.contains(app.processIdentifier)
                    && (app.executableURL?.resolvingSymlinksInPath().path.hasPrefix(bundlePath) ?? false) {
                    self.yieldedTo.insert(app.processIdentifier)
                    NSApp.yieldActivation(to: app)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.runningAppsWatch?.invalidate()
            self?.runningAppsWatch = nil
        }
    }

    /// Opened by Sparkle right after an update (the old version left this mark in run/, Phase2Files.relaunchedByUpdate):
    /// start quietly, like a start at login — the person clicked "安裝並重新啟動" and is likely typing again. The mark
    /// is taken (deleted) whatever its age; an old one (an update that never finished) does not count.
    static func takeUpdateRelaunchMark(project: String) -> Bool {
        let path = (project as NSString).appendingPathComponent("run/更新後重開.txt")
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        try? FileManager.default.removeItem(atPath: path)
        guard let written = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let age = Date().timeIntervalSince1970 - written
        return age >= 0 && age < 120
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fm = FileManager.default
        let appFolder = Bundle.main.bundleURL.deletingLastPathComponent().path
        let developmentProgram = (appFolder as NSString).appendingPathComponent(".build/release/ZyfixerCapture")
        let embeddedProgram = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ZyfixerCapture").path
        let program: String
        let project: String
        if fm.isExecutableFile(atPath: developmentProgram) {
            program = developmentProgram
            project = appFolder
        } else if fm.isExecutableFile(atPath: embeddedProgram) {
            program = embeddedProgram
            project = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Zyfixer")
        } else {
            tell("Zyfixer.app 檔案不完整，請重新下載或複製。")
            exit(1)
        }
        let quietAfterUpdate = Self.takeUpdateRelaunchMark(project: project)
        if !quietAfterUpdate { handActivationToOwnProcesses() }
        for folder in ["run", "logs"] {
            let folderPath = (project as NSString).appendingPathComponent(folder)
            let attrs: [FileAttributeKey: Any]? = (folder == "logs") ? [.posixPermissions: 0o700] : nil
            try? fm.createDirectory(atPath: folderPath, withIntermediateDirectories: true, attributes: attrs)
            if folder == "logs" { chmod(folderPath, 0o700) }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = ["--app", "--project", project]
        p.currentDirectoryURL = URL(fileURLWithPath: project)
        var env = ProcessInfo.processInfo.environment
        env["ZYFIXER_APP"] = "1"
        env["ZYFIXER_LAUNCHER_WAITS_FOR_READY"] = "1"
        env["ZYFIXER_APP_BUNDLE"] = Bundle.main.bundlePath
        if quietAfterUpdate { env["ZYFIXER_START_QUIET"] = "1" }
        if CommandLine.arguments.contains(Self.reopenedFlag) { env["ZYFIXER_REOPENED"] = "1" }
        p.environment = env
        p.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                if self?.terminatePending == true {
                    // A quit asked of this process (log out, restart) waits for the child; granting it lets it go on.
                    NSApp.reply(toApplicationShouldTerminate: true)
                    return
                }
                if ended.terminationStatus == 86 {
                    let again = Process()
                    again.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    again.arguments = ["-n", Bundle.main.bundlePath, "--args", Self.reopenedFlag]
                    try? again.run()
                    again.waitUntilExit()
                    exit(0)
                }
                exit(ended.terminationStatus)
            }
        }
        signal(SIGUSR2, SIG_IGN)
        let ready = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        ready.setEventHandler { [weak self] in self?.childReady = true }
        ready.resume()
        sources.append(ready)
        do { try p.run() } catch {
            tell("無法開啟 Zyfixer（\(error.localizedDescription)），請重新下載或複製。")
            exit(1)
        }
        child = p
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                if let c = self?.child, c.isRunning { kill(c.processIdentifier, SIGTERM) } else { exit(0) }
            }
            source.resume()
            sources.append(source)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if childReady, let c = child, c.isRunning {
            if #available(macOS 14.0, *), let target = NSRunningApplication(processIdentifier: c.processIdentifier) {
                NSApp.yieldActivation(to: target)
            }
            kill(c.processIdentifier, SIGUSR1)
        }
        return false
    }

    var terminatePending = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let c = child, c.isRunning {
            terminatePending = true
            kill(c.processIdentifier, SIGTERM)
            return .terminateLater
        }
        return .terminateNow
    }

    private func tell(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .aqua)
        alert.messageText = "Zyfixer"
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let launcher = Launcher()
app.delegate = launcher
app.run()
