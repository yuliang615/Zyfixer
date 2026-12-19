import Cocoa
import Carbon
import notify
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI

extension LogCollector {

    final class TapView {
        private let lock = NSLock()
        private var fieldActive = false
        private var composing = false
        private var panelOpen = false
        private var zhuyinActive = true
        private var keys = 0
        private var expectedComposing: Bool?
        private var expectedPanelOpen: Bool?
        private var expectedSince: Double = 0
        func publish(fieldActive: Bool, composing: Bool, panelOpen: Bool, fedUpTo: Double) {
            lock.lock()
            self.fieldActive = fieldActive; self.composing = composing; self.panelOpen = panelOpen
            if fedUpTo >= expectedSince { expectedComposing = nil; expectedPanelOpen = nil }
            lock.unlock()
        }
        func setZhuyinActive(_ active: Bool) {
            lock.lock()
            zhuyinActive = active
            lock.unlock()
        }
        var core: (fieldActive: Bool, composing: Bool, panelOpen: Bool, zhuyinActive: Bool) {
            lock.lock(); defer { lock.unlock() }
            return (fieldActive, expectedComposing ?? composing, expectedPanelOpen ?? panelOpen, zhuyinActive)
        }
        func expect(composing: Bool? = nil, panelOpen: Bool? = nil, at time: Double) {
            lock.lock()
            if let composing { expectedComposing = composing }
            if let panelOpen { expectedPanelOpen = panelOpen }
            expectedSince = time
            lock.unlock()
        }
        var framedKeys: Int {
            get { lock.lock(); defer { lock.unlock() }; return keys }
            set { lock.lock(); keys = newValue; lock.unlock() }
        }
        private var takeBack: (session: Int, keys: Int, events: Int)?
        /// The tracker gave up on the framing an Enter closed (its counts and the tap's cannot match any more): the tap
        /// takes that Enter's counts back at its next key, so both count again from there.
        func takeBack(_ enter: LogDrivenTracker.FramingEnter) {
            lock.lock(); takeBack = (enter.session, enter.keys, enter.events); lock.unlock()
        }
        func takeBackDue() -> (session: Int, keys: Int, events: Int)? {
            lock.lock(); defer { takeBack = nil; lock.unlock() }
            return takeBack
        }
    }

    func resetTapFraming() {
        tapKeys = 0; tapEvents = 0; tapEventsSinceEnter = 0
        tapSession &+= 1
        tapView.framedKeys = 0
    }

    /// Tap thread, before a key is counted.
    private func applyFramingTakeBack() {
        guard let back = tapView.takeBackDue(), back.session == tapSession else { return }
        tapKeys -= back.keys
        tapEvents -= back.events
        if tapKeys == 0 || tapEvents <= 0 { resetTapFraming() } else { tapView.framedKeys = tapKeys }
    }

    public func enableFramingGesture() -> String? {
        guard installFramingTap() else {
            return "建立不了框選用的鍵盤監聽，請到「系統設定 → 隱私權與安全性 → 輔助使用」把「Zyfixer」打開"
        }
        _ = heldKeys
        tapView.setZhuyinActive(Self.currentInputSourceIsZhuyin())
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.tapView.setZhuyinActive(Self.currentInputSourceIsZhuyin())
        }
        FramingToast.configure(runDir: runDir)
        tracker.framedWordTaken = { [weak self] word in self?.recordFramedWord(word) }
        tracker.appleCommitted = { [weak self] field, text, byEnter in self?.appleCommitted(text, in: field, byEnter: byEnter) }
        tracker.escapePressed = { [weak self] field in self?.letGoFramedWords(in: field, why: "按了 Esc") }
        tracker.compositionEnded = { [weak self] field in self?.letGoFramedWords(in: field, why: "沒有按 Enter 送出") }
        tracker.framedWordRefused = { [weak self] reason, keys, kind in self?.recordRefusedFraming(reason, keys: keys, kind: kind) }
        tracker.framingAbandoned = { [weak self] enter in self?.tapView.takeBack(enter) }
        tracker.isSecureInputOn = { IsSecureEventInputEnabled() }
        log.write("框選造詞已啟用", [:])
        return nil
    }

    public func suspendTaps() {
        guard framingTap != nil else { return }
        closeTaps()
        heldKeys.dropAll(why: "輔助使用權限沒了")
        log.write("輔助使用權限沒了，先拆掉鍵盤監聽", [:])
    }

    public func resumeTaps() {
        guard framingTap == nil else { return }
        guard installFramingTap() else {
            log.write("輔助使用權限回來了，但鍵盤監聽還建不起來", [:])
            return
        }
        _ = ComposingSyncAnswerer.shared.restartWatchingKeysLetThrough()
        log.write("輔助使用權限回來了，鍵盤監聽重新裝好", [:])
    }

    private func installFramingTap() -> Bool {
        let mask = [
            CGEventType.keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        ].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                return autoreleasepool {
                    Unmanaged<LogCollector>.fromOpaque(info).takeUnretainedValue().framingTapReceived(type, event)
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            return false
        }
        framingTap = tap
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            self?.framingRunLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "framing tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return true
    }

    func framingTapReceived(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let framingTap { CGEvent.tapEnable(tap: framingTap, enable: true) }
            heldKeys.forgetSentinel()
            let duringFraming = tapEvents > 0
            DispatchQueue.main.async { [weak self] in
                self?.log.write("鍵盤監聽曾被系統暫停，已重新啟用", [
                    "原因": type == .tapDisabledByTimeout ? "逾時" : "使用者輸入",
                    "正在框選": duringFraming])
            }
            return pass
        default:
            break
        }
        if WakeKey.isWake(event) { return pass }
        if heldKeys.keep(type: type, event: event) {
            return nil
        }
        if ReleaseSentinel.isSentinel(event) { return pass }
        switch type {
        case .keyUp, .flagsChanged, .leftMouseUp, .rightMouseUp, .otherMouseUp,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return pass
        case .keyDown:
            applyFramingTakeBack()
        default:
            resetTapFraming()
            return pass
        }
        let flags = event.flags
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let otherModifiers = flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate)
        let core = tapView.core
        guard core.fieldActive, !otherModifiers, core.composing else { resetTapFraming(); return pass }
        guard core.zhuyinActive else { resetTapFraming(); return pass }
        if flags.contains(.maskShift), keyCode == 123 || keyCode == 124 {
            if core.panelOpen { resetTapFraming(); return pass }
            tapKeys += keyCode == 123 ? 1 : -1
            tapEvents += 1; tapEventsSinceEnter += 1
            if tapKeys == 0 { resetTapFraming() } else { tapView.framedKeys = tapKeys }
            return pass
        }
        if keyCode == 36 || keyCode == 76, tapKeys != 0, tapEventsSinceEnter > 0 {
            let flagsVisibleToApple = flags.contains(.maskShift) || flags.contains(.maskAlphaShift)
                || flags.contains(.maskNumericPad) || flags.contains(.maskHelp) || flags.contains(.maskSecondaryFn)
            let passEventThrough = core.panelOpen && !flagsVisibleToApple
            let enter = LogDrivenTracker.FramingEnter(keys: tapKeys, events: tapEvents, time: Date().timeIntervalSince1970,
                                           swallowed: !passEventThrough, session: tapSession)
            if passEventThrough {
                resetTapFraming()
                tapView.expect(panelOpen: false, at: enter.time)
            } else {
                tapEventsSinceEnter = 0
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.log.write(passEventThrough ? "放行框選後的 Enter（選字視窗開著）" : "攔截框選後的第一下 Enter", [
                    "格數": enter.keys, "按鍵次數": enter.events, "時刻": enter.time,
                    "帶修飾鍵": flagsVisibleToApple])
                self.tracker.framingEnter(enter)
                self.writeStatusFile(notify: true)
            }
            return passEventThrough ? pass : nil
        }
        expectAfterPassing(keyCode: keyCode, flags: flags, panelOpen: core.panelOpen)
        resetTapFraming()
        return pass
    }

    func expectAfterPassing(keyCode: Int64, flags: CGEventFlags, panelOpen: Bool) {
        let next = CandidatePanelExpectation.after(keyCode: keyCode, flags: flags, panelOpen: panelOpen)
        guard next.composing != nil || next.panelOpen != nil else { return }
        tapView.expect(composing: next.composing, panelOpen: next.panelOpen, at: Date().timeIntervalSince1970)
    }

    static let zhuyinSourceID = "com.apple.inputmethod.TCIM.Zhuyin"

    static func currentInputSourceIsZhuyin() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let id = safeCFString(fromOpaque: TISGetInputSourceProperty(source, kTISPropertyInputSourceID)) else { return false }
        return id == zhuyinSourceID
    }

    func recordFramedWord(_ word: LogDrivenTracker.FramedWord) {
        if framedInPracticeField() {
            let practice: [String: Any] = ["詞": word.text, "注音": word.zhuyin, "時間": Date().timeIntervalSince1970,
                                           "組字": tracker.currentComposition]
            if let data = try? JSONSerialization.data(withJSONObject: practice) {
                try? data.write(to: URL(fileURLWithPath: (runDir as NSString).appendingPathComponent(Phase2Files.practiceWord)),
                                options: .atomic)
            }
            log.write("在 Zyfixer 視窗的練習框裡框了一個詞（不寫進框選的詞）", ["詞": word.text, "注音": word.zhuyin])
            FramingToast.show(FramingToast.kept(word.text, reading: word.zhuyin), seconds: FramingToast.keptSeconds)
            writeStatusFile(notify: true)
            return
        }
        let time = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        var record: [String: Any] = [
            "時間": time, "詞": word.text, "注音": word.zhuyin,
            "每個音": word.cells.map { cell -> [String: Any] in
                ["注音": cell.syllables.joined(separator: " "), "輸入法原本給的字": cell.original,
                 "最後的字": cell.final, "換過": cell.changed]
            },
            "輸入法原本給的": word.cells.map(\.original).joined(),
            "在哪個程式": word.app.isEmpty ? "不知道" : word.app,
            "框選時游標左邊": word.leftContext,
            "那一段前文可不可信": word.leftContextTrusted,
        ]
        if let readings = word.leftReadings, readings.count == word.leftContext.count { record["左邊讀音"] = readings }
        if !word.compositionLeft.isEmpty {
            record[framedRecordDocumentLeftKey] = word.documentLeft
            record[framedRecordCompositionLeftKey] = word.compositionLeft.map { ["字": $0.text, "注音": $0.syllables] }
        }
        var line = "★ 記了詞「\(word.text)」　注音 \(word.zhuyin)"
        let changed = word.cells.filter(\.changed)
        if !changed.isEmpty {
            line += "　輸入法原本給的是「\(word.cells.map(\.original).joined())」，換過："
                + changed.map { "\($0.original)→\($0.final)" }.joined(separator: "、")
        }
        framedInNote = word.text
        // The first Enter only frames: the word becomes a record when Enter makes Apple commit text holding it in the same
        // field. Esc, deleting the composition, or any commit not made by Enter lets it go (StagedFramedWords).
        guard tracker.appleComposingInCurrentField, let field = tracker.currentItem else {
            // Apple already took the composition before this framing was settled: whatever ended it was not seen as
            // the second Enter, so the word is not written behind the user's back.
            log.write("框住的詞結算時已經沒有在組字，不記", ["詞": word.text, "注音": word.zhuyin])
            recordRefusedFraming("結算框選時組字已經送出", keys: word.text.count, kind: .lostTrack)
            return
        }
        var staged = StagedFramedWords.Word(field: field, record: record, text: word.text, reading: word.zhuyin, line: line)
        if word.extendsPrevious, !stagedFramedWords.hasWord(in: field), let previous = lastFramedRecordKey {
            // Widening a word already written (none waiting here): the new record replaces that one.
            staged.record[framedRecordReplacesKey] = previous
        }
        stagedFramedWords.stage(staged, extendsPrevious: word.extendsPrevious)
        log.write("框住了一個詞，等按 Enter 上字才記", ["詞": word.text, "注音": word.zhuyin])
        if phase2IsRunning {
            FramingToast.showLive("已框住「\(word.text)」　再按一下 Enter 加入")
        } else {
            FramingToast.showLive("已記住「\(word.text)」　再按一下 Enter 送出")
        }
        writeStatusFile(notify: true)
    }

    private func saveFramedRecord(_ record: [String: Any], text: String, line: String) {
        if !unsavedFramedRecords.isEmpty || !appendFramedRecord(record, runDir: runDir) {
            let why = String(cString: strerror(errno))
            unsavedFramedRecords.append(record)
            let message = "無法寫入框選紀錄「\(text)」（\(why)），暫存於記憶體並稍後重試"
            writeQuietly("⚠ \(message)\n", to: STDERR_FILENO)
            log.write("框選紀錄暫存於記憶體", ["詞": text, "原因": why])
        }
        lastFramedRecordKey = (record["時間"] as? String ?? "") + "\u{1}" + text
        wordsTaken += 1
        lastWord = text
        log.write("記了一個詞", record)
        noteInDetailLog(line)
    }

    /// Apple committed `text` into `field`; with Enter, every word framed there whose characters are now in the document
    /// is kept.
    func appleCommitted(_ text: String, in field: LogDrivenTracker.FieldState, byEnter: Bool) {
        guard !stagedFramedWords.isEmpty else { return }
        let kept = stagedFramedWords.committed(text, in: field, byEnter: byEnter)
        for staged in kept { saveFramedRecord(staged.record, text: staged.text, line: staged.line) }
        guard let last = kept.last else { return }
        if phase2IsRunning {
            let words = kept.map { "「\($0.text)」" }.joined()
            FramingToast.show(kept.count == 1 ? "正在加入\(words) \(last.reading)⋯" : "正在加入\(words)⋯", seconds: 6.0)
        } else {
            FramingToast.hideLive()
        }
        writeStatusFile(notify: true)
    }

    func letGoFramedWords(in field: LogDrivenTracker.FieldState, why: String) {
        guard !stagedFramedWords.isEmpty else { return }
        letGo(stagedFramedWords.release(in: field), why: why)
    }

    /// Framed words whose field no longer composes (or is gone) without Enter having committed them are let go.
    func settleStagedFramedWords() {
        guard !stagedFramedWords.isEmpty else { return }
        letGo(stagedFramedWords.settle(), why: "沒有按 Enter 送出")
    }

    func dropStagedFramedWords(why: String) {
        guard !stagedFramedWords.isEmpty else { return }
        let gone = stagedFramedWords.dropAll()
        log.write("框住但還沒上字的詞不記了", ["詞": gone.map(\.text), "原因": why])
    }

    private func letGo(_ gone: [StagedFramedWords.Word], why: String) {
        guard !gone.isEmpty else { return }
        let words = gone.map(\.text)
        log.write("框住的詞\(why)，不記", ["詞": words])
        noteInDetailLog("框住的「\(words.joined(separator: "」「"))」\(why)，不加入")
        if stagedFramedWords.isEmpty { FramingToast.hideLive() }
        writeStatusFile(notify: true)
    }

    func recordRefusedFraming(_ reason: String, keys: Int, kind: LogDrivenTracker.FramingRefusalKind) {
        framedInNote = ""
        if framedInPracticeField() {
            let practice: [String: Any] = ["拒絕": true, "原因": kind.note, "時間": Date().timeIntervalSince1970]
            if let data = try? JSONSerialization.data(withJSONObject: practice) {
                try? data.write(to: URL(fileURLWithPath: (runDir as NSString).appendingPathComponent(Phase2Files.practiceWord)),
                                options: .atomic)
            }
        }
        FramingToast.show(kind.note)
        wordsRefused += 1
        noteInDetailLog("\(keys >= 0 ? "往左" : "往右")框了 \(abs(keys)) 下，但沒有記：\(reason)")
        writeStatusFile(notify: true)
    }

    func framedInPracticeField() -> Bool {
        let file = (runDir as NSString).appendingPathComponent(Phase2Files.practiceFocus)
        guard let text = try? String(contentsOfFile: file, encoding: .utf8),
              let pid = Int32(text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""),
              pid > 0, kill(pid, 0) == 0 else { return false }
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let appEl = safeAXUIElement(value) else { return false }
        var focused: pid_t = 0
        guard AXUIElementGetPid(appEl, &focused) == .success else { return false }
        return focused == pid
    }

    func noteInDetailLog(_ lineText: String) {
        guard log.isEnabled else { return }
        log.write("畫面訊息", ["訊息": lineText])
    }

    func saveUnsavedFramedRecords() {
        while let first = unsavedFramedRecords.first {
            guard appendFramedRecord(first, runDir: runDir) else { return }
            unsavedFramedRecords.removeFirst()
            log.write("已補寫暫存的框選詞", ["詞": first["詞"] ?? ""])
        }
    }

    func writeStatusFile(notify: Bool = false) {
        saveUnsavedFramedRecords()
        var content: [String: Any] = [
            "是注音": tracker.currentFieldUsesZhuyin,
            "有作用中的輸入框": tracker.currentFieldIsActive,
            "組字中": tracker.statusComposition,
            "框住的字": tracker.framedTextNow,
            "選字視窗開著": tracker.candidatePanelOpenInCurrentField,
            "紀錄讀到的時刻": tracker.lastFedEventTime,
            "注音": tracker.statusZhuyin,
            "記了幾個詞": wordsTaken,
            "框了但沒有記幾次": wordsRefused,
            "最後記的詞": lastWord ?? "還沒有",
            "這個輸入框": tracker.currentFieldApp.isEmpty && !tracker.currentFieldAppHasNoIdentifier
                ? "還沒看到你打字" : "在「\(AppNames.display(tracker.currentFieldApp))」裡",
            "重開蘋果注音後的提醒": restartWarning ?? "沒有",
            "紀錄檔": log.path,
        ]
        if ComposingSyncAnswerer.shared.started { content[ComposingSync.statusField] = true }
        if PendingRowAnswer.started { content[PendingRowSync.statusField] = true }
        if let rect = tracker.currentCursorRect {
            content["游標方框"] = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        }
        if let diagnostics = tracker.diagnostics {
            for (k, v) in diagnostics.statusFields(droppedTimestamps: Reader?.droppedUnparseableTimestamps ?? 0) {
                content[k] = v
            }
        }
        statusComposingText = tracker.statusComposition
        statusFramedText = tracker.framedTextNow
        statusZhuyinText = tracker.statusZhuyin
        statusCandidatePanelOpen = tracker.candidatePanelOpenInCurrentField
        let filePathStr = (runDir as NSString).appendingPathComponent("status.json")
        // The 1-second timer mostly finds nothing changed: rewriting the same bytes would still rename a new file into
        // run/ and wake everything watching that folder (Phase2Loop, the main window), so equal bytes are not written.
        if let d = try? JSONSerialization.data(withJSONObject: content, options: [.withoutEscapingSlashes, .sortedKeys]),
           d != statusFileWritten {
            if (try? d.write(to: URL(fileURLWithPath: filePathStr), options: .atomic)) != nil { statusFileWritten = d }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePathStr)
            if notify {
                DistributedNotificationCenter.default().postNotificationName(
                    IPCStore.statusChangedNotification, object: runDir, userInfo: nil, deliverImmediately: true
                )
            }
        }
    }
}

enum HeldEventDecision: Equatable {
    case hold(isMouse: Bool)
    case pass
}

struct KeyHoldEventFilter {
    private(set) var mode: CapsLockSwitchMode = .romanSwitch
    private(set) var heldMouseButtons: Set<Int> = []

    mutating func reset(mode: CapsLockSwitchMode = .romanSwitch) {
        self.mode = mode
        heldMouseButtons.removeAll()
    }

    mutating func decide(type: CGEventType, buttonNumber: Int = 0, userData: Int64 = 0, keyCode: Int64 = 0,
                         flags: CGEventFlags = []) -> HeldEventDecision {
        if userData == KeyHold.passMark { return .pass }
        if ShortcutKeys.goAtOnce(type, keyCode: keyCode, flags: flags) { return .pass }
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            return .hold(isMouse: false)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard mode.shouldHoldMouseClicksDuringRestart else { return .pass }
            heldMouseButtons.insert(Self.buttonKey(type: type, buttonNumber: buttonNumber))
            return .hold(isMouse: true)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard mode.shouldHoldMouseClicksDuringRestart else { return .pass }
            let key = Self.buttonKey(type: type, buttonNumber: buttonNumber)
            return heldMouseButtons.contains(key) ? .hold(isMouse: true) : .pass
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard mode.shouldHoldMouseClicksDuringRestart else { return .pass }
            let key = Self.buttonKey(type: type, buttonNumber: buttonNumber)
            guard heldMouseButtons.remove(key) != nil else { return .pass }
            return .hold(isMouse: true)
        default:
            return .pass
        }
    }

    static func buttonKey(type: CGEventType, buttonNumber: Int) -> Int {
        switch type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp: return 0
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp: return 1
        default: return buttonNumber
        }
    }
}

final class HeldKeys {
    private let lock = NSLock()
    private var events: [(event: CGEvent, isMouse: Bool)] = []
    private var letGo: [(type: UInt32, key: Int64, time: CGEventTimestamp)] = []
    private var awaitingSentinel: CGEventTimestamp?
    private var drainedWaiter: (() -> Void)?
    private var since: Date?
    private var activeHoldPID: pid_t?
    private var latestMode: CapsLockSwitchMode
    private var filter = KeyHoldEventFilter()
    private var closed = false
    private var watchdog: DispatchSourceTimer?
    private var notifyToken: Int32 = 0
    private let queue = DispatchQueue(label: "app.zyfixer.keyhold")
    private var checkNotifyToken: Int32 = 0
    private var sawRestartHold = false
    private static func holdOwner() -> pid_t? { KeyHold.holder() ?? KeyCheckHold.holder() }
    private let modeProvider: () -> CapsLockSwitchMode
    var log: ((String, [String: Any]) -> Void)?
    var onHoldEnded: (() -> Void)?

    /// Whether the current input source is Apple Zhuyin. Read and updated on the main thread only (TIS is not safe
    /// elsewhere); starts true so nothing changes until the first reading.
    private var zhuyinActive = true
    private var inputSourceObserver: NSObjectProtocol?

    private static func zhuyinIsCurrent() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
        return (Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String) == "com.apple.inputmethod.TCIM.Zhuyin"
    }

    /// Keys only need holding while they would go to Zhuyin. In another input source (ABC after Caps Lock, say)
    /// they never reach Zhuyin, and macOS does not relaunch Zhuyin until it is selected again, so holding them would
    /// freeze typing until the person switches back.
    func inputSourceChanged(zhuyin: Bool) {
        lock.lock()
        zhuyinActive = zhuyin
        let holding = since != nil
        lock.unlock()
        if !zhuyin, holding { queue.async { [weak self] in self?.release(why: "已切換離注音輸入法") } }
    }

    private func watchInputSource() {
        let read: () -> Void = { [weak self] in self?.inputSourceChanged(zhuyin: Self.zhuyinIsCurrent()) }
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { _ in read() }
        if Thread.isMainThread { read() } else { DispatchQueue.main.async(execute: read) }
    }

    init(modeProvider: @escaping () -> CapsLockSwitchMode = { CapsLockModeDetector.current() }, watchInputSource watch: Bool = true) {
        self.modeProvider = modeProvider
        self.latestMode = modeProvider()
        defer { if watch { watchInputSource() } }
        let changed: (Int32) -> Void = { [weak self] _ in
            guard let self else { return }
            if let pid = Self.holdOwner() {
                if KeyHold.holder() != nil { self.sawRestartHold = true }
                let refreshed = self.modeProvider()
                self.lock.lock()
                self.latestMode = refreshed
                if self.since == nil {
                    self.activeHoldPID = pid
                    self.filter.reset(mode: refreshed)
                }
                self.lock.unlock()
                return
            }
            self.release(why: self.holdEndedWhy())
            self.onHoldEnded?()
        }
        notify_register_dispatch(KeyHold.name, &notifyToken, queue, changed)
        notify_register_dispatch(KeyCheckHold.name, &checkNotifyToken, queue, changed)
    }

    func keep(type: CGEventType, event: CGEvent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let isOwn: ((type: UInt32, key: Int64, time: CGEventTimestamp)) -> Bool = {
            $0.type == type.rawValue && $0.key == key && $0.time == event.timestamp
        }
        if ReleaseSentinel.isSentinel(event) {
            guard let awaited = awaitingSentinel, event.timestamp == awaited else { return false }
            awaitingSentinel = nil
            if let waiter = drainedWaiter {
                drainedWaiter = nil
                DispatchQueue.main.async(execute: waiter)
            } else if !events.isEmpty, !closed {
                queue.async { [weak self] in self?.releaseQueuedBehindLastRelease() }
            }
            return true
        }
        guard !closed else { return false }
        if let i = letGo.firstIndex(where: isOwn) {
            letGo.remove(at: i)
            return false
        }
        if since == nil, awaitingSentinel == nil, !zhuyinActive { return false }
        let currentHolder = Self.holdOwner()
        guard since != nil || currentHolder != nil || awaitingSentinel != nil else {
            if activeHoldPID != nil {
                activeHoldPID = nil
                filter.reset()
            }
            return false
        }
        if since == nil, let pid = currentHolder, activeHoldPID != pid {
            activeHoldPID = pid
            filter.reset(mode: latestMode)
        }
        let buttonNumber = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        let userData = event.getIntegerValueField(.eventSourceUserData)
        guard case .hold(let isMouse) = filter.decide(type: type, buttonNumber: buttonNumber, userData: userData,
                                                      keyCode: key, flags: event.flags) else {
            return false
        }
        guard let copy = event.copy() else { return false }
        events.append((copy, isMouse))
        if since == nil {
            since = Date()
            startWatchdog()
        }
        return true
    }

    private func holdEndedWhy() -> String {
        defer { sawRestartHold = false }
        return sawRestartHold ? "注音已重新連線" : "未重開注音"
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let began = self.since; self.lock.unlock()
            guard let began else { return }
            if let pid = Self.holdOwner() {
                if kill(pid, 0) != 0 {
                    if KeyHold.holder() == pid { KeyHold.clearStale() }
                    if KeyCheckHold.holder() == pid { KeyCheckHold.clearStale() }
                    self.release(why: "重開蘋果注音的那支程式不在了")
                } else if Date().timeIntervalSince(began) > 3 {
                    KeyHold.clearStale()
                    KeyCheckHold.clearStale()
                    self.release(why: "等了三秒沒有等到重新連上")
                }
            } else {
                self.release(why: self.holdEndedWhy())
            }
        }
        watchdog = timer
        timer.resume()
    }

    private let releasing = NSLock()

    private func releaseQueuedBehindLastRelease() {
        guard Self.holdOwner() == nil else { return }
        release(why: "接在前一批放出的鍵後面")
    }

    func forgetSentinel() {
        lock.lock()
        awaitingSentinel = nil
        let waiting = !events.isEmpty && !closed
        let waiter = drainedWaiter
        drainedWaiter = nil
        lock.unlock()
        if let waiter { DispatchQueue.main.async(execute: waiter) }
        if waiting { queue.async { [weak self] in self?.releaseQueuedBehindLastRelease() } }
    }

    private func sentinelOverdue(_ time: CGEventTimestamp) {
        lock.lock()
        let stillWaiting = awaitingSentinel == time
            && ReleaseSentinel.overdue(posted: time, now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        lock.unlock()
        guard stillWaiting else { return }
        log?("放行後的記號鍵沒有回來，直接放行接下來的鍵", ["等了幾毫秒": Int(ReleaseSentinel.waitLimit * 1000)])
        lock.lock()
        awaitingSentinel = nil
        let waiting = !events.isEmpty && !closed
        let waiter = drainedWaiter
        drainedWaiter = nil
        lock.unlock()
        if let waiter { DispatchQueue.main.async(execute: waiter) }
        if waiting, Self.holdOwner() == nil { release(why: "放行後的記號鍵沒有回來", sentinel: false) }
    }

    func dropAll(why: String) {
        lock.lock()
        let count = events.count
        events.removeAll()
        since = nil
        awaitingSentinel = nil
        activeHoldPID = nil
        filter.reset()
        watchdog?.cancel()
        watchdog = nil
        let waiter = drainedWaiter
        drainedWaiter = nil
        lock.unlock()
        if let waiter { DispatchQueue.main.async(execute: waiter) }
        log?("丟掉暫扣的按鍵", ["幾個事件": count, "為什麼": why])
    }

    func whenDrained(_ done: @escaping () -> Void) {
        lock.lock()
        if awaitingSentinel == nil { lock.unlock(); DispatchQueue.main.async(execute: done); return }
        drainedWaiter = done
        lock.unlock()
    }

    func release(why: String, closing: Bool = false, sentinel postSentinel: Bool = true) {
        releasing.lock(); defer { releasing.unlock() }
        lock.lock()
        guard let began = since else {
            activeHoldPID = nil
            filter.reset()
            if closing { closed = true }
            lock.unlock()
            return
        }
        if awaitingSentinel != nil && !closing {
            lock.unlock()
            return
        }
        let sessionMode = filter.mode
        var count = 0
        var mouseCount = 0
        while !events.isEmpty {
            let entry = events.removeFirst()
            letGo.append((entry.event.type.rawValue, entry.event.getIntegerValueField(.keyboardEventKeycode), entry.event.timestamp))
            if letGo.count > 512 { letGo.removeFirst(letGo.count - 512) }
            lock.unlock()
            entry.event.post(tap: .cgSessionEventTap)
            count += 1
            if entry.isMouse { mouseCount += 1 }
            lock.lock()
        }
        if postSentinel, let sentinel = ReleaseSentinel.make() {
            awaitingSentinel = sentinel.time
            lock.unlock()
            sentinel.event.post(tap: .cgSessionEventTap)
            queue.asyncAfter(deadline: .now() + ReleaseSentinel.waitLimit) { [weak self] in self?.sentinelOverdue(sentinel.time) }
            lock.lock()
        }
        since = nil
        activeHoldPID = nil
        filter.reset()
        if closing { closed = true }
        watchdog?.cancel()
        watchdog = nil
        lock.unlock()
        var fields: [String: Any] = [
            "幾個事件": count,
            "扣了幾毫秒": Int(Date().timeIntervalSince(began) * 1000),
            "為什麼放": why,
            "Caps Lock 模式": sessionMode.displayName,
        ]
        if mouseCount > 0 { fields["含滑鼠事件"] = mouseCount }
        log?(mouseCount > 0 ? "已放行暫扣的按鍵與滑鼠" : "已放行暫扣的按鍵", fields)
        writeQuietly("\(clockStamp())　寫詞扣鍵放行：\(count) 個事件、扣了 \(Int(Date().timeIntervalSince(began) * 1000)) 毫秒（\(why)）。\n",
                     to: STDERR_FILENO)
    }
}
