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
