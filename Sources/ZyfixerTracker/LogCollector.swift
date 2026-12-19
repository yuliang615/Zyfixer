import Cocoa
import Carbon
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI

public final class LogCollector {
    public static let statusChangedNotification = IPCStore.statusChangedNotification

    public let log: DetailLog
    let runDir: String
    let engineHomeDir: String
    public let tracker: LogDrivenTracker
    var Reader: AppleZhuyinDebugLog.Reader?

    let stateLock = NSLock()
    var eventQueue: [AppleZhuyinDebugLog.TimedEvent] = []
    var drainScheduled = false
    var hasReceivedAnyEvent = false

    public init(runDir: String, logDir: String, diagnostics: TrackerDiagnostics? = nil) {
        self.runDir = runDir
        self.engineHomeDir = (runDir as NSString).appendingPathComponent("引擎用的家")
        self.log = DetailLog(dir: logDir, runDir: runDir)
        self.tracker = LogDrivenTracker(diagnostics: diagnostics)
        tracker.writeLog = { [weak self] nameVal, fieldsDict in self?.log.write(nameVal, fieldsDict) }
        tracker.resolveTypingApp = { Self.focusedAppBundleID() }
        tracker.onSegmentCaptured = { [weak self] segment in self?.recordSegment(segment) }
    }

    public func start() -> String? {
        defer { TrackingHandover.end() }
        guard DebugSwitchHolder.heldForThisCollector else { return "沒有先拿到「誰在用除錯開關」那把鎖（程式的錯，要查）" }
        let needRestart = !AppleZhuyinDebugLog.runningZhuyinAlreadyLogs()
        let previousPID = needRestart ? Set(AppleZhuyinDebugLog.appleZhuyinPIDs().map { Int($0) }) : []
        let overrideLock = NSLock()
        var waitingForStartupOverride = needRestart

        let readVal = AppleZhuyinDebugLog.Reader(startEpoch: Date().timeIntervalSince1970)
        readVal.onEvent = { [weak self] e in
            if previousPID.contains(e.processObj) { return }
            if case .keyboardOverride(let name) = e.isMatch {
                overrideLock.lock()
                let first = waitingForStartupOverride
                waitingForStartupOverride = false
                overrideLock.unlock()
                // The first keyboard the restarted Apple Zhuyin asks for; it comes whenever a field first connects, so
                // the start does not wait for it.
                if first, !name.contains("Zhuyin") {
                    DispatchQueue.main.async { self?.noteKeyboardAfterStartupRestart(name) }
                }
            }
            self?.didReceive(e)
        }
        if let errMsg = readVal.start() { return "讀不到蘋果注音的除錯紀錄：\(errMsg)" }
        readVal.onUnexpectedStop = { [weak self] cause, hadStarted in
            DispatchQueue.main.async { self?.logStreamStopped(cause, hadStarted: hadStarted) }
        }
        Reader = readVal
        AppleSharedData.onMessage = { [weak self] messageLine in self?.noteInDetailLog("⚠ \(messageLine)") }
        tracker.onDiagnosticNote = { [weak self] messageLine in self?.noteInDetailLog("⚠ \(messageLine)") }
        tracker.onAppleCommitted = { [weak self] in self?.refreshPracticeAnswer() }
        removePracticeAnswer()
        if readVal.onReady.wait(timeout: .now() + 5) == .timedOut {
            log.write("讀取系統紀錄逾時", ["秒數": 5])
            noteInDetailLog("⚠ 讀取系統紀錄逾時（5 秒）")
        }
        var zhuyinToStartAfterCopy: [Int32]?
        if needRestart {
            // Asked in this process: start() runs on the worker's main thread before its run loop, and the worker never
            // owns a text field (the case in which the system insists on the main thread for these calls).
            let sourceBefore = AppleZhuyinDebugLog.inputSourceInThisProcess()
            // Keys are held until the new Apple Zhuyin is connected only when a field may be typing through it. Outside
            // Zhuyin, or with no text field in front (the guide's permission page), nothing connects to the new Zhuyin
            // yet: waiting for it only held the guide on "starting" (2–15 s) with the keyboard held.
            let fieldUsesZhuyin = sourceBefore == "com.apple.inputmethod.TCIM.Zhuyin"
                && frontFieldMayType()
            if let errMsg = AppleZhuyinDebugLog.enableSwitchAndRestartZhuyin(verifyLayout: false, waitUntilReady: fieldUsesZhuyin, launchAfterKill: false) {
                readVal.stop()
                return "打不開蘋果注音的除錯紀錄：\(errMsg)"
            }
            if !fieldUsesZhuyin { zhuyinToStartAfterCopy = AppleZhuyinDebugLog.lastKilledPIDs }
            noteInDetailLog("啟動時已重開蘋果注音以啟用除錯紀錄。")
            for note in AppleZhuyinDebugLog.lastRestartNotes { noteInDetailLog("⚠ \(note)") }
        } else if let fresh = Self.zhuyinStartedWhileKeysWereHeld() {
            log.write("蘋果注音剛重開，略過寫回", ["晚於交接毫秒": fresh])
        } else {
            AppleZhuyinDebugLog.flushLearningToDisk()
            log.write("蘋果注音已在寫除錯紀錄，略過重開", [:])
        }
        processesAtCopy = Set(AppleZhuyinDebugLog.appleZhuyinPIDs().map { Int($0) })
        if processesAtCopy.isEmpty, zhuyinToStartAfterCopy == nil {
            log.write("複製學習資料時找不到蘋果注音行程", [:])
        }
        if let errMsg = ZhuyinEngineBridge.recopyDictionaryAndLearningData(at: engineHomeDir) {
            readVal.stop()
            writeQuietly("⚠ 複製學習資料失敗：\(errMsg)\n", to: STDERR_FILENO)
            log.write("複製學習資料失敗", ["原因": errMsg])
            return "複製學習資料失敗：\(errMsg)"
        }
        if !ZhuyinEngineBridge.missingOnLastCopy.isEmpty {
            let missingNames = ZhuyinEngineBridge.missingOnLastCopy.joined(separator: "、")
            log.write("尚未建立詞庫或學習資料", ["缺少": missingNames])
            noteInDetailLog("目前尚未建立\(missingNames)，從空白狀態開始。")
        }
        stateLock.lock()
        readyToProcess = true
        let shouldSchedule = !eventQueue.isEmpty && !drainScheduled
        if shouldSchedule { drainScheduled = true }
        stateLock.unlock()
        if shouldSchedule { DispatchQueue.main.async { [weak self] in self?.processNextEvent() } }
        if let ended = zhuyinToStartAfterCopy {
            // The learning data is copied and the first process to write a line is taken as ours (isProcessOfOurCopy):
            // the new Apple Zhuyin is asked for now, without anyone waiting for it.
            DispatchQueue.global(qos: .userInitiated).async {
                let launch = AppleZhuyinDebugLog.launchUntilNewProcess(previousPIDs: ended, limit: 3)
                writeQuietly("\(clockStamp())　重開蘋果注音：" + (launch.newPIDs.isEmpty
                    ? "三秒內沒看到新的行程（\(launch.summary)），切回注音時系統會叫起來。\n"
                    : "新的行程出現了（\(launch.newPIDs.map(String.init).joined(separator: "、"))；\(launch.summary)）。\n"),
                             to: STDERR_FILENO)
            }
        }
        log.write("啟動", ["Caps Lock 模式": CapsLockModeDetector.current().displayName])
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.writeStatusFile()
        }
        startAnsweringComposingSync()
        startAnsweringPendingRow()
        writeStatusFile()
        DispatchQueue.main.async { [weak self] in self?.refreshPracticeAnswer() }
        return nil
    }

    private var practiceAnswerEngine: ZhuyinEngineBridge?
    /// The engine while Apple's data for it is still loading (seconds on a busy Mac); `done` is left when it is loaded.
    private var loadingPracticeEngine: (engine: ZhuyinEngineBridge, done: DispatchGroup)?
    private var practiceAnswer: String?

    func refreshPracticeAnswer() {
        if let answer = askPracticeAnswerEngine() { takePracticeAnswer(answer) }
    }

    /// Main thread only. The wait for Apple's data runs on a background queue so that typing is followed meanwhile;
    /// without `waitForLoading` this answers nil until it is loaded, and the answer is then worked out by itself.
    private func preparedPracticeAnswerEngine(waitForLoading: Bool) -> ZhuyinEngineBridge? {
        if let ready = practiceAnswerEngine { return ready }
        if loadingPracticeEngine == nil {
            let (made, why) = ZhuyinEngineBridge.create()
            guard let engine = made else {
                log.write("算不出練習讀音現在打出什麼", ["原因": why ?? "引擎建不起來"])
                return nil
            }
            guard let mecabra = Self.mecabra(of: engine),
                  let wait = AppleEngineRuntime.mecabraSymbol("MecabraWaitForAsyncDataLoading") else {
                practiceAnswerEngine = engine
                return engine
            }
            let done = DispatchGroup()
            done.enter()
            loadingPracticeEngine = (engine, done)
            let mecabraAddress = UInt(bitPattern: mecabra)
            let waitAddress = UInt(bitPattern: wait)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                typealias Wait = @convention(c) (OpaquePointer?) -> Void
                guard let waitSymbol = UnsafeMutableRawPointer(bitPattern: waitAddress) else { return }
                    unsafeBitCast(waitSymbol, to: Wait.self)(OpaquePointer(bitPattern: mecabraAddress))
                done.leave()
                DispatchQueue.main.async {
                    self?.practiceEngineFinishedLoading()
                    self?.refreshPracticeAnswer()
                }
            }
        }
        guard waitForLoading, let loading = loadingPracticeEngine else { return nil }
        loading.done.wait()
        practiceEngineFinishedLoading()
        return practiceAnswerEngine
    }

    private func practiceEngineFinishedLoading() {
        guard let loading = loadingPracticeEngine else { return }
        practiceAnswerEngine = loading.engine
        loadingPracticeEngine = nil
    }

    /// Writes what the engine shared by the mirrors and the practice answer has learned into the engine home, after one
    /// analysis (the practice answer) has moved the row of the last commit from Apple's learner into its lexicon.
    func flushEngineLearning() -> Bool {
        _ = preparedPracticeAnswerEngine(waitForLoading: true)
        refreshPracticeAnswer()
        guard let engine = preparedPracticeAnswerEngine(waitForLoading: true), let mecabra = Self.mecabra(of: engine),
              let flush = AppleEngineRuntime.mecabraSymbol("MecabraFlushDynamicData") else { return false }
        typealias Flush = @convention(c) (OpaquePointer?, Int32) -> Void
        unsafeBitCast(flush, to: Flush.self)(mecabra, 1)
        return true
    }

    /// Whether a text field in front may be typing through Apple Zhuyin right now. Not knowing counts as yes once the
    /// guide is done; during the guide the front is its own window or System Settings.
    private func frontFieldMayType() -> Bool {
        let guideDone = FileManager.default.fileExists(atPath: (runDir as NSString).appendingPathComponent(Phase2Files.onboardingDone))
        return Self.fieldMayType(front: TextReader.read(timeout: 0.30, retryOnce: true)?.support, guideDone: guideDone)
    }

    /// `front` is nil when the focused element could not be read.
    static func fieldMayType(front: FieldSupport?, guideDone: Bool) -> Bool {
        guard let front else { return guideDone }
        return front != .noTextField
    }

    private func noteKeyboardAfterStartupRestart(_ layout: String) {
        let recovery = CapsLockModeDetector.current() == .romanSwitch
            ? "按兩下 Caps Lock 或切換一次視窗"
            : "切換一次視窗或輸入法"
        let note = "啟動重開蘋果注音後收到的鍵盤配置為「\(layout)」，不是標準注音配置；若打字異常請\(recovery)。"
        writeQuietly("⚠ \(note)\n", to: STDERR_FILENO)
        log.write("重開蘋果注音之後鍵盤配置變了", ["說明": note])
        restartWarning = note
    }

    private static func mecabra(of engine: ZhuyinEngineBridge) -> OpaquePointer? {
        typealias Getter = @convention(c) (AnyObject, Selector) -> OpaquePointer?
        let selector = NSSelectorFromString("zhuyinEngine")
        guard let imp = appleMethod(engine.rawEngineObject, selector) else { return nil }
        return unsafeBitCast(imp, to: Getter.self)(engine.rawEngineObject, selector)
    }

    private func askPracticeAnswerEngine() -> String? {
        guard let engine = preparedPracticeAnswerEngine(waitForLoading: false) else { return nil }
        return Self.practiceAnswer(of: engine)
    }

    static func practiceAnswer(of engine: ZhuyinEngineBridge) -> String {
        engine.resetSameInstance()
        for symbol in PracticeLesson.reading where symbol != " " { _ = engine.feedBopomofo(String(symbol)) }
        let answer = engine.composedText
        engine.resetSameInstance()
        return answer
    }

    private func takePracticeAnswer(_ answer: String) {
        guard answer != practiceAnswer else { return }
        practiceAnswer = answer
        let path = (runDir as NSString).appendingPathComponent(Phase2Files.practiceAnswer)
        try? answer.write(toFile: path, atomically: true, encoding: .utf8)
        log.write("練習讀音現在打出", ["讀音": PracticeLesson.reading, "字": answer])
        DistributedNotificationCenter.default().postNotificationName(
            IPCStore.statusChangedNotification, object: runDir, userInfo: nil, deliverImmediately: true)
    }

    func removePracticeAnswer() {
        practiceAnswer = nil
        try? FileManager.default.removeItem(atPath: (runDir as NSString).appendingPathComponent(Phase2Files.practiceAnswer))
    }
    var readyToProcess = false
    var restartWarning: String?

    /// `appsComposing`: the apps (bundle IDs) whose fields still hold text when `composingLeft`.
    func finish(skipComposingWait: Bool = false, composingLeft: Bool = false, appsComposing: [String] = []) {
        finishOnce.run { finishNow(skipComposingWait: skipComposingWait, composingLeft: composingLeft, appsComposing: appsComposing) }
    }

    /// How long quitting waits for a word still being composed to be committed. Quitting (and with it a restart or a
    /// log out, which waits for Zyfixer) must not hang on a field left with uncommitted text; past this the switch is
    /// turned off and the Apple Zhuyin restart is left to --guard-debug-switch.
    public static let composingWaitLimit: Double = 3

    private func finishNow(skipComposingWait: Bool, composingLeft: Bool, appsComposing: [String]) {
        Reader?.stop()
        Reader = nil
        removePracticeAnswer()
        if composingLeft {
            // Restarting Apple Zhuyin now would cut what is still being composed. The switch goes off at once; the
            // restart that makes it take effect is left to --guard-debug-switch, which waits until nobody composes —
            // in these apps too, which may be in the background by then.
            AppleZhuyinDebugLog.noteAppsLeftComposing(bundleIDs: appsComposing)
            AppleZhuyinDebugLog.turnSwitchSettingOffNow()
            noteShutdownProblem("還有輸入框沒上字，除錯開關先關掉，等上字後再重開蘋果注音")
        } else if let errMsg = AppleZhuyinDebugLog.disableSwitchAndRestartZhuyin(skipComposingWait: skipComposingWait,
                                                                                composingWaitLimit: Self.composingWaitLimit) {
            writeQuietly("⚠ 關閉除錯開關失敗：\(errMsg)\n", to: STDERR_FILENO)
            noteShutdownProblem("關閉除錯開關失敗（\(errMsg)）")
        }
        if let app = AppleZhuyinDebugLog.lastRestartLeftComposing {
            noteShutdownProblem("「\(AppNames.display(app))」還沒上字，除錯開關已關，等上字後再重開蘋果注音")
        }
        for note in AppleZhuyinDebugLog.lastRestartNotes { noteShutdownProblem(note) }
        log.write("已關閉除錯紀錄", [
            "開關狀態": AppleZhuyinDebugLog.isDebugSwitchEnabled() ? "仍為開啟" : "已關閉"])
        if AppleZhuyinDebugLog.isDebugSwitchEnabled() {
            noteShutdownProblem("收尾後除錯開關仍為開啟")
        }
    }

    public func gracefulShutdown(completionBlock: @escaping () -> Void) {
        DispatchQueue.main.async { [self] in
            guard !isShuttingDown else { onShutdownComplete = completionBlock; shutdownStartedSem.signal(); return }
            isShuttingDown = true
            shutdownStartedSem.signal()
            FramingToast.hideLive()
            var notedWaiting = false
            var composingLeft = false
            var appsAtGiveUp: [String] = []
            let giveUpAt = DispatchTime.now() + Self.composingWaitLimit
            func waitForComposition() {
                let hasMore = tracker.fieldsWithAppleComposition
                if !hasMore.isEmpty {
                    let apps = hasMore.map { "「\(AppNames.display($0.0))」" }.joined(separator: "、")
                    if DispatchTime.now() >= giveUpAt {
                        composingLeft = true
                        appsAtGiveUp = hasMore.map(\.app)
                        noteShutdownProblem("\(apps) 仍有未上字的內容，不再等，先收尾")
                    } else {
                        if !notedWaiting {
                            notedWaiting = true
                            noteShutdownProblem("\(apps) 仍有未上字的內容，等待上字後再收尾")
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { waitForComposition() }
                        return
                    }
                }
                Reader?.stop()
                drainRemainingEvents()
            }
            func drainRemainingEvents() {
                stateLock.lock(); let isProcessingEvents = !eventQueue.isEmpty || drainScheduled; stateLock.unlock()
                if isProcessingEvents || tracker.finalize() { DispatchQueue.main.async { drainRemainingEvents() }; return }
                dropStagedFramedWords(why: "Zyfixer 結束時還沒上字")
                writeStatusFile()
                let appsLeft = tracker.fieldsWithAppleComposition.map(\.app)
                let leaveRestart = composingLeft || !appsLeft.isEmpty
                DispatchQueue.global().async { [self] in
                    finish(skipComposingWait: true, composingLeft: leaveRestart, appsComposing: appsLeft + appsAtGiveUp)
                    completionBlock()
                }
            }
            waitForComposition()
        }
    }
    var isShuttingDown = false
    private let finishOnce = RunOnce()
    var onShutdownComplete: (() -> Void)?
    public let shutdownStartedSem = DispatchSemaphore(value: 0)

    public func emergencyShutdownOffMain() {
        noteShutdownProblem("收尾逾時，部分未處理的紀錄已略過")
        finish()
    }

    func noteShutdownProblem(_ messageLine: String) {
        writeQuietly("⚠ \(messageLine)\n", to: STDERR_FILENO)
        noteInDetailLog("⚠ \(messageLine)")
    }

    func logStreamStopped(_ cause: String, hadStarted: Bool) {
        guard !isShuttingDown else { return }
        log.write("系統紀錄串流中斷", ["原因": cause, "串流起來過": hadStarted])
        writeQuietly("⚠ \(cause)\n", to: STDERR_FILENO)
        noteInDetailLog("⚠ \(cause)")
        if hasReceivedAnyEvent || hadStarted {
            shouldRestartAfterShutdown(detailText: "系統紀錄串流中斷，正在重新連線", waitForQueueDrain: true)
        } else {
            noteShutdownProblem("系統紀錄串流啟動即中斷（\(cause)），停止重試")
            gracefulShutdown { DispatchQueue.main.async { exit(76) } }
        }
    }

    func shouldRestartAfterShutdown(detailText: String, waitForQueueDrain: Bool) {
        isShuttingDown = true
        noteInDetailLog("⚠ \(detailText)")
        func stepItem() {
            if waitForQueueDrain {
                stateLock.lock(); let isProcessingEvents = !eventQueue.isEmpty || drainScheduled; stateLock.unlock()
                if isProcessingEvents { DispatchQueue.main.async { stepItem() }; return }
            }
            if tracker.finalize() { DispatchQueue.main.async { stepItem() }; return }
            writeStatusFile()
            if let afterFinish = onShutdownComplete {
                DispatchQueue.global().async { [self] in finish(); afterFinish() }
                return
            }
            restartSelf()
        }
        stepItem()
    }

    static func focusedAppBundleID() -> String? {
        let systemObj = AXUIElementCreateSystemWide()
        var rawValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemObj, kAXFocusedApplicationAttribute as CFString, &rawValue) == .success,
           let appEl = safeAXUIElement(rawValue) {
            var pid: pid_t = 0
            if AXUIElementGetPid(appEl, &pid) == .success,
               let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
                return bundleID
            }
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    func didReceive(_ e: AppleZhuyinDebugLog.TimedEvent) {
        ComposingSyncAnswerer.shared.appleLogged(e.isMatch)
        stateLock.lock()
        hasReceivedAnyEvent = true
        eventQueue.append(e)
        let shouldSchedule = readyToProcess && !drainScheduled
        if shouldSchedule { drainScheduled = true }
        stateLock.unlock()
        if shouldSchedule { DispatchQueue.main.async { [weak self] in self?.processNextEvent() } }
    }

    func processNextEvent() {
        stateLock.lock()
        guard let e = eventQueue.first else {
            drainScheduled = false; stateLock.unlock()
            ComposingSyncAnswerer.shared.check()
            return
        }
        stateLock.unlock()
        if !isShuttingDown, !isProcessOfOurCopy(e.processObj) {
            appleZhuyinRestartedMidSession(oldVal: processesAtCopy.sorted(), newVal: e.processObj)
            return
        }
        if tracker.receive(e) {
            stateLock.lock()
            if !eventQueue.isEmpty { eventQueue.removeFirst() }
            stateLock.unlock()
        }
        tapView.publish(fieldActive: tracker.currentFieldIsActive, composing: tracker.appleComposingInCurrentField,
                        panelOpen: tracker.candidatePanelOpenInCurrentField, fedUpTo: tracker.lastFedEventTime)
        if framingTap != nil {
            FramingToast.setNativeCursorRect(tracker.currentCursorRect)
            settleStagedFramedWords()
        }
        showWhatIsFramed()
        if tracker.statusComposition != statusComposingText || tracker.statusZhuyin != statusZhuyinText
            || tracker.framedTextNow != statusFramedText
            || tracker.candidatePanelOpenInCurrentField != statusCandidatePanelOpen {
            writeStatusFile(notify: true)
        }
        DispatchQueue.main.async { [weak self] in self?.processNextEvent() }
    }

    var framedInNote = ""
    var stagedFramedWords = StagedFramedWords()
    var phase2IsRunning: Bool {
        FileManager.default.fileExists(atPath: (runDir as NSString).appendingPathComponent(Phase2Files.running))
    }
    var restartingAfterHold = false

    func showWhatIsFramed() {
        let framed = tracker.framedTextNow
        guard framed != framedInNote else { return }
        framedInNote = framed
        if framed.isEmpty || framedInPracticeField() {
            if stagedFramedWords.isEmpty {
                FramingToast.hideLive()
            }
        } else if framed.count >= 2 {
            FramingToast.showLive("已框住「\(framed)」　連按兩下 Enter 記住")
        } else {
            FramingToast.showLive("已框住「\(framed)」　至少框兩個字")
        }
    }
    var processesAtCopy: Set<Int> = []
    func isProcessOfOurCopy(_ process: Int) -> Bool {
        if processesAtCopy.isEmpty { processesAtCopy = [process] }
        return processesAtCopy.contains(process)
    }

    static func zhuyinStartedWhileKeysWereHeld() -> Int? {
        guard let since = TrackingHandover.since?.timeIntervalSince1970 else { return nil }
        let starts = AppleZhuyinDebugLog.appleZhuyinPIDs().map { AppleZhuyinDebugLog.processStartTime($0) }
        guard !starts.isEmpty, starts.allSatisfy({ ($0 ?? 0) > since }) else { return nil }
        return Int(((starts.compactMap { $0 }.min() ?? since) - since) * 1000)
    }

    func appleZhuyinCameBack() {
        guard !isShuttingDown else { return }
        guard !processesAtCopy.isEmpty,
              let newPid = AppleZhuyinDebugLog.appleZhuyinPIDs().map({ Int($0) }).first(where: { !processesAtCopy.contains($0) })
        else {
            TrackingHandover.end()
            return
        }
        appleZhuyinRestartedMidSession(oldVal: processesAtCopy.sorted(), newVal: newPid, drainFirst: true)
    }

    func appleZhuyinRestartedMidSession(oldVal: [Int], newVal: Int, drainFirst: Bool = false) {
        log.write("蘋果注音中途重開了，整個重新啟動自己", [
            "舊的行程": oldVal, "新的行程": newVal,
            "為什麼": "它從硬碟重讀了學習資料，兩邊的學習資料不再同步；重新啟動會照開始那三步重來，兩邊重新從同一份起跑"])
        var detailText = "蘋果注音中途自己重開了，抓字程式整個重新開始，兩邊重新從同一份學習資料起跑"
        if !tracker.composingDescription.isEmpty { detailText += "；那時\(tracker.composingDescription)還沒上字，被打斷了，沒有記到（要重打）" }
        shouldRestartAfterShutdown(detailText: detailText, waitForQueueDrain: drainFirst)
    }

    func restartSelf() {
        guard !restartingAfterHold else { return }
        restartingAfterHold = true
        TrackingHandover.begin()
        dropStagedFramedWords(why: "抓字程式要重新開始")
        FramingToast.hideLive()
        Reader?.stop()
        let deadline = Date().addingTimeInterval(2.5)
        func finishRestart() {
            if KeyHold.holder() != nil, Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { finishRestart() }
                return
            }
            self.heldKeys.release(why: "抓字程式要重新開始", closing: true)
            self.heldKeys.whenDrained { [weak self] in
                self?.closeTaps()
                exit(IPCStore.collectorStartOverStatus)
            }
        }
        finishRestart()
    }

    func closeTaps() {
        ComposingSyncAnswerer.shared.stopWatchingKeysLetThrough()
        guard let tap = framingTap else { return }
        framingTap = nil
        guard let runLoop = framingRunLoop else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            return
        }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            CGEvent.tapEnable(tap: tap, enable: false)
            while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
            CFMachPortInvalidate(tap)
            done.signal()
        }
        CFRunLoopWakeUp(runLoop)
        done.wait()
    }

    func recordSegment(_ segment: LogDrivenTracker.CapturedSegment) {
        let kind = segment.kind
        let changedFlag = segment.syllableList.filter { $0.isRealSyllable && $0.wasUserPicked }
        log.write("記錄一段字", [
            "打了什麼字": segment.textVal,
            "注音": segment.zhuyinText,
            "音節": segment.syllableList.map { syllableStr -> [String: Any] in
                var d: [String: Any] = ["注音": syllableStr.zhuyinText, "字": syllableStr.textVal]
                if syllableStr.wasUserPicked { d["自動給的字"] = syllableStr.autoComposedText }
                if syllableStr.isPunctuation { d["是標點"] = true }
                if syllableStr.hasIncompleteSyllable { d["沒拼完"] = true }
                if syllableStr.withoutReading { d["沒有注音"] = true }
                return d
            },
            "我們算的字": segment.ourComputedText,
            "字跟音節對得上": segment.charsMatchSyllables,
            "這一段是哪一種": kind,
            "這一段可不可信": segment.untrustedReason.map { "不可信：\($0)" } ?? "可信",
            "在哪個輸入框": segment.field,
        ])
        var lineText = "「\(segment.textVal)」" + (segment.zhuyinText.isEmpty ? "" : "　注音 \(segment.zhuyinText)")
        if !changedFlag.isEmpty {
            lineText += "　換過字：" + changedFlag.map { "\($0.autoComposedText)→\($0.textVal)" }.joined(separator: "、")
        }
        if let cause = segment.untrustedReason { lineText += "　⚠ 可能不對：\(cause)" }
        else if kind.hasPrefix("字裡面") { lineText += "　⚠ 字裡面有注音符號，那幾個鍵沒被轉成中文字" }
        let textWithoutReading = segment.syllableList.filter(\.withoutReading).map(\.textVal)
        if !textWithoutReading.isEmpty {
            lineText += "　⚠ 「\(textWithoutReading.joined())」沒有對應的注音（蘋果自己的切法裡沒有音對著它）"
        }
        noteInDetailLog(lineText)
        writeStatusFile(notify: true)
    }

    var framingTap: CFMachPort?
    var framingRunLoop: CFRunLoop?
    let tapView = TapView()
    var wordsTaken = 0
    var wordsRefused = 0
    var unsavedFramedRecords: [[String: Any]] = []
    var lastWord: String?
    var tapKeys = 0
    var tapEvents = 0
    var tapEventsSinceEnter = 0
    /// Goes up at every reset of the tap's framing counts (tap thread only); an Enter carries it (FramingEnter.session).
    var tapSession = 0
    var lastFramedRecordKey: String?
    lazy var heldKeys: HeldKeys = {
        let held = HeldKeys()
        held.log = { [weak self] event, fields in DispatchQueue.main.async { self?.log.write(event, fields) } }
        held.onHoldEnded = { [weak self] in DispatchQueue.main.async { self?.appleZhuyinCameBack() } }
        return held
    }()
    var statusComposingText = ""
    var statusFramedText = ""
    var statusZhuyinText = ""
    var statusCandidatePanelOpen = false
    /// The bytes status.json last got, so a write that would change nothing is skipped (writeStatusFile).
    var statusFileWritten: Data?
}

public enum DebugSwitchHolder {
    public static let path = (ZhuyinEngineBridge.realHomeDirectory() as NSString)
        .appendingPathComponent("Library/Application Support/Zyfixer/debug-switch.lock")

    private static var fd: Int32 = -1
    private static var held = false
    private static var heldByParent = false

    public static var heldForThisCollector: Bool { held || heldByParent }

    @discardableResult
    public static func adoptParentHold() -> Bool {
        heldByParent = holder() == getppid()
        return heldByParent
    }

    public enum Outcome {
        case taken
        case heldBy(pid_t)
        case failed(String)
    }

    private static func openOnce() -> String? {
        if fd >= 0 { return nil }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let opened = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return "開不了 \(path)（錯誤碼 \(errno)）" }
        fd = opened
        return nil
    }

    private static func lockRequest(_ type: Int32) -> flock {
        var request = flock()
        request.l_type = Int16(type)
        request.l_whence = Int16(SEEK_SET)
        request.l_start = 0
        request.l_len = 0
        return request
    }

    public static func take() -> Outcome {
        if held { return .taken }
        if let problem = openOnce() { return .failed(problem) }
        var request = lockRequest(F_WRLCK)
        while true {
            if fcntl(fd, F_SETLK, &request) == 0 { held = true; return .taken }
            let code = errno
            if code == EINTR { continue }
            if code == EAGAIN || code == EACCES { return .heldBy(holder() ?? 0) }
            return .failed("鎖不住 \(path)（錯誤碼 \(code)）")
        }
    }

    /// --guard-debug-switch, which holds the lock only while it restarts Apple Zhuyin.
    public static let guardFlag = "--guard-debug-switch"

    /// The holder, once a guard holding the lock has finished: a collector starting while the guard restarts Apple
    /// Zhuyin (under a second; measured 12/07 right as an update opened the new version) waits for it instead of
    /// taking it for another Zyfixer. A guard still there after `limit` seconds is returned like any other holder.
    public static func holderAfterGuard(limit: TimeInterval = 15) -> pid_t? {
        let deadline = Date().addingTimeInterval(limit)
        while let pid = holder() {
            guard isGuard(pid), Date() < deadline else { return pid }
            waitUntilEnded(pid, upTo: deadline.timeIntervalSinceNow)
        }
        return nil
    }

    /// take(), after waiting for a guard holding the lock to finish (see holderAfterGuard).
    public static func takeAfterGuard() -> Outcome {
        switch take() {
        case .heldBy(let pid) where isGuard(pid):
            if let other = holderAfterGuard(), other != getpid() { return .heldBy(other) }
            return take()
        case let outcome:
            return outcome
        }
    }

    private static func isGuard(_ pid: pid_t) -> Bool {
        arguments(of: pid)?.contains(guardFlag) ?? false
    }

    private static func waitUntilEnded(_ pid: pid_t, upTo seconds: TimeInterval) {
        guard seconds > 0 else { return }
        let kq = kqueue()
        guard kq >= 0 else { usleep(100_000); return }
        defer { close(kq) }
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        var got = kevent()
        var wait = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - Double(Int(seconds))) * 1e9))
        // Returns on the exit, at once if the process is already gone (an error), or when the time is up.
        while kevent(kq, &change, 1, &got, 1, &wait) < 0 && errno == EINTR {}
    }

    /// A process's arguments from the kernel (KERN_PROCARGS2: argc, the executable path, then argv).
    private static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argMax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &argMax, &size, nil, 0) == 0, argMax > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(argMax))
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size && buffer[i] != 0 { i += 1 }
        while i < size && buffer[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc && i < size {
            let start = i
            while i < size && buffer[i] != 0 { i += 1 }
            args.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    public static func holder() -> pid_t? {
        if held { return getpid() }
        if openOnce() != nil { return nil }
        var request = lockRequest(F_WRLCK)
        guard fcntl(fd, F_GETLK, &request) == 0 else { return nil }
        return request.l_type == Int16(F_UNLCK) ? nil : request.l_pid
    }
}
