import Foundation
import SQLite3
import ZyfixerCore
import ZyfixerApple

typealias Word = PendingWord

struct Job {
    let word: Word
    let keys: String
}

func somethingExists(at path: String) throws -> Bool {
    var st = stat()
    if lstat(path, &st) == 0 { return true }
    let code = errno
    if code == ENOENT || code == ENOTDIR { return false }
    throw NSError(domain: "Zyfixer", code: Int(code), userInfo: [NSLocalizedDescriptionKey:
        "看不到 \(path)（\(String(cString: strerror(code)))）"])
}

func makeCopy(named: String, from backup: String?, lex: String, lm: String) throws -> String {
    let fm = FileManager.default
    let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("zyfixer-apply-\(named)-\(getpid())")
    try? fm.removeItem(atPath: base)
    let srcLex = backup.map { $0 + "/" + UserDictionaryStore.lexiconInBackup } ?? lex
    let srcLM = backup.map { $0 + "/" + UserDictionaryStore.modelInBackup } ?? lm
    do {
        try fm.createDirectory(atPath: base + "/Library/Dictionaries", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: base + "/Library/LanguageModeling", withIntermediateDirectories: true)
        if try somethingExists(at: srcLex) {
            try fm.copyItem(atPath: srcLex, toPath: base + "/" + UserDictionaryStore.lexiconInHome)
        }
        if try somethingExists(at: srcLM) {
            try fm.copyItem(atPath: srcLM, toPath: base + "/" + UserDictionaryStore.modelInCopy)
        }
    } catch {
        try? fm.removeItem(atPath: base)
        throw error
    }
    return base
}

func removeLeftoverJournals(of path: String) throws {
    for suffix in ["-journal", "-wal", "-shm"] where try somethingExists(at: path + suffix) {
        try FileManager.default.removeItem(atPath: path + suffix)
        print("（拿掉舊的 \((path as NSString).lastPathComponent)\(suffix)：蘋果注音被結束時正在寫這個檔留下的，留著會把剛換上的檔改壞。）")
    }
}

func replace(_ src: String, into dst: String) throws {
    let fm = FileManager.default
    let tmp = dst + ".zyfixer-new"
    try? fm.removeItem(atPath: tmp)
    if !fm.fileExists(atPath: dst) {
        try fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.copyItem(atPath: src, toPath: tmp)
        if rename(tmp, dst) != 0 {
            let why = String(cString: strerror(errno))
            try? fm.removeItem(atPath: tmp)
            throw NSError(domain: "Zyfixer", code: 1, userInfo: [NSLocalizedDescriptionKey: "放不進 \(dst)（\(why)）"])
        }
        return
    }
    try fm.copyItem(atPath: src, toPath: tmp)
    if renamex_np(tmp, dst, UInt32(RENAME_SWAP)) != 0 {
        do { _ = try fm.replaceItemAt(URL(fileURLWithPath: dst), withItemAt: URL(fileURLWithPath: tmp)) } catch {
            try? fm.removeItem(atPath: tmp)
            throw error
        }
    } else {
        try? fm.removeItem(atPath: tmp)
    }
}

let absentListFile = "原本沒有的檔案.txt"
let absentLexiconEntry = UserDictionaryStore.lexiconInBackup
let absentModelEntry = UserDictionaryStore.modelInBackup

func absentName(_ entry: String) -> String { entry == absentModelEntry ? "學習資料" : "詞庫" }

func copyLearning(lex: String, lm: String, into dir: String) throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: dir + "/Dictionaries", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: dir + "/LanguageModeling", withIntermediateDirectories: true)
    var absent: [String] = []
    if try somethingExists(at: lex) { try fm.copyItem(atPath: lex, toPath: dir + "/" + absentLexiconEntry) }
    else { absent.append(absentLexiconEntry) }
    if try somethingExists(at: lm) { try fm.copyItem(atPath: lm, toPath: dir + "/" + absentModelEntry) }
    else { absent.append(absentModelEntry) }
    if !absent.isEmpty {
        try (absent.joined(separator: "\n") + "\n").write(toFile: dir + "/" + absentListFile, atomically: true, encoding: .utf8)
    }
}

func absentInBackup(_ dir: String) -> Set<String> {
    let text = (try? String(contentsOfFile: dir + "/" + absentListFile, encoding: .utf8)) ?? ""
    return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
}

func backupIsComplete(_ dir: String) -> Bool {
    let fm = FileManager.default
    let absent = absentInBackup(dir)
    let lexOK = absent.contains(absentLexiconEntry) || fm.fileExists(atPath: dir + "/" + absentLexiconEntry)
    let modelOK = absent.contains(absentModelEntry) || fm.fileExists(atPath: dir + "/" + absentModelEntry + "/dynamic.dat")
    return lexOK && modelOK
}

func installModelFolder(_ source: String, at destination: String) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: source) else { return }
    let parent = (destination as NSString).deletingLastPathComponent
    let containerData = ((parent as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
    guard fm.fileExists(atPath: containerData) else {
        throw NSError(domain: "Zyfixer", code: 2, userInfo: [NSLocalizedDescriptionKey:
            "蘋果注音還沒在這個帳號跑過（找不到它的資料夾 \(containerData)），學習資料放不進去"])
    }
    try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
    let tmp = destination + ".zyfixer-new"
    try? fm.removeItem(atPath: tmp)
    try fm.copyItem(atPath: source, toPath: tmp)
    if rename(tmp, destination) != 0 {
        let why = String(cString: strerror(errno))
        try? fm.removeItem(atPath: tmp)
        throw NSError(domain: "Zyfixer", code: 1, userInfo: [NSLocalizedDescriptionKey: "放不進 \(destination)（\(why)）"])
    }
}

func backUpBeforeUndo(home: String, lex: String, lm: String) throws -> String {
    let fm = FileManager.default
    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        .replacingOccurrences(of: "-", with: "")
    var path = (BackupStore.defaultRoot(realHome: home) as NSString)
        .appendingPathComponent("phase2-undo-\(stamp)-\(Int(Date().timeIntervalSince1970))")
    if fm.fileExists(atPath: path) {
        var n = 2
        while fm.fileExists(atPath: "\(path)-\(n)") { n += 1 }
        path += "-\(n)"
    }
    do { try copyLearning(lex: lex, lm: lm, into: path) } catch {
        try? fm.removeItem(atPath: path)
        throw error
    }
    return path
}

let modelFiles = ["dynamic.dat", "cache.dat", "meta.dat", "lexdb.dat", "tags.dat", "Info.plist"]

/// `killed` collects every Apple Zhuyin process ended here (also when it throws), for `waitForAppleZhuyinReady`.
func restore(backup: String, lex: String, lm: String, killed: inout [Int32]) throws {
    finishWhatFollowsWhateverComes()
    killed += killZhuyin()
    defer { killed += killZhuyinStartedDuringSwap() }
    try restoreFiles(backup: backup, lex: lex, lm: lm)
}

func restoreFiles(backup: String, lex: String, lm: String) throws {
    let fm = FileManager.default
    func remove(_ path: String) throws {
        if try somethingExists(at: path) { try fm.removeItem(atPath: path) }
    }
    let absent = absentInBackup(backup)
    try removeLeftoverJournals(of: lex)
    if absent.contains(absentLexiconEntry) {
        try remove(lex)
    } else {
        try replace(backup + "/" + absentLexiconEntry, into: lex)
    }
    try removeLeftoverJournals(of: lm + "/lexdb.dat")
    if absent.contains(absentModelEntry) {
        try remove(lm)
    } else {
        for f in modelFiles {
            let s = backup + "/" + absentModelEntry + "/" + f
            if fm.fileExists(atPath: s) { try replace(s, into: lm + "/" + f) }
            else { try remove(lm + "/" + f) }
        }
    }
}

func finishWhatFollowsWhateverComes() {
    for sig in [SIGINT, SIGHUP, SIGTERM, SIGPIPE] { signal(sig, SIG_IGN) }
}

@discardableResult
func killZhuyin() -> [Int32] {
    TrackingHandover.begin()
    KeyHold.begin()
    let old = AppleZhuyinDebugLog.appleZhuyinPIDs()
    writeQuietly("\(clockStamp())　重開蘋果注音：開始（結束舊的行程 \(old.map(String.init).joined(separator: "、"))）。\n", to: STDERR_FILENO)
    for pid in old { kill(pid, SIGKILL) }
    let start = Date()
    while Date().timeIntervalSince(start) < 2, old.contains(where: { kill($0, 0) == 0 }) {
        Thread.sleep(forTimeInterval: 0.002)
    }
    return old
}

@discardableResult
func killZhuyinStartedDuringSwap() -> [Int32] {
    guard !AppleZhuyinDebugLog.appleZhuyinPIDs().isEmpty else { return [] }
    print("（換檔的那一下蘋果注音被叫起來了，它讀到的是舊檔案，所以再重開它一次。）")
    return killZhuyin()
}

func restartedLine(since began: Date) -> String {
    "蘋果注音重新接手按鍵了：從結束它到它回來一共 \(Int((Date().timeIntervalSince(began) * 1000).rounded())) 毫秒（含換檔）。"
}

func tokensTyped(_ path: String) -> Int? {
    guard let d = FileManager.default.contents(atPath: path),
          let o = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any]
    else { return nil }
    if let n = o["numberOfTokensTyped"] as? Int { return n }
    if let n = o["numberOfTokensTyped"] as? Double, n.isFinite, n >= Double(Int.min), n < Double(Int.max) { return Int(n) }
    return nil
}

func checkCopyBeforeSwap(backupLM bkLM: String, stagingLM stLM: String, modelWasAbsent: Bool, thisRound: Set<String>,
                         written: [(word: String, syllables: [String])] = [])
    -> (tampered: [String], newWords: [String], readingsBack: [String]) {
    var tampered: [String] = []
    if !modelWasAbsent, adaptationVersion(bkLM + "meta.dat") != adaptationVersion(stLM + "meta.dat") {
        tampered.append("meta.dat 的調適版本號（\(adaptationVersion(bkLM + "meta.dat") ?? "讀不到") → "
                        + "\(adaptationVersion(stLM + "meta.dat") ?? "讀不到")）")
    }
    var newWords: [String] = []
    var readingsBack: [String] = []
    func readingCameBack(_ was: LexdbRow, _ now: LexdbRow) -> Bool {
        let c = was.columns, n = now.columns
        guard c[2] == lexdbNoReading, c[4] == lexdbNoReading, n[0] == c[0], n[1] == c[1], n[3] == c[3] else { return false }
        return written.contains { job in
            job.word == was.surface && lexdbZhuyin(job.syllables).map { n[4] == $0.reading && n[2] == $0.lengths } == true
        }
    }
    switch lexdbRows(bkLM + "lexdb.dat").flatMap({ before in lexdbRows(stLM + "lexdb.dat").map { (before, $0) } }) {
    case .failure(let e):
        tampered.append("lexdb.dat 讀不出來（\(e.why)）")
    case .success(let (before, after)):
        var changed = 0
        for (id, row) in before.sorted(by: { $0.key < $1.key }) {
            guard let now = after[id] else { changed += 1; continue }
            if now == row { continue }
            if readingCameBack(row, now) { readingsBack.append(row.surface) } else { changed += 1 }
        }
        let added = after.filter { before[$0.key] == nil }
        let addedWords = added.values.map(\.surface)
        if changed > 0 {
            tampered.append("lexdb.dat 原本的詞有 \(changed) 個被改動或不見了")
        } else if let maxBefore = before.keys.max(), added.keys.contains(where: { $0 <= maxBefore }) {
            tampered.append("lexdb.dat 多出來的詞用了舊的詞號")
        } else if !Set(addedWords).isSubset(of: thisRound) {
            tampered.append("lexdb.dat 多了 \(addedWords.filter { !thisRound.contains($0) }.count) 個不是這一輪讓蘋果學的詞")
        } else {
            newWords = addedWords
        }
    }
    for f in ["tags.dat", "Info.plist"] where !modelWasAbsent && sha(bkLM + f) != sha(stLM + f) {
        tampered.append(f)
    }
    return (tampered, newWords, readingsBack)
}

func adaptationVersion(_ path: String) -> String? {
    guard let d = FileManager.default.contents(atPath: path),
          let o = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any]
    else { return nil }
    return o["adaptationVersion"] as? String
}

struct LexdbRow: Equatable {
    let columns: [Data?]
    var surface: String { columns[3].flatMap { String(data: $0, encoding: .utf8) } ?? "" }
}

struct LexdbReadFailure: Error { let why: String }

func lexdbRows(_ path: String) -> Result<[Int64: LexdbRow], LexdbReadFailure> {
    guard FileManager.default.fileExists(atPath: path) else { return .success([:]) }
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return .failure(LexdbReadFailure(why: "打不開")) }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    let sql = "SELECT TokenID, PinyinReading, PinyinSyllableLengths, ZhuyinSyllableLengths, Surface, ZhuyinReading FROM Words"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .failure(LexdbReadFailure(why: "讀不出 Words 表")) }
    defer { sqlite3_finalize(stmt) }
    var rows: [Int64: LexdbRow] = [:]
    var step = sqlite3_step(stmt)
    while step == SQLITE_ROW {
        defer { step = sqlite3_step(stmt) }
        let columns: [Data?] = (1...5).map { i in
            guard let p = sqlite3_column_blob(stmt, Int32(i)) else { return nil }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, Int32(i))))
        }
        rows[sqlite3_column_int64(stmt, 0)] = LexdbRow(columns: columns)
    }
    guard step == SQLITE_DONE else { return .failure(LexdbReadFailure(why: "詞表沒有讀完（\(String(cString: sqlite3_errmsg(db)))）")) }
    return .success(rows)
}

func sha(_ path: String) -> String {
    guard let d = FileManager.default.contents(atPath: path) else { return "(沒有)" }
    var h: UInt64 = 1469598103934665603
    for b in d { h = (h ^ UInt64(b)) &* 1099511628211 }
    return String(h, radix: 16)
}

public struct ApplyResultFile: Codable, Equatable {
    public var ended: Double
    public var began: Double
    public var kind: String
    public var sentence: String
    public var output: String

    public init(ended: Double, began: Double, kind: String, sentence: String, output: String) {
        self.ended = ended; self.began = began; self.kind = kind; self.sentence = sentence; self.output = output
    }

    public static func read(_ path: String) -> ApplyResultFile? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return Phase2ResultFile.decode(ApplyResultFile.self, text)
    }
}

public struct UndoResultFile: Codable, Equatable {
    public var ended: Double
    public var kind: String
    public var sentence: String
    public var backup: String
    public var writeTime: Double?

    public init(ended: Double, kind: String, sentence: String, backup: String, writeTime: Double? = nil) {
        self.ended = ended; self.kind = kind; self.sentence = sentence; self.backup = backup; self.writeTime = writeTime
    }

    public static func read(_ path: String) -> UndoResultFile? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return Phase2ResultFile.decode(UndoResultFile.self, text)
    }
}

public struct RemoveResultFile: Codable, Equatable {
    public var ended: Double
    public var kind: String
    public var sentence: String
    public var removedKeys: [String]
    public var reason: String?

    public init(ended: Double, kind: String, sentence: String, removedKeys: [String], reason: String? = nil) {
        self.ended = ended; self.kind = kind; self.sentence = sentence; self.removedKeys = removedKeys; self.reason = reason
    }

    public static func read(_ path: String) -> RemoveResultFile? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return Phase2ResultFile.decode(RemoveResultFile.self, text)
    }
}

public func removeRetrySentence(_ result: RemoveResultFile?, attempt: Double) -> String? {
    guard let result, result.ended >= attempt - 1.0, result.kind == "failed" || result.kind == "composing",
          !result.sentence.isEmpty else { return nil }
    return result.sentence
}

public func removeStoppedSentence(_ result: RemoveResultFile?, attempt: Double) -> String? {
    guard let result, result.ended >= attempt - 1.0, result.kind == "stopped", !result.sentence.isEmpty else { return nil }
    return result.sentence
}

public func stalledApplySentence(_ result: ApplyResultFile?, oldestPending: Date?, applying: Bool) -> String? {
    guard !applying, let result, result.kind == "partial", !result.sentence.isEmpty,
          let oldestPending, result.ended > oldestPending.timeIntervalSince1970 else { return nil }
    return result.sentence
}

public enum Phase2ResultFile {
    public static var now: Double { Double(Int(Date().timeIntervalSince1970)) }

    public static func write<T: Encodable>(_ value: T, to path: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        guard text.first == "{", let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
