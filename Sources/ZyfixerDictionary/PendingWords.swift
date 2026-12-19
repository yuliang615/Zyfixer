import Foundation
import ZyfixerCore
import ZyfixerApple

public struct PendingWord {
    public let time: String
    public let word: String
    public let reading: String
    public let original: String
    public let leftContext: String
    public let leftTrusted: Bool
    public var leftReadings: [String]? = nil
    /// Set only when the framed word had part of its own composition on its left (see `CompositionSegment`).
    public var documentLeft: String? = nil
    public var compositionLeft: [CompositionSegment]? = nil
    public let date: Date?
    public var usedLeft: String { leftTrusted ? leftContext : "" }
    public var key: String { time + "\u{1}" + word }
    public var groupKey: String {
        word + "\u{1}" + reading.filter { !$0.isWhitespace && $0 != "ˉ" }
    }

    public init(time: String, word: String, reading: String, original: String, leftContext: String, leftTrusted: Bool, leftReadings: [String]? = nil, date: Date?) {
        self.time = time
        self.word = word
        self.reading = reading
        self.original = original
        self.leftContext = leftContext
        self.leftTrusted = leftTrusted
        self.leftReadings = leftReadings
        self.date = date
    }
}

private let iso8601Lock = NSLock()
private let iso8601Formatter = ISO8601DateFormatter()

public func parseISO8601(_ string: String) -> Date? {
    if let date = parseInternetDateTime(string) { return date }
    iso8601Lock.lock()
    defer { iso8601Lock.unlock() }
    return iso8601Formatter.date(from: string)
}

/// `YYYY-MM-DDTHH:MM:SS` then `Z` or `±HH:MM`, the form Zyfixer writes, read without ISO8601DateFormatter: that one loads
/// ICU's date symbols on every call (a quarter of the app's main loop when the loop re-read every framed record on each
/// wake-up). Any other form, a field out of its range, or a year before 1970 (timegm gives -1 before 1900 on macOS) gives
/// nil and is left to the formatter.
func parseInternetDateTime(_ string: String) -> Date? {
    let b = Array(string.utf8.prefix(26))
    guard b.count == 20 || b.count == 25 else { return nil }
    func number(_ at: Int, _ count: Int) -> Int? {
        var value = 0
        for i in at..<(at + count) {
            guard b[i] >= UInt8(ascii: "0"), b[i] <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int(b[i] - UInt8(ascii: "0"))
        }
        return value
    }
    guard b[4] == UInt8(ascii: "-"), b[7] == UInt8(ascii: "-"), b[10] == UInt8(ascii: "T"),
          b[13] == UInt8(ascii: ":"), b[16] == UInt8(ascii: ":"),
          let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
          let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2) else { return nil }
    var offset = 0
    if b.count == 20 {
        guard b[19] == UInt8(ascii: "Z") else { return nil }
    } else {
        guard b[19] == UInt8(ascii: "+") || b[19] == UInt8(ascii: "-"), b[22] == UInt8(ascii: ":"),
              let offsetHours = number(20, 2), let offsetMinutes = number(23, 2),
              offsetHours <= 23, offsetMinutes <= 59 else { return nil }
        offset = (offsetHours * 3600 + offsetMinutes * 60) * (b[19] == UInt8(ascii: "-") ? -1 : 1)
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let monthDays = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard year >= 1970, (1...12).contains(month), day >= 1, day <= monthDays[month - 1],
          hour <= 23, minute <= 59, second <= 59 else { return nil }
    var t = tm()
    t.tm_year = Int32(year - 1900)
    t.tm_mon = Int32(month - 1)
    t.tm_mday = Int32(day)
    t.tm_hour = Int32(hour)
    t.tm_min = Int32(minute)
    t.tm_sec = Int32(second)
    return Date(timeIntervalSince1970: TimeInterval(Int(timegm(&t)) - offset))
}

public struct PendingWordGroup {
    public var records: [PendingWord]
    public var word: String { records.first?.word ?? "" }
    public var reading: String { records.first?.reading ?? "" }
    public var newest: Date? { records.compactMap(\.date).max() }
    public init(records: [PendingWord]) { self.records = records }
}

private func fileStamp(_ path: String) -> JSONLinesCache.Stamp? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    return JSONLinesCache.Stamp(device: Int64(st.st_dev), inode: UInt64(st.st_ino), size: Int64(st.st_size),
                                seconds: Int64(st.st_mtimespec.tv_sec), nanoseconds: Int64(st.st_mtimespec.tv_nsec))
}

private func jsonLines(_ path: String) -> [[String: Any]] {
    guard let stamp = fileStamp(path) else {
        JSONLinesCache.forget(path)
        return []
    }
    if let known = JSONLinesCache.records(path, stamp) { return known }
    let records: [[String: Any]] = autoreleasepool {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        return data.split(separator: 0x0A).compactMap { line in
            autoreleasepool {
                (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            }
        }
    }
    if fileStamp(path) == stamp {
        JSONLinesCache.keep(path, stamp, records)
    }
    return records
}

private enum JSONLinesCache {
    struct Stamp: Equatable {
        var device: Int64, inode: UInt64, size: Int64, seconds: Int64, nanoseconds: Int64
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: (stamp: Stamp, records: [[String: Any]])] = [:]

    static func records(_ path: String, _ stamp: Stamp) -> [[String: Any]]? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = known[path], entry.stamp == stamp else { return nil }
        return entry.records
    }

    static func keep(_ path: String, _ stamp: Stamp, _ records: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        known[path] = (stamp, records)
    }

    static func forget(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        known[path] = nil
    }
}

/// readPendingWords for a run folder whose two files are as they were last time: Phase2Loop asks on every wake-up and
/// the menu bar on every change, and the answer depends on nothing else.
enum PendingWordsCache {
    private struct Stamps: Equatable {
        var framed: JSONLinesCache.Stamp?
        var handled: JSONLinesCache.Stamp?
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: (stamps: Stamps, words: [PendingWord])] = [:]

    /// Stamps are taken before `compute` reads: a file changed meanwhile has a new stamp next time, so the answer is
    /// read again then.
    static func words(runDir: String, framed: String, handled: String, compute: () -> [PendingWord]) -> [PendingWord] {
        let stamps = Stamps(framed: fileStamp(framed), handled: fileStamp(handled))
        lock.lock()
        if let entry = known[runDir], entry.stamps == stamps { lock.unlock(); return entry.words }
        lock.unlock()
        let words = compute()
        lock.lock(); defer { lock.unlock() }
        known[runDir] = (stamps, words)
        return words
    }
}

public func handledRecords(runDir: String) -> [[String: Any]] {
    jsonLines((runDir as NSString).appendingPathComponent("已經寫進詞庫的.jsonl"))
}

public struct ApplyOutcome {
    public var added: [PendingWordGroup] = []
    public var waiting: [PendingWordGroup] = []
    public var dropped: [PendingWordGroup] = []
}

public func classifyApplyOutcome(before: [PendingWordGroup], written: Set<String>, stillWaiting: Set<String>) -> ApplyOutcome {
    var out = ApplyOutcome()
    for group in before {
        if group.records.contains(where: { written.contains($0.key) }) { out.added.append(group) }
        else if group.records.contains(where: { stillWaiting.contains($0.key) }) { out.waiting.append(group) }
        else { out.dropped.append(group) }
    }
    return out
}

public func removeJobsForWrittenRecords(_ records: [PendingWord], runDir: String) -> [RemoveWordJob] {
    let wanted = Set(records.map(\.key))
    var lastLine: [String: Int] = [:]
    for (i, o) in handledRecords(runDir: runDir).enumerated() {
        guard o["結果"] as? String == "寫進詞庫了", let t = o["時間"] as? String, let w = o["詞"] as? String else { continue }
        let key = t + "\u{1}" + w
        if wanted.contains(key) { lastLine[key] = i }
    }
    return records.compactMap { r in
        lastLine[r.key].map { RemoveWordJob(key: r.key + "\u{1}" + "\($0)", word: r.word, reading: r.reading, left: r.leftContext) }
    }
}

public func backupOfWrittenRecords(_ records: [PendingWord], runDir: String) -> String? {
    let wanted = Set(records.map(\.key))
    var found: String?
    for o in handledRecords(runDir: runDir) {
        guard o["結果"] as? String == "寫進詞庫了", let t = o["時間"] as? String, let w = o["詞"] as? String,
              wanted.contains(t + "\u{1}" + w), let b = o["備份"] as? String else { continue }
        found = b
    }
    return found
}

public func appendRemoveJobs(_ jobs: [RemoveWordJob], runDir: String) -> Bool {
    let path = (runDir as NSString).appendingPathComponent(Phase2Files.removeRequest)
    return RunFileLock.with(path) {
        var all = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([RemoveWordJob].self, from: $0) } ?? []
        let now = Date().timeIntervalSince1970
        for var job in jobs where !all.contains(where: { $0.key == job.key }) {
            if job.queuedAt == nil { job.queuedAt = now }
            all.append(job)
        }
        guard let data = try? JSONEncoder().encode(all) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }
}

public func queuedRemoveJobs(runDir: String) -> [RemoveWordJob] {
    let path = (runDir as NSString).appendingPathComponent(Phase2Files.removeRequest)
    return RunFileLock.with(path) {
        FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([RemoveWordJob].self, from: $0) } ?? []
    }
}

@discardableResult
public func dropRemoveJobs(forWordsWritten written: [(word: String, reading: String, framed: Date?)], runDir: String) -> [RemoveWordJob] {
    func same(_ a: String, _ b: String) -> Bool {
        a.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" }) == b.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" })
    }
    let path = (runDir as NSString).appendingPathComponent(Phase2Files.removeRequest)
    return RunFileLock.with(path) {
        let all = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([RemoveWordJob].self, from: $0) } ?? []
        let dropped = all.filter { job in
            written.contains { w in
                w.word == job.word && same(w.reading, job.reading)
                    && (job.queuedAt.map { asked in (w.framed?.timeIntervalSince1970 ?? .infinity) >= asked } ?? true)
            }
        }
        guard !dropped.isEmpty else { return [] }
        let rest = all.filter { job in !dropped.contains { $0.key == job.key } }
        if rest.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
        } else if let data = try? JSONEncoder().encode(rest) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return dropped
    }
}

public func dropRemoveJobs(keys: Set<String>, runDir: String) {
    let path = (runDir as NSString).appendingPathComponent(Phase2Files.removeRequest)
    RunFileLock.with(path) {
        let all = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([RemoveWordJob].self, from: $0) } ?? []
        let rest = all.filter { !keys.contains($0.key) }
        if rest.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
        } else if let data = try? JSONEncoder().encode(rest) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}

public let menuDismissedResult = "你在選單列說不要寫進詞庫"

public func recordsDismissedDuringApply(written: [PendingWord], handled: [[String: Any]], began: Int) -> [PendingWord] {
    var dismissedKeys = Set<String>()
    for o in handled {
        guard o["結果"] as? String == menuDismissedResult, let t = o["時間"] as? String, let w = o["詞"] as? String,
              let processed = (o["處理時間"] as? String).flatMap({ parseISO8601($0) }),
              Int(processed.timeIntervalSince1970) >= began else { continue }
        dismissedKeys.insert(t + "\u{1}" + w)
    }
    return written.filter { dismissedKeys.contains($0.key) }
}

public func writtenWordKeys(runDir: String) -> Set<String> {
    Set(handledRecords(runDir: runDir).compactMap { o -> String? in
        guard o["結果"] as? String == "寫進詞庫了", let t = o["時間"] as? String, let w = o["詞"] as? String else { return nil }
        return t + "\u{1}" + w
    })
}

private func appendLines(_ lines: Data, to path: String) -> String? {
    let fd = open(path, O_RDWR | O_APPEND | O_CREAT, 0o644)
    guard fd >= 0 else { return "打不開 \(path)：\(String(cString: strerror(errno)))" }
    defer { close(fd) }
    var blob = lines
    let size = lseek(fd, 0, SEEK_END)
    var last: UInt8 = 0x0A
    if size > 0, pread(fd, &last, 1, size - 1) == 1, last != 0x0A { blob = Data([0x0A]) + lines }
    let wrote = blob.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    return wrote == blob.count ? nil : "寫進 \(path) 的時候出錯：\(String(cString: strerror(errno)))"
}

public func readPendingWords(runDir: String) -> [PendingWord] {
    let framed = (runDir as NSString).appendingPathComponent("框選的詞.jsonl")
    let handled = (runDir as NSString).appendingPathComponent("已經寫進詞庫的.jsonl")
    return PendingWordsCache.words(runDir: runDir, framed: framed, handled: handled) {
        collectPendingWords(framed: framed, handled: handled)
    }
}

func collectPendingWords(framed: String, handled: String) -> [PendingWord] {
    let already = Set(jsonLines(handled).compactMap { o -> String? in
        guard let t = o["時間"] as? String, let w = o["詞"] as? String else { return nil }
        return t + "\u{1}" + w
    })
    let records = jsonLines(framed)
    let replaced = Set(records.compactMap { o -> String? in
        guard let target = o[framedRecordReplacesKey] as? String else { return nil }
        return target == pendingWordKey(o) ? nil : target
    })
    var out: [PendingWord] = []
    var placeOfKey: [String: Int] = [:]
    for o in records {
        guard let key = pendingWordKey(o), !already.contains(key), !replaced.contains(key),
              let word = pendingWord(from: o) else { continue }
        let identity = key + "\u{1}" + word.groupKey
        if let place = placeOfKey[identity] { out[place] = word } else { placeOfKey[identity] = out.count; out.append(word) }
    }
    return out
}

public let framedRecordReplacesKey = "取代前一次框的"
public let framedRecordDocumentLeftKey = "已上字左邊"
public let framedRecordCompositionLeftKey = "組字內前文"

/// One segment of the composition left of a framed word, as Apple's Zhuyin cut it: the text it showed and its syllables.
public struct CompositionSegment: Codable, Equatable {
    public let text: String
    public let syllables: [String]
    public init(text: String, syllables: [String]) {
        self.text = text
        self.syllables = syllables
    }
}

func compositionLeft(from o: [String: Any]) -> [CompositionSegment]? {
    guard let list = o[framedRecordCompositionLeftKey] as? [[String: Any]], !list.isEmpty else { return nil }
    var out: [CompositionSegment] = []
    for item in list {
        guard let text = item["字"] as? String, let syllables = item["注音"] as? [String], !text.isEmpty, !syllables.isEmpty,
              !syllables.contains(where: \.isEmpty) else { return nil }
        out.append(CompositionSegment(text: text, syllables: syllables))
    }
    return out
}

/// The key `pendingWord(from:)` gives the record (nil where it gives none), without parsing its date: records already
/// handled are passed over by key alone.
func pendingWordKey(_ o: [String: Any]) -> String? {
    guard let t = o["時間"] as? String, let w = o["詞"] as? String,
          let r = o["注音"] as? String, !w.isEmpty, !r.isEmpty else { return nil }
    return t + "\u{1}" + w
}

public func pendingWord(from o: [String: Any]) -> PendingWord? {
    guard let t = o["時間"] as? String, let w = o["詞"] as? String,
          let r = o["注音"] as? String, !w.isEmpty, !r.isEmpty else { return nil }
    let left = (o["框選時游標左邊"] as? String) ?? ""
    var word = PendingWord(time: t, word: w, reading: r, original: (o["輸入法原本給的"] as? String) ?? "",
                           leftContext: left, leftTrusted: (o["那一段前文可不可信"] as? Bool) ?? false,
                           date: parseISO8601(t))
    if let readings = o["左邊讀音"] as? [String], readings.count == left.count { word.leftReadings = readings }
    if let segments = compositionLeft(from: o) {
        word.compositionLeft = segments
        word.documentLeft = (o[framedRecordDocumentLeftKey] as? String) ?? ""
    }
    return word
}

public func allFramedRecords(runDir: String) -> [String: [String: Any]] {
    var out: [String: [String: Any]] = [:]
    for o in jsonLines((runDir as NSString).appendingPathComponent("框選的詞.jsonl")) {
        guard let t = o["時間"] as? String, let w = o["詞"] as? String else { continue }
        out[t + "\u{1}" + w] = o
    }
    return out
}

@discardableResult
public func appendFramedRecord(_ record: [String: Any], runDir: String) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.withoutEscapingSlashes]) else { return false }
    return appendLines(data + Data("\n".utf8), to: (runDir as NSString).appendingPathComponent("框選的詞.jsonl")) == nil
}

public func manualFramedRecord(word: String, reading: String, left: String, original: String, now: Date = Date()) -> [String: Any] {
    let time = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withInternetDateTime])
    let syllables = reading.split(separator: " ").map(String.init)
    return ["時間": time, "詞": word, "注音": syllables.joined(separator: " "),
            "每個音": [["注音": syllables.joined(separator: " "), "輸入法原本給的字": original.isEmpty ? word : original,
                       "最後的字": word, "換過": !original.isEmpty && original != word]],
            "輸入法原本給的": original, "在哪個程式": "不知道", "框選時游標左邊": left, "那一段前文可不可信": true,
            "來源": "手動輸入"]
}

public func manualRecordTime(word: String, near now: Date, taken: Set<String>) -> Date {
    var time = now
    while taken.contains(ISO8601DateFormatter.string(from: time, timeZone: .current, formatOptions: [.withInternetDateTime]) + "\u{1}" + word) {
        time = time.addingTimeInterval(1)
    }
    return time
}

public func pendingWords(_ all: [PendingWord], framedSince since: Date?) -> [PendingWord] {
    guard let since else { return all }
    return all.filter { ($0.date ?? .distantPast) >= since }
}

public func pendingWords(_ all: [PendingWord], framedBefore before: Date) -> [PendingWord] {
    all.filter { ($0.date ?? .distantPast) < before }
}

public func groupPendingWords(_ words: [PendingWord]) -> [PendingWordGroup] {
    var order: [String] = []
    var groups: [String: PendingWordGroup] = [:]
    for w in words {
        if groups[w.groupKey] == nil {
            order.append(w.groupKey)
            groups[w.groupKey] = PendingWordGroup(records: [w])
        } else {
            groups[w.groupKey]?.records.append(w)
        }
    }
    return order.compactMap { groups[$0] }
}

@discardableResult
public func markPendingWordsDone(runDir: String, words: [PendingWord], note: String, backup: String? = nil,
                                 reasons: [String: String] = [:], extra: [String: [String: Any]] = [:]) -> String? {
    guard !words.isEmpty else { return nil }
    let p = (runDir as NSString).appendingPathComponent("已經寫進詞庫的.jsonl")
    var blob = Data()
    let now = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    for w in words {
        var rec: [String: Any] = ["時間": w.time, "詞": w.word, "注音": w.reading, "處理時間": now, "結果": note]
        if let backup { rec["備份"] = backup }
        if let reason = reasons[w.key] { rec[notWrittenReasonField] = reason }
        for (field, value) in extra[w.key] ?? [:] { rec[field] = value }
        if let d = try? JSONSerialization.data(withJSONObject: rec, options: [.withoutEscapingSlashes]) {
            blob += d + Data("\n".utf8)
        }
    }
    return appendLines(blob, to: p)
}

public let notWrittenResult = "寫不進去"
public let notWrittenReasonField = "原因"

@discardableResult
public func markPendingWordsNotWritten(runDir: String, skipped: [(PendingWord, String)]) -> String? {
    var reasons: [String: String] = [:]
    for (word, why) in skipped { reasons[word.key] = why }
    return markPendingWordsDone(runDir: runDir, words: skipped.map(\.0), note: notWrittenResult, reasons: reasons)
}

public func notWrittenReasons(runDir: String) -> [String: String] {
    var out: [String: String] = [:]
    for o in handledRecords(runDir: runDir) {
        guard o["結果"] as? String == notWrittenResult, let t = o["時間"] as? String, let w = o["詞"] as? String,
              let why = o[notWrittenReasonField] as? String, !why.isEmpty else { continue }
        out[t + "\u{1}" + w] = why
    }
    return out
}

public func shortApplyStopReason(output: String) -> String? {
    let known: [(marker: String, short: String)] = [
        ("毫秒都沒寫完", "注音詞庫無回應"),
        ("所以這一次不寫：拿沒寫完的資料", "注音詞庫無回應"),
        ("教詞的程式沒有做完", "寫入未完成"),
        ("備份失敗", "備份失敗"),
        ("停手：學習資料裡本來不該被動的東西變了", "詞庫驗證未通過"),
        ("這顆引擎在這台電腦上用不了", "不支援此系統的注音引擎"),
        ("一個都沒寫進副本的詞庫", "無法寫入詞庫"),
        ("覆蓋失敗", "更新詞庫失敗"),
        ("從備份複製不出", "無法建立暫存副本"),
        ("寫不出要教的詞的清單", "無法寫入暫存檔"),
        ("沒能把家目錄換成那份副本", "無法建立暫存環境"),
        ("但是記錄寫不進去", "紀錄寫不進去"),
    ]
    var best: (position: Int, short: String)?
    for entry in known {
        guard let range = output.range(of: entry.marker, options: .backwards) else { continue }
        let position = output.distance(from: output.startIndex, to: range.lowerBound)
        if best == nil || position > best!.position { best = (position, entry.short) }
    }
    return best?.short
}

public func backupsRoot() -> String {
    BackupStore.defaultRoot(realHome: ZhuyinEngineBridge.realHomeDirectory())
}

public func resolveBackupFolder(_ backup: String, backupRoot: String = backupsRoot()) -> String? {
    BackupStore.resolveBackupPath(named: backup, primaryRoot: backupRoot)
}

public let undoneMarkFile = "撤回過.txt"

public func undoneBackupList(runDir: String) -> Set<String> {
    Set(((try? String(contentsOfFile: (runDir as NSString).appendingPathComponent("撤回過的備份.txt"),
                      encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
}

public func writeWasUndone(_ backup: String, listed: Set<String>, backupRoot: String = backupsRoot()) -> Bool {
    if listed.contains(backup) { return true }
    guard let folder = resolveBackupFolder(backup, backupRoot: backupRoot) else { return false }
    return FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent(undoneMarkFile))
}

/// How long "還原上次加入" keeps offering a write. Undoing puts the backup taken before that write back in place, so
/// everything Apple learned after it goes too; past this window that cost outweighs undoing one add.
public let undoLastWriteWindow: TimeInterval = 30 * 60

/// The write "還原上次加入" can still take back: only the newest write, and only while it is not undone and is younger
/// than `undoLastWriteWindow`. An undone newest write offers nothing — undoing never walks back to an earlier write.
public func latestWriteInEffect(runDir: String, backupRoot root: String = backupsRoot(),
                                now: Date = Date()) -> (backup: String, when: Date)? {
    var newest: (backup: String, when: Date)?
    for o in jsonLines((runDir as NSString).appendingPathComponent("已經寫進詞庫的.jsonl")) {
        guard o["結果"] as? String == "寫進詞庫了", let b = o["備份"] as? String,
              let t = (o["處理時間"] as? String).flatMap({ parseISO8601($0) }) else { continue }
        if newest.map({ t > $0.when }) ?? true { newest = (b, t) }
    }
    guard let newest, now.timeIntervalSince(newest.when) <= undoLastWriteWindow,
          !writeWasUndone(newest.backup, listed: undoneBackupList(runDir: runDir), backupRoot: root) else { return nil }
    return newest
}

public func undoCommand(forBackup backup: String) -> String { "undo:" + backup }

public enum UndoRequest: Equatable {
    case latest
    case specific(backup: String)
}

public func parseUndoRequest(_ command: String) -> UndoRequest? {
    if command == "undo" { return .latest }
    guard command.hasPrefix("undo:") else { return nil }
    let backup = String(command.dropFirst("undo:".count))
    return backup.isEmpty ? .latest : .specific(backup: backup)
}

public func undoRequestStillCurrent(_ request: UndoRequest, latestBackup: String?) -> Bool {
    switch request {
    case .latest: return true
    case .specific(let backup): return latestBackup == backup
    }
}

public func lastUndoableWrite(runDir: String, backupRoot root: String = backupsRoot()) -> (backup: String, when: Date)? {
    guard let latest = latestWriteInEffect(runDir: runDir, backupRoot: root),
          resolveBackupFolder(latest.backup, backupRoot: root) != nil else { return nil }
    return latest
}

public func removeJobsForWrite(backup: String, runDir: String) -> [RemoveWordJob] {
    var jobs: [RemoveWordJob] = []
    for (i, o) in handledRecords(runDir: runDir).enumerated() {
        guard o["結果"] as? String == "寫進詞庫了", o["備份"] as? String == backup,
              let t = o["時間"] as? String, let w = o["詞"] as? String else { continue }
        let reading = o["注音"] as? String ?? ""
        jobs.append(RemoveWordJob(key: t + "\u{1}" + w + "\u{1}" + "\(i)", word: w, reading: reading, left: ""))
    }
    return jobs
}

public struct UndoRecording {
    public var listProblem: String?
    public var markProblem: String?
    public var folderGone = false
    public var stillOnOffer: Bool { listProblem != nil && markProblem != nil }
}

@discardableResult
public func markWriteUndone(runDir: String, backup: String, backupRoot: String = backupsRoot()) -> UndoRecording {
    var out = UndoRecording()
    out.listProblem = appendLines(Data((backup + "\n").utf8), to: (runDir as NSString).appendingPathComponent("撤回過的備份.txt"))
    if let folder = resolveBackupFolder(backup, backupRoot: backupRoot) {
        do {
            try "\(Int(Date().timeIntervalSince1970))\n".write(toFile: (folder as NSString).appendingPathComponent(undoneMarkFile),
                                                              atomically: true, encoding: .utf8)
        } catch {
            out.markProblem = error.localizedDescription
        }
    } else {
        out.folderGone = true
    }
    return out
}

public func listPendingWords(runDir: String, since: Date?, before: Date?, countOnly: Bool, records: Bool = false) {
    var words = pendingWords(readPendingWords(runDir: runDir), framedSince: since)
    if let before { words = pendingWords(words, framedBefore: before) }
    if records {
        for w in words {
            print([w.time, w.word, w.reading.filter { !$0.isWhitespace && $0 != "ˉ" }].joined(separator: "\t"))
        }
        return
    }
    let groups = groupPendingWords(words)
    if countOnly { print(groups.count); return }
    let f = DateFormatter(); f.dateFormat = "M 月 d 日 HH:mm"
    for g in groups {
        print([g.word, g.reading, String(g.records.count), g.newest.map { f.string(from: $0) } ?? "不知道哪一天"]
            .joined(separator: "\t"))
    }
}
