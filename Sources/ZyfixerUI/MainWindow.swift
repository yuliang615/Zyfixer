import AppKit
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

public struct WindowPreviewOverrides {
    public var dark: Bool
    public var pane: WindowPane
    public var missingPermissions: Set<String>
    public var onboardingStep: Int?
    public var practiced: Bool

    public init(
        dark: Bool = false,
        pane: WindowPane = .written,
        missingPermissions: Set<String> = [],
        onboardingStep: Int? = nil,
        practiced: Bool = false
    ) {
        self.dark = dark
        self.pane = pane
        self.missingPermissions = missingPermissions
        self.onboardingStep = onboardingStep
        self.practiced = practiced
    }
}

public enum WindowPane: String, CaseIterable, Identifiable, Hashable {
    case written, howTo, settings, about
    public var id: String { rawValue }

    var title: String {
        switch self {
        case .written: return "紀錄"
        case .howTo: return "使用教學"
        case .settings: return "設定"
        case .about: return "關於"
        }
    }
}

func shownFramedLeft(_ left: String) -> String {
    let line = left.lastIndex(where: { $0.isNewline }).map { String(left[left.index(after: $0)...]) } ?? left
    return line.count > 6 ? "…" + String(line.suffix(6)) : line
}

struct WaitingRow: Identifiable {
    let id: String
    let word: String
    let reading: String
}

struct HistoryRow: Identifiable {
    let id: Int
    let time: String
    let word: String
    let reading: String
    let left: String
    let original: String
    var addedAt: Date? = nil
}

enum DiskAccess: Equatable { case granted, missing }

enum ApplyStage: Equatable {
    case idle
    case running
}

struct CaptureStatus: Equatable {
    var composing = ""
    var zhuyin = ""
    var framed = ""
    var candidatePanelOpen = false
    var logReadUpTo: Double = 0
}

public enum MainWindowApp {
    public static let pidFile = "視窗.pid"
    public static let appLoopPidVariable = "ZYFIXER_APP_PID"
    private static var exitWatch: DispatchSourceProcess?

    static func watchExit(of pid: Int32, onExit: @escaping () -> Void) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { source.cancel(); onExit() }
        exitWatch = source
        source.resume()
        if kill(pid, 0) != 0 && errno == ESRCH { source.cancel(); onExit() }
    }
    public static let focusRequested = Notification.Name("app.zyfixer.Zyfixer.focusWindow")
    public static let quitRequested = Notification.Name("app.zyfixer.Zyfixer.quitRequested")
    public static let quitTakenByWindow = Notification.Name("app.zyfixer.Zyfixer.quitTakenByWindow")
    private static var pendingLaunchObserver: NSObjectProtocol?

    private static func activateAppAndWindow(_ window: NSWindow?) {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            // macOS can refuse the activation (measured 12/02: after "Open Anyway" the app was started while
            // Gatekeeper held it, so its time to come forward had passed). The window still goes on top of the others.
            window.orderFrontRegardless()
        }
    }

    private static func yieldActivation(to target: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: target)
        }
        target.activate(options: [])
    }

    private static func yieldToLaunchedProcess(_ pid: Int32) {
        if let target = NSRunningApplication(processIdentifier: pid) {
            yieldActivation(to: target)
            return
        }
        if let old = pendingLaunchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(old)
            pendingLaunchObserver = nil
        }
        pendingLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == pid else { return }
            yieldActivation(to: app)
            if let old = pendingLaunchObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(old)
                pendingLaunchObserver = nil
            }
        }
    }

    @discardableResult
    public static func openOrFocus(runDir: String, logDir: String, pane: WindowPane? = nil) -> Process? {
        if #available(macOS 14.0, *) { NSApp.activate() }
        if let pid = runningWindow(runDir: runDir) {
            if let pane {
                try? pane.rawValue.write(toFile: (runDir as NSString).appendingPathComponent(Phase2Files.showPane),
                                         atomically: true, encoding: .utf8)
            }
            if let target = NSRunningApplication(processIdentifier: pid) {
                yieldActivation(to: target)
            }
            DistributedNotificationCenter.default().postNotificationName(focusRequested, object: runDir, userInfo: nil,
                                                                         deliverImmediately: true)
            return nil
        }
        let p = Process()
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--window", "--run-dir", runDir, "--log-dir", logDir] + (pane.map { ["--window-pane", $0.rawValue] } ?? [])
        var env = ProcessInfo.processInfo.environment
        env[AppleEngineRuntime.homeVariable] = nil
        p.environment = env
        do { try p.run() } catch {
            NSSound.beep()
            writeQuietly("打不開視窗：\(error.localizedDescription)\n", to: STDERR_FILENO)
            return nil
        }
        yieldToLaunchedProcess(p.processIdentifier)
        return p
    }

    public static func runningWindow(runDir: String) -> Int32? {
        let file = (runDir as NSString).appendingPathComponent(pidFile)
        guard let text = try? String(contentsOfFile: file, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0, pid != getpid(),
              let app = NSRunningApplication(processIdentifier: pid),
              app.executableURL?.resolvingSymlinksInPath() == Bundle.main.executableURL?.resolvingSymlinksInPath()
        else { return nil }
        return pid
    }

    final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
        weak var model: MainWindowModel?
        weak var window: NSWindow?
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
        func applicationWillFinishLaunching(_ notification: Notification) {
            NSApp.setActivationPolicy(.accessory)
        }
        func applicationDidFinishLaunching(_ notification: Notification) {
            MainWindowApp.activateAppAndWindow(window ?? NSApp.windows.first)
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard let model else { return true }
            return MainWindowApp.settleUnsavedRemovals(model, leaving: "關閉")
        }
    }
    static func settleUnsavedRemovals(_ model: MainWindowModel, leaving verb: String) -> Bool {
        guard model.hasUnsavedHistoryChanges else { return true }
        let alert = NSAlert()
        alert.window.appearance = NSAppearance(named: .aqua)
        alert.messageText = "\(model.removedHistoryIDs.count) 個詞尚未移除"
        if model.canSaveHistory {
            alert.addButton(withTitle: "移除並\(verb)")
            alert.addButton(withTitle: "直接\(verb)")
            alert.addButton(withTitle: "取消")
            switch runCancelByDefault(alert) {
            case .alertFirstButtonReturn:
                model.saveHistoryChanges()
                return true
            case .alertSecondButtonReturn:
                model.discardPendingHistoryRemovals()
                return true
            default:
                return false
            }
        }
        alert.addButton(withTitle: "直接\(verb)")
        alert.addButton(withTitle: "取消")
        guard runCancelByDefault(alert) == .alertFirstButtonReturn else { return false }
        model.discardPendingHistoryRemovals()
        return true
    }

    private static func runCancelByDefault(_ alert: NSAlert) -> NSApplication.ModalResponse {
        for button in alert.buttons {
            button.keyEquivalent = ""
        }
        guard let cancel = alert.buttons.last else { return alert.runModal() }
        cancel.keyEquivalent = "\r"
        let escapeKeyCode: UInt16 = 53
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == escapeKeyCode, event.window === alert.window else { return event }
            cancel.performClick(nil)
            return nil
        }
        defer {
            if let escape { NSEvent.removeMonitor(escape) }
        }
        return alert.runModal()
    }

    private static let delegate = Delegate()
    private static let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

    public static func run(runDir: String, logDir: String, pane: WindowPane = .written) -> Never {
        if let other = runningWindow(runDir: runDir) {
            try? pane.rawValue.write(toFile: (runDir as NSString).appendingPathComponent(Phase2Files.showPane),
                                     atomically: true, encoding: .utf8)
            if let target = NSRunningApplication(processIdentifier: other) {
                yieldActivation(to: target)
            }
            DistributedNotificationCenter.default().postNotificationName(focusRequested, object: runDir, userInfo: nil,
                                                                         deliverImmediately: true)
            exit(0)
        }
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        let file = (runDir as NSString).appendingPathComponent(pidFile)
        try? "\(getpid())".write(toFile: file, atomically: true, encoding: .utf8)
        let practice = (runDir as NSString).appendingPathComponent(Phase2Files.practiceFocus)
        atexit_b {
            if (try? String(contentsOfFile: file, encoding: .utf8)) == "\(getpid())" {
                try? FileManager.default.removeItem(atPath: file)
            }
            if (try? String(contentsOfFile: practice, encoding: .utf8))?.hasPrefix("\(getpid())\n") == true {
                try? FileManager.default.removeItem(atPath: practice)
            }
        }
        ProcessInfo.processInfo.processName = "Zyfixer"
        signal(SIGTERM, SIG_IGN)
        terminationSource.setEventHandler { NSApp.terminate(nil) }
        terminationSource.resume()
        if ProcessInfo.processInfo.environment["ZYFIXER_APP"] != nil {
            if let loop = ProcessInfo.processInfo.environment[appLoopPidVariable].flatMap({ Int32($0) }), loop > 1 {
                watchExit(of: loop) { NSApp.terminate(nil) }
            } else {
                startWatchingParent { NSApp.terminate(nil) }
            }
        }
        let app = NSApplication.shared
        app.appearance = NSAppearance(named: .aqua)
        app.delegate = delegate
        app.mainMenu = mainMenu()
        app.applicationIconImage = iconImage()

        let model = MainWindowModel(runDir: runDir, logDir: logDir)
        delegate.model = model
        QuitTarget.shared.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 804, height: 616),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        delegate.window = window
        window.delegate = delegate
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Zyfixer"
        let host = NSHostingController(rootView: MainWindowView(model: model, start: pane))
        if #available(macOS 13.0, *) {
            host.sizingOptions = []
        }
        window.contentViewController = host
        window.minSize = NSSize(width: 724, height: 556)
        window.setContentSize(NSSize(width: 804, height: 616))
        window.center()
        window.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { _ in
            model.refresh()
        }
        DistributedNotificationCenter.default().addObserver(forName: focusRequested, object: nil, queue: .main) { note in
            guard (note.object as? String) == runDir else { return }
            model.refresh()
            activateAppAndWindow(window)
        }
        DistributedNotificationCenter.default().addObserver(forName: quitRequested, object: nil, queue: .main) { note in
            guard (note.object as? String) == runDir, model.phase2Running else { return }
            DistributedNotificationCenter.default().postNotificationName(quitTakenByWindow, object: runDir, userInfo: nil,
                                                                         deliverImmediately: true)
            if model.hasUnsavedHistoryChanges {
                activateAppAndWindow(window)
                guard settleUnsavedRemovals(model, leaving: "結束") else { return }
            }
            model.quitZyfixer()
        }
        app.run()
        exit(0)
    }

    public static func renderPNG(runDir: String, to out: String, preview: WindowPreviewOverrides) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let size = NSSize(width: 804, height: 616)
        let window = FrontLookingWindow(contentRect: NSRect(origin: .zero, size: size),
                                        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                        backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: preview.dark ? .darkAqua : .aqua)
        let model = MainWindowModel(runDir: runDir, logDir: (runDir as NSString).appendingPathComponent("../logs"),
                                    watch: false, opened: .distantPast, preview: preview)
        let host = NSHostingController(rootView: MainWindowView(model: model, start: preview.pane)
            .environment(\.controlActiveState, .key))
        if #available(macOS 13.0, *) {
            host.sizingOptions = []
        }
        window.contentViewController = host
        window.setContentSize(size)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard let frameView = window.contentView?.superview ?? window.contentView else { exit(1) }
            frameView.layoutSubtreeIfNeeded()
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { exit(1) }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                writeQuietly("寫不出圖：無法轉成 PNG\n", to: STDERR_FILENO); exit(1)
            }
            do { try png.write(to: URL(fileURLWithPath: out)) }
            catch { writeQuietly("寫不出圖：\(error.localizedDescription)\n", to: STDERR_FILENO); exit(1) }
            exit(0)
        }
        app.run()
        exit(0)
    }

    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        if ProcessInfo.processInfo.environment["ZYFIXER_APP"] != nil {
            let guide = NSMenuItem(title: "顯示使用引導", action: #selector(QuitTarget.showGuide(_:)), keyEquivalent: "")
            guide.target = QuitTarget.shared
            appMenu.addItem(guide)
            appMenu.addItem(.separator())
        }
        appMenu.addItem(withTitle: "隱藏 Zyfixer", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        if ProcessInfo.processInfo.environment["ZYFIXER_APP"] != nil {
            let quit = NSMenuItem(title: "結束 Zyfixer", action: #selector(QuitTarget.quit(_:)), keyEquivalent: "q")
            quit.target = QuitTarget.shared
            appMenu.addItem(quit)
        } else {
            appMenu.addItem(withTitle: "關閉視窗", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        }
        appItem.submenu = appMenu
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "編輯")
        edit.addItem(withTitle: "剪下", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷貝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "貼上", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let windowItem = NSMenuItem(); main.addItem(windowItem)
        let windowMenu = NSMenu(title: "視窗")
        windowMenu.addItem(withTitle: "關閉", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "縮到 Dock", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        return main
    }

    public static func writeIconPNG(to out: String, side: Double) -> Never {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let view = NSHostingView(rootView: BrandTile(size: side * 200 / 256).padding(side * 28 / 256))
        view.frame = NSRect(x: 0, y: 0, width: side, height: side)
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { print("畫不出圖示"); exit(1) }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: out))) != nil else { print("寫不進 \(out)"); exit(1) }
        exit(0)
    }

    public static func iconImage() -> NSImage {
        let view = NSHostingView(rootView: BrandTile(size: 200).padding(28))
        view.frame = NSRect(x: 0, y: 0, width: 256, height: 256)
        let image = NSImage(size: view.frame.size)
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }
}

final class QuitTarget: NSObject {
    static let shared = QuitTarget()
    weak var model: MainWindowModel?
    @objc func showGuide(_ sender: Any?) { model?.showOnboardingAgain() }
    @objc func quit(_ sender: Any?) {
        if let model, !MainWindowApp.settleUnsavedRemovals(model, leaving: "結束") { return }
        guard let model, model.phase2Running else { NSApp.terminate(nil); return }
        model.quitZyfixer()
    }
}

final class FrontLookingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    @objc func _hasActiveAppearance() -> Bool { true }
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    @objc func _hasKeyAppearance() -> Bool { true }
    @objc func _hasMainAppearance() -> Bool { true }
}
