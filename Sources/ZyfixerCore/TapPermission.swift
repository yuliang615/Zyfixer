import Cocoa
import notify

public enum TapPermission {
    public static let name = ThisUser.notifyName("app.zyfixer.Zyfixer.tapsPaused")
    public static let checkInterval: TimeInterval = 1

    private static var token: Int32 = {
        var t: Int32 = 0
        notify_register_check(name, &t)
        return t
    }()

    /// Zyfixer needs both kinds of tap: one that can hold keys (framing) and one that only listens (composing sync).
    /// On 27.3 "Choose Apps" with an app in its list, the holding tap can still be created while the listening one
    /// cannot (measured 12/02), and keys in other apps are not caught — so both must be creatable.
    ///
    /// This, not AXIsProcessTrusted(), is the test of whether access is granted. AXIsProcessTrusted() answers from a
    /// per-process cache that is refreshed only when the system posts its accessibility-changed notification. On a
    /// clean 27.2.1 the first switch-on (the one that asks for a password) posts that notification about 0.2 s before
    /// the new value is written and posts nothing afterwards, so the cache stays "denied" until the switch is flipped
    /// again (measured 12/03: 2 min 19 s stuck). The window server checks every tap creation against the live value.
    public static func canInstallTaps() -> Bool {
        for options in [CGEventTapOptions.defaultTap, .listenOnly] {
            guard let probe = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .tailAppendEventTap, options: options,
                eventsOfInterest: CGEventMask(1) << CGEventType.keyDown.rawValue,
                callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil
            ) else { return false }
            CFMachPortInvalidate(probe)
        }
        return true
    }

    private static let probeLock = NSLock()
    private static var lastProbe: (at: Date, works: Bool)?

    /// For callers that ask often (menu bar refreshes, the wait-while-composing loop): reuses an answer for up to
    /// checkInterval, the pace the capture process already probes at.
    public static func canInstallTapsRecently() -> Bool {
        probeLock.lock()
        defer { probeLock.unlock() }
        if let last = lastProbe, Date().timeIntervalSince(last.at) < checkInterval { return last.works }
        let works = canInstallTaps()
        lastProbe = (Date(), works)
        return works
    }

    public struct AccessState: Equatable {
        public let granted: Bool
        public let limitedToChosenApps: Bool

        public init(granted: Bool, limitedToChosenApps: Bool) {
            self.granted = granted
            self.limitedToChosenApps = limitedToChosenApps
        }
    }

    /// Granted means working taps and the capture side not reporting its own taps lost. AXIsProcessTrusted() is read
    /// only when that fails, to tell 27.3 "Choose Apps" (trusted, taps fail) from no access at all; a stale "denied"
    /// there can only hide the Choose Apps hint, never hold back a working grant.
    public static func accessState(tapsWork: Bool, paused: Bool, trusted: () -> Bool) -> AccessState {
        let ok = tapsWork && !paused
        return AccessState(granted: ok, limitedToChosenApps: !ok && trusted())
    }

    public static var paused: Bool {
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == 0, state != 0 else { return false }
        return kill(pid_t(truncatingIfNeeded: state), 0) == 0 || errno == EPERM
    }

    public static func setPaused(_ on: Bool) {
        notify_set_state(token, on ? UInt64(getpid()) : 0)
        notify_post(name)
    }

    @discardableResult
    public static func observe(queue: DispatchQueue, _ changed: @escaping (Bool) -> Void) -> Int32 {
        var t: Int32 = 0
        notify_register_dispatch(name, &t, queue) { _ in changed(paused) }
        return t
    }
}

public final class TapPermissionWatch {
    private let queue = DispatchQueue(label: "app.zyfixer.tapPermission")
    private var timer: DispatchSourceTimer?
    private var lost = false
    private let onChange: (Bool) -> Void

    public init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
    }

    public func start() {
        TapPermission.setPaused(false)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + TapPermission.checkInterval, repeating: TapPermission.checkInterval)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        queue.sync {
            if lost { TapPermission.setPaused(false) }
            lost = false
        }
    }

    private func check() {
        let nowLost = !TapPermission.canInstallTaps()
        guard nowLost != lost else { return }
        lost = nowLost
        TapPermission.setPaused(nowLost)
        onChange(nowLost)
    }
}
