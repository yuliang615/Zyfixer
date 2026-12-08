import Foundation
import ZyfixerApple
import ZyfixerCore

/// Puts in the copy about to be swapped in the lexicon row of the user's last commit that Apple Zhuyin holds in memory
/// only (`PendingRowSync`): the swap ends Apple Zhuyin before its next analysis would add the row, so without this the
/// row of the sentence the word was framed in is lost. The row is the one the collector's own engine learned from the
/// same commit, moved column by column; nothing is counted or taught. Skipped when it is the word written this time, a
/// row this write took out, or already the newest row of the lexicon.
func addLastCommitRow(_ made: Prepared, jobs: [Job], runDir: String) {
    let file = PendingRowSync.replyFile(runDir: runDir)
    defer { try? FileManager.default.removeItem(atPath: file) }
    func skip(_ why: String) { made.lastCommitNote = why }
    let reply: PendingRowReply
    switch PendingRowSync.ask(runDir: runDir) {
    case .notAsked:
        return skip("抓字程式沒有在跑，或不會回這件事")
    case .noAnswer:
        return skip("抓字程式 \(Int(PendingRowSync.writerWaitLimit * 1000)) 毫秒內沒有回")
    case .answered(let token):
        guard let data = FileManager.default.contents(atPath: file),
              let read = try? JSONDecoder().decode(PendingRowReply.self, from: data), read.token == String(token) else {
            return skip("抓字程式的回覆讀不出來，或不是這一次問的")
        }
        reply = read
    }
    guard let row = reply.rows.first else { return skip(reply.why) }
    guard AppleZhuyinDebugLog.appleZhuyinPIDs().contains(reply.pid) else {
        return skip("上字時的蘋果注音已經不在了（那一列已經跟著它沒了）")
    }
    let written = made.taught.contains { i in
        jobs[i].word.word == row.surfaceText && toneMarkedSyllables(jobs[i].word.reading).joined() == row.readingText
    }
    guard !written else { return skip("最後上字那一段就是這次寫的詞") }
    guard !droppedRowKeys(backup: made.backup).contains(row.key) else { return skip("最後上字那一段是這次寫詞特地拿掉的列") }
    if let newest = newestLexiconRow(lexicon: (made.backup as NSString).appendingPathComponent(UserDictionaryStore.lexiconInBackup)),
       newest.sameWord(as: row) {
        return skip("蘋果已經把最後上字那一段寫進詞庫了")
    }
    switch upsertRawLexiconRow(lexicon: made.staging + "/" + UserDictionaryStore.lexiconInHome, row: row) {
    case .failure(let e):
        skip("寫不進副本（\(e.localizedDescription)）")
    case .success:
        made.lastCommitRow = row
        made.lastCommitNote = "補上了"
        print("  另外補上你最後上字那一段（\(row.surfaceText.count) 個字）的詞庫列：蘋果注音還沒把它寫進詞庫，換檔重開會把它弄丟")
    }
}

/// Typing the whole reading of the row added by `addLastCommitRow`, asked with the words' questions.
func lastCommitQuestion(_ row: RawLexiconRow) -> ComposeQuestion? {
    guard let syllables = row.readingSyllables, let keys = Keys.typingKeys(forReading: syllables.joined(separator: " ")) else { return nil }
    return ComposeQuestion(keys: keys, left: "")
}
