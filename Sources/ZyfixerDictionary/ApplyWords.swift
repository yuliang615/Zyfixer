import ApplicationServices
import Foundation
import SQLite3
import ZyfixerCore
import ZyfixerApple

@discardableResult
public func applyWords(runDir: String, dryRun: Bool, skipExisting: Bool = false, framedSince: Date? = nil) -> ApplyEnd {
    setvbuf(stdout, nil, _IOLBF, 0)
    let home = ZhuyinEngineBridge.realHomeDirectory()
    let realLex = (home as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
    let realLM = (home as NSString)
        .appendingPathComponent(UserDictionaryStore.modelInContainer)

    let pending = pendingWords(readPendingWords(runDir: runDir), framedSince: framedSince)
    if pending.isEmpty {
        print("沒有新的詞要寫進詞庫。"); return .finished
    }
    if skipExisting {
        markPendingWordsDone(runDir: runDir, words: pending, note: "你叫我跳過的")
        print("把這 \(pending.count) 個詞標成「不寫進詞庫」了，以後不會再問。你的詞庫完全沒被動。")
        return .finished
    }
    guard flushBeforeCopying() else { return .stopped }

    print("有 \(pending.count) 個框選到的詞還沒寫進詞庫：")
    for w in pending {
        print("  「\(w.word)」　注音 \(w.reading)" + (w.original.isEmpty ? "" : "　輸入法原本給的是「\(w.original)」"))
    }

    let (jobs, skipped, alsoDone) = planWrite(pending)

    if jobs.isEmpty {
        print("沒有寫得進詞庫的詞。")
        markPendingWordsNotWritten(runDir: runDir, skipped: skipped)
        return .finished
    }
    print("要寫進詞庫 \(jobs.count) 個："
          + jobs.map { "「\($0.word.word)」" }.joined(separator: "、"))
    if dryRun { print("（--dry-run，到這裡停，沒有碰你的資料）"); return .finished }

    let p: Prepared
    switch prepareUntilSwap(jobs: jobs, alsoDone: alsoDone, skipped: skipped, home: home, realLex: realLex, realLM: realLM,
                            runDir: runDir) {
    case .ended(let end): return end
    case .ready(let made): p = made
    }
    defer { p.removeTemporaries() }
    defer { KeyHold.end() }

    guard swapIn(p, realLex: realLex, realLM: realLM) else { return .stopped }
    recordAndReport(p, jobs: jobs, alsoDone: alsoDone, skipped: skipped, realLex: realLex, runDir: runDir)
    return .finished
}

func flushBeforeCopying() -> Bool {
    print("同步蘋果注音資料…")
    let flushed = ZhuyinFlush.flushAndWait()
    print(ZhuyinFlush.describe(flushed))
    if case .notSeen = flushed {
        print("所以這一次不寫：拿沒寫完的資料，稍後再試。")
        return false
    }
    return true
}

func planWrite(_ pending: [Word])
    -> (jobs: [Job], skipped: [(Word, String)], alsoDone: [(word: Word, job: Int)]) {
    var jobs: [Job] = []
    var skipped: [(Word, String)] = []
    var alsoDone: [(word: Word, job: Int)] = []
    for w in pending {
        guard let keys = Keys.typingKeys(forReading: w.reading) else {
            skipped.append((w, "讀音包含不支援的符號")); continue
        }
        if let first = jobs.firstIndex(where: { $0.keys == keys && $0.word.word == w.word }) {
            alsoDone.append((w, first))
            print("  「\(w.word)」框過不只一次，算同一件事（跟 \(jobs[first].word.time) 那一次一起做）")
            continue
        }
        jobs.append(Job(word: w, keys: keys))
    }
    for (w, why) in skipped { print("  跳過「\(w.word)」：\(why)") }
    return (jobs, skipped, alsoDone)
}

func leftOf(_ job: Job) -> String { job.word.leftTrusted ? job.word.leftContext : "" }

/// The part of the framed word's own composition on its left, as Apple cut it (nil when the word started the composition
/// or the record is older than this field).
func compositionLeft(of job: Job) -> [CompositionSegment]? { job.word.compositionLeft.flatMap { $0.isEmpty ? nil : $0 } }

/// The question asked after writing, typed the way the user typed the sentence: with part of the composition on the
/// word's left, that part and the word in one composition after the committed text; otherwise the word after `leftOf`.
func question(for job: Job) -> ComposeQuestion {
    if let segments = compositionLeft(of: job),
       let keysBefore = Keys.typingKeys(forReading: segments.flatMap(\.syllables).joined(separator: " ")) {
        return ComposeQuestion(keys: job.keys, left: job.word.documentLeft ?? "", word: job.word.word, keysBefore: keysBefore)
    }
    return ComposeQuestion(keys: job.keys, left: leftOf(job), word: job.word.word)
}

/// What a fully taught word gives for `question(for:)`: the composition's left part followed by the word.
func expectedAnswer(for job: Job) -> String { (question(for: job).keysBefore != nil ? textBefore(job) : "") + job.word.word }
func textBefore(_ job: Job) -> String { compositionLeft(of: job)?.map(\.text).joined() ?? "" }

func prepareRound(jobs: [Job], home: String, realLex: String, realLM: String, runDir: String) -> Prepared? {
    let fm = FileManager.default
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        .replacingOccurrences(of: "-", with: "")
    let backupRoot = BackupStore.defaultRoot(realHome: home)
    var backup = (backupRoot as NSString).appendingPathComponent("phase2-\(stamp)-\(Int(Date().timeIntervalSince1970))")
    if fm.fileExists(atPath: backup) {
        var n = 2
        while fm.fileExists(atPath: "\(backup)-\(n)") { n += 1 }
        backup += "-\(n)"
    }
    do {
        try copyLearning(lex: realLex, lm: realLM, into: backup)
    } catch {
        print("備份失敗，所以什麼都不做：\(error.localizedDescription)"); return nil
    }
    print("備份好了：\(backup)")
    let absentBefore = absentInBackup(backup)
    if !absentBefore.isEmpty {
        print("（這個帳號原本還沒有\(absentBefore.sorted().map(absentName).joined(separator: "和"))，換進去時會直接建好；撤回時會把它拿掉。）")
    }

    let made: Prepared
    do { made = Prepared(backup: backup, staging: try makeCopy(named: "staging", from: backup, lex: realLex, lm: realLM)) } catch {
        discardBackupFolder(backup)
        print("從備份複製不出副本（\(error.localizedDescription)）。")
        return nil
    }
    var teachJobs = jobs.map { job in
        TeachJob(reading: job.word.reading, word: job.word.word, left: leftOf(job),
                 leftReadings: job.word.leftTrusted ? job.word.leftReadings : nil,
                 documentLeft: compositionLeft(of: job) == nil ? nil : (job.word.documentLeft ?? ""),
                 compositionLeft: compositionLeft(of: job))
    }
    for (index, words) in appleWordsOnCopy(jobs: teachJobs, backup: backup, realLex: realLex, realLM: realLM) {
        teachJobs[index].compositionLeft = words
    }
    dropBlockingRows(jobs: jobs, leftWords: teachJobs.map(\.compositionLeft),
                     lexicon: made.staging + "/" + UserDictionaryStore.lexiconInHome, backup: backup, runDir: runDir)
    func writeJobs() -> Bool {
        guard let data = try? JSONEncoder().encode(teachJobs) else { return false }
        return fm.createFile(atPath: made.jobsFile, contents: data)
    }
    guard writeJobs() else {
        print("寫不出要教的詞的清單（\(made.jobsFile)）。")
        made.discard()
        return nil
    }
    keepAliveBeforeTeaching(stagingLexicon: made.staging + "/" + UserDictionaryStore.lexiconInHome, runDir: runDir)
    let run = teachOnCopy(jobsFile: made.jobsFile, staging: made.staging)
    made.taught = run.taught.filter { jobs.indices.contains($0) }
    for line in run.lines where !line.contains("NSCFString") && !line.hasPrefix("副本在") {
        let text = line.trimmingCharacters(in: .whitespaces)
        print(text.hasPrefix("── ") ? "\n" + text : "  " + text)
    }
    guard run.finished else {
        print("\n教詞的程式沒有做完，此次不更新詞庫。")
        made.discard()
        return nil
    }
    let stagingLexdb = made.staging + "/" + UserDictionaryStore.modelInCopy + "/lexdb.dat"
    for i in made.taught.sorted() {
        let word = jobs[i].word.word, syllables = toneMarkedSyllables(jobs[i].word.reading)
        switch restoreLexdbReading(lexdb: stagingLexdb, word: word, syllables: syllables) {
        case .success(let token?):
            print("  「\(word)」之前從詞庫移除過：蘋果語言模型新詞表裡它那一列（詞號 \(token)）的注音是「*」，"
                  + "照這次框的讀音「\(syllables.joined(separator: " "))」寫回去")
        case .success(nil):
            break
        case .failure(let e):
            print("\n寫不回副本裡蘋果語言模型新詞表的讀音（\(e.why)），所以這一次不換。你的資料完全沒被動，詞都還在，下次再寫。")
            made.discard()
            return nil
        }
    }
    addLastCommitRow(made, jobs: jobs, runDir: runDir)
    if made.lastCommitRow == nil { print("  （最後上字那一段沒有另外補詞庫列：\(made.lastCommitNote)）") }
    made.asked = (try? makeCopy(named: "asked", from: nil,
                                lex: made.staging + "/" + UserDictionaryStore.lexiconInHome,
                                lm: made.staging + "/" + UserDictionaryStore.modelInCopy)) ?? ""
    var questions = jobs.map(question(for:))
    if let row = made.lastCommitRow, let extra = lastCommitQuestion(row) { questions.append(extra) }
    if !made.asked.isEmpty,
       let data = try? JSONEncoder().encode(questions),
       fm.createFile(atPath: made.questionsFile, contents: data) {
        made.question = BackgroundRun(["--compose-each", made.questionsFile, "--home", made.asked])
    }

    let bkLM = backup + "/" + UserDictionaryStore.modelInBackup + "/"
    let modelWasAbsent = absentBefore.contains(absentModelEntry)
    let (tampered, newWords, readingsBack) = checkCopyBeforeSwap(
        backupLM: bkLM, stagingLM: made.staging + "/" + UserDictionaryStore.modelInCopy + "/", modelWasAbsent: modelWasAbsent,
        thisRound: Set(jobs.map(\.word.word)).union(run.introduced),
        written: made.taught.sorted().map { (jobs[$0].word.word, toneMarkedSyllables(jobs[$0].word.reading)) })
    if !tampered.isEmpty {
        print("\n停手：學習資料裡本來不該被動的東西變了（\(tampered.joined(separator: "、"))）。")
        made.discard()
        return nil
    }
    made.newWords = newWords
    made.lexdbChanged = !newWords.isEmpty || !readingsBack.isEmpty
    made.absentBefore = absentBefore
    if modelWasAbsent {
        print("\n換檔前檢查通過（新建學習資料）。")
    } else {
        print("\n換檔前檢查通過（版本 \(adaptationVersion(bkLM + "meta.dat") ?? "?")）。")
    }
    return made
}

enum PrepareOutcome { case ready(Prepared), ended(ApplyEnd) }

func prepareUntilSwap(jobs: [Job], alsoDone: [(word: Word, job: Int)], skipped: [(Word, String)], home: String,
                              realLex: String, realLM: String, runDir: String) -> PrepareOutcome {
    var round = 0
    while true {
        round += 1
        guard let made = prepareRound(jobs: jobs, home: home, realLex: realLex, realLM: realLM, runDir: runDir) else { return .ended(.stopped) }
        if made.taught.isEmpty {
            print("\n一個都沒寫進副本的詞庫，略過換檔。")
            markPendingWordsNotWritten(runDir: runDir, skipped: skipped)
            made.discard()
            return .ended(.stopped)
        }
        let moment = lastMoment(backup: made.backup, realLex: realLex, realLM: realLM, runDir: runDir)
        if case .go = moment { return .ready(made) }
        made.discard()
        switch moment {
        case .learnedMeanwhile where round < 3:
            print("\n詞庫於準備期間有變動，以最新資料重試⋯")
        case .learnedMeanwhile:
            print("\n重試 3 次期間詞庫皆有變動，稍後再試。")
            return .ended(.userTyping)
        case .stillComposing:
            print("\n組字中（逾時 3 秒），稍後再試。")
            return .ended(.userTyping)
        case .composingWhenHeld:
            print("\n換檔前偵測到組字中，已放行按鍵，稍後再試。")
            return .ended(.userTyping)
        case .appleBehind:
            print("\n蘋果注音尚未處理完前序按鍵，已放行按鍵，稍後再試。")
            return .ended(.userTyping)
        case .flushNotSeen(let ms):
            print("\n蘋果注音 \(ms) 毫秒都沒寫完，此次不換檔。")
            return .ended(.stopped)
        case .go:
            break
        }
    }
}

func swapIn(_ p: Prepared, realLex: String, realLM: String) -> Bool {
    let fm = FileManager.default
    print("\n換進去（會重開蘋果注音一次）…")
    finishWhatFollowsWhateverComes()
    let layoutBefore = AppleZhuyinDebugLog.keyboardLayoutRightNow()
    let sourceBefore = AppleZhuyinDebugLog.inputSourceRightNow()
    let restartBegan = Date()
    let oldPids = killZhuyin()
    var swapError: String?
    let stagingModel = p.staging + "/" + UserDictionaryStore.modelInCopy
    do {
        try removeLeftoverJournals(of: realLex)
        if p.lexdbChanged { try removeLeftoverJournals(of: realLM + "/lexdb.dat") }
        try replace(p.staging + "/" + UserDictionaryStore.lexiconInHome, into: realLex)
        if p.absentBefore.contains(absentModelEntry) {
            try installModelFolder(stagingModel, at: realLM)
        } else {
            for f in ["dynamic.dat", "cache.dat"] + (p.lexdbChanged ? ["lexdb.dat"] : []) {
                let s = stagingModel + "/" + f
                if fm.fileExists(atPath: s) { try replace(s, into: realLM + "/" + f) }
            }
        }
    } catch { swapError = error.localizedDescription }
    let startedDuringSwap = killZhuyinStartedDuringSwap()
    if let e = swapError {
        let failMsg = "覆蓋失敗（\(e)），把備份放回去…"
        print(failMsg)
        writeQuietly("⚠ \(failMsg)\n", to: STDERR_FILENO)
        var killedPids = oldPids + startedDuringSwap
        do { try restore(backup: p.backup, lex: realLex, lm: realLM, killed: &killedPids) } catch {
            let msg = "⚠ 放回備份時也出錯（\(error.localizedDescription)）。"
            print(msg)
            writeQuietly(msg + "\n", to: STDERR_FILENO)
        }
        if AppleZhuyinDebugLog.waitForAppleZhuyinReady(previousPIDs: killedPids) {
            AppleZhuyinDebugLog.checkZhuyinLayoutAfterRestart(beforeLayout: layoutBefore, beforeSource: sourceBefore)
        } else {
            let msg = "⚠ 放回備份之後，蘋果注音沒有在預期時間內起來。"
            print(msg)
            writeQuietly(msg + "\n", to: STDERR_FILENO)
        }
        let back = sha(realLex) == sha(p.backup + "/" + absentLexiconEntry)
            && sha(realLM + "/dynamic.dat") == sha(p.backup + "/" + absentModelEntry + "/dynamic.dat")
        if back {
            print("已經放回備份。你的資料回到原狀。")
        } else {
            let mismatch = "⚠ 放回去之後的內容跟備份不一樣，請看一下 \(p.backup)（那一份是動手之前完整的詞庫和學習資料）。"
            print(mismatch)
            writeQuietly(mismatch + "\n", to: STDERR_FILENO)
        }
        return false
    }
    if AppleZhuyinDebugLog.waitForAppleZhuyinReady(previousPIDs: oldPids + startedDuringSwap) {
        print(restartedLine(since: restartBegan))
        AppleZhuyinDebugLog.checkZhuyinLayoutAfterRestart(beforeLayout: layoutBefore, beforeSource: sourceBefore)
    } else {
        let msg = "⚠ 蘋果注音沒有在預期時間內起來。要是打字出現怪狀況（第一個鍵變注音符號、大寫鎖定變成切大小寫），請切換一次視窗或重新開啟 Zyfixer。"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
    }
    return true
}

func recordAndReport(_ p: Prepared, jobs: [Job], alsoDone: [(word: Word, job: Int)], skipped: [(Word, String)],
                             realLex: String, runDir: String) {
    func askedResults() -> [(Job, String)] {
        guard !p.asked.isEmpty else {
            print("（複製不出問句子用的那一份副本，所以沒有問每一句現在打出什麼。詞已經照常寫進去了。）")
            return []
        }
        var got = [String](repeating: "?", count: jobs.count)
        var place = [Int?](repeating: nil, count: jobs.count)
        for line in (p.question?.output() ?? "").split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let i = Int(parts[1]), got.indices.contains(i) else { continue }
            if parts[0] == "composed" { got[i] = String(parts[2]) }
            if parts[0] == "place" { place[i] = Int(parts[2]) }
        }
        var out: [(Job, String)] = []
        for (i, (job, got)) in zip(jobs, got).enumerated() {
            let asked = question(for: job)
            let left = asked.keysBefore != nil ? asked.left + textBefore(job) : leftOf(job)
            let howTyped = asked.keysBefore != nil ? "，同一段組字裡打" : ""
            var line = "「\(job.word.word)」：在你框選的那一句（\(left.isEmpty ? "游標左邊沒有字" : "游標左邊是「\(shownLeft(left))」")\(howTyped)）蘋果打出「\(got)」"
            if got != expectedAnswer(for: job) {
                switch place[i] {
                case .some(let n) where n > 0: line += "，「\(job.word.word)」在選字視窗第 \(n) 個，挑得到"
                case .some: line += "，「\(job.word.word)」不在這一句的選字視窗裡（詞庫紀錄已經寫了）"
                case .none: line += "，「\(job.word.word)」寫在詞庫裡（這一句沒有問到它在選字視窗第幾個）"
                }
                if jobs.contains(where: { $0.keys == job.keys && $0.word.word != job.word.word && expectedAnswer(for: $0) == got }) { line += "（\(got)是同一批後來框的詞）" }
            }
            out.append((job, got))
            print(line)
        }
        if let row = p.lastCommitRow {
            let asked = (p.question?.output() ?? "").split(separator: "\n").compactMap { line -> String? in
                let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                return parts.count == 3 && parts[0] == "composed" && Int(parts[1]) == jobs.count ? String(parts[2]) : nil
            }.first
            switch asked {
            case .some(let got) where got == row.surfaceText: print("補上的最後一段：整段重打，蘋果打出的跟那一列一樣")
            case .some(let got): print("補上的最後一段：整段重打，蘋果打出的跟那一列不一樣（打出 \(got.count) 個字）")
            case nil: print("補上的最後一段：沒有問整段重打會打出什麼")
            }
        }
        return out
    }
    func markNotWritten() {
        markPendingWordsNotWritten(runDir: runDir, skipped: skipped)
    }

    let landed = sha(realLex) == sha(p.staging + "/" + UserDictionaryStore.lexiconInHome)
    if landed {
        print("詞庫檔案確認換好了。")
    } else {
        let msg = "⚠ 詞庫檔案的內容跟副本不一樣，可能沒寫成功。備份在 \(p.backup)"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
    }
    print("")
    let written = jobs.indices.filter { p.taught.contains($0) }
    let notTaught = jobs.indices.filter { !p.taught.contains($0) }
    let doneWords = written.map { jobs[$0].word } + alsoDone.filter { p.taught.contains($0.job) }.map(\.word)
    var origins: [String: [String: Any]] = [:]
    for word in doneWords {
        guard let origin = originForNewWrite(word: word.word, reading: word.reading, backup: p.backup, runDir: runDir) else { continue }
        origins[word.key] = origin.fields
        if origin.row != nil || origin.inNewWordTable {
            print("  「\(word.word)」原本就在你的詞庫裡" + (origin.row != nil ? "（有它那一列）" : "（在蘋果的新詞表）")
                  + "，之後移除它只會還原成加入之前的樣子，不會刪掉")
        }
    }
    if let why = markPendingWordsDone(runDir: runDir, words: doneWords, note: "寫進詞庫了",
                                      backup: (p.backup as NSString).lastPathComponent, extra: origins) {
        let msg = "⚠ 詞已經換進詞庫了，但是記錄寫不進去（\(why)）：下一次這幾個詞會再寫一次，「還原上次加入」也找不到這一次。備份在 \(p.backup)"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
    }
    markNotWritten()
    let writtenWords = written.map { (word: jobs[$0].word.word, reading: jobs[$0].word.reading, framed: jobs[$0].word.date) }
    let undropped = dropRemoveJobs(forWordsWritten: writtenWords, runDir: runDir)
    if !undropped.isEmpty {
        print("待移除清單裡還有 " + Array(Set(undropped.map { "「\($0.word)」" })).sorted().joined(separator: "、")
              + "（之前移除沒做成），這次又加入了，所以從待移除清單拿掉，不會之後又被刪掉。")
    }
    let pruned = BackupStore.pruneBackups(in: backupsRoot())
    if !pruned.isEmpty {
        print("（自動清理了 \(pruned.count) 份較舊的自動備份，保留最早一份與最近 \(BackupStore.defaultKeepRecent) 份。）")
    }
    let results = askedResults()
    print("\n寫進詞庫了 \(written.count) 個：" + written.map { "「\(jobs[$0].word.word)」" }.joined()
          + "。每一句挑不挑得到寫在上面。備份留在 \(p.backup)")
    for i in notTaught {
        print("  「\(jobs[i].word.word)」這一次沒寫進副本的詞庫（原因寫在上面），留著下次再寫。")
    }
    for (job, got) in results where got != expectedAnswer(for: job) {
        guard let i = jobs.firstIndex(where: { $0.keys == job.keys && $0.word.word == job.word.word }), p.taught.contains(i) else { continue }
        print("  「\(job.word.word)」在你框選的那一句，蘋果的第一個是「\(got)」，「\(job.word.word)」在選字視窗裡（位置寫在上面）")
    }
}

public enum ApplyEnd { case finished, stopped, userTyping }

final class Prepared {
    let backup: String
    let staging: String
    var asked = ""
    var question: BackgroundRun?
    var newWords: [String] = []
    var lexdbChanged = false
    var absentBefore: Set<String> = []
    var taught: Set<Int> = []
    /// The row `addLastCommitRow` put in the copy, and why it put none.
    var lastCommitRow: RawLexiconRow?
    var lastCommitNote = ""
    init(backup: String, staging: String) { self.backup = backup; self.staging = staging }
    var jobsFile: String { staging + ".jobs.json" }
    var questionsFile: String { asked + ".questions.json" }

    func removeTemporaries() {
        question?.stop()
        let fm = FileManager.default
        for path in [staging, jobsFile] { try? fm.removeItem(atPath: path) }
        if !asked.isEmpty { for path in [asked, questionsFile] { try? fm.removeItem(atPath: path) } }
    }

    func discard() {
        removeTemporaries()
        discardBackupFolder(backup)
    }
}

func discardBackupFolder(_ backup: String) {
    let parent = (backup as NSString).deletingLastPathComponent
    if parent == backupsRoot(), (backup as NSString).lastPathComponent.hasPrefix("phase2-") {
        try? FileManager.default.removeItem(atPath: backup)
    }
}

enum LastMoment { case go, learnedMeanwhile, stillComposing, composingWhenHeld, appleBehind, flushNotSeen(Int) }

/// `lexiconOnly`: the backup holds the lexicon alone (`restoreLexicon`), so only the lexicon is compared.
func lastMoment(backup: String, realLex: String, realLM: String, runDir: String, lexiconOnly: Bool = false) -> LastMoment {
    if !waitUntilNotComposing(limit: 3, runDir: runDir) { return .stillComposing }
    if case .notSeen(let ms) = ZhuyinFlush.flushAndWait() { return .flushNotSeen(ms) }
    let same = lexiconOnly
        ? FileManager.default.contents(atPath: realLex) == FileManager.default.contents(atPath: backup + "/" + UserDictionaryStore.lexiconInBackup)
        : sameLearning(backup: backup, realLex: realLex, realLM: realLM)
    if !same { return .learnedMeanwhile }
    switch checkWithKeysHeld(runDir: runDir) {
    case .go: return .go
    case .composing: return .composingWhenHeld
    case .appleBehind: return .appleBehind
    }
}

enum HeldCheck { case go, composing, appleBehind }

func checkWithKeysHeld(runDir: String) -> HeldCheck {
    KeyCheckHold.begin()
    defer { KeyCheckHold.end() }
    let sync = ComposingSync.ask(runDir: runDir)
    if sync == .noAnswer {
        print("（抓字程式 \(Int(ComposingSync.writerWaitLimit * 1000)) 毫秒內沒有回報讀到哪，照它現有的組字狀態判斷。）")
    }
    if sync == .gaveUp { return .appleBehind }
    if composingNow(runDir: runDir) { return .composing }
    KeyHold.begin()
    return .go
}

public func composingNow(runDir: String) -> Bool {
    if collectorReportsComposing(runDir: runDir) { return true }
    guard TapPermission.canInstallTapsRecently() else { return false }
    guard let snap = TextReader.read(timeout: 0.3, retryOnce: true) else {
        writeQuietly("⚠ 無法讀取輸入框狀態（逾時或失敗），保守視為仍在組字中。\n", to: STDERR_FILENO)
        return true
    }
    return snap.isComposing
}

func waitUntilNotComposing(limit: TimeInterval, runDir: String) -> Bool {
    let start = Date()
    while composingNow(runDir: runDir) {
        if Date().timeIntervalSince(start) >= limit { return false }
        Thread.sleep(forTimeInterval: 0.2)
    }
    return true
}

func sameLearning(backup: String, realLex: String, realLM: String) -> Bool {
    let fm = FileManager.default
    let bkLM = backup + "/" + UserDictionaryStore.modelInBackup + "/"
    return [(realLex, backup + "/" + UserDictionaryStore.lexiconInBackup),
            (realLM + "/dynamic.dat", bkLM + "dynamic.dat"),
            (realLM + "/lexdb.dat", bkLM + "lexdb.dat")]
        .allSatisfy { fm.contents(atPath: $0.0) == fm.contents(atPath: $0.1) }
}
