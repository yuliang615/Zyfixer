import Cocoa
import notify
import ZyfixerCore
import ZyfixerApple
import ZyfixerUI
import ZyfixerTracker
import ZyfixerDictionary

enum CollectorSupervisor {
    static let workerFlag = "--engine-worker"
    static let startOverStatus: Int32 = IPCStore.collectorStartOverStatus

    private static var worker: Process?
    private static var stopping = false
    private static var signalSources: [DispatchSourceSignal] = []
    private static var menuBar: MenuBarController?
    private static var launchObserver: NSObjectProtocol?
    private static var handoverHold: HandoverKeyHold?
    private static var reconnectGuard: ReconnectGuard?

    static func run(runDir: String, logDir: String, pidPath: String) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard TapPermission.canInstallTaps() else {
            writeQuietly("缺少輔助使用權限，請到「系統設定 → 隱私權與安全性 → 輔助使用」開啟「\(permissionHolder)」。\n", to: STDERR_FILENO)
            exit(2)
        }
        switch SystemPermissions.learningDataAccess() {
        case .granted: break
        case .missing:
            writeQuietly("缺少注音詞庫資料夾的存取權，請在 Zyfixer 的設定按「選擇資料夾」，或到「系統設定 → 隱私權與安全性 → 完全取用磁碟」開啟「\(permissionHolder)」。\n", to: STDERR_FILENO)
            exit(2)
        }
        switch DebugSwitchHolder.takeAfterGuard() {
        case .taken: break
        case .heldBy(let pid):
            writeQuietly("已有另一個 Zyfixer 正在執行（PID \(pid)）。\n", to: STDERR_FILENO)
            exit(3)
        case .failed(let problem):
            writeQuietly("無法確認除錯開關狀態（\(problem)）。\n", to: STDERR_FILENO)
            exit(3)
        }
        let guardKeys = ReconnectGuard(runDir: runDir)
        if !guardKeys.waitUntilReading(upTo: 2) {
            writeQuietly("⚠ 讀取注音連線紀錄逾時（2 秒）。\n", to: STDERR_FILENO)
        }
        reconnectGuard = guardKeys
        atexit_b { guardKeys.stop() }
        handoverHold = HandoverKeyHold(reconnectGuard: guardKeys)
        TapPermission.observe(queue: .main) { paused in
            if paused { handoverHold?.suspend() } else { handoverHold?.resume() }
        }
        if TapPermission.paused { handoverHold?.suspend() }
        guard startWorker() else { exit(3) }

        // Stopping the worker ends this process (workerEnded), which is what the quit asked for.
        QuitRequestHandler.install(mayTurnOff: { true }, wrapUp: { _ in shutDown() })
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { AppleZhuyinDebugLog.turnSwitchSettingOffNow(); shutDown() }
            source.resume()
            signalSources.append(source)
        }
        if CommandLine.arguments.contains("--watch-parent") {
            startWatchingParent { AppleZhuyinDebugLog.turnSwitchSettingOffNow(); shutDown() }
        }
        // Build the menu bar icon only once AppKit has finished launching. finishLaunching asks WindowServer to make this
        // process frontmost, and WindowServer grants that when the pointer rests on one of the process's windows; on
        // macOS 15 the status item is such a window. Built earlier, an icon that appears under a resting pointer can
        // pull this helper to the front and take focus away from the text field the user is typing in.
        launchObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: app, queue: nil
        ) { _ in
            menuBar = MenuBarController(runDir: runDir, logDir: logDir, onBeforeQuit: { shutDown() })
        }
        atexit_b {
            if (try? String(contentsOfFile: pidPath, encoding: .utf8)) == "\(getpid())" {
                try? FileManager.default.removeItem(atPath: pidPath)
            }
        }
        app.run()
        exit(0)
    }

    static var permissionHolder: String { SystemPermissions.permissionHolder }

    static func fullDiskAccess() -> SystemPermissions.FullDiskAccessState {
        SystemPermissions.fullDiskAccess()
    }

    @discardableResult
    private static func startWorker() -> Bool {
        let p = Process()
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = Array(CommandLine.arguments.dropFirst()) + [workerFlag]
        p.terminationHandler = { ended in DispatchQueue.main.async { workerEnded(ended) } }
        do { try p.run() } catch {
            writeQuietly("沒有開始抓字：開不了抓字程式（\(error.localizedDescription)）。\n", to: STDERR_FILENO)
            return false
        }
        worker = p
        return true
    }

    private static func workerEnded(_ ended: Process) {
        let status = ended.terminationStatus
        let byExit = ended.terminationReason == .exit
        if byExit && status == startOverStatus && !stopping {
            if startWorker() { return }
            handoverHold?.releaseNow(why: "新的抓字程式開不起來")
            exit(1)
        }
        handoverHold?.releaseNow(why: "抓字程式結束了，不會再重新開始")
        if !stopping && !byExit {
            writeQuietly("抓字程式意外結束了（被訊號 \(status) 結束）。\n", to: STDERR_FILENO)
        }
        exit(byExit ? status : 1)
    }

    private static func shutDown() {
        guard !stopping else { return }
        stopping = true
        handoverHold?.releaseNow(why: "Zyfixer 要結束了")
        guard let w = worker, w.isRunning else { exit(0) }
        kill(w.processIdentifier, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 28) {
            if w.isRunning { kill(w.processIdentifier, SIGKILL) }
        }
    }
}

final class HandoverKeyHold {
    static func letsByUnheld(isMouse: Bool, ownRelease: Bool, guardRelease: Bool, mark: Int64, restarting: Bool) -> Bool {
        isMouse || ownRelease || guardRelease || (mark == KeyHold.passMark && restarting)
    }

    private let lock = NSLock()
    private var events: [CGEvent] = []
    private var letGo: [(type: UInt32, key: Int64, time: CGEventTimestamp)] = []
    private var awaitingSentinel: CGEventTimestamp?
    private var since: Date?
    private var tap: CFMachPort?
    private var notifyToken: Int32 = 0
    private var watchdog: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "app.zyfixer.handover")
    private let releasing = NSLock()
    private var activeSince: Date?
    private let reconnectGuard: ReconnectGuard?
    private var wrapUp = HandoverWrapUp()
    private var wrapUpSince: Date?
    private var wrapUpToken: Int32 = 0
    static let wrapUpLimit: TimeInterval = 3

    init(reconnectGuard: ReconnectGuard? = nil) {
        self.reconnectGuard = reconnectGuard
        TrackingHandover.keepStates()
        TrackingHandover.end()
        WriteWrapUp.keepStates()
        notify_register_dispatch(TrackingHandover.name, &notifyToken, queue) { [weak self] _ in
            guard let self else { return }
            if TrackingHandover.active {
                if self.activeSince == nil { self.activeSince = Date() }
                return
            }
            if let began = self.activeSince {
                self.activeSince = nil
                writeQuietly("\(clockStamp())　抓字程式交接：從重開蘋果注音到新的抓字程式開始讀紀錄，一共 \(Int(Date().timeIntervalSince(began) * 1000)) 毫秒。\n",
                             to: STDERR_FILENO)
            }
            self.lock.lock()
            let step = self.wrapUp.handoverEnded(wrapUpPending: WriteWrapUp.pending)
            if step == .wait { self.wrapUpSince = Date() }
            let holding = self.since != nil
            self.lock.unlock()
            if step == .wait {
                writeQuietly("\(clockStamp())　抓字程式交接完了，但寫詞程式還沒決定能不能按 Esc 取消剛加入的詞：\(holding ? "扣住的鍵" : "接下來打的鍵")先扣著，等它決定。\n",
                             to: STDERR_FILENO)
                return
            }
            self.release(why: "新的抓字程式開始讀紀錄了")
        }
        notify_register_dispatch(WriteWrapUp.name, &wrapUpToken, queue) { [weak self] _ in
            self?.wrapUpMayHaveEnded(why: "寫詞程式決定好能不能按 Esc 取消了")
        }
        install()
    }

    private func wrapUpMayHaveEnded(why: String) {
        lock.lock()
        let step = wrapUp.wrapUpChanged(pending: WriteWrapUp.pending, handoverActive: TrackingHandover.active)
        let waited = wrapUpSince.map { Int(Date().timeIntervalSince($0) * 1000) }
        if step == .letGo { wrapUpSince = nil }
        lock.unlock()
        guard step == .letGo else { return }
        release(why: "\(why)；交接完後多等了 \(waited ?? 0) 毫秒")
    }

    private func install() {
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(CGEventMask(1) << 14) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                return Unmanaged<HandoverKeyHold>.fromOpaque(info).takeUnretainedValue().handle(type, event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            writeQuietly("⚠ 抓字程式交接時扣鍵的監聽建不起來；重新開始抓字的那一刻打的字可能沒記到。\n", to: STDERR_FILENO)
            return
        }
        tap = port
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "handover key hold"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            reconnectGuard?.forgetSentinel()
            lock.lock()
            awaitingSentinel = nil
            let waiting = !events.isEmpty
            lock.unlock()
            if waiting { queue.async { [weak self] in self?.releaseQueuedBehindLastRelease() } }
            return pass
        }
        if WakeKey.isWake(event) { return pass }
        if ReleaseSentinel.isSentinel(event) {
            lock.lock()
            if let awaited = awaitingSentinel, event.timestamp == awaited {
                awaitingSentinel = nil
                let waiting = !events.isEmpty
                lock.unlock()
                if waiting { queue.async { [weak self] in self?.releaseQueuedBehindLastRelease() } }
                return nil
            }
            lock.unlock()
            return reconnectGuard?.takeOwnSentinel(event) == true ? nil : pass
        }
        let mark = event.getIntegerValueField(.eventSourceUserData)
        let isMouse = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown || type.rawValue == 14
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if ShortcutKeys.goAtOnce(type, keyCode: key, flags: event.flags) { return pass }
        lock.lock()
        let ownRelease = letGo.firstIndex { $0.type == type.rawValue && $0.key == key && $0.time == event.timestamp }
        if let ownRelease { letGo.remove(at: ownRelease) }
        lock.unlock()
        let guardRelease = reconnectGuard?.letGoIncludes(type, event) ?? false
        guard !Self.letsByUnheld(isMouse: isMouse, ownRelease: ownRelease != nil, guardRelease: guardRelease, mark: mark,
                                 restarting: KeyHold.holder() != nil) else {
            if reconnectGuard?.filter(type, event) == true { return nil }
            return pass
        }
        lock.lock()
        let holding = since != nil || awaitingSentinel != nil
            || wrapUp.holdsNewKeys(handoverActive: TrackingHandover.active, restarting: KeyHold.holder() != nil)
        guard holding, let copy = event.copy() else {
            lock.unlock()
            return reconnectGuard?.filter(type, event) == true ? nil : pass
        }
        events.append(copy)
        let first = since == nil
        if first { since = Date() }
        lock.unlock()
        if first { startWatchdog() }
        return nil
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let began = self.since; let waiting = self.wrapUp.waiting; let waitingSince = self.wrapUpSince
            self.lock.unlock()
            guard let began else { return }
            if waiting {
                if !WriteWrapUp.pending {
                    self.wrapUpMayHaveEnded(why: "寫詞程式收尾了")
                } else if let waitingSince, Date().timeIntervalSince(waitingSince) > Self.wrapUpLimit {
                    self.lock.lock(); self.wrapUp.stopWaiting(); self.wrapUpSince = nil; self.lock.unlock()
                    self.release(why: "交接完後等寫詞程式決定 Esc 取消超過 \(Int(Self.wrapUpLimit)) 秒")
                }
            } else if !TrackingHandover.active {
                self.release(why: "新的抓字程式開始讀紀錄了")
            } else if Date().timeIntervalSince(self.activeSince ?? began) > 3 {
                TrackingHandover.end()
                self.release(why: "從重開蘋果注音算起三秒沒有等到新的抓字程式開始讀紀錄")
            }
        }
        lock.lock()
        let old = watchdog
        watchdog = timer
        lock.unlock()
        old?.cancel()
        timer.resume()
    }

    private func sentinelOverdue(_ time: CGEventTimestamp) {
        lock.lock()
        guard awaitingSentinel == time,
              ReleaseSentinel.overdue(posted: time, now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) else { lock.unlock(); return }
        awaitingSentinel = nil
        let waiting = !events.isEmpty
        lock.unlock()
        writeQuietly("\(clockStamp())　放行後的記號鍵 \(Int(ReleaseSentinel.waitLimit * 1000)) 毫秒沒有回來，直接放行接下來的鍵。\n", to: STDERR_FILENO)
        guard waiting else { return }
        lock.lock(); let wrapUpWaiting = wrapUp.waiting; lock.unlock()
        guard !TrackingHandover.active, !wrapUpWaiting else { return }
        release(why: "放行後的記號鍵沒有回來", sentinel: false)
    }

    func suspend() {
        lock.lock()
        let t = tap
        tap = nil
        let count = events.count
        events.removeAll()
        since = nil
        awaitingSentinel = nil
        let old = watchdog
        watchdog = nil
        lock.unlock()
        old?.cancel()
        guard let t else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        CFMachPortInvalidate(t)
        reconnectGuard?.dropHeld()
        writeQuietly("\(clockStamp())　輔助使用權限沒了：交接扣鍵的監聽先拆掉（丟掉 \(count) 個暫扣的事件），權限回來再裝。\n", to: STDERR_FILENO)
    }

    func resume() {
        lock.lock()
        let has = tap != nil
        lock.unlock()
        guard !has else { return }
        install()
        writeQuietly("\(clockStamp())　輔助使用權限回來了：交接扣鍵的監聽重新裝好。\n", to: STDERR_FILENO)
    }

    func releaseNow(why: String) {
        TrackingHandover.end()
        lock.lock(); wrapUp.stopWaiting(); wrapUpSince = nil; lock.unlock()
        release(why: why)
    }

    private func releaseQueuedBehindLastRelease() {
        lock.lock(); let waiting = wrapUp.waiting; lock.unlock()
        guard !TrackingHandover.active, !waiting else { return }
        release(why: "接在前一批放出的鍵後面")
    }

    private func release(why: String, sentinel postSentinel: Bool = true) {
        releasing.lock(); defer { releasing.unlock() }
        lock.lock()
        guard let began = since else { lock.unlock(); return }
        if awaitingSentinel != nil { lock.unlock(); return }
        var count = 0
        while !events.isEmpty {
            let e = events.removeFirst()
            letGo.append((e.type.rawValue, e.getIntegerValueField(.keyboardEventKeycode), e.timestamp))
            if letGo.count > 512 { letGo.removeFirst(letGo.count - 512) }
            lock.unlock()
            e.post(tap: .cgSessionEventTap)
            count += 1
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
        watchdog?.cancel()
        watchdog = nil
        lock.unlock()
        writeQuietly("\(clockStamp())　抓字程式交接時扣住的按鍵放回去了：\(count) 個事件、扣了 \(Int(Date().timeIntervalSince(began) * 1000)) 毫秒（\(why)）。\n",
                     to: STDERR_FILENO)
    }
}
