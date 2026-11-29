import Foundation
import notify

public enum ComposingSync {
    public static func requestName(runDir: String) -> String { "app.zyfixer.Zyfixer.composingSync.request." + folderTag(runDir) }
    public static func replyName(runDir: String) -> String { "app.zyfixer.Zyfixer.composingSync.reply." + folderTag(runDir) }

    static func folderTag(_ runDir: String) -> String {
        let path = ((runDir as NSString).standardizingPath as NSString).resolvingSymlinksInPath
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0100_0000_01b3 }
        return String(hash, radix: 16)
    }
    public static let statusField = "換檔前會回報讀到哪"
    public static let collectorWaitLimit: TimeInterval = 0.3
    public static let writerWaitLimit: TimeInterval = 0.8

    public enum Answer: Equatable {
        case caughtUp
        case gaveUp
        case noAnswer
        case notAsked
    }

    public static func collectorAnswers(runDir: String) -> Bool {
        (readLiveCollectorStatus(runDir: runDir)?[statusField] as? Bool) == true
    }

    public static func ask(runDir: String, waitLimit: TimeInterval = writerWaitLimit) -> Answer {
        guard collectorAnswers(runDir: runDir) else { return .notAsked }
        let token = UInt64.random(in: 1...(UInt64.max >> 2)) << 1
        let answered = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var answer = Answer.noAnswer
        var replyToken: Int32 = 0
        let queue = DispatchQueue(label: "app.zyfixer.composingSync.writer")
        notify_register_dispatch(replyName(runDir: runDir), &replyToken, queue) { t in
            var state: UInt64 = 0
            notify_get_state(t, &state)
            guard state & ~1 == token else { return }
            lock.lock()
            let first = answer == .noAnswer
            if first { answer = state & 1 == 1 ? .caughtUp : .gaveUp }
            lock.unlock()
            if first { answered.signal() }
        }
        var requestToken: Int32 = 0
        let request = requestName(runDir: runDir)
        notify_register_check(request, &requestToken)
        notify_set_state(requestToken, token)
        notify_post(request)
        _ = answered.wait(timeout: .now() + waitLimit)
        notify_cancel(replyToken)
        notify_cancel(requestToken)
        lock.lock(); defer { lock.unlock() }
        return answer
    }
}

public struct KeysOnTheirWay {
    private(set) var notTaken: [UInt16] = []
    private(set) var appleIsOnAKey = false
    static let limit = 64

    public init() {}

    public mutating func letThrough(keyCode: UInt16) {
        notTaken.append(keyCode)
        if notTaken.count > Self.limit { notTaken.removeFirst(notTaken.count - Self.limit) }
    }

    public mutating func appleTook(keyCode: UInt16) {
        if let i = notTaken.firstIndex(of: keyCode) { notTaken.removeFirst(i + 1) }
        appleIsOnAKey = true
    }

    public mutating func appleFinished() { appleIsOnAKey = false }

    public mutating func forget() {
        notTaken = []
        appleIsOnAKey = false
    }

    public var allDone: Bool { notTaken.isEmpty && !appleIsOnAKey }
}

public enum KeyCheckHold {
    public static let name = ThisUser.notifyName("app.zyfixer.Zyfixer.keyCheckHold")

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
