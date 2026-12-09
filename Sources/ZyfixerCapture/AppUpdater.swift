import Cocoa
import Sparkle
import ZyfixerCore
import ZyfixerUI

/// Updates through Sparkle, hosted by the long-running program (`--app`).
///
/// - The menu bar and the settings page ask for a check with UpdateChannel.checkCommand; Phase2Loop hands it here.
/// - Sparkle's own windows (new version found, download progress, ready to install) are used as they are (Sparkle ships
///   them in Traditional Chinese). Only two of its alerts are replaced: "an error happened" and "no new version", whose
///   texts are technical; ours say it in one plain sentence and the details go to the log (the user, 2026-11-25:
///   nothing should be thrown at the user, but the log must keep everything).
/// - A check that runs on its own in the background never shows anything when it fails; Sparkle calls the error alert
///   only when the user knows an update is going on (SPUUserDriver.h), and every failure is logged by the delegate.
/// - A new version that check finds is not put on screen either: it is noted for the menu bar and the window, and that
///   session ends there (PlainErrorsUserDriver.showUpdateFound). Asking for updates always reads the feed again
///   (checkNow), so it shows the newest version even when a newer one came out after the scheduled check.
/// - Before Sparkle replaces the app it waits for the first running process of the app to quit, then installs and opens
///   the new one (InstallerProgressAppController.m). Four processes of this app run at once, so the delegate holds the
///   install back until this program has closed the window and the collector and finished its usual clean-up (which
///   waits until nobody is composing before it restarts Apple Zhuyin); only then is Sparkle let go. Once Sparkle reports
///   it is installing and waiting for the app to quit, this program quits by itself and the launcher follows
///   (PlainErrorsUserDriver.showInstallingUpdate). Sparkle also asks every process of the app to quit at that point,
///   but it finds them with one look at the running applications and does not look again: on 12/09 it sent no quit
///   request at all in 2 of 15 updates, both programs still running, and the update waited for good with nothing left
///   on screen (the one that was logged in full shows that look and nothing after it).
enum AppUpdater {
    private static var updater: SPUUpdater?
    private static var userDriver: PlainErrorsUserDriver?
    private static let updaterDelegate = UpdaterDelegate()
    private static var runDir: String?
    /// The user asked for updates while Sparkle was still in another session, which it does not let a new check start
    /// in; the check starts the moment Sparkle reports that session ended (UpdaterDelegate). Main thread.
    private static var checkWhenSessionEnds = false

    /// Set by Phase2App: closes the window and the collector, runs the clean-up, then calls the closure it is given on the
    /// main thread. The process itself stays until Sparkle reports it is installing (then it quits by itself).
    static var shutDownBeforeInstall: ((_ proceed: @escaping () -> Void) -> Void)?
    /// Set by Phase2App: starts the collector again (quietly) after an update that was let through the clean-up did not
    /// get installed. Main thread.
    static var recoverAfterFailedInstall: (() -> Void)?

    /// Sparkle reported a failure while the program was shut down for an install: nothing will replace it, so it is
    /// brought back instead of staying without a collector or a menu bar until the user quits it.
    static func installDidNotHappen(_ why: String) {
        guard shuttingDownForUpdate else { return }
        shuttingDownForUpdate = false
        log("換版沒有做成（\(why)），把抓字程式接回來，原本的 Zyfixer 繼續用。")
        recoverAfterFailedInstall?()
    }

    private static let shuttingDownLock = NSLock()
    private static var shuttingDownValue = false
    /// True from the moment the install was let through the clean-up: the program must not end on its own account any
    /// more (it quits once Sparkle reports it is installing), and nothing it does on the way out may restart anything.
    static var shuttingDownForUpdate: Bool {
        get { shuttingDownLock.lock(); defer { shuttingDownLock.unlock() }; return shuttingDownValue }
        set { shuttingDownLock.lock(); shuttingDownValue = newValue; shuttingDownLock.unlock() }
    }

    /// Call on the main thread, once NSApplication exists.
    static func start(runDir: String) {
        guard updater == nil else { return }
        guard UpdateChannel.isAvailable else {
            log("沒有開更新元件：這一支不是從 Zyfixer.app 裡開的，或 app 沒寫更新來源與金鑰（\(Bundle.main.bundlePath)）。")
            return
        }
        Self.runDir = runDir
        // Left by an earlier run: that update session ended with it.
        UpdateChannel.setAvailableUpdate(nil, runDir: runDir)
        let host = Bundle.main
        let driver = PlainErrorsUserDriver(standard: SPUStandardUserDriver(hostBundle: host, delegate: nil))
        let made = SPUUpdater(hostBundle: host, applicationBundle: host, userDriver: driver, delegate: updaterDelegate)
        do {
            try made.start()
        } catch {
            log("更新元件沒有啟動起來：\(describe(error))")
            return
        }
        updater = made
        userDriver = driver
        let version = host.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = host.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        log("更新元件啟動了：這一版 \(version)（\(build)），app 在 \(host.bundlePath)，"
            + "更新來源 \(made.feedURL?.absoluteString ?? "（沒有）")，自動檢查\(made.automaticallyChecksForUpdates ? "開著" : "關著")。")
    }

    /// The menu bar's "檢查更新⋯" (or "更新到 x⋯") and the settings page's "檢查更新". The answer always comes from reading
    /// the feed now: SPUUpdater.checkForUpdates only brings up the window of a session that is still open (SPUUpdater.m),
    /// so a session from before is ended or waited for first. Main thread.
    static func checkNow() {
        guard let updater, let userDriver else {
            log("按了檢查更新，但更新元件沒有在跑（看上面它沒啟動的原因）。")
            PlainErrorsUserDriver.show(title: "更新失敗", text: "這次更新沒有完成，原本的 Zyfixer 不受影響，請稍後再試。")
            return
        }
        log("按了檢查更新。")
        if checkWhenSessionEnds {
            log("上一輪一結束就會檢查，這次不另外做。")
            return
        }
        if userDriver.hasUnansweredUpdateWindow {
            // A version window from an earlier check, left open: the feed may have a newer version by now. Closing it
            // ends that session; the check starts when Sparkle reports the end.
            checkWhenSessionEnds = true
            userDriver.closeUnansweredUpdateWindow()
            return
        }
        if userDriver.isCheckingFromUser || userDriver.isInstalling {
            // Reading the feed, downloading or ready to install: that window comes up again, nothing is stopped.
            userDriver.showUpdateInFocus()
            return
        }
        if updater.sessionInProgress {
            // A scheduled check, or Sparkle working out when the next one is due.
            checkWhenSessionEnds = true
            log("背景正在檢查，等它結束就檢查。")
            return
        }
        startUserCheck()
    }

    private static func startUserCheck() {
        guard let updater, let userDriver else { return }
        userDriver.userStartedCheck()
        updater.checkForUpdates()
    }

    /// Sparkle ended a session, or finished working out when the next scheduled check is due: a check the user asked for
    /// meanwhile starts now. Main thread.
    static func startCheckUserAskedFor(after what: String) {
        guard checkWhenSessionEnds else { return }
        checkWhenSessionEnds = false
        log("\(what)，接著做剛才按的檢查更新。")
        startUserCheck()
    }

    /// The settings page's "自動檢查更新" switch. Sparkle keeps the choice in the user defaults. Main thread.
    static func setAutomaticChecks(_ on: Bool) {
        guard let updater else {
            log("設定頁把自動檢查更新改成\(on ? "開" : "關")，但更新元件沒有在跑，沒有改。")
            return
        }
        updater.automaticallyChecksForUpdates = on
        log("自動檢查更新改成\(on ? "開" : "關")。")
    }

    /// The version the scheduled check found and has not shown, or nil once the user has seen it or the session ended.
    static func noteAvailableUpdate(_ version: String?) {
        guard let runDir else { return }
        UpdateChannel.setAvailableUpdate(version, runDir: runDir)
    }

    static func log(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        writeQuietly("[\(f.string(from: Date()))] 更新：\(text)\n", to: STDOUT_FILENO)
    }

    static func describe(_ error: Error) -> String {
        let e = error as NSError
        var parts = ["\(e.domain) \(e.code)：\(e.localizedDescription)"]
        if let reason = e.localizedFailureReason { parts.append("原因：\(reason)") }
        if let more = e.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("底層：\(more.domain) \(more.code) \(more.localizedDescription)")
        }
        if let reason = e.userInfo[SPUNoUpdateFoundReasonKey] { parts.append("沒有新版的原因代碼 \(reason)") }
        return parts.joined(separator: "；")
    }
}

/// Everything Sparkle does, written to the log; holds the install back until this program has shut down cleanly.
private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        AppUpdater.log("讀到更新清單，裡面有 \(appcast.items.count) 個版本。")
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        AppUpdater.log("有新版：\(item.displayVersionString)（\(item.versionString)）。")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        AppUpdater.log("沒有新版：\(AppUpdater.describe(error))")
        // The feed was read and has nothing newer (a failed read does not come here): a version noted before is gone.
        AppUpdater.noteAvailableUpdate(nil)
    }

    func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) {
        AppUpdater.log("下一次背景檢查排在 \(Int(delay / 60)) 分鐘後。")
        // Sparkle starts its timer after this returns (SPUUpdater.m), so the check starts on the next turn of the queue.
        DispatchQueue.main.async { AppUpdater.startCheckUserAskedFor(after: "背景檢查排好了") }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        AppUpdater.log("開始下載 \(item.displayVersionString)（\(request.url?.absoluteString ?? "?")）。")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        AppUpdater.log("下載好了 \(item.displayVersionString)。")
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        AppUpdater.log("下載 \(item.displayVersionString) 失敗：\(AppUpdater.describe(error))")
    }

    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        AppUpdater.log("解開了 \(item.displayVersionString)。")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        AppUpdater.log("準備換成 \(item.displayVersionString)。")
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let shutDown = AppUpdater.shutDownBeforeInstall else {
            AppUpdater.log("換成 \(item.displayVersionString)：這一支沒有要收尾的東西，直接交給 Sparkle。")
            return false
        }
        AppUpdater.log("換成 \(item.displayVersionString) 之前先收尾：關視窗和抓字程式、等沒人組字再重開蘋果注音一次。")
        AppUpdater.shuttingDownForUpdate = true
        shutDown {
            AppUpdater.log("收尾做完了，交給 Sparkle 換版並重新打開。")
            installHandler()
        }
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        AppUpdater.log("\(item.displayVersionString) 會在 Zyfixer 結束時換上。")
        return false
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        AppUpdater.log("Sparkle 要重新打開 Zyfixer。")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        AppUpdater.log("這一輪更新停了：\(AppUpdater.describe(error))")
        AppUpdater.installDidNotHappen(AppUpdater.describe(error))
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        let kind: String
        switch updateCheck {
        case .updates: kind = "按了檢查更新"
        case .updatesInBackground: kind = "背景自動檢查"
        case .updateInformation: kind = "只查資訊"
        @unknown default: kind = "其他（\(updateCheck.rawValue)）"
        }
        AppUpdater.log("一輪結束（\(kind)）：\(error.map(AppUpdater.describe) ?? "沒有錯誤")")
        if let error { AppUpdater.installDidNotHappen(AppUpdater.describe(error)) }
        // Sparkle allows a new session from here and then skips scheduling one of its own (SPUUpdater.m).
        AppUpdater.startCheckUserAskedFor(after: "上一輪結束了")
    }
}

/// Sparkle's standard windows, except its error and "no new version" alerts, which become one plain sentence each, and
/// a version found by the scheduled check, which is not shown (showUpdateFound). Everything else is passed to the
/// standard driver unchanged. Main thread.
private final class PlainErrorsUserDriver: NSObject, SPUUserDriver {
    private let standard: SPUStandardUserDriver
    /// The user said "install" in Sparkle's window: from here on a failure is a failed update, not a failed check.
    private var installing = false
    /// The user asked for updates and Sparkle is reading the feed (its "checking" window is up).
    private(set) var isCheckingFromUser = false
    /// Answers the version window the user asked for and has not answered yet; nil when no such window is open.
    private var answerOpenUpdateWindow: (() -> Void)?

    init(standard: SPUStandardUserDriver) {
        self.standard = standard
    }

    var isInstalling: Bool { installing }
    var hasUnansweredUpdateWindow: Bool { answerOpenUpdateWindow != nil }

    func userStartedCheck() {
        installing = false
    }

    /// Ends the session of the open version window as "暫緩"; Sparkle then closes the window (dismissUpdateInstallation)
    /// and reports the end of the session.
    func closeUnansweredUpdateWindow() {
        guard let answer = answerOpenUpdateWindow else { return }
        answerOpenUpdateWindow = nil
        answer()
    }

    /// Puts up an alert and returns at once; `closed` runs when "好" is pressed. Never modal: a modal alert run from
    /// Sparkle's callback (itself a main-queue block) holds the main queue until it is closed (measured 12/07: no collector
    /// until "好" was pressed), and the writing loop waits on the main queue (Phase2Loop.composingNow). An alert still up
    /// from before is closed first, so pressing "檢查更新" again does not pile them up.
    static func show(title: String, text: String, closed: @escaping () -> Void = {}) {
        AlertCloser.closeAll()
        let alert = plainAlert(title: title, text: text)
        let closer = AlertCloser(alert: alert, closed: closed)
        alert.buttons.first?.target = closer
        alert.buttons.first?.action = #selector(AlertCloser.close)
        AlertCloser.open.append(closer)
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
        alert.window.orderFrontRegardless()
    }

    private static func plainAlert(title: String, text: String) -> NSAlert {
        let alert = NSAlert()
        alert.icon = MainWindowApp.iconImage()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        // With no window of its own in this process the alert came up off to the left (27.3 beta 3): put it in the
        // middle of the screen the pointer is on, a little above centre.
        alert.layout()
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            let size = alert.window.frame.size
            alert.window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2,
                                                y: area.minY + area.height * 0.58 - size.height / 2))
        }
        return alert
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Not asked: the app's Info.plist sets SUEnableAutomaticChecks, and the settings page has the switch.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: UpdateChannel.automaticChecksEnabled, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        isCheckingFromUser = true
        NSApp.activate(ignoringOtherApps: true)
        standard.showUserInitiatedUpdateCheck(cancellation: cancellation)
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let version = appcastItem.displayVersionString
        guard state.userInitiated else {
            // Found by the scheduled check. This app runs in the background and starts at login, and Sparkle's standard
            // driver would put the window up while the user types (27.3, 2026-12-05: the moment the check found a
            // version, this process was made frontmost). So nothing is shown: the version is noted for the menu bar and
            // the window, and the session ends here as "暫緩", which neither skips the version nor keeps the session
            // open (SPUUIBasedUpdateDriver.m). Kept open, it made "檢查更新" bring up this same version without reading
            // the feed again (SPUUpdater.m), and held back the next scheduled check until it was answered.
            AppUpdater.log("背景找到新版 \(version)，記在選單列和「關於」頁，不跳視窗，這一輪到此結束。")
            AppUpdater.noteAvailableUpdate(version)
            reply(.dismiss)
            return
        }
        isCheckingFromUser = false
        // The user sees the newest version now.
        AppUpdater.noteAvailableUpdate(nil)
        NSApp.activate(ignoringOtherApps: true)
        var answered = false
        answerOpenUpdateWindow = {
            guard !answered else { return }
            answered = true
            AppUpdater.log("新版 \(version) 的視窗還沒回答就又按了檢查更新：結束這一輪，重新讀更新清單。")
            reply(.dismiss)
        }
        standard.showUpdateFound(with: appcastItem, state: state) { [weak self] choice in
            guard !answered else { return }
            answered = true
            self?.answerOpenUpdateWindow = nil
            let said: String
            switch choice {
            case .install: said = "安裝"; self?.installing = true
            case .skip: said = "跳過此版本"
            case .dismiss: said = "暫緩"
            @unknown default: said = "其他（\(choice.rawValue)）"
            }
            AppUpdater.log("新版 \(version) 的視窗按了「\(said)」。")
            reply(choice)
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        standard.showUpdateReleaseNotes(with: downloadData)
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {
        AppUpdater.log("更新說明沒有下載到：\(AppUpdater.describe(error))")
        standard.showUpdateReleaseNotesFailedToDownloadWithError(error)
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let version = UpdateChannel.shortVersion
        isCheckingFromUser = false
        AppUpdater.log("告訴使用者已經是最新版本（\(version)）：\(AppUpdater.describe(error))")
        // Sparkle's own "checking…" window would stay behind ours (its standard driver closes it in the method replaced
        // here); the session ends after this anyway.
        standard.dismissUpdateInstallation()
        Self.show(title: "已經是最新版本", text: "Zyfixer \(version) 是目前的最新版本。")
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        isCheckingFromUser = false
        AppUpdater.log("要讓使用者知道的錯誤（\(installing ? "更新途中" : "檢查時")）：\(AppUpdater.describe(error))")
        standard.dismissUpdateInstallation()
        // Sparkle reports the abort (didAbortWithError) only after the alert is acknowledged; the collector is brought
        // back now instead.
        AppUpdater.installDidNotHappen(AppUpdater.describe(error))
        let e = error as NSError
        if e.domain == SUSparkleErrorDomain && (e.code == Int(SUError.runningTranslocated.rawValue)
                                                || e.code == Int(SUError.runningFromDiskImageError.rawValue)) {
            // Opened straight from where it was downloaded (macOS runs it from a hidden copy): Sparkle cannot replace
            // that copy (SPUBasicUpdateDriver.m). Only moving the app fixes it, so that is what this says.
            Self.show(title: "無法更新", text: "Zyfixer 目前不是從「應用程式」資料夾打開的，無法直接更新。請先結束 Zyfixer，把它拖進「應用程式」資料夾再重開。")
        } else if installing {
            installing = false
            Self.show(title: "更新失敗", text: "這次更新沒有完成，原本的 Zyfixer 不受影響，請稍後再試。", closed: acknowledgement)
            return
        } else {
            Self.show(title: "無法檢查更新", text: "現在連不上更新伺服器，請確認網路後再試。")
        }
        installing = false
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        installing = true
        standard.showDownloadInitiated(cancellation: cancellation)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        standard.showDownloadDidReceiveExpectedContentLength(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        standard.showDownloadDidReceiveData(ofLength: length)
    }

    func showDownloadDidStartExtractingUpdate() {
        standard.showDownloadDidStartExtractingUpdate()
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        standard.showExtractionReceivedProgress(progress)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        installing = true
        NSApp.activate(ignoringOtherApps: true)
        standard.showReady(toInstallAndRelaunch: { choice in
            AppUpdater.log("準備安裝的視窗回答：\(choice == .install ? "安裝並重新啟動" : choice == .dismiss ? "不是現在" : "其他（\(choice.rawValue)）")。")
            reply(choice)
        })
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        AppUpdater.log("Sparkle 在安裝（app \(applicationTerminated ? "已經結束" : "還沒結束")）。")
        standard.showInstallingUpdate(withApplicationTerminated: applicationTerminated,
                                      retryTerminatingApplication: retryTerminatingApplication)
        // The installer has done its second stage and now only waits for the app to quit; this program finished its
        // clean-up before letting Sparkle go, so nothing is left to keep it. Quitting here goes through the same
        // QuitRequestHandler as Sparkle's own quit request, which may still arrive and is then answered "later" once.
        // Not from a block on the main dispatch queue: terminate: waits for QuitRequestHandler's answer in an inner
        // event loop, and the main queue runs nothing else until the block it is in returns (1.0.11 waited there for
        // good whenever Sparkle sent no quit request; seen with Sparkle's helper stopped on purpose, 12/09).
        if !applicationTerminated && AppUpdater.shuttingDownForUpdate {
            AppUpdater.log("收尾已完成，主動結束這一支讓 Sparkle 換版。")
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { NSApp.terminate(nil) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        standard.showUpdateInstalledAndRelaunched(relaunched, acknowledgement: acknowledgement)
    }

    /// The user asked for updates while Sparkle is reading the feed, downloading or ready to install (AppUpdater.checkNow).
    func showUpdateInFocus() {
        AppUpdater.log("把進行中的更新視窗拉到前面。")
        NSApp.activate(ignoringOtherApps: true)
        standard.showUpdateInFocus()
    }

    /// Sparkle ends every session with this.
    func dismissUpdateInstallation() {
        installing = false
        isCheckingFromUser = false
        answerOpenUpdateWindow = nil
        standard.dismissUpdateInstallation()
    }
}

/// Keeps a non-modal alert and its "好" handler alive until it is pressed.
private final class AlertCloser: NSObject {
    static var open: [AlertCloser] = []
    private let alert: NSAlert
    private let closed: () -> Void

    init(alert: NSAlert, closed: @escaping () -> Void) {
        self.alert = alert
        self.closed = closed
    }

    @objc func close() {
        alert.window.orderOut(nil)
        Self.open.removeAll { $0 === self }
        closed()
    }

    static func closeAll() {
        let all = open   // close() takes each one out of `open`
        all.forEach { $0.close() }
    }
}
