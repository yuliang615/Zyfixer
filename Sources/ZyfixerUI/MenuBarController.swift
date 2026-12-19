import Cocoa
import Carbon
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

struct MenuData {
    var hasAccessibilityPermission: Bool
    var currentVal: Date
    var isPhase2Running = false
    var phase2StartDate: Date?
    var pendingWordGroups: [PendingWord] = []
    var lastApplyDate: Date?
    var lastApplyBackup: String?
    var pendingWordCount = 0
    /// "檢查更新⋯" is offered (UpdateChannel.isAvailable: running from inside Zyfixer.app).
    var updatesAvailable = false
    /// A version the scheduled update check found and has not shown (UpdateChannel.availableUpdate).
    var availableUpdate: String?
}

func collectMenuData(runDir: String, includeFullMenu: Bool) -> MenuData {
    var menuData = MenuData(
        hasAccessibilityPermission: !TapPermission.paused && TapPermission.canInstallTapsRecently(),
        currentVal: Date())
    menuData.updatesAvailable = UpdateChannel.isAvailable
    menuData.availableUpdate = menuData.updatesAvailable ? UpdateChannel.availableUpdate(runDir: runDir) : nil

    menuData.pendingWordCount = groupPendingWords(readPendingWords(runDir: runDir)).count
    if includeFullMenu {
        let runningMarkerPath = (runDir as NSString).appendingPathComponent("phase2-在跑.txt")
        if let t = try? String(contentsOfFile: runningMarkerPath, encoding: .utf8) {
            let lineItem = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if let pid = lineItem.first.flatMap({ Int32($0) }), phase2LoopIsRunning(pid) {
                menuData.isPhase2Running = true
                menuData.phase2StartDate = lineItem.dropFirst().first.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            }
        }
        menuData.pendingWordGroups = readPendingWords(runDir: runDir)
        let latestWrite = latestWriteInEffect(runDir: runDir)
        menuData.lastApplyDate = latestWrite?.when
        menuData.lastApplyBackup = latestWrite?.backup
    }
    return menuData
}

var ownProgramName: String {
    Bundle.main.executableURL?.lastPathComponent ?? ProcessInfo.processInfo.processName
}

func processIsRunning(_ pid: Int32, namedOneOf names: [String]) -> Bool {
    guard pid > 0 else { return false }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&query, u_int(query.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
    let name = withUnsafeBytes(of: info.kp_proc.p_comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    let kept = { (n: String) in String(decoding: Array(n.utf8.prefix(Int(MAXCOMLEN))), as: UTF8.self) }
    return !name.isEmpty && names.contains { kept($0) == name }
}

func phase2LoopIsRunning(_ pid: Int32) -> Bool {
    processIsRunning(pid, namedOneOf: [ownProgramName])
}

enum OverallStatus {
    case normal
    case warning
}

private var permissionOwnerName: String { SystemPermissions.permissionHolder }

struct MenuRow {
    enum rowKind { case detailText, separator, quitCollector, applyNow, undoLastApply, submenu, dismissPendingWord, openMainWindow, openSettingsAndHistory, checkForUpdates }
    var kind: rowKind
    var textVal = ""
    var indentLevel = 0
    var children: [MenuRow] = []
    var recordItem: [String] = []

    static let separator = MenuRow(kind: .separator)
    static func detailText(_ textVal: String, indentLevel: Int = 0) -> MenuRow {
        MenuRow(kind: .detailText, textVal: textVal, indentLevel: indentLevel)
    }
    static func submenu(_ textVal: String, _ children: [MenuRow]) -> MenuRow {
        MenuRow(kind: .submenu, textVal: textVal, children: children)
    }
}

struct StatusAssessment {
    var statusKind: OverallStatus
    var LogEntry: String
    var warningItems: [MenuRow]
}

func assessOverallStatus(_ menuData: MenuData) -> StatusAssessment {
    var assessment = StatusAssessment(statusKind: .normal, LogEntry: "運作中", warningItems: [])
    if !menuData.hasAccessibilityPermission {
        assessment.statusKind = .warning
        assessment.LogEntry = "需要開啟輔助使用權限"
        assessment.warningItems.append(.detailText("請到系統設定 → 隱私權與安全性 → 輔助使用，開啟「\(permissionOwnerName)」", indentLevel: 1))
    }
    return assessment
}

struct MenuLayout {
    var assessment: StatusAssessment
    var rows: [MenuRow]
}

func buildMenuLayout(_ menuData: MenuData) -> MenuLayout {
    let assessment = assessOverallStatus(menuData)
    var layoutRows: [MenuRow] = [.detailText(assessment.LogEntry)]
    layoutRows += assessment.warningItems
    layoutRows.append(.separator)
    layoutRows.append(MenuRow(kind: .openMainWindow, textVal: "打開主視窗"))
    layoutRows += dictionarySectionRows(menuData)
    layoutRows.append(.separator)
    layoutRows.append(MenuRow(kind: .openSettingsAndHistory, textVal: "設定⋯"))
    if menuData.updatesAvailable {
        layoutRows.append(MenuRow(kind: .checkForUpdates,
                                  textVal: menuData.availableUpdate.map { "更新到 \($0)⋯" } ?? "檢查更新⋯"))
    }
    layoutRows.append(MenuRow(kind: .quitCollector, textVal: "結束 Zyfixer"))
    return MenuLayout(assessment: assessment, rows: layoutRows)
}

private func dictionarySectionRows(_ menuData: MenuData) -> [MenuRow] {
    var layoutRows: [MenuRow] = []
    let allItems = menuData.pendingWordGroups
    if allItems.isEmpty {
        layoutRows.append(.detailText("沒有待加入的詞"))
    } else {
        func wordGroup(_ g: PendingWordGroup) -> MenuRow {
            var textVal = "「\(g.word)」　\(g.reading)"
            let originalVal = g.records.last?.original ?? ""
            if !originalVal.isEmpty && originalVal != g.word { textVal += "　（原：\(originalVal)）" }
            if let dayDate = g.newest { textVal += "　\(formatRelativeDate(dayDate, currentVal: menuData.currentVal))" }
            return .submenu(textVal, [MenuRow(kind: .dismissPendingWord, textVal: "移除", recordItem: g.records.map(\.key))])
        }
        let eachItem = groupPendingWords(allItems)
        var inside: [MenuRow] = []
        if !menuData.isPhase2Running {
            inside.append(.detailText("上次未加入："))
        }
        inside += eachItem.reversed().map(wordGroup)
        layoutRows.append(.submenu("待加入的詞（\(eachItem.count)）", inside))
    }
    if menuData.isPhase2Running {
        if !allItems.isEmpty {
            layoutRows.append(MenuRow(kind: .applyNow, textVal: "現在加入"))
        }
        if let lastTime = menuData.lastApplyDate {
            layoutRows.append(MenuRow(kind: .undoLastApply, textVal: "還原上次加入（\(formatRelativeDate(lastTime, currentVal: menuData.currentVal))）",
                                      recordItem: menuData.lastApplyBackup.map { [$0] } ?? []))
        }
    }
    return layoutRows
}

private func formatRelativeDate(_ timestamp: Date, currentVal: Date) -> String {
    let cal = Calendar.current
    let hourMin = cal.dateComponents([.hour, .minute], from: timestamp)
    let timeText = String(format: "%02d:%02d", hourMin.hour ?? 0, hourMin.minute ?? 0)
    if cal.isDate(timestamp, inSameDayAs: currentVal) { return "今天 \(timeText)" }
    let dayNum = cal.dateComponents([.month, .day], from: timestamp)
    return "\(dayNum.month ?? 0) 月 \(dayNum.day ?? 0) 日 \(timeText)"
}

public final class MenuBarController: NSObject, NSMenuDelegate {
    private let runDir: String
    private let logDir: String
    private let onBeforeQuit: () -> Void
    private let statusItem: NSStatusItem?
    private let statusMenu = NSMenu()
    /// The icon's count of words waiting comes from these two files alone (readPendingWords).
    private static let wordFiles = ["框選的詞.jsonl", "已經寫進詞庫的.jsonl"]

    private var wordFileWatches: [String: (inode: UInt64, source: DispatchSourceFileSystemObject)] = [:]
    private var wordFilesSeen = ""
    private var runDirWatch: DispatchSourceFileSystemObject?
    private var updateNoteObserver: NSObjectProtocol?
    private var currentIconStatus: OverallStatus?

    public init(runDir: String, logDir: String, attachStatusItem: Bool = true, onBeforeQuit: @escaping () -> Void) {
        self.runDir = runDir
        self.logDir = logDir
        self.onBeforeQuit = onBeforeQuit
        self.statusItem = attachStatusItem ? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) : nil
        super.init()
        statusMenu.delegate = self
        if let statusItem {
            statusItem.menu = statusMenu
            watchWordFiles()
            wordFilesSeen = wordFilesStamp()
            updateStatusIcon()
            TapPermission.observe(queue: .main) { [weak self] _ in self?.updateStatusIcon() }
            updateNoteObserver = DistributedNotificationCenter.default().addObserver(
                forName: UpdateChannel.availableUpdateChanged, object: runDir, queue: .main
            ) { [weak self] _ in self?.updateStatusIcon() }
        }
    }

    deinit {
        if let updateNoteObserver { DistributedNotificationCenter.default().removeObserver(updateNoteObserver) }
    }

    public func rebuildMenu() -> NSMenu {
        menuNeedsUpdate(statusMenu)
        return statusMenu
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        if statusItem != nil { watchWordFiles() }
        let menuData = collectMenuData(runDir: runDir, includeFullMenu: true)
        let appearance = buildMenuLayout(menuData)
        applyToStatusItem(appearance.assessment, wordCount: menuData.pendingWordCount, availableUpdate: menuData.availableUpdate)
        menu.removeAllItems()
        for lineText in appearance.rows { menu.addItem(makeMenuItem(lineText)) }
    }

    private func makeMenuItem(_ lineText: MenuRow) -> NSMenuItem {
        switch lineText.kind {
        case .submenu:
            let menuItem = NSMenuItem(title: lineText.textVal, action: nil, keyEquivalent: "")
            let inside = NSMenu()
            for childRow in lineText.children { inside.addItem(makeMenuItem(childRow)) }
            menuItem.submenu = inside
            menuItem.indentationLevel = lineText.indentLevel
            return menuItem
        case .dismissPendingWord:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(dismissPendingWord), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = lineText.recordItem
            return menuItem
        case .separator:
            return .separator()
        case .detailText:
            let menuItem = NSMenuItem(title: lineText.textVal, action: nil, keyEquivalent: "")
            menuItem.indentationLevel = lineText.indentLevel
            return menuItem
        case .quitCollector:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(quitCollector), keyEquivalent: "")
            menuItem.target = self
            return menuItem
        case .applyNow:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(applyNowAction), keyEquivalent: "")
            menuItem.target = self
            return menuItem
        case .undoLastApply:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(undoLastApplyAction), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = lineText.recordItem
            return menuItem
        case .openMainWindow:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(openMainWindow), keyEquivalent: "")
            menuItem.target = self
            return menuItem
        case .openSettingsAndHistory:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(openSettingsPane), keyEquivalent: "")
            menuItem.target = self
            return menuItem
        case .checkForUpdates:
            let menuItem = NSMenuItem(title: lineText.textVal, action: #selector(checkForUpdatesAction), keyEquivalent: "")
            menuItem.target = self
            return menuItem
        }
    }

    private lazy var outbox = CommandOutbox(path: (runDir as NSString).appendingPathComponent(Phase2Files.command))

    private func sendCommandToPhase2(_ content: String) {
        outbox.send(content)
    }

    @objc(writeNow:) private func applyNowAction(_ sourceVal: Any?) { sendCommandToPhase2("write-now") }
    @objc(checkForUpdates:) private func checkForUpdatesAction(_ sourceVal: Any?) { sendCommandToPhase2(UpdateChannel.checkCommand) }
    @objc(openWindow:) private func openMainWindow(_ sourceVal: Any?) { MainWindowApp.openOrFocus(runDir: runDir, logDir: logDir) }

    @objc(skipWord:) private func dismissPendingWord(_ sourceVal: Any?) {
        guard let recordItem = (sourceVal as? NSMenuItem)?.representedObject as? [String] else { return }
        let dir = runDir
        retryUntilWritten("選單列「不要寫進詞庫」的記號", {
            let words = readPendingWords(runDir: dir).filter { recordItem.contains($0.key) }
            return markPendingWordsDone(runDir: dir, words: words, note: menuDismissedResult) == nil
        })
    }
    @objc(undoLast:) private func undoLastApplyAction(_ sourceVal: Any?) {
        let shown = ((sourceVal as? NSMenuItem)?.representedObject as? [String])?.first
        sendCommandToPhase2(shown.map(undoCommand(forBackup:)) ?? "undo")
    }
    @objc(openSettings:) private func openSettingsPane(_ sourceVal: Any?) {
        MainWindowApp.openOrFocus(runDir: runDir, logDir: logDir, pane: .settings)
    }

    @objc(quitCapture:) private func quitCollector(_ sourceVal: Any?) {
        guard loopIsRunning() else { onBeforeQuit(); return }
        guard MainWindowApp.runningWindow(runDir: runDir) != nil else { quitThroughLoop(); return }
        var taken = false
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: MainWindowApp.quitTakenByWindow, object: runDir, queue: .main) { _ in taken = true }
        center.postNotificationName(MainWindowApp.quitRequested, object: runDir, userInfo: nil, deliverImmediately: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            center.removeObserver(observer)
            if !taken { self?.quitThroughLoop() }
        }
    }

    private func quitThroughLoop() {
        sendCommandToPhase2("quit")
        endDirectlyIfLoopDoesNotRead()
    }

    private func loopIsRunning() -> Bool {
        guard let text = try? String(contentsOfFile: (runDir as NSString).appendingPathComponent("phase2-在跑.txt"), encoding: .utf8),
              let pid = text.split(separator: "\n").first.flatMap({ Int32($0.trimmingCharacters(in: .whitespaces)) }) else { return false }
        return phase2LoopIsRunning(pid)
    }

    private func endDirectlyIfLoopDoesNotRead() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            let command = (self.runDir as NSString).appendingPathComponent("phase2-指令.txt")
            let unread = (try? String(contentsOfFile: command, encoding: .utf8))?.filter { !$0.isWhitespace } == "quit"
            guard unread else { return }
            let busy = ["phase2-套用中.txt", "phase2-忙.txt"].contains {
                FileManager.default.fileExists(atPath: (self.runDir as NSString).appendingPathComponent($0))
            }
            if self.loopIsRunning() && busy { self.endDirectlyIfLoopDoesNotRead(); return }
            try? FileManager.default.removeItem(atPath: command)
            self.onBeforeQuit()
        }
    }

    private func updateStatusIcon() {
        let menuData = collectMenuData(runDir: runDir, includeFullMenu: false)
        applyToStatusItem(assessOverallStatus(menuData), wordCount: menuData.pendingWordCount,
                          availableUpdate: menuData.availableUpdate)
    }

    private var currentIconWordCount = -1

    private func applyToStatusItem(_ assessment: StatusAssessment, wordCount: Int, availableUpdate: String?) {
        guard let statusButton = statusItem?.button else { return }
        // A new version is the quietest thing here: only when nothing else is shown next to the icon.
        let updateNote = assessment.statusKind == .normal && wordCount == 0 ? availableUpdate : nil
        let tip = updateNote.map { "有新版本 \($0)" } ?? assessment.LogEntry
        if currentIconStatus == assessment.statusKind && statusButton.toolTip == tip && currentIconWordCount == wordCount { return }
        currentIconStatus = assessment.statusKind
        currentIconWordCount = wordCount

        let keyboardIcon = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Zyfixer")
        keyboardIcon?.isTemplate = true
        let addedWord = (wordCount > 0 ? " \(wordCount)" : "") + (assessment.statusKind == .warning ? "！" : "")
            + (updateNote != nil ? " •" : "")
        statusButton.image = keyboardIcon
        statusButton.title = addedWord
        statusButton.imagePosition = statusButton.title.isEmpty ? .imageOnly : .imageLeading
        statusButton.appearsDisabled = false
        statusButton.toolTip = tip
    }

    /// Each word file is watched where it is (appends, and a file put in its place); while one is missing, run/ is
    /// watched for it to appear. run/ also changes with every status.json write, so the icon is redone only when one
    /// of the two files is not as it was.
    private func watchWordFiles() {
        var missing = false
        for name in Self.wordFiles {
            let path = (runDir as NSString).appendingPathComponent(name)
            var st = stat()
            guard stat(path, &st) == 0 else {
                wordFileWatches[name]?.source.cancel()
                wordFileWatches[name] = nil
                missing = true
                continue
            }
            if wordFileWatches[name]?.inode == UInt64(st.st_ino) { continue }
            wordFileWatches[name]?.source.cancel()
            wordFileWatches[name] = nil
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { missing = true; continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                                   eventMask: [.write, .extend, .delete, .rename],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in self?.wordFilesMayHaveChanged() }
            source.setCancelHandler { close(fd) }
            source.resume()
            wordFileWatches[name] = (UInt64(st.st_ino), source)
        }
        if missing { watchRunDirectory() } else { stopWatchingDirectory() }
    }

    private func wordFilesStamp() -> String {
        Self.wordFiles.map { name -> String in
            var st = stat()
            guard stat((runDir as NSString).appendingPathComponent(name), &st) == 0 else { return "-" }
            return "\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    private func wordFilesMayHaveChanged() {
        watchWordFiles()
        let stamp = wordFilesStamp()
        guard stamp != wordFilesSeen else { return }
        wordFilesSeen = stamp
        updateStatusIcon()
    }

    private func watchRunDirectory() {
        guard runDirWatch == nil else { return }
        let pidValue = open(runDir, O_EVTONLY)
        guard pidValue >= 0 else { return }
        let sourceVal = DispatchSource.makeFileSystemObjectSource(fileDescriptor: pidValue,
                                                                 eventMask: [.write, .delete, .rename],
                                                                 queue: .main)
        sourceVal.setEventHandler { [weak self] in
            guard let self, let sourceVal = self.runDirWatch else { return }
            if !sourceVal.data.isDisjoint(with: [.delete, .rename]) { self.stopWatchingDirectory() }
            self.wordFilesMayHaveChanged()
        }
        sourceVal.setCancelHandler { close(pidValue) }
        runDirWatch = sourceVal
        sourceVal.resume()
    }

    private func stopWatchingDirectory() {
        runDirWatch?.cancel()
        runDirWatch = nil
    }
}
