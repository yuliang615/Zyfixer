import Foundation
import SQLite3
import ZyfixerCore
import ZyfixerApple

public func undoLastApply(runDir: String, dryRun: Bool) {
    let home = ZhuyinEngineBridge.realHomeDirectory()
    let realLex = (home as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
    let realLM = (home as NSString)
        .appendingPathComponent(UserDictionaryStore.modelInContainer)
    func result(_ kind: String, _ sentence: String, backup: String = "", writeTime: Date? = nil) {
        guard !dryRun else { return }
        Phase2ResultFile.write(UndoResultFile(ended: Phase2ResultFile.now, kind: kind, sentence: sentence, backup: backup,
                                              writeTime: writeTime.map { Double(Int($0.timeIntervalSince1970)) }),
                               to: (runDir as NSString).appendingPathComponent("撤回結果.txt"))
    }

    guard let last = lastUndoableWrite(runDir: runDir),
          let backup = resolveBackupFolder(last.backup) else {
        if let latest = latestWriteInEffect(runDir: runDir) {
            print("備份（\(latest.backup)）不存在，無法還原。")
            result("failed", "備份不存在，無法還原。", backup: latest.backup, writeTime: latest.when); return
        }
        print("沒有可還原的紀錄。")
        result("none", "沒有可還原的紀錄。"); return
    }
    let newest = last.backup
    guard backupIsComplete(backup) else {
        print("備份（\(newest)）不完整，取消還原。")
        result("failed", "備份不完整，取消還原。", backup: newest, writeTime: last.when); return
    }
    let f = DateFormatter(); f.dateFormat = "M 月 d 日 HH:mm:ss"
    print("要撤回的是這一次：\(f.string(from: last.when))（備份在 \(backup)）")

    let flushed = ZhuyinFlush.flushAndWait()
    print(ZhuyinFlush.describe(flushed))
    if case .notSeen = flushed {
        print("蘋果注音沒有把學到的寫回硬碟，硬碟上的不是最新的，這次不還原。")
        result("noFlush", "蘋果注音沒有把學到的寫回硬碟，這次不還原。", backup: newest, writeTime: last.when); return
    }

    let fm = FileManager.default
    let staged = (NSTemporaryDirectory() as NSString).appendingPathComponent("zyfixer-undo-\(getpid())-\(Int(Date().timeIntervalSince1970))")
    defer { try? fm.removeItem(atPath: staged) }
    var restoreFrom = backup
    var currentRows: Set<Data>?
    switch lexiconRowKeys(realLex) {
    case .missing:
        currentRows = nil
    case .rows(let rows):
        // rows this write took out itself (dropBlockingRows) come back with the backup
        currentRows = rows.union(droppedRowKeys(backup: backup))
    case .failed(let why):
        print("讀不出你現在的詞庫（\(why)），比對不出那一次之後拿掉了哪些詞，這次不還原。")
        result("busy", "讀不出現在的詞庫，這次不還原。", backup: newest, writeTime: last.when); return
    }
    if let current = currentRows {
        do { try fm.copyItem(atPath: backup, toPath: staged) } catch {
            print("複製不出那一份備份（\(error.localizedDescription)），這次不還原。")
            result("stopped", "複製不出備份，這次不還原。", backup: newest, writeTime: last.when); return
        }
        let stagedLex = staged + "/" + UserDictionaryStore.lexiconInBackup
        if !fm.fileExists(atPath: stagedLex) {
            restoreFrom = staged
        } else if let again = deleteRows(notIn: current, lexicon: stagedLex) {
            restoreFrom = staged
            if !again.isEmpty {
                print("那一次加入之後從詞庫拿掉的詞，放回備份之後一樣拿掉：" + again.map { "「\($0)」" }.joined(separator: "、"))
            }
        } else {
            print("比對不出那一次之後從詞庫拿掉了哪些詞，這次不還原。")
            result("stopped", "比對不出那一次之後拿掉的詞，這次不還原。", backup: newest, writeTime: last.when); return
        }
    }
    if restoreFrom == staged {
        switch carryLexdbMarks(from: realLM + "/lexdb.dat", into: staged + "/" + UserDictionaryStore.modelInBackup + "/lexdb.dat") {
        case .success(let words) where !words.isEmpty:
            print("那一次加入之後移除的新詞，放回備份之後選字視窗一樣不列出：" + words.map { "「\($0)」" }.joined(separator: "、"))
        case .success:
            break
        case .failure(let e):
            // Same as the lexicon above: without knowing which new words were removed since, putting the backup back
            // would bring them back to the candidate window.
            print("讀不出新詞表裡哪些詞移除過（\(e.why)），比對不出那一次之後移除了哪些新詞，這次不還原。")
            result("busy", "讀不出現在的新詞表，這次不還原。", backup: newest, writeTime: last.when); return
        }
    }
    let bkLex = restoreFrom + "/" + UserDictionaryStore.lexiconInBackup
    let bkLM = restoreFrom + "/" + UserDictionaryStore.modelInBackup

    if sha(realLex) == sha(bkLex), sha(realLM + "/dynamic.dat") == sha(bkLM + "/dynamic.dat") {
        print("你現在的詞庫和學習資料跟那一份備份一模一樣，已經是撤回後的狀態了，所以不動（也不重開輸入法）。")
        if !dryRun { noteUndone(runDir: runDir, backups: [newest]) }
        result("done", "", backup: newest, writeTime: last.when)
        return
    }
    print("現在的詞庫 \(sha(realLex))　→ 要放回去的 \(sha(bkLex))")

    if let a = tokensTyped(realLM + "/meta.dat"), let b = tokensTyped(bkLM + "/meta.dat"), a > b {
        print("（那一次之後你打的大約 \(a - b) 個詞，蘋果注音學到的也一起回到那一刻。）")
    }

    if dryRun {
        print("（--dry-run，所以什麼都沒有動。）"); return
    }

    if !waitUntilNotComposing(limit: 3, runDir: runDir) {
        print("組字中，稍後自動還原。")
        result("composing", "正在打字，上字後將自動還原。")
        return
    }
    let layoutBefore = AppleZhuyinDebugLog.keyboardLayoutRightNow()
    let sourceBefore = AppleZhuyinDebugLog.inputSourceRightNow()
    if checkWithKeysHeld(runDir: runDir) != .go {
        print("組字中或前序按鍵未完成，稍後自動還原。")
        result("composing", "正在打字，上字後將自動還原。")
        return
    }
    defer { KeyHold.end() }
    let safety: String
    do { safety = try backUpBeforeUndo(home: home, lex: realLex, lm: realLM) } catch {
        print("撤回前備份現在的詞庫和學習資料失敗（\(error.localizedDescription)），這次不還原。")
        result("stopped", "撤回前備份失敗，這次不還原。", backup: newest, writeTime: last.when); return
    }
    print("撤回前先把現在的詞庫和學習資料備份到 \(safety)。")
    var oldPids = AppleZhuyinDebugLog.appleZhuyinPIDs()
    print("放回備份（會重開蘋果注音一次，大約零點二秒沒有輸入法）⋯⋯")
    let restartBegan = Date()
    var restoreError: String?
    do { try restore(backup: restoreFrom, lex: realLex, lm: realLM, killed: &oldPids) } catch {
        restoreError = error.localizedDescription
        let msg = "⚠ 放回備份時出錯（\(error.localizedDescription)），改把撤回前的那一份放回去⋯⋯"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
        do { try restore(backup: safety, lex: realLex, lm: realLM, killed: &oldPids) } catch {
            let again = "⚠ 撤回前的那一份也放不回去（\(error.localizedDescription)）。"
            print(again)
            writeQuietly(again + "\n", to: STDERR_FILENO)
        }
    }
    if AppleZhuyinDebugLog.waitForAppleZhuyinReady(previousPIDs: oldPids) {
        print(restartedLine(since: restartBegan))
        AppleZhuyinDebugLog.checkZhuyinLayoutAfterRestart(beforeLayout: layoutBefore, beforeSource: sourceBefore)
    } else {
        let msg = "⚠ 蘋果注音沒有自己回來。請切換一次視窗或重新開啟 Zyfixer。"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
    }
    if let why = restoreError {
        let back = sha(realLex) == sha(safety + "/" + absentLexiconEntry)
            && sha(realLM + "/dynamic.dat") == sha(safety + "/" + absentModelEntry + "/dynamic.dat")
        print(back ? "已經回到撤回前的狀態，詞庫和學習資料沒有變。" : "⚠ 現在的內容跟撤回前也不一樣，請看一下 \(safety)。")
        result("stopped", "放回備份時出錯（\(why)），" + (back ? "已經回到撤回前的狀態。" : "請看一下 \(safety)。"),
               backup: newest, writeTime: last.when)
        return
    }

    let ok = sha(realLex) == sha(bkLex) && sha(realLM + "/dynamic.dat") == sha(bkLM + "/dynamic.dat")
    print(ok ? "放回去了，詞庫和學習資料都跟那一次動手之前一模一樣。"
             : "⚠ 放回去之後的內容跟備份不一樣，請看一下 \(backup)。")
    if ok { noteUndone(runDir: runDir, backups: [newest]) }
    result(ok ? "done" : "stopped", ok ? "" : "放回去之後的內容跟備份不一樣，請看一下 \(backup)。", backup: newest, writeTime: last.when)

    print("")
    print("那幾個詞在記錄裡還標著「已經處理過」，所以不會自動再寫一次。")
}

func noteUndone(runDir: String, backups: [String]) {
    for backup in backups {
        let r = markWriteUndone(runDir: runDir, backup: backup)
        if r.stillOnOffer {
            print("⚠ 已經放回去了，但是「撤回過」這件事記不下來（run/撤回過的備份.txt：\(r.listProblem!)；備份資料夾裡：\(r.markProblem!)）："
                  + "選單和視窗還會顯示可以還原這一次，不要再按，再按會把同一份備份再放回去一次、蓋掉這之後蘋果注音學到的。")
        } else if let why = r.listProblem {
            print("（「撤回過」沒有記進 run/撤回過的備份.txt（\(why)）；"
                  + (r.folderGone ? "那一次的備份資料夾已經不在了，本來就不會再提供還原它。）"
                                  : "已經記在那份備份資料夾裡，選單和視窗不會再提供還原這一次。）"))
        } else if let why = r.markProblem {
            print("（備份資料夾裡「撤回過」的記號沒寫進去（\(why)）；已經記在 run/撤回過的備份.txt，不會再提供還原這一次。）")
        }
    }
}

@discardableResult
public func removeWords(runDir: String, dryRun: Bool) -> ApplyEnd {
    setvbuf(stdout, nil, _IOLBF, 0)
    let fm = FileManager.default
    let reqPath = (runDir as NSString).appendingPathComponent(Phase2Files.removeRequest)
    let resultPath = (runDir as NSString).appendingPathComponent(Phase2Files.removeResult)
    func writeResult(_ kind: String, _ sentence: String, removedKeys: [String] = [], reason: String? = nil) {
        guard !dryRun else { return }
        Phase2ResultFile.write(
            RemoveResultFile(ended: Phase2ResultFile.now, kind: kind, sentence: sentence, removedKeys: removedKeys, reason: reason),
            to: resultPath
        )
    }
    func writeFailed(_ reason: String, _ sentence: String? = nil) {
        writeResult("failed", sentence ?? "\(reason)，稍後將自動重試。", reason: reason)
    }

    let jobsNow: [RemoveWordJob]? = RunFileLock.with(reqPath) {
        guard let data = fm.contents(atPath: reqPath),
              let jobs = try? JSONDecoder().decode([RemoveWordJob].self, from: data), !jobs.isEmpty else {
            try? fm.removeItem(atPath: reqPath)
            return nil
        }
        return jobs
    }
    guard let jobs = jobsNow else {
        print("沒有待移除的詞。")
        writeResult("done", "沒有待移除的詞。")
        return .finished
    }
    let home = ZhuyinEngineBridge.realHomeDirectory()
    let realLex = (home as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
    let realLM = (home as NSString).appendingPathComponent(UserDictionaryStore.modelInContainer)

    print("準備從蘋果注音詞庫移除 \(jobs.distinctWordCount) 個詞：" + jobs.map { "「\($0.word)」" }.joined(separator: "、"))
    if dryRun { print("（--dry-run，到這裡停，沒有碰你的資料）"); return .finished }
    guard flushBeforeCopying() else {
        writeFailed("注音詞庫無回應")
        return .stopped
    }

    func normalizedSyllables(for job: RemoveWordJob) -> [String] { toneMarkedSyllables(job.reading) }

    // A word the user already had before Zyfixer wrote it goes back to how it was, instead of being deleted.
    let records = handledRecords(runDir: runDir)
    var originOfPair: [String: WriteOrigin] = [:]
    for job in jobs {
        guard let index = job.key.split(separator: "\u{1}", omittingEmptySubsequences: false).last.flatMap({ Int($0) }),
              records.indices.contains(index), records[index]["詞"] as? String == job.word,
              let origin = writeOrigin(at: index, in: records) else { continue }
        let pair = WordPair.key(word: job.word, reading: job.reading)
        if originOfPair[pair].map({ $0.row == nil && !$0.inNewWordTable }) ?? true { originOfPair[pair] = origin }
    }

    func prepareRemoveRound() -> Prepared? {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
            .replacingOccurrences(of: "-", with: "")
        let backupRoot = BackupStore.defaultRoot(realHome: home)
        var backup = (backupRoot as NSString).appendingPathComponent("phase2-remove-\(stamp)-\(Int(Date().timeIntervalSince1970))")
        if fm.fileExists(atPath: backup) {
            var n = 2
            while fm.fileExists(atPath: "\(backup)-\(n)") { n += 1 }
            backup += "-\(n)"
        }
        do {
            try copyLearning(lex: realLex, lm: realLM, into: backup)
        } catch {
            let msg = "備份失敗（\(error.localizedDescription)），未進行移除。"
            print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
            writeFailed("備份失敗")
            return nil
        }
        print("備份好了：\(backup)")
        let absentBefore = absentInBackup(backup)
        let made: Prepared
        do {
            made = Prepared(backup: backup, staging: try makeCopy(named: "staging-remove", from: backup, lex: realLex, lm: realLM))
        } catch {
            let msg = "從備份複製不出副本（\(error.localizedDescription)），所以什麼都不做。"
            print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
            discardBackupFolder(backup)
            writeFailed("無法建立暫存副本")
            return nil
        }
        let stagingLex = (made.staging as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
        let stagingLexdb = made.staging + "/" + UserDictionaryStore.modelInCopy + "/lexdb.dat"
        let keep = zyfixerWrittenRowKeys(runDir: runDir)
        var carriersRemoved = 0
        for job in jobs {
            let syllables = normalizedSyllables(for: job)
            let origin = originOfPair[WordPair.key(word: job.word, reading: job.reading)]
            if origin?.inNewWordTable == true || origin?.row != nil {
                var restored = 0
                if let row = origin?.row, !syllables.isEmpty {
                    guard let n = restoreLexiconRow(lexicon: stagingLex, reading: syllables, word: job.word, to: row) else {
                        let msg = "副本裡的詞庫改不回「\(job.word)」原本那一列，所以什麼都不做；詞彙維持保留，稍後自動再試。"
                        print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
                        writeFailed("更新詞庫失敗")
                        made.discard()
                        return nil
                    }
                    restored = n
                } else if !syllables.isEmpty {
                    restored = -removeLearnedRows(lexicon: stagingLex, reading: syllables, word: job.word)
                }
                print("── 移除「\(job.word)」：它在加入之前就在你的詞庫裡，"
                      + (restored > 0 ? "詞庫那一列還原成加入之前的樣子" : restored < 0 ? "刪掉加入時多出來的詞庫列 \(-restored) 筆" : "詞庫裡沒有要還原的列")
                      + (origin?.inNewWordTable == true ? "，蘋果新詞表裡的它照原樣留著" : "") + "；學習次數不動")
                if origin?.inNewWordTable == true { continue }
                switch blankLexdbReading(lexdb: stagingLexdb, word: job.word, syllables: syllables) {
                case .success(let token?):
                    made.lexdbChanged = true
                    print("   蘋果語言模型新詞表裡它那一列（詞號 \(token)）是這次加入才有的，注音改成「*」")
                case .success(nil):
                    break
                case .failure(let e):
                    let msg = "改不了副本裡蘋果語言模型的新詞表（\(e.why)），所以什麼都不做；詞彙維持保留，稍後自動再試。"
                    print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
                    writeFailed("更新詞庫失敗")
                    made.discard()
                    return nil
                }
                continue
            }
            let deletedRows = removeLearnedRows(lexicon: stagingLex, reading: syllables.isEmpty ? nil : syllables, word: job.word)
            let marked: Int64?, isNewWord: Bool
            switch blankLexdbReading(lexdb: stagingLexdb, word: job.word, syllables: syllables)
                .flatMap({ token in lexdbHasWord(stagingLexdb, word: job.word).map { (token, $0) } }) {
            case .success(let (token, has)):
                (marked, isNewWord) = (token, has)
            case .failure(let e):
                let msg = "改不了副本裡蘋果語言模型的新詞表（\(e.why)），所以什麼都不做；詞彙維持保留，稍後自動再試。"
                print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
                writeFailed("更新詞庫失敗")
                made.discard()
                return nil
            }
            var carriers: [String] = []
            var unknown = 0
            if isNewWord {
                guard let rows = lexiconRows(stagingLex) ?? (fm.fileExists(atPath: stagingLex) ? nil : []) else {
                    let msg = "讀不出副本裡的詞庫，找不到含「\(job.word)」的詞庫列，所以什麼都不做；詞彙維持保留，稍後自動再試。"
                    print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
                    writeFailed("更新詞庫失敗")
                    made.discard()
                    return nil
                }
                for row in rowsCarrying(job.word, syllables: syllables, in: rows, keep: keep)
                where removeLearnedRows(lexicon: stagingLex, reading: [row.reading], word: row.surface) > 0 {
                    carriers.append(row.surface)
                }
                if !syllables.isEmpty { unknown = rowsWithUnknownSyllables(job.word, in: rows) }
            }
            carriersRemoved += carriers.count
            var alsoLonger = carriers.isEmpty ? "" : "；另外刪掉蘋果自己記的、含「\(job.word)」的詞庫列 \(carriers.count) 列："
                + carriers.map { "「\($0)」" }.joined(separator: "、")
            if unknown > 0 { alsoLonger += "；有 \(unknown) 列字裡有「\(job.word)」但分不出每個字的注音，沒有動" }
            if let token = marked {
                made.lexdbChanged = true
                print("── 移除「\(job.word)」：刪除詞庫列 \(deletedRows) 筆，蘋果語言模型新詞表裡它那一列（詞號 \(token)）的注音改成「*」，"
                      + "選字視窗不再列出它；詞號留著不讓新詞拿去，學習次數不動" + alsoLonger)
            } else {
                print("── 移除「\(job.word)」：刪除詞庫列 \(deletedRows) 筆（保留學習次數）" + alsoLonger)
            }
        }
        let tampered = checkRemoveCopyBeforeSwap(backup: made.backup, staging: made.staging,
                                                 removed: jobs.map { ($0.word, normalizedSyllables(for: $0)) }, keep: keep)
        if !tampered.isEmpty {
            let msg = "換進去之前的檢查發現副本裡不該變的東西變了（\(tampered.joined(separator: "、"))），所以不換；詞彙維持保留。"
            print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
            writeFailed("詞庫驗證未通過")
            made.discard()
            return nil
        }
        print("換進去之前的檢查：只少了要移除的詞庫列" + (carriersRemoved > 0 ? "和含它們的詞庫列" : "")
              + (made.lexdbChanged ? "、新詞表只有要移除的詞注音變成「*」、詞號一個都沒少" : "")
              + "，學習次數和其他檔案跟備份一樣。")
        made.absentBefore = absentBefore
        return made
    }

    var prepared: Prepared?
    for round in 1...3 {
        guard let made = prepareRemoveRound() else { return .stopped }
        let moment = lastMoment(backup: made.backup, realLex: realLex, realLM: realLM, runDir: runDir)
        if case .go = moment {
            prepared = made
            break
        }
        made.discard()
        switch moment {
        case .learnedMeanwhile where round < 3:
            print("換進去之前發現詞庫或學習資料變了（你又打了字，或蘋果注音更新了詞庫裡的時間記錄），用最新資料重做一次⋯⋯")
        case .learnedMeanwhile, .stillComposing, .composingWhenHeld, .appleBehind:
            let msg = "正在打字，上字後將自動移除。"
            print(msg)
            writeResult("composing", msg)
            return .userTyping
        case .flushNotSeen(let ms):
            let msg = "蘋果注音 \(ms) 毫秒內沒有寫回，這一次先不換檔。"
            print(msg); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
            writeFailed("注音詞庫無回應")
            return .stopped
        case .go:
            break
        }
    }
    guard let p = prepared else {
        writeResult("composing", "正在打字，上字後將自動移除。")
        return .userTyping
    }
    defer { p.removeTemporaries() }
    defer { KeyHold.end() }

    guard swapIn(p, realLex: realLex, realLM: realLM) else {
        writeFailed("更新詞庫失敗")
        return .stopped
    }

    let removedFile = (runDir as NSString).appendingPathComponent(Phase2Files.removedHistory)
    var existing = (try? String(contentsOfFile: removedFile, encoding: .utf8)) ?? ""
    if !existing.isEmpty && !existing.hasSuffix("\n") { existing += "\n" }
    for job in jobs { existing += job.key + "\n" }
    do {
        try existing.write(toFile: removedFile, atomically: true, encoding: .utf8)
    } catch {
        let msg = "詞庫已移除，但寫入紀錄檔失敗（\(error.localizedDescription)）。"
        print("⚠ \(msg)"); writeQuietly("⚠ \(msg)\n", to: STDERR_FILENO)
        writeFailed("紀錄更新失敗", "已從詞庫移除，但紀錄更新失敗，稍後將自動重試。")
        return .stopped
    }
    dropRemoveJobs(keys: Set(jobs.map(\.key)), runDir: runDir)
    markWritesWithEveryWordRemoved(removed: Set(existing.split(separator: "\n").map(String.init)), runDir: runDir)
    _ = BackupStore.pruneBackups(in: backupsRoot())
    writeResult("done", "已移除 \(jobs.distinctWordCount) 個詞。", removedKeys: jobs.map(\.key))
    print("已從蘋果注音詞庫移除 \(jobs.distinctWordCount) 個詞。")
    return .finished
}

func runSelf(_ args: [String], environment extra: [String: String] = [:]) -> String {
    let p = Process()
    p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    p.arguments = args
    if !extra.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(extra) { _, new in new } }
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch {
        print("  ⚠ 叫不起這支程式自己（\(error.localizedDescription)），下面的結果不可信")
        return ""
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

func markWritesWithEveryWordRemoved(removed: Set<String>, runDir: String) {
    var byBackup: [String: [String]] = [:]
    for (i, o) in handledRecords(runDir: runDir).enumerated() {
        guard o["結果"] as? String == "寫進詞庫了", let b = o["備份"] as? String, let w = o["詞"] as? String else { continue }
        byBackup[b, default: []].append(((o["時間"] as? String) ?? "") + "\u{1}" + w + "\u{1}" + "\(i)")
    }
    let undone = undoneBackupList(runDir: runDir)
    for (backup, keys) in byBackup.sorted(by: { $0.key < $1.key })
    where keys.allSatisfy(removed.contains) && !writeWasUndone(backup, listed: undone) {
        let r = markWriteUndone(runDir: runDir, backup: backup)
        print("那一次加入（備份 \(backup)）的 \(keys.count) 個詞都已經移除，「還原上次加入」不再指向它。"
              + (r.stillOnOffer ? "（但記不下來：\(r.listProblem ?? "")；\(r.markProblem ?? "")）" : ""))
    }
}
