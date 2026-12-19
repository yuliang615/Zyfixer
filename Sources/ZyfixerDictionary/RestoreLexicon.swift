import Foundation
import ZyfixerCore
import ZyfixerApple

/// Before a write's words are taught on its copy: puts back and raises the words still in 已加入的詞 (`planKeepAlive`),
/// so the words framed now are written after them with the newest Seeds. When it fails the copy stays as it was and the
/// write goes on: the words the user just framed come first.
func keepAliveBeforeTeaching(stagingLexicon: String, runDir: String) {
    guard FileManager.default.fileExists(atPath: stagingLexicon) else { return }
    switch keepAddedWordsAlive(lexicon: stagingLexicon, words: activeWrittenWords(runDir: runDir)) {
    case .success(let plan) where !plan.isEmpty:
        print("  已加入的詞：" + describeKeepAlive(plan))
    case .success:
        break
    case .failure(let e):
        print("  （已加入的詞這次沒有補回：\(e.localizedDescription)；照常寫這次框的詞）")
    }
}

/// `--restore-lexicon`: after Apple cut its lexicon, puts back the rows of the words still in 已加入的詞 and moves the
/// ones past the newest rows to the top, on a copy of the lexicon alone, and swaps that copy in. The learning data
/// (zh_Hant-dynamic.lm) is never touched, nothing is recorded as a write, and "還原上次加入" stays as it was.
@discardableResult
public func restoreLexicon(runDir: String, dryRun: Bool) -> ApplyEnd {
    setvbuf(stdout, nil, _IOLBF, 0)
    let home = ZhuyinEngineBridge.realHomeDirectory()
    let realLex = (home as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
    let realLM = (home as NSString).appendingPathComponent(UserDictionaryStore.modelInContainer)
    let words = activeWrittenWords(runDir: runDir)
    print("已加入的詞（扣掉撤回、移除過和等著移除的）一共 \(words.count) 個。")
    if dryRun {
        print(words.map { "「\($0.word)」" }.joined(separator: "、"))
        print("（--dry-run，到這裡停：沒有讀詞庫，也沒有碰你的資料）")
        return .finished
    }
    guard FileManager.default.fileExists(atPath: realLex) else { print("這個帳號還沒有詞庫，不用補。"); return .finished }
    guard let rows = lexiconWordRows(realLex) else { print("讀不出詞庫，這次不補。"); return .stopped }
    let due = planKeepAlive(rows: rows, words: words)
    guard !due.isEmpty else {
        print("已加入的詞都還在詞庫裡，也都在最新 \(keepAliveNewestRows) 列之內，不用補。")
        return .finished
    }
    print(describeKeepAlive(due) + "。")
    guard flushBeforeCopying() else { return .stopped }

    var prepared: Prepared?
    for round in 1...3 {
        let made: Prepared
        switch prepareRestoreRound(words: words, home: home, realLex: realLex, realLM: realLM, runDir: runDir) {
        case .failed: return .stopped
        case .nothingToDo:
            print("同步之後再看，已加入的詞都還在，不用補。")
            return .finished
        case .ready(let p): made = p
        }
        let moment = lastMoment(backup: made.backup, realLex: realLex, realLM: realLM, runDir: runDir, lexiconOnly: true)
        if case .go = moment {
            prepared = made
            break
        }
        made.discard()
        switch moment {
        case .learnedMeanwhile where round < 3:
            print("\n詞庫於準備期間有變動，以最新資料重試⋯")
        case .learnedMeanwhile, .stillComposing, .composingWhenHeld, .appleBehind:
            print("\n正在打字，稍後再補。")
            return .userTyping
        case .flushNotSeen(let ms):
            print("\n蘋果注音 \(ms) 毫秒都沒寫完，此次不換檔。")
            return .stopped
        case .go:
            break
        }
    }
    guard let p = prepared else { return .userTyping }
    defer { p.removeTemporaries() }
    defer { KeyHold.end() }
    guard swapInLexicon(p, realLex: realLex) else { return .stopped }
    let landed = sha(realLex) == sha(p.staging + "/" + UserDictionaryStore.lexiconInHome)
    print(landed ? "詞庫檔案確認換好了。" : "⚠ 詞庫檔案的內容跟副本不一樣，可能沒換成功。備份在 \(p.backup)")
    BackupStore.pruneBackups(in: backupsRoot())
    return .finished
}

enum RestoreRound { case ready(Prepared), nothingToDo, failed }

/// Backs up the lexicon alone (`phase2-restore-…`), keeps the added words alive on a copy of it, puts in the last
/// commit's row the swap would lose (`addLastCommitRow`), and checks the copy against the backup.
func prepareRestoreRound(words: [ActiveWord], home: String, realLex: String, realLM: String, runDir: String) -> RestoreRound {
    let fm = FileManager.default
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        .replacingOccurrences(of: "-", with: "")
    var backup = (BackupStore.defaultRoot(realHome: home) as NSString)
        .appendingPathComponent("phase2-restore-\(stamp)-\(Int(Date().timeIntervalSince1970))")
    if fm.fileExists(atPath: backup) {
        var n = 2
        while fm.fileExists(atPath: "\(backup)-\(n)") { n += 1 }
        backup += "-\(n)"
    }
    let backupLex = backup + "/" + UserDictionaryStore.lexiconInBackup
    do {
        try fm.createDirectory(atPath: (backupLex as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.copyItem(atPath: realLex, toPath: backupLex)
    } catch {
        discardBackupFolder(backup)
        print("備份詞庫失敗，所以什麼都不做：\(error.localizedDescription)")
        return .failed
    }
    print("備份好了（只有詞庫）：\(backup)")
    let made: Prepared
    do { made = Prepared(backup: backup, staging: try makeCopy(named: "staging-restore", from: backup, lex: realLex, lm: realLM)) } catch {
        discardBackupFolder(backup)
        print("從備份複製不出副本（\(error.localizedDescription)）。")
        return .failed
    }
    let stagingLex = made.staging + "/" + UserDictionaryStore.lexiconInHome
    let plan: KeepAlivePlan
    switch keepAddedWordsAlive(lexicon: stagingLex, words: words) {
    case .failure(let e):
        print("副本的詞庫改不了（\(e.localizedDescription)），這次不補。")
        made.discard()
        return .failed
    case .success(let done) where done.isEmpty:
        made.discard()
        return .nothingToDo
    case .success(let done):
        plan = done
    }
    addLastCommitRow(made, jobs: [], runDir: runDir)
    if made.lastCommitRow == nil { print("  （最後上字那一段沒有另外補詞庫列：\(made.lastCommitNote)）") }
    let problems = checkKeepAliveCopyBeforeSwap(backupLexicon: backupLex, stagingLexicon: stagingLex, plan: plan,
                                                lastCommitRow: made.lastCommitRow)
    guard problems.isEmpty else {
        print("停手：副本的詞庫跟備份比，有不該變的地方（\(problems.joined(separator: "、"))），所以不換。")
        made.discard()
        return .failed
    }
    print("換檔前檢查通過：原本的列都在，只多了補回的列、只改了要移的列的學習順序"
          + (made.lastCommitRow != nil ? "，另外補上最後上字那一段" : "") + "。")
    return .ready(made)
}

/// Swaps only the lexicon in, the way `swapIn` does (Apple Zhuyin ended around the swap and waited for). When the swap
/// fails only the backup's lexicon goes back: this backup holds nothing else, and the learning data is never touched.
func swapInLexicon(_ p: Prepared, realLex: String) -> Bool {
    print("\n換進去（只換詞庫，會重開蘋果注音一次）…")
    finishWhatFollowsWhateverComes()
    let layoutBefore = AppleZhuyinDebugLog.keyboardLayoutRightNow()
    let sourceBefore = AppleZhuyinDebugLog.inputSourceRightNow()
    let restartBegan = Date()
    var killed = killZhuyin()
    let backupLex = p.backup + "/" + UserDictionaryStore.lexiconInBackup
    var swapError: String?
    do {
        try removeLeftoverJournals(of: realLex)
        try replace(p.staging + "/" + UserDictionaryStore.lexiconInHome, into: realLex)
    } catch { swapError = error.localizedDescription }
    killed += killZhuyinStartedDuringSwap()
    if let e = swapError {
        let msg = "⚠ 覆蓋失敗（\(e)），把備份的詞庫放回去…"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
        do {
            try removeLeftoverJournals(of: realLex)
            try replace(backupLex, into: realLex)
        } catch {
            let again = "⚠ 放回備份的詞庫時也出錯（\(error.localizedDescription)）。"
            print(again)
            writeQuietly(again + "\n", to: STDERR_FILENO)
        }
        killed += killZhuyinStartedDuringSwap()
    }
    if AppleZhuyinDebugLog.waitForAppleZhuyinReady(previousPIDs: killed) {
        print(restartedLine(since: restartBegan))
        AppleZhuyinDebugLog.checkZhuyinLayoutAfterRestart(beforeLayout: layoutBefore, beforeSource: sourceBefore)
    } else {
        let msg = "⚠ 蘋果注音沒有在預期時間內起來。要是打字出現怪狀況（第一個鍵變注音符號、大寫鎖定變成切大小寫），請切換一次視窗或重新開啟 Zyfixer。"
        print(msg)
        writeQuietly(msg + "\n", to: STDERR_FILENO)
    }
    guard swapError == nil else {
        if sha(realLex) == sha(backupLex) {
            print("已經放回備份的詞庫。你的詞庫回到原狀。")
        } else {
            let mismatch = "⚠ 放回去之後的詞庫跟備份不一樣，請看一下 \(p.backup)（那一份是動手之前完整的詞庫）。"
            print(mismatch)
            writeQuietly(mismatch + "\n", to: STDERR_FILENO)
        }
        return false
    }
    return true
}
