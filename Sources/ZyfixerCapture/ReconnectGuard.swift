import ApplicationServices
import Carbon
import Cocoa
import notify
import ZyfixerApple
import ZyfixerCore

final class ReconnectGuard {
    static let deadline: TimeInterval = 2.5

    private let lock = NSLock()
    private var gate = ConnectionGate()
    private var zhuyinActive = false
    private var held: [CGEvent] = []
    private var heldSince: Date?
    private var letGo: [(type: UInt32, key: Int64, time: CGEventTimestamp)] = []
    private var awaitingSentinel: CGEventTimestamp?
    private var stopped = false
    private var deadlineTimer: DispatchSourceTimer?
    private var deadlineTimerEpoch = 0
    private let worker = DispatchQueue(label: "app.zyfixer.reconnect-guard", qos: .userInteractive)
    private let healer = DispatchQueue(label: "app.zyfixer.reconnect-guard.heal", qos: .userInitiated)
    private var stream: Process?
    private var streamTail = Data()
    private var escWindow = EscWindow()
    private var heldForEscPause = false
    private var escPauseTimer: DispatchSourceTimer?
    private let overridingSeen = NSCondition()
    private var overridingCount = 0
    private var rawTail = Data()
    private var lastZhuyin: pid_t?
    private let streamReady = DispatchSemaphore(value: 0)
    private var streamStarted = false
    private var restartToken: Int32 = 0
    private var observers: [NSObjectProtocol] = []
    private var stallTimer: (token: Int, timer: DispatchSourceTimer)?
    private var focusTimer: (token: Int, timer: DispatchSourceTimer)?
    static let wakeAfter: TimeInterval = 0.8
    static let secondWakeAfter: TimeInterval = 1.7
    static let wakesWhileClosed = 2
    private var wakeDue: (token: Int, stage: Int)?
    private var wakeTimer: (token: Int, timers: [DispatchSourceTimer])?
    private var wakesSentWhileClosed = 0

    enum WakeStep: Equatable { case press, whenAKeyIsHeld, nothing }

    static func wakeStep(stage: Int, sentSoFar: Int, sameWait: Bool, connectionRequested: Bool, keysHeld: Bool) -> WakeStep {
        guard sameWait, sentSoFar < min(stage, wakesWhileClosed) else { return .nothing }
        if stage >= 2, connectionRequested { return .nothing }
        return keysHeld ? .press : .whenAKeyIsHeld
    }
    static let healCooldown: TimeInterval = 10
    private var lastHealAt: Date?
    private var healToken = 0
    private let runDir: String
    private var lastFocusedPID: pid_t = 0
    private var axObservers: [pid_t: AXObserver] = [:]
    private var axRunLoop: CFRunLoop?
    private let axQueue = DispatchQueue(label: "app.zyfixer.reconnect-guard.ax", qos: .userInitiated)

    init(runDir: String) {
        self.runDir = runDir
        zhuyinActive = Self.zhuyinIsCurrent()
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let on = Self.zhuyinIsCurrent()
            self.lock.lock()
            self.zhuyinActive = on
            let holding = self.heldSince != nil
            self.lock.unlock()
            // Keys held for Zhuyin to reconnect mean nothing once the person has left Zhuyin: let them through now.
            if !on, holding { self.worker.async { [weak self] in self?.release(why: "已切換離注音輸入法") } }
        })
        notify_register_dispatch(KeyHold.name, &restartToken, worker) { [weak self] _ in
            guard let self else { return }
            if KeyHold.holder() != nil {
                self.step { $0.restartBegan(); return .none }
                self.axQueue.async { self.watchEveryProgram() }
            } else {
                self.step { $0.restartEnded() }
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) {
            [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self.worker.async {
                self.lock.lock(); self.lastFocusedPID = pid; self.lock.unlock()
                self.step { $0.focus(pid) }
            }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: nil) {
            [weak self] note in
            guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self.axQueue.async { self.watch(pid) }
        })
        startFocusThread()
        startStream()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func stop() {
        locked { $0.stopped = true }
        stream?.terminate()
        release(why: "Zyfixer 要結束了")
    }

    func waitUntilReading(upTo seconds: Double) -> Bool { streamReady.wait(timeout: .now() + seconds) == .success }

    func filter(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard type == .keyDown || type == .keyUp else { return false }
        if WakeKey.isWake(event) { return false }
        lock.lock(); defer { lock.unlock() }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let isOwn: ((type: UInt32, key: Int64, time: CGEventTimestamp)) -> Bool = {
            $0.type == type.rawValue && $0.key == key && $0.time == event.timestamp
        }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let i = letGo.firstIndex(where: isOwn) {
            letGo.remove(at: i)
            noteEscWentOut(type, key, event, now: now)
            return false
        }
        if ShortcutKeys.goAtOnce(type, keyCode: key, flags: event.flags) { return false }
        if heldSince != nil {
            if let copy = event.copy() { held.append(copy) }
            wakeIfDue()
            return true
        }
        if awaitingSentinel != nil {
            guard let copy = event.copy() else { return false }
            held.append(copy)
            heldSince = Date()
            return true
        }
        if zhuyinActive, !gate.isClosed, let goAt = escWindow.holdUntil(typed: event.timestamp, now: now) {
            guard let copy = event.copy() else { return false }
            held.append(copy)
            heldSince = Date()
            heldForEscPause = true
            letEscPauseEnd(at: goAt, now: now)
            return true
        }
        guard gate.isClosed, zhuyinActive else {
            noteEscWentOut(type, key, event, now: now)
            return false
        }
        guard let copy = event.copy() else { return false }
        held.append(copy)
        heldSince = Date()
        wakeIfDue()
        return true
    }

    private func noteEscWentOut(_ type: CGEventType, _ key: Int64, _ event: CGEvent, now: UInt64) {
        guard type == .keyUp, key == 53, !event.flags.contains(.maskCommand), !event.flags.contains(.maskControl) else { return }
        let wasOpen = escWindow.isOpen, before = escWindow.sentAt
        escWindow.escWentOut(typed: event.timestamp, now: now)
        guard escWindow.isOpen, !wasOpen || escWindow.sentAt != before else { return }
        let late = (now - event.timestamp) / 1_000_000
        writeQuietly("\(Self.clock())　Esc 晚了 \(late) 毫秒才送出：接下來的鍵保留你原本在 Esc 之後的停頓（最多 800 毫秒），有程式接好就提早送。\n",
                     to: STDERR_FILENO)
    }

    private func letEscPauseEnd(at goAt: UInt64, now: UInt64) {
        guard escPauseTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: worker)
        t.schedule(deadline: .now() + Double(goAt > now ? goAt - now : 0) / 1e9)
        t.setEventHandler { [weak self] in self?.endEscPause(why: "Esc 之後保留了你原本的停頓") }
        t.resume()
        escPauseTimer = t
    }

    private func endEscPause(why: String, shut: Bool = false) {
        lock.lock()
        if shut { escWindow.shut() }
        escPauseTimer?.cancel(); escPauseTimer = nil
        let go = heldForEscPause && !gate.isClosed
        lock.unlock()
        if go { release(why: why) }
    }

    private func wakeIfDue() {
        guard let due = wakeDue else { return }
        wakeDue = nil
        guard gate.wakeToken == due.token, wakesSentWhileClosed < Self.wakesWhileClosed else { return }
        worker.async { [weak self] in self?.wakeIfStillWaiting(due.token, stage: due.stage) }
    }

    func letGoIncludes(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard type == .keyDown || type == .keyUp else { return false }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        lock.lock(); defer { lock.unlock() }
        return letGo.contains { $0.type == type.rawValue && $0.key == key && $0.time == event.timestamp }
    }

    private func step(_ change: (inout ConnectionGate) -> ConnectionGate.Outcome) {
        lock.lock()
        let wasWaitingForFocus = gate.focusWait?.pid, wasRestarting = gate.restarting, wasRound = gate.isWaitingForARound
        let preconnectedBefore = gate.preconnectedPIDs
        let outcome = change(&gate)
        for pid in gate.preconnectedPIDs.subtracting(preconnectedBefore) {
            writeQuietly("\(Self.clock())　行程 \(pid) 在背景連上新的蘋果注音（焦點不在它）：不關門，記下它已經連過。\n", to: STDERR_FILENO)
        }
        if let pid = gate.focusWait?.pid, pid != wasWaitingForFocus {
            wakesSentWhileClosed = 0
            let when = wasRestarting && !gate.restarting ? "蘋果注音重開完，但焦點在行程 \(pid)"
                : wasRound && !gate.isWaitingForARound ? "有程式接好了，但焦點在行程 \(pid)" : "焦點換到行程 \(pid)"
            writeQuietly("\(Self.clock())　\(when)，它還沒接上這次重開的蘋果注音：先扣住接下來打的鍵，等它接好。\n", to: STDERR_FILENO)
        }
        let closed = gate.isClosed, restarting = gate.restarting, epoch = gate.deadlineEpoch
        if !closed { wakesSentWhileClosed = 0 }
        lock.unlock()
        switch outcome {
        case .open(let why): release(why: why)
        case .heal: heal()
        case .none: break
        }
        armDeadline(closed: closed, restarting: restarting, epoch: epoch)
        armRoundTimers()
    }

    private func armRoundTimers() {
        lock.lock()
        let stall = gate.stalledRoundToken, focus = gate.focusWaitToken
        if stallTimer?.token != stall {
            stallTimer?.timer.cancel(); stallTimer = nil
            if let stall { stallTimer = (stall, timer(after: ConnectionGate.stallAfterActivate) { $0.activateStalled(stall) }) }
        }
        if focusTimer?.token != focus {
            focusTimer?.timer.cancel(); focusTimer = nil
            if let focus { focusTimer = (focus, timer(after: ConnectionGate.focusWithoutConnection) { $0.focusWaitExpired(focus) }) }
        }
        let wake = gate.wakeToken
        if wakeTimer?.token != wake {
            wakeTimer?.timers.forEach { $0.cancel() }; wakeTimer = nil
            if let wake {
                let timers = [(Self.wakeAfter, 1), (Self.secondWakeAfter, 2)].map { after, stage -> DispatchSourceTimer in
                    let t = DispatchSource.makeTimerSource(queue: worker)
                    t.schedule(deadline: .now() + after)
                    t.setEventHandler { [weak self] in self?.wakeIfStillWaiting(wake, stage: stage) }
                    t.resume()
                    return t
                }
                wakeTimer = (wake, timers)
            }
        }
        lock.unlock()
    }

    private func wakeIfStillWaiting(_ token: Int, stage: Int) {
        lock.lock()
        let step = Self.wakeStep(stage: stage, sentSoFar: wakesSentWhileClosed, sameWait: gate.wakeToken == token,
                                 connectionRequested: gate.isWaitingForARound, keysHeld: !held.isEmpty)
        switch step {
        case .nothing: lock.unlock(); return
        case .whenAKeyIsHeld: wakeDue = (token, stage); lock.unlock(); return
        case .press: break
        }
        wakesSentWhileClosed += 1
        let waiting = gate.focusWait.map { "等行程 \($0.pid) 發連線請求" }
            ?? (gate.isWaitingForARound ? "有程式發了連線請求但沒有接下去" : "重開完還沒有程式接上")
        let after = stage >= 2 ? Self.secondWakeAfter : Self.wakeAfter
        let nth = wakesSentWhileClosed
        lock.unlock()
        writeQuietly("\(Self.clock())　\(waiting)已 \(Int(after * 1000)) 毫秒以上、鍵扣著：按一下 Option 讓它連（這次關門第 \(nth) 次）。\n",
                     to: STDERR_FILENO)
        WakeKey.post()
    }

    private func panelWentAway(_ pid: pid_t) {
        lock.lock(); let watched = lastFocusedPID; lock.unlock()
        guard pid == watched, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != pid else { return }
        var value: CFTypeRef?
        let panel = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(panel, 0.05)
        guard AXUIElementCopyAttributeValue(panel, kAXFocusedWindowAttribute as CFString, &value) != .success || value == nil else { return }
        lock.lock()
        guard lastFocusedPID == pid else { lock.unlock(); return }
        lastFocusedPID = front
        lock.unlock()
        worker.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let needs = self.gate.hasObservedLogSignals && !self.gate.connectedPIDs.contains(front) && !self.gate.skippedPIDs.contains(front)
            self.lock.unlock()
            self.step { $0.focus(front) }
            guard needs else { return }
            self.lock.lock()
            let wake = self.wakesSentWhileClosed < Self.wakesWhileClosed
            if wake { self.wakesSentWhileClosed += 1 }
            self.lock.unlock()
            writeQuietly("\(Self.clock())　浮動面板（行程 \(pid)）關掉了，焦點回到行程 \(front)，它還沒接上這次重開的蘋果注音：關門"
                         + (wake ? "、按一下 Option 讓它連。\n" : "（這次關門已按過 Option，不再按）。\n"), to: STDERR_FILENO)
            if wake { WakeKey.post() }
        }
    }

    private func timer(after seconds: TimeInterval, _ change: @escaping (inout ConnectionGate) -> ConnectionGate.Outcome) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: worker)
        t.schedule(deadline: .now() + seconds)
        t.setEventHandler { [weak self] in self?.step(change) }
        t.resume()
        return t
    }

    private func startFocusThread() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            self?.axRunLoop = CFRunLoopGetCurrent()
            var context = CFRunLoopSourceContext()
            let keep = CFRunLoopSourceCreate(nil, 0, &context)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), keep, .defaultMode)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "reconnect guard focus"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        axQueue.async { [weak self] in self?.watchEveryProgram() }
    }

    private func watchEveryProgram() {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let got = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        let alive = Set(pids.prefix(Int(max(got, 0))).filter { $0 > 0 })
        for pid in alive where pid != getpid() && ThisUser.owns(pid) { watch(pid) }
        for (pid, observer) in axObservers where !alive.contains(pid) {
            if let loop = axRunLoop { CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode) }
            axObservers[pid] = nil
        }
    }

    private static let focusCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        let me = Unmanaged<ReconnectGuard>.fromOpaque(refcon).takeUnretainedValue()
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return }
        if (notification as String) == kAXUIElementDestroyedNotification {
            me.lock.lock(); let watched = me.lastFocusedPID; me.lock.unlock()
            guard pid == watched else { return }
            me.axQueue.async { me.panelWentAway(pid) }
            return
        }
        me.worker.async {
            // Every program is watched, and a program in the background moves its own focus too (a window it opens or
            // closes by itself). Only the program that has the keyboard is the one the next keys go to.
            guard ReconnectGuard.hasKeyboardFocus(pid) else { return }
            me.lock.lock(); me.lastFocusedPID = pid; me.lock.unlock()
            me.step { $0.focus(pid) }
        }
    }

    private static func hasKeyboardFocus(_ pid: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var value: CFTypeRef?
        var focused: pid_t = 0
        if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
           let app = safeAXUIElement(value), AXUIElementGetPid(app, &focused) == .success, focused > 0 {
            return focused == pid
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func watch(_ pid: pid_t) {
        guard axObservers[pid] == nil, let loop = axRunLoop else { return }
        var made: AXObserver?
        guard AXObserverCreate(pid, Self.focusCallback, &made) == .success, let observer = made else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        let me = Unmanaged.passUnretained(self).toOpaque()
        var added = false
        for name in [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification, kAXUIElementDestroyedNotification] {
            if AXObserverAddNotification(observer, app, name as CFString, me) == .success { added = true }
        }
        guard added else { return }
        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode)
        CFRunLoopWakeUp(loop)
        axObservers[pid] = observer
    }

    private func armDeadline(closed: Bool, restarting: Bool, epoch: Int) {
        lock.lock(); defer { lock.unlock() }
        guard closed, !restarting else {
            deadlineTimer?.cancel(); deadlineTimer = nil
            return
        }
        if deadlineTimer != nil, deadlineTimerEpoch != epoch { deadlineTimer?.cancel(); deadlineTimer = nil }
        guard deadlineTimer == nil else { return }
        deadlineTimerEpoch = epoch
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now() + Self.deadline)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.locked { $0.deadlineTimer = nil }
            self.step { $0.deadlinePassed() }
        }
        deadlineTimer = timer
        timer.resume()
    }

    private func heal() {
        lock.lock()
        if !zhuyinActive {
            lock.unlock()
            writeQuietly("\(Self.clock())　看起來有程式只接上一半，但目前不是注音輸入法：不重開蘋果注音，扣住的鍵直接放行。\n",
                         to: STDERR_FILENO)
            worker.async { [weak self] in self?.step { $0.cancelHeal() } }
            return
        }
        if let last = lastHealAt, Date().timeIntervalSince(last) < Self.healCooldown {
            lock.unlock()
            writeQuietly("\(Self.clock())　有程式只接上一半新的蘋果注音，但 \(Int(Self.healCooldown)) 秒內已經重開修補過一次：這次不重開，等保底時間放行。\n",
                         to: STDERR_FILENO)
            return
        }
        healToken += 1
        let token = healToken
        lock.unlock()
        writeQuietly("\(Self.clock())　有程式只接上一半新的蘋果注音（有 Activate Server，沒有 Overriding keyboard），"
                     + "打的字不會組字；先扣住鍵，重開蘋果注音一次修好它。\n", to: STDERR_FILENO)
        healer.async { [weak self] in self?.healOnHealer(token) }
    }

    /// No Accessibility call on this path: the program with the half connection got no Overriding keyboard, so it cannot
    /// be composing, and text still composing anywhere else is in the collector's own status (a file read). On 12/18 the
    /// focused-field read this restart used to make timed out under load (AX -25204) while keys were held.
    private func healOnHealer(_ token: Int) {
        if collectorReportsComposing(runDir: runDir) {
            writeQuietly("\(Self.clock())　抓字程式回報還有沒上字的字：不重開蘋果注音（重開會切斷那些字），扣住的鍵直接放行。\n",
                         to: STDERR_FILENO)
            worker.async { [weak self] in self?.step { $0.cancelHeal(why: "還有沒上字的字，不重開蘋果注音") } }
            return
        }
        AppleZhuyinDebugLog.restartForHalfConnection { [weak self] in self?.healStillWanted(token) ?? false }
    }

    /// Asked after the write-back, before any key is held or Apple Zhuyin ended. The cooldown starts only here, so a heal
    /// called off before ending Apple Zhuyin does not keep the next one from repairing.
    private func healStillWanted(_ token: Int) -> Bool {
        lock.lock()
        let off = Self.healCalledOff(token: token, latestToken: healToken, healing: gate.healing, zhuyinActive: zhuyinActive)
        if off == nil { lastHealAt = Date() }
        lock.unlock()
        guard let off else { return true }
        writeQuietly("\(Self.clock())　重開蘋果注音：寫回之後發現\(off)，不重開、不結束蘋果注音。\n", to: STDERR_FILENO)
        return false
    }

    /// Why a heal no longer ends Apple Zhuyin, or nil when it still should.
    static func healCalledOff(token: Int, latestToken: Int, healing: Bool, zhuyinActive: Bool) -> String? {
        if token != latestToken { return "已經有後來的一次修補" }
        if !zhuyinActive { return "已經切離注音輸入法" }
        if !healing { return "扣住的鍵已經放行（程式自己接好了，或等不到接好的紀錄保底放行）" }
        return nil
    }

    private func releaseQueuedBehindLastRelease() {
        lock.lock(); let closed = gate.isClosed; lock.unlock()
        guard !closed else { return }
        release(why: "接在前一批放出的鍵後面")
    }

    func takeOwnSentinel(_ event: CGEvent) -> Bool {
        lock.lock()
        guard let awaited = awaitingSentinel, event.timestamp == awaited else { lock.unlock(); return false }
        awaitingSentinel = nil
        let waiting = !held.isEmpty
        lock.unlock()
        if waiting { worker.async { [weak self] in self?.releaseQueuedBehindLastRelease() } }
        return true
    }

    private func sentinelOverdue(_ time: CGEventTimestamp) {
        lock.lock()
        let stillWaiting = awaitingSentinel == time
            && ReleaseSentinel.overdue(posted: time, now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        lock.unlock()
        guard stillWaiting else { return }
        writeQuietly("\(Self.clock())　放行後的記號鍵 \(Int(ReleaseSentinel.waitLimit * 1000)) 毫秒沒有回來，直接放行接下來的鍵。\n", to: STDERR_FILENO)
        lock.lock()
        awaitingSentinel = nil
        let waiting = !held.isEmpty && !gate.isClosed
        lock.unlock()
        if waiting { release(why: "放行後的記號鍵沒有回來", sentinel: false) }
    }

    func dropHeld() {
        lock.lock()
        held.removeAll()
        heldSince = nil
        heldForEscPause = false
        awaitingSentinel = nil
        let pause = escPauseTimer
        escPauseTimer = nil
        lock.unlock()
        pause?.cancel()
    }

    func forgetSentinel() {
        lock.lock()
        awaitingSentinel = nil
        let waiting = !held.isEmpty
        lock.unlock()
        if waiting { worker.async { [weak self] in self?.releaseQueuedBehindLastRelease() } }
    }

    private func release(why: String, sentinel postSentinel: Bool = true) {
        releasing.lock(); defer { releasing.unlock() }
        lock.lock()
        guard let began = heldSince else { lock.unlock(); return }
        if awaitingSentinel != nil && !stopped { lock.unlock(); return }
        var count = 0
        while !held.isEmpty {
            let e = held.removeFirst()
            letGo.append((e.type.rawValue, e.getIntegerValueField(.keyboardEventKeycode), e.timestamp))
            if letGo.count > 512 { letGo.removeFirst(letGo.count - 512) }
            let pause = EscPause.after(e, before: held.first)
            lock.unlock()
            let before = overridingSoFar
            e.post(tap: .cgSessionEventTap)
            count += 1
            waitForOverriding(after: before, upTo: pause)
            lock.lock()
        }
        heldSince = nil
        heldForEscPause = false
        if postSentinel, count > 0, !stopped, let sentinel = ReleaseSentinel.make() {
            awaitingSentinel = sentinel.time
            lock.unlock()
            sentinel.event.post(tap: .cgSessionEventTap)
            worker.asyncAfter(deadline: .now() + ReleaseSentinel.waitLimit) { [weak self] in self?.sentinelOverdue(sentinel.time) }
            lock.lock()
        }
        lock.unlock()
        writeQuietly("\(Self.clock())　重開蘋果注音或有程式重新連上時先扣住的鍵放出去了：\(count) 個事件、第一個鍵在 \(Self.clock(began)) 扣住、扣了 \(Int(Date().timeIntervalSince(began) * 1000)) 毫秒（\(why)）。\n",
                     to: STDERR_FILENO)
    }

    private let releasing = NSLock()

    private static let overridingBytes = Data("Overriding keyboard".utf8)

    private func countOverriding(in d: Data) {
        overridingSeen.lock()
        var hay = rawTail + d
        var found = 0
        while let r = hay.range(of: Self.overridingBytes) { found += 1; hay = hay.subdata(in: r.upperBound..<hay.endIndex) }
        rawTail = hay.suffix(Self.overridingBytes.count - 1)
        if found > 0 { overridingCount += found; overridingSeen.broadcast() }
        overridingSeen.unlock()
        if found > 0 { worker.async { [weak self] in self?.endEscPause(why: "Esc 之後有程式接好了（Overriding keyboard）", shut: true) } }
    }

    var overridingSoFar: Int { overridingSeen.lock(); defer { overridingSeen.unlock() }; return overridingCount }

    func waitForOverriding(after count: Int, upTo seconds: TimeInterval) {
        guard seconds > 0 else { return }
        let deadline = Date().addingTimeInterval(seconds)
        overridingSeen.lock()
        while overridingCount <= count, overridingSeen.wait(until: deadline) {}
        overridingSeen.unlock()
    }

    private func startStream() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "ndjson", "--level", "debug", "--predicate",
                       "process == \"TCIM_Extension\" AND (eventMessage CONTAINS \"got IMKClient connection request\""
                       + " OR eventMessage == \"Activate Server\" OR eventMessage == \"Deactivate Server\""
                       + " OR eventMessage CONTAINS \"Overriding keyboard\""
                       + " OR eventMessage CONTAINS \"Get selected range\")"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.countOverriding(in: d)
            self?.worker.async { self?.streamReceived(d) }
        }
        p.terminationHandler = { [weak self] _ in
            guard let self, !self.isStopped else { return }
            self.worker.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.locked { $0.streamStarted = false }
                self?.startStream()
            }
        }
        do { try p.run(); stream = p } catch {
            writeQuietly("⚠ 讀不到蘋果注音的連線紀錄（\(error.localizedDescription)）；重開蘋果注音之後打的鍵不會先扣住等程式接好。\n",
                         to: STDERR_FILENO)
        }
    }

    private func streamReceived(_ d: Data) {
        if !streamStarted {
            locked { $0.streamStarted = true }
            streamReady.signal()
        }
        streamTail.append(d)
        while let i = streamTail.firstIndex(of: 0x0A) {
            let line = streamTail[streamTail.startIndex..<i]
            streamTail.removeSubrange(streamTail.startIndex...i)
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let message = o["eventMessage"] as? String,
                  let zhuyin = (o["processID"] as? NSNumber)?.int32Value, ThisUser.ownsLogger(zhuyin),
                  let signal = ConnectionGate.signal(in: message) else { continue }
            if let last = lastZhuyin, last != zhuyin {
                writeQuietly("\(Self.clock())　蘋果注音換了一個行程（\(last) → \(zhuyin)）：每個程式都要重新連上它。\n", to: STDERR_FILENO)
                step { $0.zhuyinProcessChanged(); return .none }
            }
            lastZhuyin = zhuyin
            step { $0.saw(signal) }
        }
    }

    private static let clockFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static func clock(_ date: Date = Date()) -> String { clockFormat.string(from: date) }

    private static func zhuyinIsCurrent() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
        return (Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String) == "com.apple.inputmethod.TCIM.Zhuyin"
    }

    private func locked(_ body: (ReconnectGuard) -> Void) {
        lock.lock(); body(self); lock.unlock()
    }
}
