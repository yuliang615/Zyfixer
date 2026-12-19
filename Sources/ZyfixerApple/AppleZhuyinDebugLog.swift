import AppKit
import Carbon
import Foundation
import CoreGraphics
import ZyfixerCore

@objc protocol LaunchAgentEndpointProtocol {
    func getIMKXPCEndpointForBundle(_ bundleID: String, reply: @escaping (NSXPCListenerEndpoint?) -> Void)
}

public enum AppleZhuyinDebugLog {
    public static let debugSwitchKey = "IMKServerClientXPCTracing"

    /// `waitUntilReady: false` is for when the current input source is not Zhuyin: the old process is still ended
    /// (so the next one writes the debug log) and started again, but no keys are held and the new connection is not
    /// waited for. (12/02 saw the new one not come up in ABC within 8 s; 12/09 showed that was a launch request
    /// skipped by imklaunchagent — see `LaunchReply` — and the same requests start it in ABC as in Zhuyin.)
    /// `launchAfterKill: false` (only without `waitUntilReady`) leaves starting the new Apple Zhuyin to the caller, who
    /// stays alive and asks for it after copying the learning data: `lastKilledPIDs` names the processes ended here.
    public static func enableSwitchAndRestartZhuyin(verifyLayout: Bool = true, waitUntilReady: Bool = true,
                                                    launchAfterKill: Bool = true) -> String? {
        if let errMsg = writeDebugSwitch(enabled: true) { return errMsg }
        clearAppsLeftComposing()
        restartZhuyin(verifyLayout: verifyLayout, waitUntilReady: waitUntilReady, launchAfterKill: launchAfterKill)
        return nil
    }

    /// With `composingWaitLimit`, someone still composing after that many seconds is not cut: the switch is set off but
    /// Apple Zhuyin is not restarted (`lastRestartLeftComposing` names the app), and the restart is left to
    /// `--guard-debug-switch`, which waits until nobody composes. Outside Zhuyin nothing is waited for.
    public static func disableSwitchAndRestartZhuyin(skipComposingWait: Bool = false, composingWaitLimit: Double? = nil) -> String? {
        if let errMsg = writeDebugSwitch(enabled: false) { return errMsg }
        let inZhuyin = inputSourceRightNow().map { $0 == "com.apple.inputmethod.TCIM.Zhuyin" } ?? true
        restartZhuyin(skipComposingWait: skipComposingWait, waitUntilReady: inZhuyin, composingWaitLimit: composingWaitLimit)
        return nil
    }

    public static func isDebugSwitchEnabled() -> Bool {
        let rawValue = emittedText(["/usr/bin/defaults", "read", "-g", debugSwitchKey])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return rawValue == "1"
    }

    static let switchOnSinceFile = (ZhuyinEngineBridge.realHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/Zyfixer/debug-switch-on-since")

    /// Apps that were still composing when a restart of Apple Zhuyin was given up on. The restart is left to
    /// --guard-debug-switch, which reads the focused field only: an app in the background still holding text would look
    /// like nobody composing, and the restart would cut that text.
    static let appsLeftComposingFile = (ZhuyinEngineBridge.realHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/Zyfixer/debug-switch-composing-apps.txt")

    public struct AppLeftComposing: Hashable {
        public let pid: Int32
        /// Tells this process from a later one given the same pid.
        public let started: Double
        public let bundleID: String

        /// From the kernel's process table: NSRunningApplication is not kept current in a process that does not run
        /// its main run loop, like the guard (measured 12/07: its frontmost app never changed over 8 switches).
        var hasQuit: Bool { pid > 0 && AppleZhuyinDebugLog.processStartTime(pid) != started }
    }

    /// Apps by pid, as read from the focused field (pid known), or by bundle ID, looked up here in a process whose main
    /// run loop runs. An app that cannot be found is kept by bundle ID alone and is waited for until seen not composing.
    public static func noteAppsLeftComposing(pids: [Int32] = [], bundleIDs: [String] = []) {
        var apps = Set(appsLeftComposing())
        for pid in pids where pid > 0 {
            guard let started = processStartTime(pid) else { continue }
            apps.insert(.init(pid: pid, started: started, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""))
        }
        for id in bundleIDs where !id.isEmpty {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            let found = running.compactMap { app in
                processStartTime(app.processIdentifier).map { AppLeftComposing(pid: app.processIdentifier, started: $0, bundleID: id) }
            }
            apps.formUnion(found.isEmpty ? [.init(pid: 0, started: 0, bundleID: id)] : found)
        }
        guard !apps.isEmpty else { return }
        let lines = apps.map { "\($0.pid)\t\($0.started)\t\($0.bundleID)" }.sorted()
        try? (lines.joined(separator: "\n") + "\n").write(toFile: appsLeftComposingFile, atomically: true, encoding: .utf8)
    }

    public static func appsLeftComposing() -> [AppLeftComposing] {
        let text = (try? String(contentsOfFile: appsLeftComposingFile, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, let pid = Int32(parts[0]), let started = Double(parts[1]) else { return nil }
            return AppLeftComposing(pid: pid, started: started, bundleID: parts[2])
        }
    }

    public static func clearAppsLeftComposing() {
        try? FileManager.default.removeItem(atPath: appsLeftComposingFile)
    }

    public static func processStartTime(_ pid: Int32) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
    }

    public static func runningZhuyinAlreadyLogs() -> Bool {
        guard isDebugSwitchEnabled(),
              let text = try? String(contentsOfFile: switchOnSinceFile, encoding: .utf8),
              let since = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        let pids = appleZhuyinPIDs()
        guard !pids.isEmpty else { return false }
        return pids.allSatisfy { pid in (processStartTime(pid) ?? 0) > since }
    }

    static let switchOffSinceFile = (ZhuyinEngineBridge.realHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/Zyfixer/debug-switch-off-since")

    /// Keeps when the switch went from on to off. Several quit paths turn it off in turn (the update's clean-up, the
    /// collector's signal handler, the system's quit request); one coming after Apple Zhuyin was already restarted with
    /// the switch off moved this time past that restart, and the new Apple Zhuyin read as started with the switch on
    /// (measured 12/07: an update restarted it once more, holding the switch lock as the new version started).
    private static func noteSwitchOff() {
        let alreadyOff = !FileManager.default.fileExists(atPath: switchOnSinceFile)
            && FileManager.default.fileExists(atPath: switchOffSinceFile)
        try? FileManager.default.removeItem(atPath: switchOnSinceFile)
        guard !alreadyOff else { return }
        try? String(Date().timeIntervalSince1970).write(toFile: switchOffSinceFile, atomically: true, encoding: .utf8)
    }

    static let sessionEndingFile = (ZhuyinEngineBridge.realHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/Zyfixer/session-ending-since")

    /// The login session is ending (log out, restart, shut down). Apple Zhuyin ends with it, so it need not be restarted;
    /// and a process that first starts AppKit now is aborted by the system, because launchservicesd takes no new
    /// connections (measured 12/07: "_RegisterApplication(), unable to get application ASN ... so aborting").
    public static func noteSessionEnding() {
        try? FileManager.default.createDirectory(atPath: (sessionEndingFile as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? String(Date().timeIntervalSince1970).write(toFile: sessionEndingFile, atomically: true, encoding: .utf8)
    }

    /// Whether the session was found ending at or after `time`; a note left by an earlier session is older than any
    /// process running now, so callers pass their own start time.
    public static func sessionEnding(since time: Double) -> Bool {
        guard let text = try? String(contentsOfFile: sessionEndingFile, encoding: .utf8),
              let at = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return at >= time
    }

    public static func runningZhuyinStillLogsAfterSwitchOff() -> Bool {
        guard !isDebugSwitchEnabled(),
              let text = try? String(contentsOfFile: switchOffSinceFile, encoding: .utf8),
              let since = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return appleZhuyinPIDs().contains { pid in (processStartTime(pid) ?? .infinity) < since }
    }

    @discardableResult
    public static func flushLearningToDisk(limit: TimeInterval = 5) -> ZhuyinFlush.Outcome { ZhuyinFlush.flushAndWait(limit: limit) }

    public static func turnSwitchSettingOffNow() {
        try? FileManager.default.createDirectory(atPath: (switchOnSinceFile as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        noteSwitchOff()
        CFPreferencesSetValue(debugSwitchKey as CFString, nil, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
                              kCFPreferencesAnyHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    static func writeDebugSwitch(enabled: Bool) -> String? {
        try? FileManager.default.createDirectory(atPath: (switchOnSinceFile as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        if enabled {
            try? String(Date().timeIntervalSince1970).write(toFile: switchOnSinceFile, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(atPath: switchOffSinceFile)
        } else {
            noteSwitchOff()
        }
        CFPreferencesSetValue(debugSwitchKey as CFString, enabled ? kCFBooleanTrue : nil, kCFPreferencesAnyApplication,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            return enabled ? "改了那個開關的設定但沒成功" : "關掉那個開關的設定沒有存進去"
        }
        return nil
    }

    /// `stillWanted` is asked once the learning data is written back, before any key is held or process ended: false
    /// leaves Apple Zhuyin running and returns.
    static func restartZhuyin(skipComposingWait: Bool = false, verifyLayout: Bool = true, waitUntilReady: Bool = true,
                              composingWaitLimit: Double? = nil, launchAfterKill: Bool = true,
                              flushLimit: TimeInterval = 5, readyTimeout: Double = 8, stillWanted: (() -> Bool)? = nil) {
        lastRestartNotes = []
        lastKilledPIDs = []
        lastRestartCouldNotTell = nil
        lastRestartLeftComposing = nil
        // Outside Zhuyin nobody can be composing, and asking the focused field (often System Settings right after a
        // permission) can take its full 0.6 s timeout.
        if !skipComposingWait && waitUntilReady {
            switch waitUntilNoOneComposing(limit: composingWaitLimit) {
            case .clear: break
            case .cannotTell(let app):
                lastRestartCouldNotTell = app
            case .stillComposing(let app):
                lastRestartLeftComposing = app
                noteAppsLeftComposing(pids: [lastComposingPID])
                writeQuietly("「\(AppNames.display(app))」裡還有沒上字的字，這次不重開蘋果注音（會切斷那些字）；開關已經關了，等上字後再重開。\n",
                             to: STDERR_FILENO)
                return
            }
        }
        let layoutBefore = verifyLayout ? keyboardLayoutRightNow() : nil
        let sourceBefore = verifyLayout ? inputSourceRightNow() : nil
        let pidList = appleZhuyinPIDs()
        let flushBegan = Date()
        let flushed = flushLearningToDisk(limit: flushLimit)
        writeQuietly("\(clockStamp())　重開蘋果注音：先請它把學到的寫回硬碟（最多等 \(Int(flushLimit * 1000)) 毫秒），"
                     + "花了 \(Int(Date().timeIntervalSince(flushBegan) * 1000)) 毫秒：\(ZhuyinFlush.describe(flushed))\n", to: STDERR_FILENO)
        if case .notSeen(let ms) = flushed {
            lastRestartNotes.append("蘋果注音寫回逾時（\(ms) ms）")
        }
        if let stillWanted, !stillWanted() { return }
        guard waitUntilReady else {
            writeQuietly("\(clockStamp())　重開蘋果注音：現在沒有輸入框在用注音（不是注音輸入法，或前景沒有輸入框），結束舊的行程，不扣按鍵。\n", to: STDERR_FILENO)
            for pidValue in pidList { _ = kill(pidValue, SIGKILL) }
            let start = Date()
            while Date().timeIntervalSince(start) < 2, pidList.contains(where: { kill($0, 0) == 0 }) {
                Thread.sleep(forTimeInterval: 0.002)
            }
            lastKilledPIDs = pidList
            guard launchAfterKill else { return }
            // Asked here, not on a background queue: the callers that quit (--guard-debug-switch, the shutdown
            // command) exit right after this returns, which could drop a request still waiting to be sent.
            let launch = launchUntilNewProcess(previousPIDs: pidList, limit: 3)
            writeQuietly("\(clockStamp())　重開蘋果注音：" + (launch.newPIDs.isEmpty
                ? "三秒內沒看到新的行程（\(launch.summary)），切回注音時系統會叫起來。\n"
                : "新的行程出現了（\(launch.newPIDs.map(String.init).joined(separator: "、"))；\(launch.summary)）。\n"),
                         to: STDERR_FILENO)
            return
        }
        KeyHold.begin()
        defer { KeyHold.end() }
        writeQuietly("\(clockStamp())　重開蘋果注音：開始（扣住按鍵，結束舊的行程）。\n", to: STDERR_FILENO)
        for pidValue in pidList { _ = kill(pidValue, SIGKILL) }
        if !waitForAppleZhuyinReady(previousPIDs: pidList, timeoutSeconds: readyTimeout) {
            let note = "蘋果注音重開後未在預期時間內就緒。"
            writeQuietly(note + "\n", to: STDERR_FILENO)
            lastRestartNotes.append(note)
        }
        if verifyLayout {
            checkZhuyinLayoutAfterRestart(beforeLayout: layoutBefore, beforeSource: sourceBefore)
        }
    }

    /// For ReconnectGuard, which holds keys meanwhile. No focused-field read: the program with the half connection got no
    /// Overriding keyboard and cannot be composing, and the guard has already asked the collector about text composing
    /// elsewhere. On 12/18 (load 95) this restart took 10.3 s from the decision until the new process could be used: 7.6 s
    /// to the kill (that read timed out with AX -25204, then the write-back, whose time was not logged), then 2.7 s for the
    /// new process. The guard opens its gate 2.5 s into a wait (its deadline), so a kill that late ends Apple Zhuyin after
    /// the keys were let go and holds them again; `stillWanted` calls such a kill off. Write-backs measured so far took
    /// under 0.12 s.
    public static func restartForHalfConnection(stillWanted: @escaping () -> Bool) {
        restartZhuyin(skipComposingWait: true, verifyLayout: false, flushLimit: 0.5, readyTimeout: 4.5, stillWanted: stillWanted)
    }

    public static var lastRestartNotes: [String] = []
    /// Apple Zhuyin processes ended by the last restart that did not wait for the new one.
    public static var lastKilledPIDs: [Int32] = []
    public static var lastRestartCouldNotTell: String?
    /// Set when the restart was skipped because someone was still composing after the limit given.
    public static var lastRestartLeftComposing: String?
    /// The app last seen composing by waitUntilNoOneComposing.
    static var lastComposingPID: Int32 = 0

    public static func keyboardLayoutRightNow() -> String? {
        let p = Process()
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--print-keyboard-layout"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (out?.isEmpty ?? true) ? nil : out
    }

    public static func keyboardLayoutInThisProcess() -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        return safeCFString(fromOpaque: TISGetInputSourceProperty(source, kTISPropertyInputSourceID))
    }

    public static func inputSourceRightNow() -> String? {
        let p = Process()
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--print-input-source"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (out?.isEmpty ?? true) ? nil : out
    }

    public static func inputSourceInThisProcess() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return safeCFString(fromOpaque: TISGetInputSourceProperty(source, kTISPropertyInputSourceID))
    }

    public static func layoutDriftNote(before: String, after: String, mode: CapsLockSwitchMode) -> String {
        switch mode {
        case .romanSwitch:
            return "鍵盤配置偏移為「\(after)」（原「\(before)」）；若異常請按兩下 Caps Lock 或切換一次視窗。"
        case .zhuyinInlineEnglish:
            return "鍵盤配置偏移為「\(after)」（原「\(before)」）；若異常請切換一次視窗或輸入法。"
        }
    }

    public static func checkZhuyinLayoutAfterRestart(beforeLayout: String?, beforeSource: String?) {
        guard let before = beforeLayout, before.contains("Zhuyin") else { return }
        guard let after = keyboardLayoutRightNow(), after != before else { return }
        let currentSource = inputSourceRightNow()
        guard currentSource == "com.apple.inputmethod.TCIM.Zhuyin"
            || (currentSource == nil && beforeSource == "com.apple.inputmethod.TCIM.Zhuyin") else { return }
        let note = layoutDriftNote(before: before, after: after, mode: CapsLockModeDetector.current())
        writeQuietly("⚠ \(note)\n", to: STDERR_FILENO)
        lastRestartNotes.append(note)
    }

    static let zhuyinBundleID = "com.apple.inputmethod.TCIM"
    static let zhuyinContainerPath = "/System/Library/Input Methods/TCIM.app"
    private static let zhuyinBundlePathLock = NSLock()
    private static var foundZhuyinBundlePath: String?

    // Found through Launch Services and the file system, never through Text Input Sources: this runs on background
    // queues, sometimes while keys are held, and HIToolbox stops a process that asks for the input source list off the
    // main queue once one of its text fields has been focused (islGetInputSourceListWithAdditions →
    // dispatch_assert_queue; the supervisor crashed this way on 2026-12-01).
    public static func zhuyinBundlePath() -> String? {
        zhuyinBundlePathLock.lock()
        defer { zhuyinBundlePathLock.unlock() }
        if let found = foundZhuyinBundlePath { return found }
        var places: [URL] = []
        if let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: zhuyinBundleID) { places.append(registered) }
        places.append(URL(fileURLWithPath: zhuyinContainerPath))
        for place in places {
            if let path = zhuyinBundlePath(in: place) {
                foundZhuyinBundlePath = path
                return path
            }
        }
        return nil
    }

    static func zhuyinBundlePath(in place: URL) -> String? {
        if Bundle(url: place)?.bundleIdentifier == zhuyinBundleID { return place.path }
        let plugIns = place.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)) ?? []
        return items.first { $0.pathExtension == "appex" && Bundle(url: $0)?.bundleIdentifier == zhuyinBundleID }?.path
    }

    /// What imklaunchagent answered to one launch request (CFMessagePort msgid 8000).
    public enum LaunchReply: Equatable {
        case notSent(String)
        /// `kInputMethodLaunchStatusKey` 0. imklaunchagent first asks LaunchServices which processes run Zhuyin's
        /// .appex (`_LSCopyApplicationsWithPath`) and, if any is listed, skips the launch without logging and answers 0
        /// (macOS 27.2 machine code). Right after a SIGKILL, LaunchServices can still list the old process: in a slow
        /// restart seen 12/09 the request landed 2 ms before LaunchServices dropped the old process, and nothing was
        /// launched for 2 s. So this answer means "not started" and the request has to go again.
        case stillListed
        /// Any other answer: imklaunchagent went on to start the extension. It answers -50 even when the start works,
        /// and also when it skipped because it had not yet handled the old process's interruption (seen in the
        /// imklaunchagent debug log on 12/09: request handled 6 ms before the interruption, and no launch). Only
        /// a new process tells the two apart.
        case tried(status: Int?)
    }

    static func launchReply(from data: Data?) -> LaunchReply {
        guard let data,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return .tried(status: nil) }
        let status = (plist["kInputMethodLaunchStatusKey"] as? NSNumber)?.intValue
        return status == 0 ? .stillListed : .tried(status: status)
    }

    public static func sendLaunchRequest() -> LaunchReply {
        guard let bundlePath = zhuyinBundlePath() else { return .notSent("找不到蘋果注音的程式包") }
        let request: NSDictionary = ["kInputMethodExecutablePathKey": bundlePath,
                                     "kInputMethodBundleIdentifierKey": zhuyinBundleID,
                                     "kInputMethodIsNSExtensionKey": true]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0),
              let port = CFMessagePortCreateRemote(nil, "com.apple.inputmethodkit.launcher" as CFString) else {
            return .notSent("連不上負責啟動輸入法的系統服務（imklaunchagent）")
        }
        var reply: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(port, 8000, data as CFData, 2.0, 5.0,
                                              "IMKClient_com.apple.inputmethodkit.launcher" as CFString, &reply)
        let answer = reply?.takeRetainedValue() as Data?
        guard status == kCFMessagePortSuccess else {
            return .notSent("請 imklaunchagent 啟動蘋果注音的那一則訊息送不出去（狀態 \(status)）")
        }
        return launchReply(from: answer)
    }

    public static func askLaunchAgentToLaunchZhuyin() -> String? {
        if case .notSent(let problem) = sendLaunchRequest() { return problem }
        return nil
    }

    /// Gap between launch requests while one is answered -50 but no new process exists yet. A request that reaches
    /// imklaunchagent while a start is under way changes nothing (12/09, 27.2.1: requests every 10 ms, 12 restarts,
    /// 12 extension starts, one process each), and a start shows its process 17–89 ms after the request (25 restarts).
    /// So this gap decides nothing; it only keeps the system log from getting a "-50" line every 10 ms.
    static let launchRequestGap: TimeInterval = 0.1

    public struct LaunchOutcome {
        public var newPIDs: [Int32] = []
        public var requests = 0
        public var stillListed = 0
        public var problem: String?
        public var summary: String {
            "送了 \(requests) 次啟動請求，其中 \(stillListed) 次系統回「舊的還在」" + (problem.map { "；\($0)" } ?? "")
        }
    }

    /// Asks imklaunchagent to start Apple Zhuyin, and asks again while no new process exists. imklaunchagent only
    /// learns that the old process died through LaunchServices and its own interruption handler, both of which can
    /// trail `kill(pid, 0)` failing; a request that arrives first is skipped (see `LaunchReply`). "Still listed" is
    /// asked again at the caller's next look (10 ms); "tried" is asked again after `launchRequestGap`.
    struct LaunchAsker {
        var outcome = LaunchOutcome()
        private var lastSent: Date?
        private var askAtNextLook = true

        mutating func askIfDue(send: () -> LaunchReply = sendLaunchRequest, now: Date = Date()) {
            guard askAtNextLook || lastSent.map({ now.timeIntervalSince($0) >= launchRequestGap }) ?? true else { return }
            outcome.requests += 1
            lastSent = now
            switch send() {
            case .notSent(let problem): outcome.problem = problem; askAtNextLook = false
            case .stillListed: outcome.stillListed += 1; askAtNextLook = true
            case .tried: askAtNextLook = false
            }
        }
    }

    static func newZhuyinPIDs(besides previousPIDs: [Int32]) -> [Int32]? {
        let now = appleZhuyinPIDs()
        return !now.isEmpty && !now.allSatisfy({ previousPIDs.contains($0) }) ? now : nil
    }

    /// Starts Apple Zhuyin without holding keys and returns once a process not in `previousPIDs` exists (or `limit`).
    public static func launchUntilNewProcess(previousPIDs: [Int32], limit: TimeInterval) -> LaunchOutcome {
        var asker = LaunchAsker()
        let start = Date()
        while Date().timeIntervalSince(start) < limit {
            if let pids = newZhuyinPIDs(besides: previousPIDs) {
                asker.outcome.newPIDs = pids
                break
            }
            asker.askIfDue()
            Thread.sleep(forTimeInterval: 0.01)
        }
        return asker.outcome
    }

    public static func waitForAppleZhuyinReady(previousPIDs: [Int32], timeoutSeconds: Double = 8) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < 2, previousPIDs.contains(where: { kill($0, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.002)
        }
        let requestSentAt = Date()
        var asker = LaunchAsker()
        var sawNewProcess = false
        var rescueShiftSent = false
        var endpointChecks: [String] = []
        var quickNoes = 0
        while Date().timeIntervalSince(start) < timeoutSeconds {
            if !sawNewProcess {
                let currentItem = appleZhuyinPIDs()
                sawNewProcess = !currentItem.isEmpty && !currentItem.allSatisfy { previousPIDs.contains($0) }
                if sawNewProcess {
                    let asked = asker.outcome.requests > 1 || asker.outcome.problem != nil ? "；\(asker.outcome.summary)" : ""
                    writeQuietly("\(clockStamp())　重開蘋果注音：新的行程出現了（\(currentItem.map(String.init).joined(separator: "、"))）\(asked)。\n",
                                 to: STDERR_FILENO)
                } else {
                    asker.askIfDue()
                }
            }
            // Last line only (kept from before 1.0.8): the requests above should never leave it two seconds without a
            // new process. The Shift makes the front app's text system ask for Zhuyin through its own path.
            if !sawNewProcess, !rescueShiftSent, Date().timeIntervalSince(requestSentAt) > 2 {
                rescueShiftSent = true
                writeQuietly("請 imklaunchagent 啟動之後兩秒還沒看到蘋果注音（\(asker.outcome.summary)），送一下 Shift 讓系統把它叫起來。\n", to: STDERR_FILENO)
                postHarmlessWakeKey()
            }
            var ready = false
            if sawNewProcess {
                let asked = Date()
                ready = isAppleZhuyinEndpointAvailable()
                let took = Int(Date().timeIntervalSince(asked) * 1000)
                if took > 150 {
                    if endpointChecks.count < 12 { endpointChecks.append("\(ready ? "有" : "沒有")（\(took) 毫秒）") }
                } else if !ready {
                    quickNoes += 1
                }
            }
            if ready {
                if !endpointChecks.isEmpty || quickNoes > 0 {
                    writeQuietly("\(clockStamp())　重開蘋果注音：問系統要新行程的連線入口，很快回「沒有」\(quickNoes) 次；超過 150 毫秒才回的：\(endpointChecks.isEmpty ? "無" : endpointChecks.joined(separator: "、"))。\n",
                                 to: STDERR_FILENO)
                }
                writeQuietly("\(clockStamp())　重開蘋果注音：新的行程可以用了，送一下 Shift 給前景程式。\n", to: STDERR_FILENO)
                letFrontAppFetchTheNewConnection()
                KeyHold.end()
                return true
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        writeQuietly("請 imklaunchagent 啟動之後 \(Int(timeoutSeconds)) 秒都沒看到蘋果注音上線；下一次打字時系統會把它叫起來。\n", to: STDERR_FILENO)
        KeyHold.end()
        return false
    }

    public static func letFrontAppFetchTheNewConnection() {
        postHarmlessWakeKey()
    }

    static func postHarmlessWakeKey() {
        for (pressDown, eventFlags) in [(true, CGEventFlags.maskShift), (false, CGEventFlags(rawValue: 0))] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 56 , keyDown: pressDown)
            else { continue }
            e.type = .flagsChanged
            e.flags = eventFlags
            e.setIntegerValueField(.eventSourceUserData, value: KeyHold.passMark)
            e.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.03)
        }
    }

    public static func isAppleZhuyinEndpointAvailable(_ bundleID: String = "com.apple.inputmethod.TCIM",
                             timeoutSeconds: Double = 1.0) -> Bool {
        let xpcConnection = NSXPCConnection(machServiceName: "com.apple.inputmethodkit.getxpcendpoint",
                                options: [])
        xpcConnection.remoteObjectInterface = NSXPCInterface(with: LaunchAgentEndpointProtocol.self)
        xpcConnection.resume()
        defer { xpcConnection.invalidate() }
        let waitSem = DispatchSemaphore(value: 0)
        var isPresent = false
        let remoteProxy = xpcConnection.remoteObjectProxyWithErrorHandler { _ in waitSem.signal() }
        guard let queryableEndpoint = remoteProxy as? LaunchAgentEndpointProtocol else { return false }
        queryableEndpoint.getIMKXPCEndpointForBundle(bundleID) { endpointObj in
            isPresent = (endpointObj != nil)
            waitSem.signal()
        }
        _ = waitSem.wait(timeout: .now() + timeoutSeconds)
        return isPresent
    }

    /// A field that has already answered can stop answering for a moment while its app is busy: TextEdit autosaving
    /// held its main thread 0.58 s (ViewBridge "VBWAIT"), longer than one read (0.30 s, retried once), and the restart
    /// then cut the word being typed (27.3 beta 3, 12/03). So only a field never read is given up on at once (as
    /// before: often System Settings right after a permission, which may never answer); a readable one gets up to 5 s
    /// of no answers, and while someone is known to be composing there, no limit — the wait ends when it answers again
    /// (composing or not) or when the focus moves to another field.
    static func waitUntilNoOneComposing(limit: Double? = nil, alsoWaitFor apps: [AppLeftComposing] = []) -> ComposingCheck {
        var waitingFor: String?
        var sawReadableField = false
        var silentSince: Double?
        var listed = apps
        var notedListed = false
        lastComposingPID = 0
        func name(_ app: AppLeftComposing) -> String { "「\(AppNames.display(app.bundleID.isEmpty ? "\(app.pid)" : app.bundleID))」" }
        let began = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
        func overLimit() -> Bool {
            guard let limit else { return false }
            return Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 - began >= limit
        }
        func dropAppsThatQuit() {
            for app in listed where app.hasQuit {
                listed.removeAll { $0 == app }
                writeQuietly("\(name(app))已經結束，不用再等它上字。\n", to: STDERR_FILENO)
            }
        }
        /// A listed app may still hold text: true to keep waiting instead of taking what is in front as the answer.
        func stillWaitingForListed() -> Bool {
            guard !listed.isEmpty else { return false }
            if !notedListed {
                notedListed = true
                let names = Set(listed.map(name)).sorted().joined(separator: "、")
                writeQuietly("\(names)裡還有沒上字的字，等它上字（或程式結束）才重開蘋果注音。\n", to: STDERR_FILENO)
            }
            return true
        }
        while true {
            dropAppsThatQuit()
            guard let momentNow = TextReader.read(timeout: 0.30, retryOnce: true) else {
                if stillWaitingForListed() {
                    if overLimit() { return .stillComposing(app: listed[0].bundleID) }
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                guard sawReadableField else {
                    writeQuietly("\(clockStamp())　⚠ 讀取焦點輸入框逾時或失敗，無法確認是否正在組字（\(TextReader.lastFailure)）。\n", to: STDERR_FILENO)
                    return .cannotTell(app: "")
                }
                let now = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
                if silentSince == nil {
                    silentSince = now
                    writeQuietly("輸入框暫時沒有回應（程式可能在忙），繼續等，不在這時重開蘋果注音。\n", to: STDERR_FILENO)
                }
                if waitingFor == nil, let since = silentSince, now - since >= 5 {
                    writeQuietly("⚠ 輸入框 5 秒沒有回應，無法確認是否正在組字。\n", to: STDERR_FILENO)
                    return .cannotTell(app: "")
                }
                if let waitingFor, overLimit() { return .stillComposing(app: waitingFor) }
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if silentSince != nil {
                silentSince = nil
                writeQuietly("輸入框又有回應了。\n", to: STDERR_FILENO)
            }
            if momentNow.support == .direct, momentNow.isComposing {
                sawReadableField = true
                lastComposingPID = momentNow.pid
                if waitingFor == nil {
                    waitingFor = momentNow.appName
                    writeQuietly("「\(AppNames.display(momentNow.appName))」裡還有沒上字的字，等你上字之後才重開蘋果注音（重開會切斷打到一半的字）。\n", to: STDERR_FILENO)
                }
                if overLimit() { return .stillComposing(app: momentNow.appName) }
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if momentNow.support == .direct {
                let seen = listed.filter { $0.pid == momentNow.pid || ($0.pid == 0 && $0.bundleID == momentNow.bundleID) }
                listed.removeAll { seen.contains($0) }
                if let app = seen.first {
                    writeQuietly("\(clockStamp())　\(name(app))裡的字上出去了（讀到 \((momentNow.text as NSString).length) 個字、"
                                 + "組字範圍 \(momentNow.markedLocation)+\(momentNow.markedLength)）。\n", to: STDERR_FILENO)
                }
            }
            if stillWaitingForListed() {
                if overLimit() { return .stillComposing(app: listed[0].bundleID) }
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if momentNow.support == .noTextField { return .clear }
            guard momentNow.support == .direct else { return .cannotTell(app: momentNow.appName) }
            if let waitingFor { writeQuietly("「\(AppNames.display(waitingFor))」裡的字上出去了，接著重開蘋果注音。\n", to: STDERR_FILENO) }
            return .clear
        }
    }

    public static func waitUntilNobodyComposes(alsoWaitFor apps: [AppLeftComposing] = []) -> Bool {
        if case .clear = waitUntilNoOneComposing(alsoWaitFor: apps) { return true }
        return false
    }

    enum ComposingCheck {
        case clear
        case cannotTell(app: String)
        case stillComposing(app: String)
    }

    public static func appleZhuyinPIDs() -> [Int32] {
        let approxCount = proc_listallpids(nil, 0)
        guard approxCount > 0 else { return [] }
        var pidList = [pid_t](repeating: 0, count: Int(approxCount) + 64)
        let itemCount = pidList.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard itemCount > 0 else { return [] }
        var nameStr = [CChar](repeating: 0, count: 256)
        var matchedItems: [Int32] = []
        for pidValue in pidList.prefix(Int(itemCount)) where pidValue > 0 {
            nameStr.withUnsafeMutableBufferPointer { _ = proc_name(pidValue, $0.baseAddress, UInt32($0.count)) }
            if String(cString: nameStr) == "TCIM_Extension", ThisUser.owns(pidValue) { matchedItems.append(pidValue) }
            nameStr[0] = 0
        }
        return matchedItems
    }

}

public enum ZhuyinFlush {
    public enum Outcome {
        case notRunning
        case nothingLoaded
        case written(ms: Int)
        case notSeen(ms: Int)
    }

    static var cacheFile: String {
        (ZhuyinEngineBridge.realHomeDirectory() as NSString).appendingPathComponent(
            AppleEngineRuntime.modelInContainer + "/cache.dat")
    }
    static var facemarkFile: String {
        (ZhuyinEngineBridge.realHomeDirectory() as NSString).appendingPathComponent("Library/Dictionaries/facemark.dat")
    }

    public static func flushAndWait(limit: TimeInterval = 5) -> Outcome {
        let pids = AppleZhuyinDebugLog.appleZhuyinPIDs()
        guard !pids.isEmpty else { return .notRunning }
        guard pids.contains(where: { mapsChineseModel(pid: $0) != false }) else {
            for pid in pids { _ = kill(pid, SIGTERM) }
            return .nothingLoaded
        }
        let files = [cacheFile, facemarkFile]
        let wake = DispatchSemaphore(value: 0)
        var sources: [DispatchSourceFileSystemObject] = []
        for path in files + files.map({ ($0 as NSString).deletingLastPathComponent }) {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename, .link], queue: .global())
            source.setEventHandler { wake.signal() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
        defer { sources.forEach { $0.cancel() } }

        let before = files.map(stamp(of:))
        let began = Date()
        for pid in pids { _ = kill(pid, SIGTERM) }
        let deadline = DispatchTime.now() + limit
        func bothRewritten() -> Bool {
            guard let cache = stamp(of: cacheFile), let facemark = stamp(of: facemarkFile) else { return false }
            return cache != before[0] && facemark != before[1] && !earlier(facemark.modified, than: cache.modified)
        }
        func done() -> Bool { bothRewritten() && !pids.contains { holdsOpen(pid: $0, path: facemarkFile) } }
        func elapsed() -> Int { Int((Date().timeIntervalSince(began) * 1000).rounded()) }
        while true {
            if done() { return .written(ms: elapsed()) }
            let next = bothRewritten() ? min(deadline, .now() + .milliseconds(1)) : deadline
            if wake.wait(timeout: next) == .timedOut, DispatchTime.now() >= deadline {
                return done() ? .written(ms: elapsed()) : .notSeen(ms: elapsed())
            }
        }
    }

    public static func describe(_ outcome: Outcome) -> String {
        switch outcome {
        case .notRunning: return "蘋果注音沒在跑，記憶體裡沒有要寫回的東西。"
        case .nothingLoaded: return "蘋果注音剛重開、還沒打過字，記憶體裡沒有學到的東西，不用等它寫。"
        case .written(let ms): return "蘋果注音寫好了（\(ms) 毫秒）。"
        case .notSeen(let ms):
            return "蘋果注音收到「寫回硬碟」的要求之後 \(ms) 毫秒都沒寫完（量過的都在 0.12 秒內），硬碟上的學習資料可能少了它最後學到的。"
        }
    }

    private struct Stamp: Equatable {
        let inode: UInt64
        let modified: timespec
        let size: Int64
        static func == (a: Stamp, b: Stamp) -> Bool {
            a.inode == b.inode && a.size == b.size
                && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
        }
    }

    private static func stamp(of path: String) -> Stamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Stamp(inode: UInt64(st.st_ino), modified: st.st_mtimespec, size: Int64(st.st_size))
    }

    static func holdsOpen(pid: Int32, path: String) -> Bool {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / MemoryLayout<proc_fdinfo>.stride + 16)
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return false }
        let wanted = (path as NSString).resolvingSymlinksInPath
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let open = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            if open == path || open == wanted { return true }
        }
        return false
    }

    private static func earlier(_ a: timespec, than b: timespec) -> Bool {
        a.tv_sec < b.tv_sec || (a.tv_sec == b.tv_sec && a.tv_nsec < b.tv_nsec)
    }

    static func mapsChineseModel(pid: Int32) -> Bool? {
        var address: UInt64 = 0
        var info = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        var readAny = false
        while proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &info, size) == size {
            readAny = true
            let path = withUnsafeBytes(of: info.prp_vip.vip_path) { raw -> String in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            if path.contains("RequiredAssets_zh-Hant.bundle") { return true }
            let next = info.prp_prinfo.pri_address + info.prp_prinfo.pri_size
            guard next > address else { break }
            address = next
        }
        return readAny ? false : nil
    }
}
