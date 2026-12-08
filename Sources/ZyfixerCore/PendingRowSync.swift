import Foundation
import notify

/// The writer asks the collector, before swapping files in, for the lexicon row of the user's last commit that Apple Zhuyin
/// still holds in memory only. Apple adds that row to the lexicon at its next analysis (the next key typed); the swap
/// ends the process first, so without this the row is lost (measured 2026-12-08: a flush does not write it).
/// The collector's mirror learns the same commit, so it hands over the row its own engine made. The reply is a file
/// (`replyFile`) holding the request's token; the notification only says it is there.
public enum PendingRowSync {
    public static func requestName(runDir: String) -> String { "app.zyfixer.Zyfixer.pendingRow.request." + ComposingSync.folderTag(runDir) }
    public static func replyName(runDir: String) -> String { "app.zyfixer.Zyfixer.pendingRow.reply." + ComposingSync.folderTag(runDir) }
    public static let statusField = "寫詞前會交出蘋果還沒寫進詞庫的那一列"
    public static let fileName = "待補詞庫列.json"
    public static func replyFile(runDir: String) -> String { (runDir as NSString).appendingPathComponent(fileName) }
    /// The collector's own limit is `ComposingSync.collectorWaitLimit` for catching up, then one flush of its engine.
    public static let writerWaitLimit: TimeInterval = 1.5

    public enum Answer: Equatable {
        case answered(token: UInt64)
        case noAnswer
        case notAsked
    }

    public static func collectorAnswers(runDir: String) -> Bool {
        (readLiveCollectorStatus(runDir: runDir)?[statusField] as? Bool) == true
    }

    public static func ask(runDir: String, waitLimit: TimeInterval = writerWaitLimit) -> Answer {
        guard collectorAnswers(runDir: runDir) else { return .notAsked }
        try? FileManager.default.removeItem(atPath: replyFile(runDir: runDir))
        let token = UInt64.random(in: 1...(UInt64.max >> 1))
        let answered = DispatchSemaphore(value: 0)
        var replyToken: Int32 = 0
        notify_register_dispatch(replyName(runDir: runDir), &replyToken, DispatchQueue(label: "app.zyfixer.pendingRow.writer")) { t in
            var state: UInt64 = 0
            notify_get_state(t, &state)
            if state == token { answered.signal() }
        }
        var requestToken: Int32 = 0
        let request = requestName(runDir: runDir)
        notify_register_check(request, &requestToken)
        notify_set_state(requestToken, token)
        notify_post(request)
        let gotIt = answered.wait(timeout: .now() + waitLimit) == .success
        notify_cancel(replyToken)
        notify_cancel(requestToken)
        return gotIt ? .answered(token: token) : .noAnswer
    }

    /// Collector side: `asked` runs on the main queue with the request's token.
    public static func listen(runDir: String, _ asked: @escaping (UInt64) -> Void) {
        var requestToken: Int32 = 0
        notify_register_dispatch(requestName(runDir: runDir), &requestToken, .main) { t in
            var state: UInt64 = 0
            notify_get_state(t, &state)
            if state != 0 { asked(state) }
        }
    }

    private static var replyTokens: [String: Int32] = [:]

    /// Collector side, main queue only. The registration is kept, so the state stays on the name until the writer reads it.
    public static func reply(runDir: String, token: UInt64) {
        let name = replyName(runDir: runDir)
        var replyToken = replyTokens[name] ?? 0
        if replyTokens[name] == nil {
            notify_register_check(name, &replyToken)
            replyTokens[name] = replyToken
        }
        notify_set_state(replyToken, token)
        notify_post(name)
    }
}
