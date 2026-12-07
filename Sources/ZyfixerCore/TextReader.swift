import Cocoa
import ApplicationServices
import notify

public enum FieldSupport {
    case direct
    case derived
    case textless
    case noTextField
}

public struct FocusSnapshot {
    public var appName: String
    public var support: FieldSupport
    public var text: String
    public var markedLocation: Int
    public var markedLength: Int
    public var contentStartOffset: Int = 0
    /// The app the focused field belongs to.
    public var bundleID: String?
    public var pid: pid_t = 0

    public init(appName: String, support: FieldSupport, text: String, markedLocation: Int, markedLength: Int, contentStartOffset: Int = 0) {
        self.appName = appName
        self.support = support
        self.text = text
        self.markedLocation = markedLocation
        self.markedLength = markedLength
        self.contentStartOffset = contentStartOffset
    }

    public var isComposing: Bool { support == .direct && markedLength > 0 }
}

public let axMarkedRangeAttribute = "AXTextInputMarkedRange"

public enum TextReader {

    static func attrWithError(_ el: AXUIElement, _ name: String) -> (value: CFTypeRef?, error: AXError) {
        var out: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &out)
        return (err == .success ? out : nil, err)
    }

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        attrWithError(el, name).value
    }

    static func attrNames(_ el: AXUIElement) -> [String] {
        var n: CFArray?
        AXUIElementCopyAttributeNames(el, &n)
        return (n as? [String]) ?? []
    }

    static func bearsText(_ el: AXUIElement) -> Bool {
        let n = attrNames(el)
        if n.contains(axMarkedRangeAttribute) { return true }
        if n.contains(kAXSelectedTextRangeAttribute as String) { return true }
        return false
    }

    nonisolated(unsafe) static var notifiedElement: AXUIElement?
    nonisolated(unsafe) static var notifiedPid: pid_t = 0
    nonisolated(unsafe) static var observers: [pid_t: AXObserver] = [:]
    nonisolated(unsafe) static var failedObserverPids: Set<pid_t> = []

    private static let onNotification: AXObserverCallback = { _, element, notification, _ in
        guard (notification as String) == (kAXSelectedTextChangedNotification as String) else { return }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        TextReader.notifiedElement = element
        TextReader.notifiedPid = pid
    }

    static func ensureObserving(pid: pid_t) {
        guard pid != 0, observers[pid] == nil, !failedObserverPids.contains(pid) else { return }

        var obs: AXObserver?
        let ce = AXObserverCreate(pid, onNotification, &obs)
        guard ce == .success, let o = obs else {
            failedObserverPids.insert(pid)
            return
        }
        let appEl = AXUIElementCreateApplication(pid)
        let err = AXObserverAddNotification(o, appEl, kAXSelectedTextChangedNotification as CFString, nil)
        guard err == .success else {
            failedObserverPids.insert(pid)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        observers[pid] = o
    }

    static func searchForTextElement(_ root: AXUIElement, maxDepth: Int = 14) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var seen = 0
        while !queue.isEmpty {
            let (el, d) = queue.removeFirst()
            seen += 1
            if seen > 600 || d > maxDepth { continue }
            if d > 0 && bearsText(el) { return el }
            guard let kidsRef = attr(el, kAXChildrenAttribute as String),
                  let kids = kidsRef as? [AXUIElement] else { continue }
            let focusedFirst = kids.sorted { a, b in
                let fa = (attr(a, kAXFocusedAttribute as String) as? Bool) ?? false
                let fb = (attr(b, kAXFocusedAttribute as String) as? Bool) ?? false
                return fa && !fb
            }
            for k in focusedFirst { queue.append((k, d + 1)) }
        }
        return nil
    }

    static func usableNotifiedElement(pid: pid_t, focused: AXUIElement) -> AXUIElement? {
        guard let el = notifiedElement, notifiedPid == pid else { return nil }
        var current: AXUIElement? = el
        for _ in 0..<24 {
            guard let node = current else { break }
            if CFEqual(node, focused) { return bearsText(el) ? el : nil }
            current = safeAXUIElement(attr(node, kAXParentAttribute as String))
        }
        return nil
    }

    public static func isExplicitNoTextFieldError(_ error: AXError) -> Bool {
        switch error {
        case .noValue, .attributeUnsupported, .invalidUIElement:
            return true
        default:
            return false
        }
    }

    /// Why the last read gave nothing (for logs).
    nonisolated(unsafe) public static var lastFailure = ""

    public static func read(timeout: Double = 0.30, retryOnce: Bool = true) -> FocusSnapshot? {
        if let s = readOnce(timeout: timeout) { return s }
        if retryOnce { return readOnce(timeout: timeout) }
        return nil
    }

    nonisolated(unsafe) static let systemWide: AXUIElement = {
        let s = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(s, 0.5)
        return s
    }()
}

@inline(__always)
public func safeAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return (ref as! AXUIElement)
}

@inline(__always)
public func safeAXValue(_ ref: CFTypeRef?) -> AXValue? {
    guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    return (ref as! AXValue)
}

@inline(__always)
public func safeCFString(fromOpaque ptr: UnsafeMutableRawPointer?) -> String? {
    guard let ptr else { return nil }
    let ref = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
    guard CFGetTypeID(ref) == CFStringGetTypeID() else { return nil }
    return (ref as? String)
}

extension TextReader {
    static func readOnce(timeout: Double) -> FocusSnapshot? {
        var snap = FocusSnapshot(appName: "?", support: .noTextField,
                                 text: "", markedLocation: 0, markedLength: 0)

        AXUIElementSetMessagingTimeout(systemWide, Float(timeout))
        let focusedResult = attrWithError(systemWide, kAXFocusedUIElementAttribute as String)
        guard let focusedRef = focusedResult.value,
              var el = safeAXUIElement(focusedRef) else {
            if isExplicitNoTextFieldError(focusedResult.error) {
                snap.support = .noTextField
                return snap
            }
            lastFailure = "focused element: AX error \(focusedResult.error.rawValue)"
            return nil
        }

        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        let owner = NSRunningApplication(processIdentifier: pid)
        snap.appName = owner?.localizedName ?? "（沒有名字）"
        snap.bundleID = owner?.bundleIdentifier
        snap.pid = pid
        AXUIElementSetMessagingTimeout(el, Float(timeout))

        ensureObserving(pid: pid)

        if bearsText(el) {
        } else if let given = usableNotifiedElement(pid: pid, focused: el) {
            el = given
            AXUIElementSetMessagingTimeout(el, Float(timeout))
        } else if let found = searchForTextElement(el) {
            el = found
            AXUIElementSetMessagingTimeout(el, Float(timeout))
        } else {
            snap.support = .noTextField
            return snap
        }

        let roleResult = attrWithError(el, kAXRoleAttribute as String)
        if roleResult.error == .cannotComplete { return nil }
        if (roleResult.value as? String) == "AXSecureTextField" {
            snap.support = .noTextField
            return snap
        }

        let names = attrNames(el)
        let markedAvailable = names.contains(axMarkedRangeAttribute)

        let valResult = attrWithError(el, kAXValueAttribute as String)
        if valResult.error == .cannotComplete { return nil }
        if let v = valResult.value as? String {
            snap.text = v
        } else if names.contains(kAXValueAttribute as String) {
            snap.text = ""
        } else {
            snap.support = .textless
            return snap
        }

        if let r = safeAXValue(attr(el, kAXVisibleCharacterRangeAttribute as String)) {
            var isVisibleChar = CFRange(location: 0, length: 0)
            if AXValueGetValue(r, .cfRange, &isVisibleChar),
               isVisibleChar.location > 0, isVisibleChar.length == (snap.text as NSString).length {
                snap.contentStartOffset = isVisibleChar.location
            }
        }
        let offsetDelta = snap.contentStartOffset

        if markedAvailable {
            let markedResult = attrWithError(el, axMarkedRangeAttribute)
            if markedResult.error == .cannotComplete { return nil }
            if let r = safeAXValue(markedResult.value) {
                var cfr = CFRange(location: 0, length: 0)
                if AXValueGetValue(r, .cfRange, &cfr) {
                    snap.markedLocation = cfr.location - offsetDelta
                    snap.markedLength = cfr.length
                    snap.support = .direct
                    return snap
                }
            }
        }
        snap.support = .derived
        return snap
    }
}

extension String {
    private static let appleBopomofoSet: CharacterSet? = {
        guard let syllableStr = askAppleCharacterSet("zhuyinPhonemeCharacterSet"),
              let adjustOffset = askAppleCharacterSet("zhuyinToneCharacterSet") else { return nil }
        return syllableStr.union(adjustOffset)
    }()

    private static let appleToneSet: CharacterSet? = askAppleCharacterSet("zhuyinToneCharacterSet")

    private static func askAppleCharacterSet(_ name: String) -> CharacterSet? {
        typealias Getter = @convention(c) (AnyObject, Selector) -> NSCharacterSet?
        let selector = NSSelectorFromString(name)
        guard let meta = object_getClass(NSCharacterSet.self), class_respondsToSelector(meta, selector),
              let imp = class_getMethodImplementation(meta, selector),
              let set = unsafeBitCast(imp, to: Getter.self)(NSCharacterSet.self, selector) else { return nil }
        return set as CharacterSet
    }

    public static func isZhuyinToneScalar(_ u: Unicode.Scalar) -> Bool {
        if let set = appleToneSet { return set.contains(u) }
        return "ˇˉˊˋ˙".unicodeScalars.contains(u)
    }

    public static func isBopomofoScalar(_ u: Unicode.Scalar) -> Bool {
        if let appleVal = appleBopomofoSet { return appleVal.contains(u) }
        return (u.value >= 0x3105 && u.value <= 0x3129) || "ˇˉˊˋ˙".unicodeScalars.contains(u)
    }

}

public enum TrackingHandover {
    public static let name = ThisUser.notifyName("app.zyfixer.Zyfixer.trackingHandover")

    private static var token: Int32 = {
        var t: Int32 = 0
        notify_register_check(name, &t)
        return t
    }()

    private static let sinceName = ThisUser.notifyName("app.zyfixer.Zyfixer.trackingHandover.since")
    private static var sinceToken: Int32 = {
        var t: Int32 = 0
        notify_register_check(sinceName, &t)
        return t
    }()

    public static func begin() {
        if !active { notify_set_state(sinceToken, UInt64(Date().timeIntervalSince1970 * 1000)) }
        notify_set_state(token, UInt64(getpid()))
        notify_post(name)
    }

    public static func end() {
        notify_set_state(token, 0)
        notify_post(name)
    }

    public static var active: Bool {
        var state: UInt64 = 0
        return notify_get_state(token, &state) == 0 && state != 0
    }

    public static func keepStates() {
        _ = token
        _ = sinceToken
    }

    public static var since: Date? {
        var ms: UInt64 = 0
        guard active, notify_get_state(sinceToken, &ms) == 0, ms != 0 else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
}

public enum WriteWrapUp {
    public static let name = ThisUser.notifyName("app.zyfixer.Zyfixer.writeWrapUp")

    private static var token: Int32 = {
        var t: Int32 = 0
        notify_register_check(name, &t)
        return t
    }()

    public static func begin() {
        notify_set_state(token, UInt64(getpid()))
        notify_post(name)
    }

    public static func end() {
        notify_set_state(token, 0)
        notify_post(name)
    }

    public static var pending: Bool {
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == 0, state != 0 else { return false }
        return kill(pid_t(truncatingIfNeeded: state), 0) == 0 || errno == EPERM
    }

    public static func keepStates() { _ = token }
}

public enum ShortcutKeys {
    static let commandAndControlKeys: Set<Int64> = [54, 55, 59, 62]

    public static func goAtOnce(_ type: CGEventType, keyCode: Int64, flags: CGEventFlags) -> Bool {
        let chord = flags.contains(.maskCommand) || flags.contains(.maskControl)
        switch type {
        case .keyDown, .keyUp: return chord
        case .flagsChanged: return chord || commandAndControlKeys.contains(keyCode)
        default: return false
        }
    }
}

public enum ReleaseSentinel {
    public static let mark: Int64 = 0x5A68_4669_7853_4E54
    static let keyCode: CGKeyCode = 90

    public static func make() -> (event: CGEvent, time: CGEventTimestamp)? {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else { return nil }
        e.setIntegerValueField(.eventSourceUserData, value: mark)
        let time = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        e.timestamp = time
        return (e, time)
    }

    public static func isSentinel(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == mark
    }

    public static let waitLimit: TimeInterval = 0.5

    public static func overdue(posted: CGEventTimestamp, now: UInt64) -> Bool {
        now >= posted && Double(now - posted) / 1e9 >= waitLimit
    }
}

public enum WakeKey {
    public static let mark: Int64 = 0x5A68_4669_7857_414B
    static let keyCode: CGKeyCode = 58

    public static func isWake(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == mark
    }

    public static func post() {
        for (down, flags) in [(true, CGEventFlags.maskAlternate), (false, CGEventFlags(rawValue: 0))] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down) else { continue }
            e.type = .flagsChanged
            e.flags = flags
            e.setIntegerValueField(.eventSourceUserData, value: mark)
            e.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.03)
        }
    }
}

public enum EscPause {
    public static let limit: TimeInterval = 0.8

    public static func after(_ event: CGEvent, before next: CGEvent?) -> TimeInterval {
        guard let next, event.type == .keyUp, event.getIntegerValueField(.keyboardEventKeycode) == 53,
              next.timestamp > event.timestamp else { return 0 }
        return min(Double(next.timestamp - event.timestamp) / 1e9, limit)
    }
}

public enum KeyHold {
    public static let name = ThisUser.notifyName("app.zyfixer.Zyfixer.keyHold")
    public static let passMark: Int64 = 0x5A68_4669_7848_4F4C

    private static var token: Int32 = {
        var t: Int32 = 0
        notify_register_check(name, &t)
        return t
    }()
    private static var began = false

    public static func begin() {
        guard !began else { return }
        began = true
        notify_set_state(token, UInt64(getpid()))
        notify_post(name)
    }

    public static func end() {
        guard began else { return }
        began = false
        notify_set_state(token, 0)
        notify_post(name)
    }

    public static func clearStale() {
        notify_set_state(token, 0)
        notify_post(name)
    }

    public static func holder() -> pid_t? {
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == 0, state != 0 else { return nil }
        return pid_t(truncatingIfNeeded: state)
    }
}
