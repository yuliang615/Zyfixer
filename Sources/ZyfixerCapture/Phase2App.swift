import Cocoa
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI
import ZyfixerTracker

enum Phase2App {
    private static var signalSources: [DispatchSourceSignal] = []
    /// The loop once it is made (permissions given), so an update can run its clean-up before Sparkle takes over.
    private static var currentLoop: Phase2Loop?

    static func run(projectDir: String) -> Never {
        let runDir = (projectDir as NSString).appendingPathComponent("run")
        let logDir = (projectDir as NSString).appendingPathComponent("logs")
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        FileManager.default.changeCurrentDirectoryPath(projectDir)
        setenv(MainWindowApp.appLoopPidVariable, "\(getpid())", 1)
        let another = DebugSwitchHolder.holder() != nil
        let logPath = (runDir as NSString).appendingPathComponent(another ? "phase2-app.沒開始的那一支.log" : "phase2-app.log")
        let previous = (runDir as NSString).appendingPathComponent("phase2-app.上一次.log")
        if !another, FileManager.default.fileExists(atPath: logPath) {
            try? FileManager.default.removeItem(atPath: previous)
            try? FileManager.default.moveItem(atPath: logPath, toPath: previous)
        }
        let log = open(logPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if log >= 0 { dup2(log, STDOUT_FILENO); dup2(log, STDERR_FILENO); close(log) }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.applicationIconImage = MainWindowApp.iconImage()
        FramingToast.configure(runDir: runDir)

        signal(SIGUSR1, SIG_IGN)
        let reopen = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        reopen.setEventHandler { MainWindowApp.openOrFocus(runDir: runDir, logDir: logDir) }
        reopen.resume()
        signalSources.append(reopen)
        let environment = ProcessInfo.processInfo.environment
        if environment["ZYFIXER_APP"] == "1", environment["ZYFIXER_LAUNCHER_WAITS_FOR_READY"] == "1" { kill(getppid(), SIGUSR2) }
        unsetenv("ZYFIXER_LAUNCHER_WAITS_FOR_READY")

        AppUpdater.shutDownBeforeInstall = { proceed in shutDownForUpdate(runDir: runDir, proceed: proceed) }
        AppUpdater.start(runDir: runDir)

        func begin() {
            let loop = Phase2Loop(projectDir: projectDir, runDir: runDir)
            currentLoop = loop
            let quiet = !(ProcessInfo.processInfo.environment["ZYFIXER_START_QUIET"] ?? "").isEmpty
            loop.onStarted = { if !quiet { DispatchQueue.main.async { MainWindowApp.openOrFocus(runDir: runDir, logDir: logDir) } } }
            QuitRequestHandler.install(mayTurnOff: { loop.started })
            for sig in [SIGINT, SIGTERM, SIGHUP] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                source.setEventHandler {
                    if loop.started { AppleZhuyinDebugLog.turnSwitchSettingOffNow() }
                    loop.cleanup(); if loop.started { closeWindow(runDir: runDir) }; exit(1)
                }
                source.resume()
                signalSources.append(source)
            }
            startWatchingParent {
                DispatchQueue.global().async {
                    if loop.started { AppleZhuyinDebugLog.turnSwitchSettingOffNow() }
                    loop.cleanup(); if loop.started { closeWindow(runDir: runDir) }; exit(1)
                }
            }
            runLoop(loop, runDir: runDir)
        }

        try? FileManager.default.removeItem(atPath: (runDir as NSString).appendingPathComponent(Phase2Files.onboardingRequest))
        let guideDone = FileManager.default.fileExists(atPath: (runDir as NSString).appendingPathComponent(Phase2Files.onboardingDone))
        if permissionMissing(prompt: guideDone) {
            let request = (runDir as NSString).appendingPathComponent(Phase2Files.onboardingRequest)
            var waiting = true
            var waitingSources: [DispatchSourceSignal] = []
            for sig in [SIGINT, SIGTERM, SIGHUP] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                source.setEventHandler { if waiting { closeWindow(runDir: runDir); exit(2) } }
                source.resume()
                waitingSources.append(source)
            }
            startWatchingParent { DispatchQueue.main.async { if waiting { closeWindow(runDir: runDir); exit(2) } } }
            guard let window = MainWindowApp.openOrFocus(runDir: runDir, logDir: logDir) else { exit(2) }
            window.terminationHandler = { _ in
                DispatchQueue.main.async { if waiting && !AppUpdater.shuttingDownForUpdate { exit(2) } }
            }
            print("還少權限，沒有開始抓字：視窗說是哪一個。")

            let folder = open(runDir, O_EVTONLY)
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .main)
            watch.setEventHandler {
                guard waiting, let asked = (try? String(contentsOfFile: request, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { return }
                try? FileManager.default.removeItem(atPath: request)
                switch asked {
                case "relaunch":
                    print("視窗要求重新啟動 Zyfixer。")
                    closeWindow(runDir: runDir)
                    exit(86)
                case "start":
                    guard !permissionMissing(prompt: false) else {
                        if environment["ZYFIXER_APP"] == "1", environment["ZYFIXER_REOPENED"] != "1" {
                            print("視窗說權限開好了，但這支程式是給權限之前開的、還看不到；自己重新啟動一次。")
                            closeWindow(runDir: runDir)
                            exit(86)
                        }
                        let msg = environment["ZYFIXER_APP"] == "1"
                            ? "系統設定裡的 Zyfixer 權限沒有作用在這一份 Zyfixer 上（清單裡的可能是舊的那一份）：請在「隱私權與安全性」的清單裡選取 Zyfixer 按「−」移除，再按「＋」加回這一份。"
                            : "從終端機開時，權限要給終端機；給好之後請重開 Zyfixer。"
                        print("視窗說權限開好了，但這支程式看到的還少，沒有開始。")
                        writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
                        _ = IPCStore.writeText(msg, to: (runDir as NSString).appendingPathComponent(Phase2Files.permissionError))
                        return
                    }
                    try? FileManager.default.removeItem(atPath: (runDir as NSString).appendingPathComponent(Phase2Files.permissionError))
                    print("權限開好了，開始抓字。")
                    waiting = false
                    waitingSources.forEach { $0.cancel() }
                    watch.cancel()
                    begin()
                default: break
                }
            }
            watch.setCancelHandler { close(folder) }
            watch.resume()
            app.run()
            exit(2)
        }

        begin()
        app.run()
        exit(0)
    }

    private static func runLoop(_ loop: Phase2Loop, runDir: String) {
        Thread.detachNewThread {
            let result = loop.run()
            if loop.started { closeWindow(runDir: runDir) }
            DispatchQueue.main.async {
                if AppUpdater.shuttingDownForUpdate {
                    // The loop ended because the update's clean-up stopped the collector. Sparkle quits this process
                    // when it is ready to install (QuitRequestHandler), and the launcher follows.
                    AppUpdater.log("主迴圈收好了，等 Sparkle 結束這一支再換版。")
                    return
                }
                var lines: [String] = []
                let engineSaid = (loop.startProblem ?? "") + "\n" + loop.lastEngineLines.joined(separator: "\n")
                if loop.otherCollectorRunning {
                    lines.append("Zyfixer 已在執行中。")
                } else if engineSaid.contains("Must be admin") {
                    lines.append("Zyfixer 需要管理員權限的帳號才能運作。")
                } else if loop.startProblem != nil {
                    lines.append("無法啟動 Zyfixer，請重新開啟。")
                } else if let code = result.engineStatus, code != 0 {
                    lines.append("Zyfixer 意外結束，請重新開啟。")
                }
                if !lines.isEmpty { tell(lines.joined(separator: "\n")) }
                exit(result.status)
            }
        }
    }

    /// Before Sparkle replaces the app: the same clean-up as quitting (wait for a word being written, stop the collector,
    /// restart Apple Zhuyin once with its debug switch off, which waits until nobody is composing) and the window
    /// closed, while this process stays. `proceed` runs on the main thread when all of it is done.
    private static func shutDownForUpdate(runDir: String, proceed: @escaping () -> Void) {
        let loop = currentLoop
        DispatchQueue.global().async {
            if let loop {
                if loop.started { AppleZhuyinDebugLog.turnSwitchSettingOffNow() }
                loop.cleanup()
            }
            AppUpdater.log("抓字程式收好了。")
            DispatchQueue.main.async {
                closeWindowAndWait(runDir: runDir) {
                    markRelaunchByUpdate(runDir: runDir)
                    proceed()
                }
            }
        }
    }

    /// The new version Sparkle opens right after this starts quietly (no window, no activation): the person just clicked
    /// "安裝並重新啟動" and is likely back to typing. Its launcher takes this mark; a missing permission
    /// still brings up the guide as usual.
    private static func markRelaunchByUpdate(runDir: String) {
        let path = (runDir as NSString).appendingPathComponent(Phase2Files.relaunchedByUpdate)
        if IPCStore.writeText("\(Int(Date().timeIntervalSince1970))\n", to: path) {
            AppUpdater.log("留了記號讓新版安靜啟動。")
        } else {
            AppUpdater.log("寫不進讓新版安靜啟動的記號（\(path)），新版會照一般方式打開視窗。")
        }
    }

    /// The window gone for good before Sparkle is let go: Sparkle asks every running process of the app to quit and
    /// starts replacing it as soon as the first one has, so none of them may still be on its way out.
    private static func closeWindowAndWait(runDir: String, then proceed: @escaping () -> Void) {
        guard let pid = MainWindowApp.runningWindow(runDir: runDir) else {
            AppUpdater.log("沒有開著的視窗。")
            proceed()
            return
        }
        let exited = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        var done = false
        func finish(_ note: String) {
            guard !done else { return }
            done = true
            exited.cancel()
            AppUpdater.log(note)
            proceed()
        }
        exited.setEventHandler { finish("視窗程式結束了。") }
        exited.resume()
        kill(pid, SIGTERM)
        if kill(pid, 0) != 0 { finish("視窗程式已經不在了。") }
        // Only a safety net: Sparkle asks it to quit again anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { finish("視窗程式 10 秒還沒結束，照樣交給 Sparkle（它會再要求結束一次）。") }
    }

    private static func permissionMissing(prompt: Bool) -> Bool {
        let tapsWork = TapPermission.canInstallTaps()
        if !tapsWork && prompt {
            // Only asks the system to list Zyfixer and show its prompt; the answer is not used (see canInstallTaps).
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        if case .missing = SystemPermissions.learningDataAccess() { return true }
        return !tapsWork
    }

    private static func closeWindow(runDir: String) {
        if let pid = MainWindowApp.runningWindow(runDir: runDir) {
            _ = kill(pid, SIGTERM)
        }
    }

    private static func tell(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .aqua)
        alert.icon = MainWindowApp.iconImage()
        alert.messageText = "Zyfixer"
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

final class QuitRequestHandler: NSObject, NSApplicationDelegate {
    private static var installed: QuitRequestHandler?
    private let mayTurnOff: () -> Bool

    static func install(mayTurnOff: @escaping () -> Bool) {
        let handler = QuitRequestHandler(mayTurnOff: mayTurnOff)
        installed = handler
        NSApplication.shared.delegate = handler
    }

    private init(mayTurnOff: @escaping () -> Bool) { self.mayTurnOff = mayTurnOff }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if mayTurnOff() {
            AppleZhuyinDebugLog.turnSwitchSettingOffNow()
            writeQuietly("收到系統結束要求，正在關閉除錯開關並收尾。\n", to: STDOUT_FILENO)
        }
        kill(getpid(), SIGTERM)
        return .terminateCancel
    }
}
