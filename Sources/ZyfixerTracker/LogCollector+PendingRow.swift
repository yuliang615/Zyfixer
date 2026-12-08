import Foundation
import ZyfixerApple
import ZyfixerCore
import ZyfixerDictionary

enum PendingRowAnswer {
    static var started = false
}

extension LogCollector {
    func startAnsweringPendingRow() {
        guard !PendingRowAnswer.started else { return }
        PendingRowAnswer.started = true
        PendingRowSync.listen(runDir: runDir) { [weak self] token in
            let asked = Date()
            ComposingSyncAnswerer.shared.whenCaughtUp(id: token) { caughtUp in
                self?.answerPendingRow(token: token, asked: asked, caughtUp: caughtUp)
            }
        }
    }

    /// The writer is about to copy Apple Zhuyin's data and restart it. When the user's last commit is trusted and nothing
    /// has been composed since, Apple still holds its lexicon row in memory only; the mirror learned the same commit, so
    /// its engine's newest row, once flushed, is that row. Only a row ending the way the commit ends is handed over.
    func answerPendingRow(token: UInt64, asked: Date, caughtUp: Bool) {
        var rows: [RawLexiconRow] = []
        var pid: Int32 = 0
        let why: String
        if !caughtUp {
            why = "蘋果注音還沒處理完前面的鍵"
        } else {
            tracker.feedReadyEmptyGroupIfNeeded()
            if let live = tracker.currentPendingLiveCommit() {
                let lexicon = (engineHomeDir as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
                if !flushEngineLearning() {
                    why = "抓字程式的引擎寫不出學到的東西"
                } else if let row = newestLexiconRow(lexicon: lexicon) {
                    if live.expectedTail.hasSuffix(row.surfaceText) {
                        rows = [row]
                        pid = Int32(truncatingIfNeeded: live.pid)
                        why = "交出最後上字那一段的詞庫列"
                    } else {
                        why = "抓字程式的引擎最新一列不是最後上字那一段的結尾"
                    }
                } else {
                    why = "抓字程式的引擎的詞庫讀不到"
                }
            } else {
                why = "最後上字那一段不用補（上字後又組出中文字、不可信、或沒有注音）"
            }
        }
        let waited = Int((Date().timeIntervalSince(asked) * 1000).rounded())
        var fields: [String: Any] = ["結果": why, "等了幾毫秒": waited]
        if let row = rows.first { fields["字數"] = row.surfaceText.count }
        guard Date().timeIntervalSince(asked) < PendingRowSync.writerWaitLimit else {
            fields["結果"] = why + "（寫詞程式已經不等了，沒有回）"
            log.write("寫詞前交出待補的詞庫列", fields)
            return
        }
        let reply = PendingRowReply(token: token, pid: pid, rows: rows, why: why)
        let file = PendingRowSync.replyFile(runDir: runDir)
        guard let data = try? JSONEncoder().encode(reply), (try? data.write(to: URL(fileURLWithPath: file), options: .atomic)) != nil else {
            fields["結果"] = why + "（回覆檔寫不出來）"
            log.write("寫詞前交出待補的詞庫列", fields)
            return
        }
        PendingRowSync.reply(runDir: runDir, token: token)
        log.write("寫詞前交出待補的詞庫列", fields)
    }
}
