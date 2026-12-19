import Cocoa
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI
import ZyfixerTracker

final class Phase2Loop {
    let projectDir: String
    let runDir: String
    let retryGap = 15
    let start: Int

    private let runningTools = RunningTools()
    private let wakeSignal = LoopWakeSignal()
    private var engine: Process?
    private var lastTry: Double?
    private var nextAutoRetryAt: Double = 0
    private var postAddUndo: PostAddUndo?
    private var tapPermissionWatch: TapPermissionWatch?
    private let undoLabelLock = NSLock()
    private var escUndoLabel: String?
    private var waitingForCommit = false
    private var addAllRequested = false
    private var undoRequested: (fromEsc: Bool, label: String)?
    private var undoBusyRetried = false
    private var removeRequested = false
    private var lastAddedRecords: [PendingWord] = []
    private var removeLabel: String?
    private var removeFailLabel: String?
    private var loopQueuedRemoveKeys: Set<String> = []
    private var fallbackUndoBackup: String?
    private var lastActionTry: Double?
    private var lastFailureNote: String?
    private var retryStop = ApplyRetryStop()
    private var removeRetryStop = ApplyRetryStop()
    private var undoRetryStop = ApplyRetryStop()
    private var lastRemoveFailureNote: String?
    private var nextActionAt: Double = 0
    private var cleaned = false
    private let cleanupLock = NSLock()
    private var folderWatch: DispatchSourceFileSystemObject?
    private var lexiconRestore = LexiconRestoreState()

    var onStarted: (() -> Void)?
    private(set) var started = false
    private(set) var startProblem: String?
    private(set) var otherCollectorRunning = false
    private(set) var lastEngineLines: [String] = []

    init(projectDir: String, runDir: String) {
        self.projectDir = projectDir
        self.runDir = runDir
        start = Int(Date().timeIntervalSince1970)
    }

    private func file(_ name: String) -> String { (runDir as NSString).appendingPathComponent(name) }
    private var applyOutput: String { file("phase2-套用輸出.txt") }
    private var engineErrors: String { (projectDir as NSString).appendingPathComponent("run/engine.err") }
    private var oldRemindersFile: String { (projectDir as NSString).appendingPathComponent("run/上次關掉時的提醒.txt") }
    private let takenCommandFile = "phase2-指令.讀取中.txt"

    private func say(_ text: String) {
        writeQuietly(text + "\n", to: STDOUT_FILENO)
    }

    private func steadySeconds() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }

    private func waitingGroups(framedSince since: Int?) -> [PendingWordGroup] {
        groupPendingWords(pendingWords(readPendingWords(runDir: runDir), framedSince: since.map {
            Date(timeIntervalSince1970: TimeInterval($0))
        }))
    }
    private func wordsWaiting() -> Int { waitingGroups(framedSince: nil).count }
    private func wordsKey(_ groups: [PendingWordGroup]) -> String {
        ApplyRetryStop.wordsKey(groups.flatMap { $0.records.map(\.key) })
    }
    private func autoRetryStillStopped(_ waiting: @autoclosure () -> [PendingWordGroup]) -> Bool {
        retryStop.stoppedFor != nil && retryStop.isStopped(waitingNow: wordsKey(waiting()))
    }

    private var executableURL: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    }

    private func composingNow() -> String {
        let realRunDir = (projectDir as NSString).appendingPathComponent("run")
        return Thread.isMainThread
            ? composingAnswer(runDir: realRunDir)
            : DispatchQueue.main.sync { composingAnswer(runDir: realRunDir) }
    }

    private func spawn(_ arguments: [String], _ line: (String) -> Void) -> Int32 {
        let p = Process()
        p.executableURL = executableURL
        p.arguments = arguments
        p.currentDirectoryURL = URL(fileURLWithPath: projectDir)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in ended.signal() }
        do { try p.run() } catch { line("開不了程式：\(error.localizedDescription)"); return 127 }
        var pending = Data()
        let reader = pipe.fileHandleForReading
        while true {
            let done = autoreleasepool { () -> Bool in
                let chunk = reader.availableData
                if chunk.isEmpty { return true }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0A) {
                    line(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...nl)
                }
                return false
            }
            if done { break }
        }
        if !pending.isEmpty { line(String(decoding: pending, as: UTF8.self)) }
        ended.wait()
        return Self.status(of: p)
    }

    private func startCollectorProcess() -> Process? {
        let p = Process()
        p.executableURL = executableURL
        p.arguments = ["--project", projectDir, "--watch-parent", "--注音來源", "照紀錄", "--造詞手勢"]
        p.currentDirectoryURL = URL(fileURLWithPath: projectDir)
        FileManager.default.createFile(atPath: engineErrors, contents: nil)
        let err = FileHandle(forWritingAtPath: engineErrors)
        p.standardOutput = err
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            try? "開不了抓字程式：\(error.localizedDescription)\n".write(toFile: engineErrors, atomically: true, encoding: .utf8)
            return nil
        }
        DebugSwitchGuard.spawn(watching: p.processIdentifier, executable: executableURL, runDir: runDir)
        return p
    }

    private var collectorRestarted = false

    private func collectorSawTyping() -> Bool {
        guard let data = FileManager.default.contents(atPath: file("status.json")),
              let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let field = status["這個輸入框"] as? String else { return false }
        return field != "還沒看到你打字"
    }

    private func waitUntilCollectorReady(_ collector: Process) -> Int32? {
        let pidFile = (projectDir as NSString).appendingPathComponent("run/engine.pid")
        while true {
            let check = autoreleasepool { () -> (ready: Bool, status: Int32?) in
                if (try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    == "\(collector.processIdentifier)" { return (true, nil) }
                if !collector.isRunning { return (false, Self.status(of: collector)) }
                return (false, nil)
            }
            if check.ready { return nil }
            if let status = check.status { return status }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func isCleaningUp() -> Bool {
        cleanupLock.lock(); defer { cleanupLock.unlock() }
        return cleaned
    }

    private func restartCollectorAfterCrash(_ code: Int32) -> Process? {
        guard !isCleaningUp() else { return nil }
        let lines = lastLines(of: engineErrors, count: 5)
        say(""); say("抓字程式意外停掉了（結束碼 \(code)）。它最後說的話：")
        for line in lines { say("  " + line) }
        let joined = lines.joined(separator: "\n")
        if code == 3 || code == 76 || joined.contains("Must be admin") {
            say("這種停法重開也一樣（另一支抓字程式拿著鎖，或讀不到系統紀錄），不重開。")
            return nil
        }
        if collectorRestarted && !collectorSawTyping() {
            say("上一次重開之後它還沒處理過任何打字就又停了，重開也救不了，不再重開。")
            return nil
        }
        var waited = 0
        while (DebugSwitchHolder.holder() != nil || !EngineWorkerLock.isFree(runDir: runDir)) && waited < 60 {
            if waited == 0 {
                say("等舊的抓字程式" + (DebugSwitchHolder.holder().map { "（行程編號 \($0)）" } ?? "") + "收完尾⋯⋯")
            }
            Thread.sleep(forTimeInterval: 0.5)
            waited += 1
        }
        guard !isCleaningUp() else { return nil }
        try? FileManager.default.removeItem(atPath: file("status.json"))
        guard DebugSwitchHolder.holder() == nil, EngineWorkerLock.isFree(runDir: runDir), let next = startCollectorProcess() else {
            say("舊的抓字程式一直沒有結束，或新的開不起來，不重開。")
            return nil
        }
        if let status = waitUntilCollectorReady(next) {
            say("重開的抓字程式沒有開起來（結束碼 \(status)）。")
            lastEngineLines = lastLines(of: engineErrors, count: 5)
            return nil
        }
        engine = next
        collectorRestarted = true
        say("抓字程式重新開起來了，繼續抓字。")
        writeQuietly("⚠ 抓字程式意外停掉（結束碼 \(code)），已經自動重開。\n", to: STDERR_FILENO)
        return next
    }

    @discardableResult
    func run() -> (status: Int32, engineStatus: Int32?) {
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        let logsPath = (projectDir as NSString).appendingPathComponent("logs")
        try? FileManager.default.createDirectory(atPath: logsPath, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(logsPath, 0o700)
        if let holder = DebugSwitchHolder.holderAfterGuard() {
            otherCollectorRunning = true
            let msg = "另一支抓字程式還開著（行程編號 \(holder)）。兩支一起跑會把同一段字記兩次，所以這一支不開始；先關掉那一支再開。"
            startProblem = msg
            say(""); say(msg)
            return (1, nil)
        }
        guard var engine = startCollectorProcess() else {
            notStarted(); cleanup(); return (1, nil)
        }
        self.engine = engine
        if let status = waitUntilCollectorReady(engine) {
            if status == 0 { cleanup(); return (0, status) }
            notStarted(); cleanup(); return (1, status)
        }

        for stale in ["phase2-指令.txt", takenCommandFile, "phase2-套用中.txt", "phase2-忙.txt"] {
            try? FileManager.default.removeItem(atPath: file(stale))
        }
        try? "\(getpid())\n\(start)\n".write(toFile: file("phase2-在跑.txt"), atomically: true, encoding: .utf8)
        signal(SIGPIPE, SIG_IGN)
        started = true

        postAddUndo = PostAddUndo(
            isComposingOrPanelOpen: { [runDir] in collectorReportsComposingOrPanelOpen(runDir: runDir) },
            onCancel: { [weak self] label in
                guard let self else { return }
                self.undoLabelLock.lock()
                self.escUndoLabel = label
                self.undoLabelLock.unlock()
                self.wakeSignal.poke()
                DispatchQueue.main.async { self.note("正在取消\(label)⋯", seconds: 3.0) }
            }
        )
        postAddUndo?.onDisarmedByOtherInput = { [weak self] in self?.escCancelWentAway() }
        tapPermissionWatch = TapPermissionWatch { [weak self] lost in
            if lost {
                self?.postAddUndo?.suspend()
                writeQuietly("⚠ 輔助使用權限沒了：先拆掉所有鍵盤監聽，權限回來會自己接回去。\n", to: STDERR_FILENO)
            } else {
                self?.postAddUndo?.resume()
                writeQuietly("輔助使用權限回來了，鍵盤監聽重新接上。\n", to: STDERR_FILENO)
            }
            self?.wakeSignal.poke()
        }
        tapPermissionWatch?.start()

        watchRunFolder()
        startLexiconWatch()
        listLeftOver()
        if FileManager.default.fileExists(atPath: file(Phase2Files.removeRequest)) { removeRequested = true }
        onStarted?()

        enum TurnOutcome { case next, stop(status: Int32, engineStatus: Int32?) }
        while true {
            let turn = autoreleasepool { () -> TurnOutcome in
                if !engine.isRunning {
                    let code = Self.status(of: engine)
                    if code != 0, let restarted = restartCollectorAfterCrash(code) {
                        engine = restarted
                        return .next
                    }
                    say("")
                    if code == 0 {
                        say("抓字程式收到結束的要求，好好收尾之後結束了，沒有出錯。")
                    } else {
                        say("抓字程式停掉了（結束碼 \(code)）。它最後說的話：")
                        lastEngineLines = lastLines(of: engineErrors, count: 5)
                        for line in lastEngineLines { say("  " + line) }
                    }
                    return .stop(status: code == 0 ? 0 : 1, engineStatus: code)
                }
                let now = steadySeconds()

                if let escLabel = takeEscUndo() {
                    runUndo(fromEsc: true, label: escLabel)
                    return .next
                }

                if let raw = takeCommand() {
                    if handle(command: raw.filter { !$0.isWhitespace }) { return .stop(status: 0, engineStatus: nil) }
                    return .next
                }

                let actionRetryAllowed = lastActionTry.map({ now - $0 >= Double(retryGap) }) ?? true
                let tapsLost = TapPermission.paused
                if (undoRequested != nil || removeRequested) && !tapsLost && actionRetryAllowed && now >= nextActionAt && composingNow() == "沒有" {
                    if let undo = undoRequested {
                        undoRequested = nil
                        runUndo(fromEsc: undo.fromEsc, label: undo.label)
                    } else {
                        removeRequested = false
                        runRemove()
                    }
                    return .next
                }

                let waiting = waitingGroups(framedSince: nil)
                if retryStop.stoppedFor != nil { retryStop.waitingWords(wordsKey(waiting)) }
                let retryAllowed = now >= nextAutoRetryAt && (lastTry.map({ now - $0 >= Double(retryGap) }) ?? true)
                let addsBlocked = tapsLost || undoRequested != nil || (postAddUndo?.isArmed ?? false)
                if addAllRequested && retryAllowed && !addsBlocked {
                    if waiting.isEmpty {
                        addAllRequested = false
                    } else if composingNow() == "沒有" {
                        writeNow(reason: "你按了「現在加入」，等你上字之後接著加入", all: true, announce: false)
                        return .next
                    }
                }

                let canAutoWrite = !waiting.isEmpty && retryAllowed && !addsBlocked && !autoRetryStillStopped(waiting)
                if canAutoWrite {
                    if composingNow() != "沒有" {
                        if !waitingForCommit {
                            waitingForCommit = true
                            say(""); say("（剛框了新詞，等你上字之後就自動寫進詞庫。）")
                        }
                    } else {
                        waitingForCommit = false
                        writeNow(reason: "框詞後自動加入", all: false)
                        return .next
                    }
                } else {
                    waitingForCommit = false
                }

                if restoreLexiconWhenIdle(now: now, tapsLost: tapsLost, waiting: waiting) { return .next }

                let somethingWaits = waitingForCommit || addAllRequested || undoRequested != nil || removeRequested
                let waitSeconds: TimeInterval = tapsLost ? 1.0 : somethingWaits ? 0.15 : (waiting.isEmpty ? 1.0 : 0.25)
                wakeSignal.wait(upTo: waitSeconds) {
                    self.commandArrived() || self.escUndoWaiting()
                        || (!somethingWaits
                            && !TapPermission.paused
                            && !(self.postAddUndo?.isArmed ?? false)
                            && self.steadySeconds() >= self.nextAutoRetryAt
                            && (self.lastTry.map({ self.steadySeconds() - $0 >= Double(self.retryGap) }) ?? true)
                            && self.wordsWaiting() > 0
                            && !self.autoRetryStillStopped(self.waitingGroups(framedSince: nil)))
                }
                return .next
            }
            if case .stop(let status, let engineStatus) = turn {
                cleanup()
                return (status, engineStatus)
            }
        }
    }

    private func watchRunFolder() {
        let fd = open(runDir, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .global())
        source.setEventHandler { [wakeSignal] in wakeSignal.poke() }
        source.setCancelHandler { close(fd) }
        source.resume()
        folderWatch = source
    }

    private func takeEscUndo() -> String? {
        undoLabelLock.lock(); defer { undoLabelLock.unlock() }
        let label = escUndoLabel
        escUndoLabel = nil
        return label
    }

    private func escUndoWaiting() -> Bool {
        undoLabelLock.lock(); defer { undoLabelLock.unlock() }
        return escUndoLabel != nil
    }

    private func commandArrived() -> Bool {
        var info = stat()
        return stat(file("phase2-指令.txt"), &info) == 0 && info.st_size > 0
    }

    private func takeCommand() -> String? {
        guard commandArrived() else { return nil }
        let taken = file(takenCommandFile)
        guard rename(file("phase2-指令.txt"), taken) == 0 else { return nil }
        defer { try? FileManager.default.removeItem(atPath: taken) }
        return (try? String(contentsOfFile: taken, encoding: .utf8)) ?? ""
    }

    private func notStarted() {
        let said = (try? String(contentsOfFile: engineErrors, encoding: .utf8)) ?? ""
        startProblem = "抓字程式沒有啟動起來。它說：\n" + said
        say(""); say("抓字程式沒有啟動起來。它說："); say(""); say(said)
    }

    private func listLeftOver() {
        let before = Date(timeIntervalSince1970: TimeInterval(start))
        let groups = groupPendingWords(pendingWords(readPendingWords(runDir: runDir), framedBefore: before))
        guard !groups.isEmpty else { return }
        let f = DateFormatter(); f.dateFormat = "M 月 d 日 HH:mm"
        say("")
        say(" 記錄裡還有 \(groups.count) 個之前框的詞沒寫進詞庫，等你沒在組字時自動寫進去：")
        for g in groups {
            say("   「\(g.word)」　\(g.reading)　\(g.newest.map { f.string(from: $0) } ?? "不知道哪一天") 框的"
                + (g.records.count > 1 ? "（框了 \(g.records.count) 次）" : ""))
        }
    }

    private func handle(command: String) -> Bool {
        if let request = parseUndoRequest(command) {
            handleUndo(request, fromEsc: false)
            return false
        }
        switch command {
        case "quit":
            say(""); say("結束（在選單列或 Zyfixer 視窗按了結束）。")
            return true
        case "write-now":
            postAddUndo?.disarm()
            retryStop.pressedByHand()
            if undoRequested != nil {
                say(""); say("（你按了「立即套用修正」）先做完在等的撤回，接著加入。")
                addAllRequested = true
            } else {
                writeNow(reason: "你按了「立即套用修正」", all: true)
            }
        case "undo-esc":
            handleUndo(.latest, fromEsc: true)
        case "remove-words":
            postAddUndo?.disarm()
            removeRetryStop.pressedByHand()
            runRemove()
        case UpdateChannel.checkCommand:
            // Sparkle lives on the main thread; this loop runs on its own thread.
            DispatchQueue.main.async { AppUpdater.checkNow() }
        case UpdateChannel.automaticOnCommand, UpdateChannel.automaticOffCommand:
            let on = command == UpdateChannel.automaticOnCommand
            DispatchQueue.main.async { AppUpdater.setAutomaticChecks(on) }
        default:
            break
        }
        return false
    }

    private func handleUndo(_ request: UndoRequest, fromEsc: Bool) {
        postAddUndo?.disarm()
        undoRetryStop.pressedByHand()
        if undoRequested != nil {
            say(""); say("撤回已經在等你上字，這一下併進去，不會撤兩次。")
            return
        }
        if !undoRequestStillCurrent(request, latestBackup: latestWriteInEffect(runDir: runDir)?.backup) {
            say(""); say("選單上那一次加入已經不是最新的有效加入（已經撤回過了），這一下不撤。")
            note("已還原過")
            return
        }
        runUndo(fromEsc: fromEsc, label: takeEscUndo() ?? "")
    }

    private func runUndo(fromEsc: Bool, label: String) {
        say(""); say(fromEsc ? "按 Esc 取消剛才加入的詞，正在撤回⋯⋯" : "撤回上一次寫進詞庫的⋯⋯")
        busy("undo") {
            guard composingNow() == "沒有" else {
                say("你還在組字，等你上字之後再撤回。")
                undoRequested = (fromEsc, label)
                return
            }
            if fromEsc {
                let expected = backupOfWrittenRecords(lastAddedRecords, runDir: runDir)
                if expected == nil || lastUndoableWrite(runDir: runDir)?.backup != expected {
                    writeQuietly("⚠ 剛才加入的那一次（備份 \(expected ?? "記錄裡找不到")）已經不能整份放回，改成只刪詞庫那幾個詞，不去動更早的加入。\n", to: STDERR_FILENO)
                    removeInsteadOfUndo(label: label)
                    return
                }
            }
            let began = Phase2ResultFile.now
            let status = runTool(["--undo-last-apply", "--run-dir", runDir], keepFor: nil)
            waitForCollectorHandover()
            let outcome = UndoResultFile.read(file("撤回結果.txt")).flatMap { $0.ended >= began - 1 ? $0 : nil }
            switch outcome?.kind {
            case "done":
                undoBusyRetried = false
                lastActionTry = nil
                undoRetryStop.succeeded()
                note(fromEsc ? (label.isEmpty ? "已取消加入" : "已取消加入\(label)") : "已還原上次加入")
            case "composing":
                say("撤回的時候你在組字，等你上字之後再撤回。")
                nextActionAt = steadySeconds() + 1.5
                undoRequested = (fromEsc, label)
            case "busy" where !undoBusyRetried:
                undoBusyRetried = true
                writeQuietly("⚠ 撤回沒有做成（\(outcome?.sentence ?? "")），1.5 秒後再試一次。\n", to: STDERR_FILENO)
                nextActionAt = steadySeconds() + 1.5
                undoRequested = (fromEsc, label)
            case "busy", "stopped", "noFlush":
                undoBusyRetried = false
                writeQuietly("⚠ 撤回沒有做成（\(outcome?.sentence ?? "")），停手，不改成只刪詞。\n", to: STDERR_FILENO)
                note(outcome?.kind == "noFlush" ? "注音詞庫無回應"
                     : (fromEsc ? "無法取消\(label.isEmpty ? "" : label)" : "還原失敗"))
            case .some(let kind) where kind == "none" || kind == "failed":
                writeQuietly("⚠ 撤回沒有做成（結果 \(kind)：\(outcome?.sentence ?? "")，結束碼 \(status)）。\n", to: STDERR_FILENO)
                if fromEsc {
                    removeInsteadOfUndo(label: label)
                } else if let latest = latestWriteInEffect(runDir: runDir) {
                    removeInsteadOfUndo(jobs: removeJobsForWrite(backup: latest.backup, runDir: runDir),
                                        backup: latest.backup, doneNote: "已移除上次加入的詞", failNote: "還原失敗")
                } else {
                    note("沒有可還原的紀錄")
                }
            case .some(let kind):
                writeQuietly("⚠ 撤回沒有做成（結果 \(kind)：\(outcome?.sentence ?? "")，結束碼 \(status)）。\n", to: STDERR_FILENO)
                note(fromEsc ? "無法取消\(label.isEmpty ? "" : label)" : "還原失敗")
            case .none:
                let target = "\(fromEsc)\u{1}" + (latestWriteInEffect(runDir: runDir)?.backup ?? "")
                let reason = status >= 128 ? "還原的程式當掉了" : "還原的程式沒有做完"
                if undoRetryStop.failed(reason: reason, failedWords: target, waitingNow: target) {
                    writeQuietly("⚠ 撤回的程式沒有留下結果（結束碼 \(status)），同樣的原因已經連續兩次，先不自動再試；再按一次才再試。\n", to: STDERR_FILENO)
                    undoRequested = nil
                    note((fromEsc ? "無法取消\(label.isEmpty ? "" : label)" : "還原失敗") + "（\(reason)）", seconds: FramingToast.undoDisplaySeconds)
                } else {
                    writeQuietly("⚠ 撤回的程式沒有留下結果（結束碼 \(status)），\(retryGap) 秒後自動再試。\n", to: STDERR_FILENO)
                    lastActionTry = steadySeconds()
                    undoRequested = (fromEsc, label)
                }
            }
        }
        say("")
    }

    private func removeInsteadOfUndo(label: String) {
        removeInsteadOfUndo(jobs: removeJobsForWrittenRecords(lastAddedRecords, runDir: runDir),
                            backup: backupOfWrittenRecords(lastAddedRecords, runDir: runDir),
                            doneNote: label.isEmpty ? "已取消加入" : "已取消加入\(label)",
                            failNote: label.isEmpty ? "無法取消" : "無法取消\(label)")
    }

    private func removeInsteadOfUndo(jobs: [RemoveWordJob], backup: String?, doneNote: String, failNote: String) {
        guard !jobs.isEmpty, appendRemoveJobs(jobs, runDir: runDir) else {
            writeQuietly("⚠ 撤回做不成，改成只刪詞庫那一列也做不成：找不到那一次加入的記錄，或待移除的詞寫不進去。\n", to: STDERR_FILENO)
            note(failNote)
            return
        }
        say("撤回做不成，改成只從詞庫刪掉那一次加入的 \(jobs.count) 個詞（學習次數不動）。")
        loopQueuedRemoveKeys.formUnion(jobs.map(\.key))
        removeLabel = doneNote
        removeFailLabel = failNote
        fallbackUndoBackup = backup
        runRemove()
    }

    private func runRemove() {
        say(""); say("正在從蘋果注音詞庫移除選取的詞⋯⋯")
        busy("remove-words") {
            guard composingNow() == "沒有" else {
                say("你還在組字，等你上字之後再移除。")
                removeRequested = true
                return
            }
            let began = Phase2ResultFile.now
            let queuedBefore = queuedRemoveJobs(runDir: runDir)
            let status = runTool(["--remove-words", "--run-dir", runDir], keepFor: nil)
            waitForCollectorHandover()
            if status == 0 {
                lastActionTry = nil
                removeRetryStop.succeeded()
                lastRemoveFailureNote = nil
                note(removeLabel ?? "✓ 已移除")
                if let backup = fallbackUndoBackup {
                    let r = markWriteUndone(runDir: runDir, backup: backup)
                    if r.stillOnOffer {
                        writeQuietly("⚠ 那一次加入的詞已經從詞庫刪掉，但「撤回過」記不下來（\(r.listProblem ?? "")）。\n", to: STDERR_FILENO)
                    }
                }
                removeLabel = nil
                removeFailLabel = nil
                fallbackUndoBackup = nil
                loopQueuedRemoveKeys = []
            } else if status == 3 {
                say("換檔之前你在組字，等你上字之後再移除。")
                nextActionAt = steadySeconds() + 1.5
                removeRequested = true
            } else {
                removeFailed(status: status, began: began, queuedBefore: queuedBefore)
            }
        }
        say("")
    }

    private func removeFailed(status: Int32, began: Double, queuedBefore: [RemoveWordJob]) {
        let resultPath = file(Phase2Files.removeResult)
        let failLabel = removeFailLabel
        let result = RemoveResultFile.read(resultPath).flatMap { $0.ended >= began - 1 ? $0 : nil }
        let reason = result?.reason ?? (status >= 128 ? "移除的程式當掉了" : "移除的程式沒有做完")
        let queued = queuedRemoveJobs(runDir: runDir)
        let jobs = queued.isEmpty ? queuedBefore : queued
        let key = ApplyRetryStop.wordsKey(jobs.map(\.key))
        let stop = removeRetryStop.failed(reason: reason, failedWords: key, waitingNow: key)
        let next = stop ? "同樣的原因已經連續兩次，先不自動再試，這批詞也從待移除清單拿掉；再按「確認移除」才再試"
                        : "\(retryGap) 秒後自動再試"
        writeQuietly("⚠ 移除詞彙沒有做成（\(reason)，結束碼 \(status)），\(next)。\n", to: STDERR_FILENO)
        say("移除詞彙沒有做成（\(reason)），\(next)。")
        let sentence = stop ? "無法移除（\(reason)），已停止自動重試；再按「確認移除」時會再試。"
                            : (result?.sentence ?? "無法移除（\(reason)），稍後將自動重試。")
        Phase2ResultFile.write(RemoveResultFile(ended: Phase2ResultFile.now, kind: stop ? "stopped" : "failed", sentence: sentence,
                                                removedKeys: [], reason: reason), to: resultPath)
        if stop {
            removeRequested = false
            // The queue holds only what is still asked for: pressing "確認移除" again queues the words still marked, so a
            // word unmarked meanwhile is not removed later along with something else.
            dropRemoveJobs(keys: Set(queuedBefore.map(\.key)).union(loopQueuedRemoveKeys), runDir: runDir)
            loopQueuedRemoveKeys = []
            removeLabel = nil
            removeFailLabel = nil
            fallbackUndoBackup = nil
        } else {
            lastActionTry = steadySeconds()
            removeRequested = true
        }
        let failureKey = reason + "\u{2}" + key
        if let first = jobs.first, stop || failureKey != lastRemoveFailureNote {
            lastRemoveFailureNote = failureKey
            let names = Array(Set(jobs.map(\.word))).sorted()
            let label = names.count == 1 ? "「\(first.word)」" : "「\(first.word)」等 \(names.count) 個詞"
            note((failLabel ?? "無法移除\(label)") + "（\(reason)）", seconds: FramingToast.undoDisplaySeconds)
        }
    }

    private func busy(_ what: String, _ body: () -> Void) {
        try? "\(getpid())\n\(what)\n".write(toFile: file("phase2-忙.txt"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: file("phase2-忙.txt")) }
        body()
    }

    @discardableResult
    private func runTool(_ arguments: [String], keepFor keep: FileHandle?) -> Int32 {
        guard runningTools.begin() else {
            say("  Zyfixer 正在結束，這一步沒有做。")
            return 1
        }
        defer { runningTools.end() }
        return spawn(arguments + ["--project", projectDir]) { line in
            if line.contains("NSCFString") { return }
            if let keep { writeQuietly(line + "\n", to: keep.fileDescriptor) }
            say("  " + line)
        }
    }

    private func waitForCollectorHandover() {
        let deadline = Date().addingTimeInterval(3.5)
        while TrackingHandover.active && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    }

    private var escToast: (token: Int, plain: String)?

    private func showEscToast(plain: String, seconds: Double) {
        let text = "\(plain)　按 Esc 取消"
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.postAddUndo?.isArmed ?? false else {
                self.say("［小字條］\(plain)")
                FramingToast.show(plain, seconds: seconds)
                return
            }
            self.say("［小字條］\(text)")
            let token = FramingToast.show(text, seconds: seconds, progressBar: true) { [weak self] in
                self?.postAddUndo?.disarm()
            }
            self.escToast = (token, plain)
        }
    }

    private func escCancelWentAway() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let shown = self.escToast else { return }
            self.escToast = nil
            FramingToast.replaceText(shown.plain, ifStillShowing: shown.token)
            self.say("［小字條］Esc 取消已失效，改成：\(shown.plain)")
        }
    }

    private func note(_ text: String, seconds: Double = 1.6, progressBar: Bool = false, onDismiss: (() -> Void)? = nil) {
        say("［小字條］\(text)")
        DispatchQueue.main.async {
            guard Thread.isMainThread else { return }
            FramingToast.show(text, seconds: seconds, progressBar: progressBar, onDismiss: onDismiss)
        }
    }

    private func applyResult(began: Int, kind: String, sentence: String) {
        let out = (try? String(contentsOfFile: applyOutput, encoding: .utf8)) ?? ""
        Phase2ResultFile.write(ApplyResultFile(ended: Phase2ResultFile.now, began: Double(began), kind: kind, sentence: sentence,
                                               output: out), to: file("phase2-上次套用.txt"))
        try? FileManager.default.removeItem(atPath: applyOutput)
    }

    private func takeOutWordsDismissedMeanwhile(added: [PendingWordGroup], written: Set<String>, began: Int) -> [PendingWordGroup] {
        let writtenRecords = added.flatMap { $0.records.filter { written.contains($0.key) } }
        let dismissed = recordsDismissedDuringApply(written: writtenRecords, handled: handledRecords(runDir: runDir), began: began)
        guard !dismissed.isEmpty else { return added }
        let jobs = removeJobsForWrittenRecords(dismissed, runDir: runDir)
        guard !jobs.isEmpty, appendRemoveJobs(jobs, runDir: runDir) else {
            writeQuietly("⚠ 你在選單列說不要寫進詞庫的詞已經寫進去了，但要把它們拿掉的清單寫不進去；下次加入時會再試。\n", to: STDERR_FILENO)
            return added
        }
        let names = Array(Set(dismissed.map(\.word))).sorted()
        loopQueuedRemoveKeys.formUnion(jobs.map(\.key))
        removeLabel = names.count == 1 ? "已移除「\(names[0])」"
            : "已移除「\(names[0])」等 \(names.count) 個詞"
        fallbackUndoBackup = nil
        removeRequested = true
        say("你在加入的途中從選單列移除了 \(names.map { "「\($0)」" }.joined(separator: "、"))，改成只從詞庫刪掉那一列（學習次數不動）。")
        let dismissedKeys = Set(dismissed.map(\.key))
        return added.compactMap { group in
            let kept = group.records.filter { !dismissedKeys.contains($0.key) }
            return kept.isEmpty ? nil : PendingWordGroup(records: kept)
        }
    }

    private func writeNow(reason: String, all: Bool, announce: Bool = true) {
        postAddUndo?.beginWrite()
        defer { postAddUndo?.endWriteIfNotArmed() }
        let began = Int(Date().timeIntervalSince1970)
        try? FileManager.default.removeItem(atPath: applyOutput)
        let since: Int? = nil
        let before = waitingGroups(framedSince: since)
        if before.isEmpty {
            say(""); say("（\(reason)）現在沒有要寫進詞庫的詞。")
            applyResult(began: began, kind: "nothing", sentence: "沒有待加入的詞。")
            return
        }
        say(""); say("（\(reason)）有 \(before.count) 個詞要寫進詞庫。")
        if all { addAllRequested = false }
        guard composingNow() == "沒有" else {
            say("你還在組字，等你上字之後再加入。")
            applyResult(began: began, kind: "composing", sentence: "正在打字，上字後將自動加入。")
            if all {
                addAllRequested = true
                if announce { note("上字後自動加入") }
            }
            return
        }
        try? "\(began)\n\(reason)\n".write(toFile: file("phase2-套用中.txt"), atomically: true, encoding: .utf8)
        say("開始寫進詞庫（會重開蘋果注音一次，大約零點二秒沒有輸入法）⋯⋯")
        say("")
        FileManager.default.createFile(atPath: applyOutput, contents: nil)
        let keep = FileHandle(forWritingAtPath: applyOutput)
        var arguments = ["--apply-words", "--run-dir", runDir]
        if let since { arguments += ["--framed-since", "\(since)"] }
        WriteWrapUp.begin()
        defer { WriteWrapUp.end() }
        let status = runTool(arguments, keepFor: keep)
        try? keep?.close()

        let written = writtenWordKeys(runDir: runDir)
        let stillWaiting = Set(readPendingWords(runDir: runDir).map(\.key))
        let outcome = classifyApplyOutcome(before: before, written: written, stillWaiting: stillWaiting)
        var (added, waiting, dropped) = (outcome.added, outcome.waiting, outcome.dropped)
        if status == 0, !added.isEmpty {
            added = takeOutWordsDismissedMeanwhile(added: added, written: written, began: began)
        }
        say("")
        if status == 3 {
            say("換進去之前你正在打字，所以這一次先不換；還有 \(waiting.count) 個詞在等，你上字之後再寫。繼續抓字。")
            applyResult(began: began, kind: "composing", sentence: "正在打字，上字後將自動加入。")
            if all {
                addAllRequested = true
                if announce { note("上字後自動加入") }
            }
        } else if status != 0 || (added.isEmpty && !waiting.isEmpty) {
            let outputText = (try? String(contentsOfFile: applyOutput, encoding: .utf8)) ?? ""
            let why = status >= 128 ? "寫進詞庫的程式當掉了（結束碼 \(status)）"
                : status != 0 ? "寫進詞庫的程式沒有做完（結束碼 \(status)）" : "詞寫進去了，但沒有記下來"
            let shortReason = shortApplyStopReason(output: outputText) ?? "加入詞庫失敗"
            let failureKey = shortReason + "\u{2}" + wordsKey(waiting)
            let stopRetrying = retryStop.failed(reason: shortReason, failedWords: wordsKey(waiting),
                                                waitingNow: wordsKey(waitingGroups(framedSince: nil)))
            let next = stopRetrying ? "同樣的原因已經連續兩次，先不自動再試；框新詞或按「現在加入」時再試"
                                    : "\(retryGap) 秒後自動再試"
            say("\(why)，原因看上面那幾行；還有 \(waiting.count) 個詞在等，\(next)。繼續抓字。")
            writeQuietly("⚠ \(why)，還有 \(waiting.count) 個詞沒有套用到，\(next)。\n", to: STDERR_FILENO)
            applyResult(began: began, kind: "partial",
                        sentence: "無法加入（\(shortReason)），" + (stopRetrying ? "請按「現在加入」重試。" : "稍後將自動重試。"))
            if stopRetrying {
                addAllRequested = false
            } else if all {
                addAllRequested = true
            }
            if let first = waiting.first, stopRetrying || failureKey != lastFailureNote {
                lastFailureNote = failureKey
                let label = waiting.count == 1 ? "「\(first.word)」" : "「\(first.word)」等 \(waiting.count) 個詞"
                note("無法加入\(label)（\(shortReason)）", seconds: FramingToast.undoDisplaySeconds)
            }
        } else {
            lastFailureNote = nil
            retryStop.succeeded()
            say(waiting.isEmpty ? "寫完了。繼續抓字。" : "寫進去 \(added.count) 個，還有 \(waiting.count) 個詞在等，接著自動再試。繼續抓字。")
            applyResult(began: began, kind: waiting.isEmpty ? "done" : "partial",
                        sentence: waiting.isEmpty ? "已加入。" : "還有 \(waiting.count) 個詞待加入，稍後自動重試。")
            if !waiting.isEmpty && all { addAllRequested = true }
        }
        var byReason: [(reason: String, words: [String])] = []
        if !dropped.isEmpty {
            let names = dropped.map { "「\($0.word)」" }.joined(separator: "、")
            say("⚠ \(names) 被寫詞程式標成寫不進去（原因看上面那幾行）。")
            writeQuietly("⚠ \(names) 被寫詞程式標成寫不進去，沒有加入詞庫。\n", to: STDERR_FILENO)
            let reasons = notWrittenReasons(runDir: runDir)
            for group in dropped {
                let reason = group.records.compactMap { reasons[$0.key] }.first ?? "無法加入"
                if let i = byReason.firstIndex(where: { $0.reason == reason }) { byReason[i].words.append(group.word) } else { byReason.append((reason, [group.word])) }
            }
        }
        // One toast for the whole batch: a refusal shown first was covered at once by "已加入".
        if !added.isEmpty {
            let label = AddOutcomeNote.words(added.map(\.word))
            lastAddedRecords = added.flatMap { $0.records.filter { written.contains($0.key) } }
            postAddUndo?.arm(label: label)
            WriteWrapUp.end()
            waitForCollectorHandover()
            let plain = AddOutcomeNote.text(added: added.map(\.word), dropped: byReason) ?? "✓ 已加入\(label)"
            showEscToast(plain: plain, seconds: AddOutcomeNote.seconds(dropped: byReason))
        } else if let text = AddOutcomeNote.text(added: [], dropped: byReason) {
            note(text, seconds: AddOutcomeNote.seconds(dropped: byReason))
        }
        try? FileManager.default.removeItem(atPath: file("phase2-套用中.txt"))
        if status == 0 && !(added.isEmpty && !waiting.isEmpty) {
            lastTry = nil
            nextAutoRetryAt = 0
        } else if status == 3 {
            nextAutoRetryAt = steadySeconds() + 1.5
        } else {
            lastTry = steadySeconds()
        }
    }

    func cleanup() {
        cleanupLock.lock(); defer { cleanupLock.unlock() }
        guard !cleaned else { return }
        cleaned = true
        tapPermissionWatch?.stop()
        tapPermissionWatch = nil
        lexiconRestore.watch?.stop()
        postAddUndo?.stop()
        postAddUndo = nil
        runningTools.closeAndWait { say("等寫進詞庫（或撤回）的那一步做完再收尾⋯⋯") }
        let mine = (try? String(contentsOfFile: file("phase2-在跑.txt"), encoding: .utf8))?
            .split(separator: "\n").first.map(String.init) == "\(getpid())"
        if started && mine {
            for name in ["phase2-在跑.txt", "phase2-指令.txt", takenCommandFile, "phase2-套用中.txt", "phase2-忙.txt"] {
                try? FileManager.default.removeItem(atPath: file(name))
            }
        }
        if let engine, engine.isRunning {
            say("關掉蘋果注音的除錯紀錄（會重開蘋果注音一次）⋯⋯")
            let ended = DispatchSemaphore(value: 0)
            engine.terminationHandler = { _ in ended.signal() }
            kill(engine.processIdentifier, SIGTERM)
            if engine.isRunning { _ = ended.wait(timeout: .now() + 30) }
        }
        if AppleZhuyinDebugLog.sessionEnding(since: AppleZhuyinDebugLog.processStartTime(getpid()) ?? .infinity) {
            // The switch setting is already off (the quit request turned it off). A helper started now would be
            // aborted by the system as it starts AppKit, and Apple Zhuyin ends with the session anyway.
            say("登入階段要結束了（登出、重新開機或關機）：除錯開關的設定已經關掉，蘋果注音會跟著結束，不用再重開它。")
        } else {
            let turnOffCode = spawn(["--turn-off-debug-switch"]) { say($0) }
            if turnOffCode != 0 {
                writeQuietly("⚠ 收尾時沒能確認蘋果注音的除錯開關關掉了（結束碼 \(turnOffCode)）；下一次開 Zyfixer 收尾時會再關一次。\n", to: STDERR_FILENO)
            }
        }
        try? FileManager.default.removeItem(atPath: oldRemindersFile)
    }

    static func status(of process: Process) -> Int32 {
        process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
    }

    private func lastLines(of path: String, count: Int) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return Array(text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .reversed().drop(while: { $0.isEmpty }).prefix(count).reversed())
    }
}

// MARK: - Putting back what Apple cut from its lexicon

extension Phase2Loop {
    private var realLexicon: String {
        (ZhuyinEngineBridge.realHomeDirectory() as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)
    }

    /// Starts watching the lexicon and looks once now, so rows cut while Zyfixer was not running come back too.
    private func startLexiconWatch() {
        let watch = LexiconWatch(lexicon: realLexicon)
        watch.start()
        watch.remember()
        lexiconRestore.watch = watch
        askForRestoreIfDue(cutSeenAt: nil)
    }

    /// `cutSeenAt`: when the watch saw a cut while running (steady seconds); nil for the look at start.
    private func askForRestoreIfDue(cutSeenAt now: Double?) {
        guard lexiconKeepAliveDue(runDir: runDir, lexicon: realLexicon) else { return }
        lexiconRestore.ask(key: lexiconRestore.watch?.lastSeen ?? "", cutSeenAt: now)
        say(""); say("已加入的詞有的被蘋果注音從詞庫修剪掉了，或快被剪到，等沒有別的事要做、你也沒在打字時補回去。")
    }

    /// One turn of the loop. After the lexicon lost rows, checks the added words; when some need putting back, does it
    /// only once nothing the user asked for waits (no word to add, no undo or removal, no Esc to cancel an add) and no
    /// one is composing (and has not been for 5 seconds). Nothing is shown to the user. True when it ran.
    /// `waiting`: the turn's words waiting to be added, read once at its start.
    private func restoreLexiconWhenIdle(now: Double, tapsLost: Bool, waiting: [PendingWordGroup]) -> Bool {
        if let watch = lexiconRestore.watch, watch.takeChange(), watch.shrank() { askForRestoreIfDue(cutSeenAt: now) }
        guard lexiconRestore.requested, !lexiconRestore.retryStop.isStopped(waitingNow: lexiconRestore.key) else { return false }
        let composing = composingNow() != "沒有"
        if composing { lexiconRestore.composing(now: now) }
        guard !composing, !tapsLost, now >= lexiconRestore.nextTryAt,
              !waitingForCommit, !addAllRequested, undoRequested == nil, !removeRequested, !escUndoWaiting(),
              !(postAddUndo?.isArmed ?? false), waiting.isEmpty else { return false }
        runRestoreLexicon()
        return true
    }

    private func runRestoreLexicon() {
        say(""); say("補回已加入、被蘋果注音修剪掉的詞⋯⋯")
        busy("restore-lexicon") {
            let status = runTool(["--restore-lexicon", "--run-dir", runDir], keepFor: nil)
            waitForCollectorHandover()
            switch status {
            case 0:
                lexiconRestore.succeeded()
                lexiconRestore.watch?.remember()
            case 3:
                say("補回的時候你在打字，等你上字之後再補。")
                lexiconRestore.foundTyping(now: steadySeconds())
            default:
                let stop = lexiconRestore.retryStop.failed(reason: "結束碼 \(status)", failedWords: lexiconRestore.key,
                                                           waitingNow: lexiconRestore.key)
                lexiconRestore.nextTryAt = steadySeconds() + Double(retryGap)
                writeQuietly("⚠ 補回詞庫沒有做成（結束碼 \(status)），"
                             + (stop ? "同樣的原因已經連續兩次，先不自動再試，蘋果注音下次修剪詞庫時再試。\n" : "\(retryGap) 秒後自動再試。\n"),
                             to: STDERR_FILENO)
            }
        }
        say("")
    }
}

private final class RunningTools {
    private let condition = NSCondition()
    private var value = 0
    private var closed = false

    func begin() -> Bool {
        condition.lock(); defer { condition.unlock() }
        if closed { return false }
        value += 1
        return true
    }

    func end() {
        condition.lock()
        value -= 1
        condition.broadcast()
        condition.unlock()
    }

    func closeAndWait(whenBusy: () -> Void) {
        condition.lock(); closed = true; let busy = value > 0; condition.unlock()
        if busy { whenBusy() }
        condition.lock(); while value > 0 { condition.wait() }; condition.unlock()
    }
}

private final class LoopWakeSignal {
    private let lock = NSCondition()

    func wait(upTo seconds: TimeInterval, until ready: () -> Bool) {
        lock.lock(); defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(seconds)
        while !ready() {
            let signaled = autoreleasepool { lock.wait(until: deadline) }
            if !signaled { break }
        }
    }

    func poke() { lock.lock(); lock.signal(); lock.unlock() }
}

func composingAnswer(runDir: String? = nil) -> String {
    if let runDir, collectorReportsComposing(runDir: runDir) { return "有" }
    guard TapPermission.canInstallTapsRecently() else { return "問不出來（沒有輔助使用權限）" }
    guard let now = TextReader.read(timeout: 0.3, retryOnce: true) else { return "問不出來" }
    return now.isComposing ? "有" : "沒有"
}

func keyboardIdleSeconds() -> Int {
    let key = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    let modifier = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
    let seconds = min(key, modifier)
    return seconds.isFinite && seconds >= 0 ? Int(seconds) : 0
}

final class PostAddUndo {
    private let lock = NSLock()
    private var armed = false
    private var watchingWrite = false
    private var actedDuringWrite = false
    private var label = ""
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var suspended = false
    private let tapQueue = DispatchQueue(label: "app.zyfixer.escUndoTap")
    private let isComposingOrPanelOpen: () -> Bool
    private let onCancel: (String) -> Void
    var onDisarmedByOtherInput: (() -> Void)?

    init(isComposingOrPanelOpen: @escaping () -> Bool, onCancel: @escaping (String) -> Void) {
        self.isComposingOrPanelOpen = isComposingOrPanelOpen
        self.onCancel = onCancel
    }

    var canCancel: Bool {
        lock.lock(); defer { lock.unlock() }
        return tap != nil
    }

    func arm(label: String) {
        lock.lock()
        self.label = label
        self.armed = tap != nil && !actedDuringWrite
        watchingWrite = false
        actedDuringWrite = false
        let idle = !armed
        lock.unlock()
        if idle { removeTapLater() }
    }

    func beginWrite() {
        tapQueue.sync {
            lock.lock()
            let need = tap == nil && !suspended
            lock.unlock()
            if need { install() }
        }
        lock.lock()
        armed = false
        label = ""
        watchingWrite = tap != nil
        actedDuringWrite = false
        lock.unlock()
    }

    func endWriteIfNotArmed() {
        lock.lock()
        guard !armed, watchingWrite else { lock.unlock(); return }
        watchingWrite = false
        actedDuringWrite = false
        lock.unlock()
        removeTapLater()
    }

    func disarm() {
        lock.lock()
        armed = false
        label = ""
        let idle = !watchingWrite
        lock.unlock()
        if idle { removeTapLater() }
    }

    func suspend() {
        tapQueue.sync { suspended = true }
        lock.lock()
        let wasArmed = armed
        armed = false
        label = ""
        watchingWrite = false
        actedDuringWrite = false
        lock.unlock()
        tapQueue.sync { removeTapIfIdle() }
        if wasArmed { onDisarmedByOtherInput?() }
    }

    func resume() {
        tapQueue.sync { suspended = false }
    }

    private func removeTapLater() {
        tapQueue.async { [weak self] in self?.removeTapIfIdle() }
    }

    private func removeTapIfIdle() {
        lock.lock()
        guard !armed, !watchingWrite else { lock.unlock(); return }
        let t = tap
        tap = nil
        let rl = runLoop
        runLoop = nil
        lock.unlock()
        if let t {
            CGEvent.tapEnable(tap: t, enable: false)
            CFMachPortInvalidate(t)
        }
        if let rl { CFRunLoopStop(rl) }
    }

    var isArmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return armed
    }

    func stop() {
        lock.lock()
        armed = false
        label = ""
        watchingWrite = false
        lock.unlock()
        tapQueue.sync { removeTapIfIdle() }
    }

    private func install() {
        let mask = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                return autoreleasepool {
                    Unmanaged<PostAddUndo>.fromOpaque(info).takeUnretainedValue().handle(type, event)
                }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            writeQuietly("⚠ 無法建立 Esc 取消監聽（請確認輔助使用權限）。\n", to: STDERR_FILENO)
            return
        }
        tap = port
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.lock.lock()
            self?.runLoop = rl
            self?.lock.unlock()
            CFRunLoopAddSource(rl, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "post-add-undo tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    static func decide(
        armed: Bool,
        isMouseDown: Bool,
        keyCode: Int64,
        hasModifiers: Bool,
        composingOrPanelOpen: Bool
    ) -> (swallowAndCancel: Bool, remainArmed: Bool) {
        guard armed else { return (false, false) }
        if isMouseDown { return (false, false) }
        guard keyCode == 53, !hasModifiers else { return (false, false) }
        if composingOrPanelOpen { return (false, false) }
        return (true, false)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            writeQuietly("⚠ Esc 取消監聽曾被系統暫停，已重新啟用。\n", to: STDERR_FILENO)
            return pass
        }
        let isMouseDown = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        guard type == .keyDown || isMouseDown else { return pass }
        if WakeKey.isWake(event) { return pass }
        let lone = !isMouseDown && event.getIntegerValueField(.keyboardEventKeycode) == 53
            && event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        lock.lock()
        if watchingWrite && !lone { actedDuringWrite = true }
        let wasArmed = armed
        let currentLabel = label
        lock.unlock()
        guard wasArmed else { return pass }

        let keyCode = isMouseDown ? -1 : event.getIntegerValueField(.keyboardEventKeycode)
        let hasMods = isMouseDown ? false : !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
        let busyWithIME = (!isMouseDown && keyCode == 53 && !hasMods) ? isComposingOrPanelOpen() : false
        let decision = Self.decide(
            armed: wasArmed,
            isMouseDown: isMouseDown,
            keyCode: keyCode,
            hasModifiers: hasMods,
            composingOrPanelOpen: busyWithIME
        )
        if decision.swallowAndCancel { onCancel(currentLabel) }
        disarm()
        if !decision.swallowAndCancel { onDisarmedByOtherInput?() }
        return decision.swallowAndCancel ? nil : pass
    }
}

/// The toast a write ends with: what was added and what could not be, in one sentence, so neither covers the other.
enum AddOutcomeNote {
    /// Long enough to read both halves when a batch was only partly added.
    static let mixedSeconds: Double = 4.5

    static func words(_ list: [String]) -> String {
        list.count == 1 ? "「\(list[0])」" : "「\(list.first ?? "")」等 \(list.count) 個詞"
    }

    static func text(added: [String], dropped: [(reason: String, words: [String])]) -> String? {
        let refusals = dropped.map { "\(words($0.words))無法加入（\($0.reason)）" }.joined(separator: "；")
        switch (added.isEmpty, dropped.isEmpty) {
        case (true, true): return nil
        case (true, false): return refusals
        case (false, true): return "✓ 已加入\(words(added))"
        case (false, false): return "✓ 已加入\(words(added))，但\(refusals)"
        }
    }

    static func seconds(dropped: [(reason: String, words: [String])]) -> Double {
        dropped.isEmpty ? FramingToast.undoDisplaySeconds : mixedSeconds
    }
}
