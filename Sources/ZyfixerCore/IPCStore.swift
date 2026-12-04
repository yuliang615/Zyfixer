import AppKit
import Foundation

public enum IPCStore {
    public static let statusChangedNotification = Notification.Name("app.zyfixer.Zyfixer.statusChanged")
    public static let collectorStartOverStatus: Int32 = 85

    @discardableResult
    public static func writeText(_ text: String, to path: String) -> Bool {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            return true
        } catch {
            return false
        }
    }

    public enum ExclusiveWriteResult: Equatable { case written, alreadyExists, failed }

    public static func writeTextExclusively(_ text: String, to path: String) -> ExclusiveWriteResult {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let temp = (dir as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try text.write(toFile: temp, atomically: false, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp)
        } catch {
            try? fm.removeItem(atPath: temp)
            return .failed
        }
        defer { unlink(temp) }
        if link(temp, path) == 0 { return .written }
        return errno == EEXIST ? .alreadyExists : .failed
    }
}

public enum EngineWorkerLock {
    public static let fileName = "engine-worker.lock"
    private static var heldFD: Int32 = -1

    private static func openFile(runDir: String) -> Int32 {
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        return open((runDir as NSString).appendingPathComponent(fileName), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    }

    @discardableResult
    public static func holdForLifetime(runDir: String) -> Bool {
        let fd = openFile(runDir: runDir)
        guard fd >= 0 else { return false }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            close(fd)
            return false
        }
        heldFD = fd
        return true
    }

    public static func isFree(runDir: String) -> Bool {
        let fd = openFile(runDir: runDir)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) == 0
    }
}

public enum RunFileLock {
    public static func with<T>(_ path: String, _ body: () throws -> T) rethrows -> T {
        let fd = open(path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        if fd >= 0 { while flock(fd, LOCK_EX) != 0 && errno == EINTR {} }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        return try body()
    }
}

public enum Phase2Files {
    public static let running = "phase2-在跑.txt"
    public static let command = "phase2-指令.txt"
    public static let applying = "phase2-套用中.txt"
    public static let lastApply = "phase2-上次套用.txt"
    public static let undoResult = "撤回結果.txt"
    public static let undone = "撤回過的備份.txt"
    public static let practiceFocus = "練習框.txt"
    public static let practiceWord = "練習記到的詞.json"
    public static let practiceAnswer = "練習讀音現在打出.txt"
    public static let onboardingDone = "引導做完了.txt"
    public static let onboardingRequest = "引導要求.txt"
    public static let showPane = "視窗要看的頁.txt"
    public static let removeRequest = "待移除的詞.json"
    public static let removeResult = "移除結果.txt"
    public static let removedHistory = "已經移除的紀錄.txt"
    public static let permissionError = "權限啟動失敗.txt"
    /// The version a scheduled update check found and has not shown yet (UpdateChannel.availableUpdate).
    public static let availableUpdate = "有新版.txt"
    /// Written by the old version just before Sparkle replaces the app and opens the new one; the launcher of the new
    /// one takes it (and deletes it) to start quietly. Its name is repeated in Sources/ZyfixerApp/main.swift, which has
    /// no dependencies.
    public static let relaunchedByUpdate = "更新後重開.txt"
}

public struct RemoveWordJob: Codable, Equatable {
    public let key: String
    public let word: String
    public let reading: String
    public let left: String
    public var queuedAt: Double?

    public init(key: String, word: String, reading: String, left: String, queuedAt: Double? = nil) {
        self.key = key
        self.word = word
        self.reading = reading
        self.left = left
        self.queuedAt = queuedAt
    }

    public static func == (a: RemoveWordJob, b: RemoveWordJob) -> Bool {
        a.key == b.key && a.word == b.word && a.reading == b.reading && a.left == b.left
    }
}

public enum WordPair {
    public static func key(word: String, reading: String) -> String {
        word + "\u{1}" + reading.filter { !$0.isWhitespace && $0 != "ˉ" }
    }
}

extension Array where Element == RemoveWordJob {
    public var distinctWordCount: Int {
        Set(map { WordPair.key(word: $0.word, reading: $0.reading) }).count
    }
}

public enum AppNames {
    private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    public static func display(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "<private>" || trimmed == "不知道" || trimmed == "讀不到" { return "不知道是哪個程式" }
        lock.lock(); defer { lock.unlock() }
        if let known = cache[trimmed] { return known }
        var name = trimmed
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            if let local = localizedName(url) {
                name = local
            } else {
                let shown = FileManager.default.displayName(atPath: url.path)
                name = shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
            }
        }
        cache[trimmed] = name
        return name
    }

    private static func localizedName(_ url: URL) -> String? {
        guard let bundle = Bundle(url: url) else { return nil }
        let languages = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: Locale.preferredLanguages)
        let table = bundle.path(forResource: "InfoPlist", ofType: "loctable").flatMap { NSDictionary(contentsOfFile: $0) }
        for language in languages {
            let strings = bundle.path(forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: language)
                .flatMap { NSDictionary(contentsOfFile: $0) }
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let s = strings?[key] as? String, !s.isEmpty { return s }
                if let s = (table?[language] as? [String: Any])?[key] as? String, !s.isEmpty { return s }
            }
        }
        return nil
    }
}

public enum SystemPermissions {
    public static var permissionHolder: String { ProcessInfo.processInfo.environment["ZYFIXER_APP"] != nil ? "Zyfixer" : "終端機" }

    public enum FullDiskAccessState { case granted, missing }

    public static func fullDiskAccess() -> FullDiskAccessState {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if fd >= 0 { close(fd); return .granted }
        return (errno == EPERM || errno == EACCES) ? .missing : .granted
    }

    /// Data folder of the Apple Zhuyin container: the folder the folder panel offers. Measured on 15.7.3, 27.2.1 and
    /// 27.3: the panel opens with it as the current folder, and allowing it keeps working after relaunch, reboot,
    /// login start and for child processes (allowing the container folder itself does not last on 27.2.1).
    public static var imeContainerData: String {
        (realHomeDirectoryPath() as NSString).appendingPathComponent("Library/Containers/com.apple.inputmethod.TCIM/Data")
    }

    /// Library folder inside that Data folder; LanguageModeling (the learning data) lives under it.
    public static var imeContainerLibrary: String {
        (imeContainerData as NSString).appendingPathComponent("Library")
    }

    public static var addressBookFolder: String {
        (realHomeDirectoryPath() as NSString).appendingPathComponent("Library/Application Support/AddressBook")
    }

    static var chosenFoldersPath: String {
        (realHomeDirectoryPath() as NSString).appendingPathComponent("Library/Application Support/Zyfixer/chosen-folders.txt")
    }

    /// Folders the person picked in a folder panel. A folder is only ever opened after it was picked here, so a
    /// Mac that would ask "access data from other apps" never sees that question from a status check.
    public static func chosenFolders() -> Set<String> {
        guard let text = try? String(contentsOfFile: chosenFoldersPath, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map(String.init))
    }

    public static func recordChosenFolder(_ path: String) {
        var folders = chosenFolders()
        folders.insert(path)
        try? FileManager.default.createDirectory(atPath: (chosenFoldersPath as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? folders.sorted().joined(separator: "\n").write(toFile: chosenFoldersPath, atomically: true, encoding: .utf8)
    }

    public static func canList(_ folder: String) -> Bool {
        guard let dir = opendir(folder) else { return false }
        closedir(dir)
        return true
    }

    /// What Zyfixer needs to back up and update the Zhuyin learning data: either Full Disk Access, or the container's
    /// Library folder picked once in a folder panel. Measured by actually opening the folder, never by version.
    public static func learningDataAccess() -> FullDiskAccessState {
        if fullDiskAccess() == .granted { return .granted }
        guard chosenFolders().contains(where: { $0 == imeContainerData || $0 == imeContainerLibrary }) else { return .missing }
        return canList(imeContainerLibrary) ? .granted : .missing
    }

    public static func contactsReadable() -> Bool {
        if fullDiskAccess() == .granted { return true }
        return chosenFolders().contains(addressBookFolder) && canList(addressBookFolder)
    }
}

public func realHomeDirectoryPath() -> String {
    if let itemEntry = getpwuid(getuid()), let filePath = itemEntry.pointee.pw_dir {
        return String(cString: filePath)
    }
    return NSHomeDirectory()
}

func readLiveCollectorStatus(runDir: String) -> [String: Any]? {
    let pidPath = (runDir as NSString).appendingPathComponent("engine.pid")
    guard let pidText = try? String(contentsOfFile: pidPath, encoding: .utf8),
          let pid = pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)),
          pid > 0, kill(pid, 0) == 0 else { return nil }
    let statusPath = (runDir as NSString).appendingPathComponent("status.json")
    guard let data = FileManager.default.contents(atPath: statusPath),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    return obj
}

public func collectorReportsComposing(runDir: String) -> Bool {
    guard let obj = readLiveCollectorStatus(runDir: runDir),
          let composing = obj["組字中"] as? String else { return false }
    return !composing.isEmpty
}

public func collectorReportsComposingOrPanelOpen(runDir: String) -> Bool {
    guard let obj = readLiveCollectorStatus(runDir: runDir) else { return false }
    let composing = (obj["組字中"] as? String) ?? ""
    let panelOpen = (obj["選字視窗開著"] as? Bool) ?? false
    return !composing.isEmpty || panelOpen
}

public func startWatchingParent(onExit: @escaping () -> Void) {
    let original = getppid()
    if original == 1 {
        DispatchQueue.main.async { onExit() }
        return
    }
    Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
        if getppid() != original {
            timer.invalidate()
            onExit()
        }
    }
}

public let args = CommandLine.arguments

public func arg(_ name: String, _ fallback: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return fallback
}

public func unrecognizedArguments(takingValue: [String], alone: [String]) -> [String] {
    var unknown: [String] = []
    var k = 1
    while k < args.count {
        let a = args[k]
        if takingValue.contains(a) { k += 2; continue }
        if alone.contains(a) { k += 1; continue }
        unknown.append(a); k += 1
    }
    return unknown
}

public func validateSharedFlags() {
    func stop(_ why: String) -> Never { print(why + "所以什麼都沒做。"); exit(2) }
    for name in ["--run-dir", "--project", "--log-dir", "--home", "--staging",
                 "--framed-since", "--framed-before"] {
        guard let i = args.firstIndex(of: name) else { continue }
        guard i + 1 < args.count else { stop("\(name) 後面要接一個值，你沒有給（它是最後一個參數）。") }
        if args[i + 1].isEmpty { stop("\(name) 後面接的是空的（多半是腳本裡的變數沒有值）。") }
    }
    let realHome = (realHomeDirectoryPath() as NSString).resolvingSymlinksInPath
    for name in ["--home", "--staging"] {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { continue }
        var path = (args[i + 1] as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(path) }
        let resolved = ((path as NSString).standardizingPath as NSString).resolvingSymlinksInPath
        if resolved == realHome || resolved.hasPrefix(realHome + "/Library") {
            stop("\(name) 要給一份複製出來的家目錄，你給的「\(args[i + 1])」是你真正的家目錄（或它的 Library 裡面）。")
        }
    }
}

private let clockStampFormat: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()

public func clockStamp() -> String { clockStampFormat.string(from: Date()) }

@discardableResult
public func writeQuietly(_ text: String, to fd: Int32 = STDERR_FILENO) -> Bool {
    let bytes = Array(text.utf8)
    var done = 0
    while done < bytes.count {
        let n = bytes[done...].withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
        if n < 0 {
            if errno == EINTR { continue }
            return false
        }
        done += n
    }
    return true
}

public func retryUntilWritten(_ what: String, _ attempt: @escaping () -> Bool, then done: @escaping () -> Void = {}) {
    if attempt() { done(); return }
    writeQuietly("⚠ \(what)寫不進 Zyfixer 的資料夾，每秒自動再試，寫進去為止。\n")
    func again(_ tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard attempt() else { again(tries + 1); return }
            writeQuietly("\(what)試到第 \(tries) 次寫進去了。\n")
            done()
        }
    }
    again(2)
}

public final class CommandOutbox {
    private let path: String
    private var queue: [String] = []
    private var waiting = false

    public init(path: String) { self.path = path }

    public func send(_ command: String) {
        queue.append(command)
        guard !waiting else { return }
        flush()
    }

    private func flush() {
        guard let next = queue.first else { waiting = false; return }
        waiting = true
        switch IPCStore.writeTextExclusively(next, to: path) {
        case .written:
            queue.removeFirst()
            flush()
        case .alreadyExists:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.flush() }
        case .failed:
            var last = IPCStore.ExclusiveWriteResult.failed
            retryUntilWritten("給背景迴圈的指令「\(next)」", {
                last = IPCStore.writeTextExclusively(next, to: self.path)
                return last != .failed
            }) { [weak self] in
                guard let self else { return }
                if last == .written { self.queue.removeFirst() }
                self.flush()
            }
        }
    }
}
