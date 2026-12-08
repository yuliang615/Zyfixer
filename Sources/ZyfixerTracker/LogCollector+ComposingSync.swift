import Cocoa
import notify
import ZyfixerApple
import ZyfixerCore

final class ComposingSyncAnswerer {
    static let shared = ComposingSyncAnswerer()

    private let lock = NSLock()
    private var keys = KeysOnTheirWay()
    private var pending: (token: UInt64, asked: Date)?
    private var requestToken: Int32 = 0
    private var replyToken: Int32 = 0
    private(set) var started = false
    private var replyName = ""

    var nothingQueued: () -> Bool = { true }
    var writeStatus: () -> Void = {}
    var log: (String, [String: Any]) -> Void = { _, _ in }

    func noteKeyLetThrough(keyCode: UInt16) {
        lock.lock(); keys.letThrough(keyCode: keyCode); lock.unlock()
    }

    private var letThroughTap: CFMachPort?
    private var isZhuyinField: () -> Bool = { false }

    func startWatchingKeysLetThrough(isZhuyinField: @escaping () -> Bool) -> Bool {
        guard letThroughTap == nil else { return true }
        self.isZhuyinField = isZhuyinField
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
            callback: { _, type, event, _ in
                ComposingSyncAnswerer.shared.letThroughTapSaw(type, event)
                return Unmanaged.passUnretained(event)
            }, userInfo: nil) else { return false }
        letThroughTap = tap
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "keys let through"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    func restartWatchingKeysLetThrough() -> Bool {
        startWatchingKeysLetThrough(isZhuyinField: isZhuyinField)
    }

    func stopWatchingKeysLetThrough() {
        guard let tap = letThroughTap else { return }
        letThroughTap = nil
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
    }

    private func letThroughTapSaw(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let letThroughTap { CGEvent.tapEnable(tap: letThroughTap, enable: true) }
        case .keyDown:
            guard !event.flags.contains(.maskCommand), !WakeKey.isWake(event), isZhuyinField() else { return }
            noteKeyLetThrough(keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)))
        default:
            break
        }
    }

    func appleLogged(_ line: AppleZhuyinDebugLog.Event) {
        lock.lock(); defer { lock.unlock() }
        switch line {
        case .keyEvent(let kind, let keyCode, _, _, _) where kind == 1 || kind == 2: keys.appleTook(keyCode: keyCode)
        case .handle: keys.appleFinished()
        default: break
        }
    }

    private var appleDoneWithEveryKey: Bool {
        lock.lock(); defer { lock.unlock() }
        return keys.allDone
    }

    private func forgetKeys() {
        lock.lock(); keys.forget(); lock.unlock()
    }

    func start(runDir: String) {
        guard !started else { return }
        started = true
        replyName = ComposingSync.replyName(runDir: runDir)
        notify_register_check(replyName, &replyToken)
        notify_register_dispatch(ComposingSync.requestName(runDir: runDir), &requestToken, .main) { [weak self] t in
            var state: UInt64 = 0
            notify_get_state(t, &state)
            self?.asked(token: state)
        }
    }

    private func asked(token: UInt64) {
        guard token != 0 else { return }
        pending = (token, Date())
        check()
        guard pending?.token == token else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + ComposingSync.collectorWaitLimit) { [weak self] in
            guard let self, self.pending?.token == token else { return }
            self.answer(caughtUp: false)
        }
    }

    func check() {
        guard pending != nil || !caughtUpWaiters.isEmpty, appleDoneWithEveryKey, nothingQueued() else { return }
        if pending != nil { answer(caughtUp: true) }
        let waiters = caughtUpWaiters
        caughtUpWaiters = []
        waiters.forEach { $0.run(true) }
    }

    private var caughtUpWaiters: [(id: UInt64, run: (Bool) -> Void)] = []

    /// Main queue. Runs `run(true)` once Apple has handled every key let through and every logged event is processed, or
    /// `run(false)` after `ComposingSync.collectorWaitLimit`.
    func whenCaughtUp(id: UInt64, _ run: @escaping (Bool) -> Void) {
        caughtUpWaiters.append((id, run))
        check()
        guard caughtUpWaiters.contains(where: { $0.id == id }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + ComposingSync.collectorWaitLimit) { [weak self] in
            guard let self, let i = self.caughtUpWaiters.firstIndex(where: { $0.id == id }) else { return }
            self.caughtUpWaiters.remove(at: i).run(false)
        }
    }

    private func answer(caughtUp: Bool) {
        guard let p = pending else { return }
        pending = nil
        if !caughtUp { forgetKeys() }
        writeStatus()
        notify_set_state(replyToken, p.token & ~1 | (caughtUp ? 1 : 0))
        notify_post(replyName)
        let waited = Int((Date().timeIntervalSince(p.asked) * 1000).rounded())
        if caughtUp {
            log("換檔前已同步組字狀態", ["等了幾毫秒": waited])
        } else {
            log("換檔前同步組字狀態逾時", ["等了幾毫秒": waited])
        }
    }
}

extension LogCollector {
    func startAnsweringComposingSync() {
        let answerer = ComposingSyncAnswerer.shared
        answerer.nothingQueued = { [weak self] in
            guard let self else { return true }
            self.stateLock.lock(); defer { self.stateLock.unlock() }
            return self.eventQueue.isEmpty && !self.drainScheduled
        }
        answerer.writeStatus = { [weak self] in self?.writeStatusFile() }
        answerer.log = { [weak self] event, fields in self?.log.write(event, fields) }
        let view = tapView
        guard answerer.startWatchingKeysLetThrough(isZhuyinField: { let c = view.core; return c.fieldActive && c.zhuyinActive }) else {
            log.write("換檔前回報：無法建立按鍵監聽", [:])
            return
        }
        answerer.start(runDir: runDir)
    }
}
