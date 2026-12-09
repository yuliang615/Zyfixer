import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

final class MainWindowModel: ObservableObject {
    let runDir: String
    let logDir: String
    let preview: WindowPreviewOverrides?
    @Published private(set) var rows: [WaitingRow] = []
    @Published private(set) var phase2Running = false
    @Published private(set) var stage: ApplyStage = .idle
    @Published private(set) var stalledApplyNote: String?
    @Published private(set) var missingPermissions = 0
    @Published private(set) var problem: String?
    @Published private(set) var history: [HistoryRow] = []
    @Published private(set) var removedHistoryIDs: Set<Int> = []
    @Published private(set) var savingHistoryRemoval = false
    private var historyRecordKeys: [Int: String] = [:]
    private var allHistoryRows: [HistoryRow] = []
    private var pendingRemovalAttemptTime: Double?
    @Published private(set) var commandPending = false
    @Published private(set) var accessibility = true
    @Published private(set) var diskAccess: DiskAccess = .granted
    @Published private(set) var contactsReadable = false
    /// Accessibility granted through 27.3's "Choose Apps": trusted, yet no event tap can be created.
    @Published private(set) var accessibilityLimitedToChosenApps = false
    /// What the last "選擇資料夾" of each folder came to, shown under that folder's own row.
    @Published private(set) var folderFeedback: [PickedFolder: FolderPickFeedback] = [:]
    @Published private(set) var capture: CaptureStatus?
    private var practiceWord: (word: String, reading: String, composing: String, time: Double)?
    private var practicePutAway: Double?
    private var lastRefusedTime: Double = 0
    @Published private(set) var practiceDone: (word: String, reading: String)?
    @Published private(set) var practiceRefused: (reason: String, time: Double)?
    @Published var requestedPane: WindowPane?
    let fromApp = ProcessInfo.processInfo.environment["ZYFIXER_APP"] != nil
    @Published private(set) var toastPosition: ToastPosition = .standard
    @Published private(set) var launchAtLogin = false
    @Published private(set) var diagnosticLogEnabled = true
    @Published private(set) var diagnosticLogCount = 0
    @Published private(set) var diagnosticLogBytes: Int64 = 0
    @Published private(set) var layoutStatus: ZhuyinLayoutStatus = .standard
    @Published var historyNotice: String?
    @Published var settingsNotice: String?
    @Published var launchAtLoginNotice: String?
    @Published private(set) var showsOnboarding = false
    private var askedToStart = false
    private var sawRunning = false

    private var phase2Pid: Int32?
    private var directoryWatch: DispatchSourceFileSystemObject?
    private var fileWatches: [String: (inode: UInt64, source: DispatchSourceFileSystemObject)] = [:]
    private var phase2Watch: DispatchSourceProcess?
    private var statusNotificationObserver: NSObjectProtocol?
    private var accessChangeObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private let practiceIOQueue = DispatchQueue(label: "zyfixer.practice.io", qos: .utility)
    private var lastFullRefreshSignature = ""
    private static let isoFormatter = ISO8601DateFormatter()
    private static let hmFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let mdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M 月 d 日 HH:mm"
        return f
    }()
    private let opened: Date

    var canSaveHistory: Bool {
        phase2Running && !commandPending && stage == .idle && !removedHistoryIDs.isEmpty && !savingHistoryRemoval
    }
    var hasUnsavedHistoryChanges: Bool { !removedHistoryIDs.isEmpty && !savingHistoryRemoval }

    private var resolvedAppBundlePath: String? {
        OnboardingView.appBundle?.path
            ?? (FileManager.default.fileExists(atPath: "/Applications/Zyfixer.app") ? "/Applications/Zyfixer.app" : nil)
    }

    init(runDir: String, logDir: String, watch: Bool = true, opened: Date = Date(),
         preview: WindowPreviewOverrides? = nil) {
        self.runDir = runDir
        self.logDir = logDir
        self.opened = opened
        self.preview = preview
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        refresh()
        if watch { startWatching() }
    }

    deinit {
        permissionCheck?.invalidate()
        directoryWatch?.cancel()
        fileWatches.values.forEach { $0.source.cancel() }
        phase2Watch?.cancel()
        if let obs = statusNotificationObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        accessChangeObservers.forEach { $0.0.removeObserver($0.1) }
    }

    private func path(_ name: String) -> String { (runDir as NSString).appendingPathComponent(name) }

    private var permissionCheck: Timer?

    private var lastTapProbe: (at: Date, works: Bool)?

    /// Creating a probe tap talks to the window server, so refreshes (which can follow every status write) reuse the
    /// answer for a second, the same pace the capture process already probes at.
    private func tapProbe() -> Bool {
        // A "no" is kept only briefly, so a permission just granted shows up on the next quick check.
        if let last = lastTapProbe,
           Date().timeIntervalSince(last.at) < (last.works ? TapPermission.checkInterval : Self.missingPermissionCheck) {
            return last.works
        }
        let works = TapPermission.canInstallTaps()
        lastTapProbe = (Date(), works)
        return works
    }

    /// While the guide waits for a permission, it looks again this often, so it moves on soon after the switch.
    private static let missingPermissionCheck: TimeInterval = 0.25

    private func checkPermissionsWhileMissing(_ missing: Bool) {
        if missing, fromApp, preview?.onboardingStep == nil {
            guard permissionCheck == nil else { return }
            permissionCheck = Timer.scheduledTimer(withTimeInterval: Self.missingPermissionCheck, repeats: true) { [weak self] _ in
                self?.refresh()
            }
        } else {
            permissionCheck?.invalidate()
            permissionCheck = nil
        }
    }

    func clearProblem() {
        problem = nil
        try? FileManager.default.removeItem(atPath: path(Phase2Files.permissionError))
    }

    func refresh() {
        let signatureAtStart = nonPracticeSignature()
        var running = false
        var pid: Int32?
        if let text = try? String(contentsOfFile: path(Phase2Files.running), encoding: .utf8) {
            let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if let p = lines.first.flatMap({ Int32($0) }), phase2LoopIsRunning(p) {
                running = true
                pid = p
            }
        }
        phase2Running = running
        if pid != phase2Pid { phase2Pid = pid; watchPhase2(pid) }
        availableUpdate = updatesAvailable ? UpdateChannel.availableUpdate(runDir: runDir) : nil

        let all = readPendingWords(runDir: runDir)
        let groups = groupPendingWords(all)
        rows = groups.reversed().compactMap { g in
            guard !g.records.isEmpty else { return nil }
            return WaitingRow(id: g.records.map(\.key).joined(separator: "\u{2}"),
                              word: g.word, reading: g.reading)
        }

        let fm = FileManager.default
        let command = (try? String(contentsOfFile: path(Phase2Files.command), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if running && (fm.fileExists(atPath: path(Phase2Files.applying)) || command == "write-now") {
            stage = .running
        } else {
            stage = .idle
        }

        stalledApplyNote = stalledApplySentence(ApplyResultFile.read(path(Phase2Files.lastApply)),
                                                oldestPending: all.compactMap(\.date).min(),
                                                applying: stage != .idle)

        commandPending = running && fm.fileExists(atPath: path(Phase2Files.command))
        let (historyRows, historyKeys) = readHistory()
        historyRecordKeys = historyKeys
        allHistoryRows = historyRows
        history = Self.mergedHistory(historyRows)
        let validIDs = Set(history.map(\.id))
        removedHistoryIDs.formIntersection(validIDs)
        reconcilePendingRemoval(running: running)

        readCapture()
        readPractice()
        updatePracticeDone()

        if !running,
           let permErr = (try? String(contentsOfFile: path(Phase2Files.permissionError), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !permErr.isEmpty {
            problem = permErr
        } else if running {
            // Zyfixer is working, so the permission failure it reported before is over, whether or not its file is still
            // there.
            if problem != nil { problem = nil }
            if fm.fileExists(atPath: path(Phase2Files.permissionError)) {
                try? fm.removeItem(atPath: path(Phase2Files.permissionError))
            }
        }

        let pretendMissing = preview?.missingPermissions ?? []
        var missing = 0
        // Working taps are what count as granted (see TapPermission.canInstallTaps for why AXIsProcessTrusted() can
        // stay "denied" after the switch is on). The capture side reports its own taps failing through
        // TapPermission.paused, which lands on the same fix text as 27.3 "Choose Apps".
        let access = TapPermission.accessState(tapsWork: tapProbe(), paused: TapPermission.paused,
                                               trusted: { AXIsProcessTrusted() })
        accessibility = access.granted && !pretendMissing.contains("輔助使用")
        accessibilityLimitedToChosenApps = access.limitedToChosenApps && !pretendMissing.contains("輔助使用")
        if !accessibility { missing += 1 }
        switch pretendMissing.contains("注音詞庫資料夾") ? .missing : SystemPermissions.learningDataAccess() {
        case .granted: diskAccess = .granted
        case .missing: diskAccess = .missing; missing += 1
        }
        contactsReadable = SystemPermissions.contactsReadable()
        if diskAccess == .granted, folderFeedback[.zhuyinData] != nil { folderFeedback[.zhuyinData] = nil }
        if contactsReadable, folderFeedback[.contacts] != nil { folderFeedback[.contacts] = nil }
        missingPermissions = missing
        checkPermissionsWhileMissing(missing > 0)
        toastPosition = ToastPosition.read(runDir: runDir)
        let launchDir = LoginItemStore.defaultLaunchAgentsDir(realHome: ZhuyinEngineBridge.realHomeDirectory())
        launchAtLogin = LoginItemStore.isEnabled(in: launchDir, appBundlePath: resolvedAppBundlePath)
        if launchAtLogin && LoginItemStore.needsRewrite(in: launchDir) {
            if case .failure(let err) = LoginItemStore.setEnabled(true, appBundlePath: resolvedAppBundlePath, in: launchDir) {
                launchAtLoginNotice = err.userMessage
            }
        }
        diagnosticLogEnabled = AppSettings.isDiagnosticLogEnabled(runDir: runDir)
        let logSummary = DetailLog.summary(in: logDir)
        diagnosticLogCount = logSummary.count
        diagnosticLogBytes = logSummary.bytes
        layoutStatus = ZhuyinLayoutDetector.currentStatus()
        showsOnboarding = preview?.onboardingStep != nil
            || (fromApp && !fm.fileExists(atPath: path(Phase2Files.onboardingDone)))
        if fromApp, showsOnboarding, preview == nil { turnOnLaunchAtLoginOnce(launchDir) }
        if running { sawRunning = true }
        if fromApp, !running, !sawRunning, missing == 0, preview?.onboardingStep == nil {
            if !askedToStart { askedToStart = true; askApp("start") }
        } else {
            askedToStart = false
        }

        if let pane = (try? String(contentsOfFile: path(Phase2Files.showPane), encoding: .utf8))
            .flatMap({ WindowPane(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
            try? fm.removeItem(atPath: path(Phase2Files.showPane))
            requestedPane = pane
        }
        lastFullRefreshSignature = signatureAtStart
    }

    private func reconcilePendingRemoval(running: Bool) {
        guard savingHistoryRemoval else { return }
        if let attempt = pendingRemovalAttemptTime,
           let res = RemoveResultFile.read(path(Phase2Files.removeResult)),
           res.ended >= attempt - 1.0, res.kind == "done" {
            savingHistoryRemoval = false
            pendingRemovalAttemptTime = nil
            removedHistoryIDs.removeAll()
            historyNotice = res.sentence.isEmpty ? "已移除。" : res.sentence
            return
        }
        if let attempt = pendingRemovalAttemptTime,
           let sentence = removeStoppedSentence(RemoveResultFile.read(path(Phase2Files.removeResult)), attempt: attempt) {
            savingHistoryRemoval = false
            pendingRemovalAttemptTime = nil
            historyNotice = sentence
            return
        }
        if let attempt = pendingRemovalAttemptTime,
           let sentence = removeRetrySentence(RemoveResultFile.read(path(Phase2Files.removeResult)), attempt: attempt),
           historyNotice != sentence {
            historyNotice = sentence
        }
        if !running {
            savingHistoryRemoval = false
            pendingRemovalAttemptTime = nil
            historyNotice = "Zyfixer 已停止運作，無法完成移除。"
            NSSound.beep()
        }
    }

    private func askApp(_ request: String) {
        _ = IPCStore.writeText(request, to: path(Phase2Files.onboardingRequest))
    }

    enum PickedFolder { case zhuyinData, contacts }

    struct FolderPickFeedback: Equatable {
        let notice: String
        /// The right folder was chosen but the system still would not let Zyfixer read it: only then is there anything
        /// to do in System Settings.
        let refused: Bool
    }

    /// One click in a folder panel that already shows the right folder. What the system then allows is checked by
    /// opening the folder; when it still refuses, the notice points to Full Disk Access instead.
    func pickFolder(_ which: PickedFolder) {
        let folder = which == .zhuyinData ? SystemPermissions.imeContainerData : SystemPermissions.addressBookFolder
        let probe = which == .zhuyinData ? SystemPermissions.imeContainerLibrary : SystemPermissions.addressBookFolder
        guard FileManager.default.fileExists(atPath: folder) else {
            folderFeedback[which] = FolderPickFeedback(
                notice: which == .zhuyinData
                    ? "這台 Mac 還沒用過蘋果注音。請先切到注音打一個字，再回來按「選擇資料夾」。"
                    : "這台 Mac 沒有通訊錄資料，不需要開啟。",
                refused: false)
            return
        }
        let accepted = [folder, probe].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
        var message = which == .zhuyinData
            ? "請直接按「允許」，讓 Zyfixer 備份與更新蘋果注音詞庫。"
            : "請直接按「允許」，讓 Zyfixer 認得通訊錄裡的人名。"
        folderFeedback[which] = nil
        NSApp.activate(ignoringOtherApps: true)
        // A wrong folder just opens the panel again at the right one; Cancel leaves.
        while true {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.showsHiddenFiles = true
            panel.directoryURL = URL(fileURLWithPath: folder)
            panel.prompt = "允許"
            panel.message = message
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let picked = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard accepted.contains(picked) else {
                message = "剛剛選到別的資料夾了，請直接按「允許」。"
                continue
            }
            guard SystemPermissions.canList(probe) else {
                folderFeedback[which] = FolderPickFeedback(notice: "這台 Mac 不接受這個方式，請改到「系統設定」開啟「完全取用磁碟」。",
                                                           refused: true)
                return
            }
            SystemPermissions.recordChosenFolder(picked == accepted[1] ? probe : folder)
            refresh()
            return
        }
    }

    func relaunchApp() {
        try? FileManager.default.removeItem(atPath: path(Phase2Files.permissionError))
        askApp("relaunch")
    }

    func finishOnboarding() {
        let donePath = path(Phase2Files.onboardingDone)
        let stamp = "\(Date().timeIntervalSince1970)\n"
        retryUntilWritten("「引導看過了」的記號", { IPCStore.writeText(stamp, to: donePath) }) { [weak self] in self?.refresh() }
        practiceFocused(false)
        refresh()
    }

    @discardableResult
    func setToastPosition(_ position: ToastPosition) -> Bool {
        let dir = runDir
        retryUntilWritten("小字條位置的設定", { position.write(runDir: dir) })
        toastPosition = position
        return true
    }

    private static let launchAtLoginDefaultedFile = "開機自動啟動預設過.txt"

    /// Start at login is on by default: turned on once, the first time the guide shows for a copy that is installed
    /// (not run from the disk image or a translocated copy). Turning it off later is never undone.
    private func turnOnLaunchAtLoginOnce(_ launchDir: String) {
        let mark = path(Self.launchAtLoginDefaultedFile)
        guard !FileManager.default.fileExists(atPath: mark), let bundle = resolvedAppBundlePath,
              !bundle.hasPrefix("/Volumes/"), !LoginItemStore.isTranslocated(bundle) else { return }
        if !launchAtLogin {
            guard case .success = LoginItemStore.setEnabled(true, appBundlePath: bundle, in: launchDir) else { return }
            launchAtLogin = !LoginItemStore.turnedOffInSystemSettings(in: launchDir)
        }
        _ = IPCStore.writeText("\(Date().timeIntervalSince1970)\n", to: mark)
    }

    /// Updates (settings page). Shown only in Zyfixer.app (UpdateChannel.isAvailable); the long-running program does the
    /// work, so both controls send it a command and wait for nothing.
    let updatesAvailable = UpdateChannel.isAvailable
    let appVersion = UpdateChannel.shortVersion
    @Published private(set) var automaticUpdateChecks = UpdateChannel.automaticChecksEnabled
    /// A version the scheduled update check found and has not shown: a dot on "關於" and "更新到⋯" on its button.
    @Published private(set) var availableUpdate: String?

    func setAutomaticUpdateChecks(_ on: Bool) {
        automaticUpdateChecks = on
        send(on ? UpdateChannel.automaticOnCommand : UpdateChannel.automaticOffCommand)
    }

    func checkForUpdates() {
        send(UpdateChannel.checkCommand)
    }

    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        let launchDir = LoginItemStore.defaultLaunchAgentsDir(realHome: ZhuyinEngineBridge.realHomeDirectory())
        switch LoginItemStore.setEnabled(enabled, appBundlePath: resolvedAppBundlePath, in: launchDir) {
        case .success where enabled && LoginItemStore.turnedOffInSystemSettings(in: launchDir):
            launchAtLogin = false
            launchAtLoginNotice = "開機自動啟動在系統設定的「登入項目」裡被關掉了，請在那裡打開 Zyfixer。"
            LoginItemStore.openLoginItemsSettings()
            return false
        case .success:
            launchAtLogin = enabled
            settingsNotice = nil
            launchAtLoginNotice = nil
            return true
        case .failure(let err):
            launchAtLoginNotice = err.userMessage
            NSSound.beep()
            return false
        }
    }

    @discardableResult
    func setDiagnosticLogEnabled(_ enabled: Bool) -> Bool {
        let dir = runDir
        retryUntilWritten("診斷紀錄開關的設定", { AppSettings.setDiagnosticLogEnabled(enabled, runDir: dir) })
        diagnosticLogEnabled = enabled
        settingsNotice = nil
        let logSummary = DetailLog.summary(in: logDir)
        diagnosticLogCount = logSummary.count
        diagnosticLogBytes = logSummary.bytes
        return true
    }

    func clearDiagnosticLogs() {
        let removed = DetailLog.clearAll(in: logDir)
        try? FileManager.default.removeItem(atPath: path("feed.txt"))
        let logSummary = DetailLog.summary(in: logDir)
        diagnosticLogCount = logSummary.count
        diagnosticLogBytes = logSummary.bytes
        settingsNotice = removed > 0 ? "已清除 \(removed) 份紀錄檔。" : "沒有可清除的紀錄檔。"
    }

    func openBackupsFolder() {
        let dir = backupsRoot()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !NSWorkspace.shared.open(URL(fileURLWithPath: dir, isDirectory: true)) { NSSound.beep() }
    }

    func discardPendingHistoryRemovals() {
        guard !savingHistoryRemoval else { return }
        let keys = Set(Self.rowsToRemove(marked: removedHistoryIDs, in: allHistoryRows).compactMap { historyRecordKeys[$0.id] })
        if !keys.isEmpty {
            let runDir = self.runDir
            DispatchQueue.global(qos: .userInitiated).async { dropRemoveJobs(keys: keys, runDir: runDir) }
        }
        withAnimation(.easeInOut(duration: 0.18)) {
            removedHistoryIDs.removeAll()
        }
    }

    func exportHistory() {
        let items = history
            .map { ExportedWord(word: $0.word, reading: $0.reading, original: $0.original, left: $0.left,
                                time: $0.addedAt.map(WordHistoryCodec.exportTime) ?? "") }
        guard !items.isEmpty else {
            settingsNotice = "沒有可匯出的詞彙。"
            return
        }
        let panel = NSSavePanel()
        panel.title = "匯出詞彙清單"
        panel.nameFieldStringValue = "Zyfixer-詞彙備份.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try WordHistoryCodec.encode(words: items)
            try data.write(to: url, options: .atomic)
            settingsNotice = "已匯出 \(items.count) 個詞彙。"
        } catch {
            settingsNotice = "匯出失敗：\(error.localizedDescription)"
            NSSound.beep()
        }
    }

    func importHistory() {
        let panel = NSOpenPanel()
        panel.title = "匯入詞彙清單"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url),
              let imported = try? WordHistoryCodec.decode(data: data) else {
            settingsNotice = "無法讀取檔案，請選擇 Zyfixer 匯出的 JSON 檔。"
            NSSound.beep()
            return
        }
        var existingKeys = Set(history.map { "\($0.word)\u{1}\($0.reading)" })
            .union(rows.map { "\($0.word)\u{1}\($0.reading)" })
        var counts = ImportCounts(total: imported.count)
        var takenTimes = Set(allFramedRecords(runDir: runDir).keys)
        let importedAt = Date()
        for item in imported {
            switch WordHistoryCodec.validate(word: item.word, reading: item.reading) {
            case .failure:
                counts.invalid += 1
            case .success(let valid):
                let dedup = "\(valid.word)\u{1}\(valid.reading)"
                if existingKeys.contains(dedup) {
                    counts.duplicate += 1
                    continue
                }
                let rec = manualFramedRecord(
                    word: valid.word,
                    reading: valid.reading,
                    left: item.left.trimmingCharacters(in: .newlines),
                    original: item.original.trimmingCharacters(in: .whitespacesAndNewlines),
                    now: manualRecordTime(word: valid.word, near: importedAt, taken: takenTimes)
                )
                if appendFramedRecord(rec, runDir: runDir) {
                    counts.added += 1
                    existingKeys.insert(dedup)
                    if let time = rec["時間"] as? String { takenTimes.insert(time + "\u{1}" + valid.word) }
                } else {
                    counts.notWritten += 1
                }
            }
        }
        refresh()
        settingsNotice = counts.sentence
    }

    var missingPermissionNames: [String] {
        var names: [String] = []
        if !accessibility { names.append("輔助使用") }
        if diskAccess == .missing { names.append("注音詞庫資料夾") }
        return names
    }

    private func readCapture() {
        guard phase2Running, let data = FileManager.default.contents(atPath: path("status.json")),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            if capture != nil { capture = nil }
            return
        }
        var c = CaptureStatus()
        c.composing = (o["組字中"] as? String) ?? ""
        c.zhuyin = (o["注音"] as? String) ?? ""
        c.framed = (o["框住的字"] as? String) ?? ""
        c.candidatePanelOpen = (o["選字視窗開著"] as? Bool) ?? false
        c.logReadUpTo = (o["紀錄讀到的時刻"] as? Double) ?? 0
        if capture != c { capture = c }
    }

    private func refreshCaptureOnly() {
        readCapture()
        readPractice()
        updatePracticeDone()
    }

    private func readPractice() {
        guard let data = FileManager.default.contents(atPath: path(Phase2Files.practiceWord)),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let time = o["時間"] as? Double, Date(timeIntervalSince1970: time) >= opened else {
            practiceWord = nil
            return
        }
        if (o["拒絕"] as? Bool) == true, let reason = o["原因"] as? String {
            practiceWord = nil
            if time > lastRefusedTime {
                lastRefusedTime = time
                practiceRefused = (reason, time)
            }
            return
        }
        guard let word = o["詞"] as? String, let reading = o["注音"] as? String else {
            practiceWord = nil
            return
        }
        practiceWord = (word, reading, o["組字"] as? String ?? "", time)
    }

    private func updatePracticeDone() {
        let next: (word: String, reading: String)?
        if let p = practiceWord, practicePutAway != p.time {
            let now = capture?.composing ?? ""
            if !now.isEmpty, now != p.composing {
                practicePutAway = p.time
                next = nil
            } else {
                next = (p.word, p.reading)
            }
        } else {
            next = nil
        }
        if practiceDone?.word != next?.word || practiceDone?.reading != next?.reading {
            practiceDone = next
        }
    }

    func applyNow() {
        guard phase2Running, !commandPending else { return }
        send("write-now")
    }

    func toggleHistoryRemoval(_ row: HistoryRow) {
        guard !savingHistoryRemoval else { return }
        let keysBefore = Set(Self.rowsToRemove(marked: removedHistoryIDs, in: allHistoryRows).compactMap { historyRecordKeys[$0.id] })
        withAnimation(.easeInOut(duration: 0.18)) {
            if removedHistoryIDs.contains(row.id) {
                removedHistoryIDs.remove(row.id)
            } else {
                removedHistoryIDs.insert(row.id)
            }
        }
        // An unmarked word leaves the queue too, in case an earlier "確認移除" left it there.
        let keysAfter = Set(Self.rowsToRemove(marked: removedHistoryIDs, in: allHistoryRows).compactMap { historyRecordKeys[$0.id] })
        let unmarked = keysBefore.subtracting(keysAfter)
        if !unmarked.isEmpty {
            let runDir = self.runDir
            DispatchQueue.global(qos: .userInitiated).async { dropRemoveJobs(keys: unmarked, runDir: runDir) }
        }
    }

    static func rowsToRemove(marked: Set<Int>, in rows: [HistoryRow]) -> [HistoryRow] {
        let pairs = Set(rows.filter { marked.contains($0.id) }.map { WordPair.key(word: $0.word, reading: $0.reading) })
        return rows.filter { marked.contains($0.id) || pairs.contains(WordPair.key(word: $0.word, reading: $0.reading)) }
    }

    static func mergedHistory(_ newestFirst: [HistoryRow]) -> [HistoryRow] {
        var seen = Set<String>()
        return newestFirst.filter { seen.insert(WordPair.key(word: $0.word, reading: $0.reading)).inserted }
    }

    func saveHistoryChanges() {
        guard canSaveHistory else { return }
        let targetIDs = removedHistoryIDs
        let targets = Self.rowsToRemove(marked: targetIDs, in: allHistoryRows)
        let jobs: [RemoveWordJob] = targets.compactMap { row in
            guard let key = historyRecordKeys[row.id] else { return nil }
            return RemoveWordJob(key: key, word: row.word, reading: row.reading, left: row.left)
        }
        guard !jobs.isEmpty else { return }
        let runDir = self.runDir
        pendingRemovalAttemptTime = Date().timeIntervalSince1970
        savingHistoryRemoval = true
        historyNotice = nil
        retryUntilWritten("要移除的詞的清單", {
            appendRemoveJobs(jobs, runDir: runDir)
        }) { [weak self] in self?.send("remove-words") }
    }

    func quitZyfixer() {
        if phase2Running { send("quit") }
    }

    func practiceFocused(_ focused: Bool) {
        let file = path(Phase2Files.practiceFocus)
        let pid = getpid()
        let stamp = Date().timeIntervalSince1970
        practiceIOQueue.async {
            if focused {
                try? "\(pid)\n\(stamp)\n".write(toFile: file, atomically: true, encoding: .utf8)
            } else if (try? String(contentsOfFile: file, encoding: .utf8))?.hasPrefix("\(pid)\n") == true {
                try? FileManager.default.removeItem(atPath: file)
            }
        }
    }

    private lazy var outbox = CommandOutbox(path: path(Phase2Files.command))

    private func send(_ command: String) {
        outbox.send(command)
        refresh()
    }

    private func readHistory() -> (rows: [HistoryRow], keys: [Int: String]) {
        let records = handledRecords(runDir: runDir)
        let undone = Set(((try? String(contentsOfFile: path(Phase2Files.undone), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init))
        let persistedRemoved = Set(((try? String(contentsOfFile: path(Phase2Files.removedHistory), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init))
        let framed = allFramedRecords(runDir: runDir)
        let backups = backupsRoot()
        let f = Self.isoFormatter
        let now = Date()
        var sortable: [(date: Date, index: Int, row: HistoryRow)] = []
        var keys: [Int: String] = [:]
        for (i, o) in records.enumerated() {
            guard let w = o["詞"] as? String, let note = o["結果"] as? String else { continue }
            guard note == "寫進詞庫了",
                  (o["備份"] as? String).map({ writeWasUndone($0, listed: undone, backupRoot: backups) }) != true else { continue }
            let key = ((o["時間"] as? String) ?? "") + "\u{1}" + w + "\u{1}" + "\(i)"
            guard !persistedRemoved.contains(key) else { continue }
            let processedDate = (o["處理時間"] as? String).flatMap { f.date(from: $0) }
                ?? (o["時間"] as? String).flatMap { f.date(from: $0) }
                ?? .distantPast
            let when = processedDate > .distantPast ? Self.say(processedDate, now: now) : "—"
            let record = (o["時間"] as? String).flatMap { framed[$0 + "\u{1}" + w] }
            let word = record.flatMap { pendingWord(from: $0) }
            let original = (word?.original).flatMap { $0.isEmpty ? nil : $0 } ?? w
            keys[i] = key
            let row = HistoryRow(id: i, time: when, word: w, reading: o["注音"] as? String ?? "",
                                 left: word?.usedLeft ?? "", original: original,
                                 addedAt: processedDate > .distantPast ? processedDate : nil)
            sortable.append((processedDate, i, row))
        }
        let sorted = sortable.sorted { a, b in
            if a.date != b.date { return a.date > b.date }
            return a.index > b.index
        }.map(\.row)
        return (sorted, keys)
    }

    static func say(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(date, inSameDayAs: now) { return "今天 " + hmFormatter.string(from: date) }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) {
            return "昨天 " + hmFormatter.string(from: date)
        }
        return mdFormatter.string(from: date)
    }

    private func nonPracticeSignature() -> String {
        let names = [
            Phase2Files.running, "框選的詞.jsonl", "已經寫進詞庫的.jsonl",
            Phase2Files.command, Phase2Files.applying, Phase2Files.lastApply,
            Phase2Files.undone, Phase2Files.removedHistory, Phase2Files.removeResult,
            Phase2Files.undoResult, Phase2Files.onboardingDone, Phase2Files.showPane,
            Phase2Files.permissionError, Phase2Files.availableUpdate, "設定.json",
        ]
        var parts: [String] = []
        parts.reserveCapacity(names.count)
        var st = stat()
        for name in names {
            if stat(path(name), &st) == 0 {
                parts.append("\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)")
            } else {
                parts.append("-")
            }
        }
        return parts.joined(separator: "|")
    }

    private func startWatching() {
        let fd = open(runDir, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in self?.changed() }
            source.setCancelHandler { close(fd) }
            source.resume()
            directoryWatch = source
            rewatchFiles()
        }
        TapPermission.observe(queue: .main) { [weak self] _ in self?.refresh() }
        // The system posts this when any app's accessibility switch changes; coming back from System Settings
        // activates the window. Both look again at once instead of waiting for the next missing-permission check.
        let recheck: (Notification) -> Void = { [weak self] _ in
            self?.lastTapProbe = nil
            self?.refresh()
        }
        let distributed = DistributedNotificationCenter.default()
        accessChangeObservers.append((distributed, distributed.addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main, using: recheck)))
        let local = NotificationCenter.default
        accessChangeObservers.append((local, local.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: recheck)))
        let watchedRunDir = runDir
        statusNotificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: IPCStore.statusChangedNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard (note.object as? String) == watchedRunDir else { return }
            self?.refreshCaptureOnly()
        }
    }

    private func changed() {
        let sig = nonPracticeSignature()
        if sig == lastFullRefreshSignature {
            readPractice()
            updatePracticeDone()
            rewatchFiles()
            return
        }
        refresh()
        rewatchFiles()
    }

    private func rewatchFiles() {
        for name in ["框選的詞.jsonl", "已經寫進詞庫的.jsonl", Phase2Files.undone, Phase2Files.removedHistory, "status.json"] {
            var st = stat()
            let p = path(name)
            guard stat(p, &st) == 0 else {
                fileWatches[name]?.source.cancel(); fileWatches[name] = nil
                continue
            }
            if let current = fileWatches[name], current.inode == UInt64(st.st_ino) { continue }
            fileWatches[name]?.source.cancel()
            let fd = open(p, O_EVTONLY)
            guard fd >= 0 else { fileWatches[name] = nil; continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                                   eventMask: [.write, .extend, .delete, .rename],
                                                                   queue: .main)
            let onlyStatus = name == "status.json"
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if onlyStatus { self.refreshCaptureOnly(); self.rewatchFiles() } else { self.changed() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            fileWatches[name] = (UInt64(st.st_ino), source)
        }
    }

    private func watchPhase2(_ pid: Int32?) {
        phase2Watch?.cancel()
        phase2Watch = nil
        guard let pid else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in self?.refresh() }
        source.resume()
        phase2Watch = source
    }
}

struct ImportCounts: Equatable {
    var total: Int
    var added = 0
    var duplicate = 0
    var invalid = 0
    var notWritten = 0

    var sentence: String {
        guard total > 0 else { return "檔案裡沒有詞彙，沒有匯入任何詞。" }
        var others: [String] = []
        if duplicate > 0 { others.append("\(duplicate) 個已經有了") }
        if invalid > 0 { others.append("\(invalid) 個格式不符") }
        if notWritten > 0 { others.append("\(notWritten) 個寫不進待加入清單（磁碟寫入失敗）") }
        if added > 0 {
            return "已匯入 \(added) 個新詞" + (others.isEmpty ? "" : "；略過：" + others.joined(separator: "、")) + "。"
        }
        if duplicate == total { return "這 \(total) 個詞都已經有了，沒有新的詞要匯入。" }
        return "沒有匯入新詞：" + others.joined(separator: "、") + "。"
    }
}
