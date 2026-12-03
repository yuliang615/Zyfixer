import Foundation
import SQLite3
import ZyfixerCore

let lexdbNoReading = Data("*".utf8)

func toneMarkedSyllables(_ reading: String) -> [String] {
    reading.split(separator: " ").map { s -> String in
        let t = String(s)
        return "ˉˊˇˋ˙".contains(t.last ?? " ") ? t : t + "ˉ"
    }
}

func lexdbZhuyin(_ syllables: [String]) -> (reading: Data, lengths: Data)? {
    guard !syllables.isEmpty, syllables.allSatisfy({ (1...9).contains($0.count) }) else { return nil }
    return (Data(syllables.joined().utf8), Data(syllables.map { String($0.count) }.joined().utf8))
}

func blankLexdbReading(lexdb: String, word: String, syllables: [String]) -> Result<Int64?, LexdbReadFailure> {
    let removed: Data?
    if syllables.isEmpty { removed = nil } else {
        guard let zhuyin = lexdbZhuyin(syllables) else { return .success(nil) }
        removed = zhuyin.reading
    }
    return rewriteLexdbZhuyin(lexdb: lexdb, word: word, to: (lexdbNoReading, lexdbNoReading)) { now in
        now != lexdbNoReading && (removed == nil || now == removed)
    }
}

func restoreLexdbReading(lexdb: String, word: String, syllables: [String]) -> Result<Int64?, LexdbReadFailure> {
    guard let zhuyin = lexdbZhuyin(syllables) else { return .success(nil) }
    return rewriteLexdbZhuyin(lexdb: lexdb, word: word, to: zhuyin) { $0 == lexdbNoReading }
}

private func rewriteLexdbZhuyin(lexdb: String, word: String, to new: (reading: Data, lengths: Data),
                                when matches: (Data) -> Bool) -> Result<Int64?, LexdbReadFailure> {
    guard FileManager.default.fileExists(atPath: lexdb) else { return .success(nil) }
    var db: OpaquePointer?
    guard sqlite3_open_v2(lexdb, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
        sqlite3_close(db)
        return .failure(LexdbReadFailure(why: "打不開"))
    }
    defer { sqlite3_close(db) }
    func failure(_ what: String) -> LexdbReadFailure { LexdbReadFailure(why: "\(what)（\(String(cString: sqlite3_errmsg(db)))）") }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    var find: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT TokenID, ZhuyinReading FROM Words WHERE Surface = ?1", -1, &find, nil) == SQLITE_OK
    else { return .failure(failure("讀不出 Words 表")) }
    let surface = Data(word.utf8)
    _ = surface.withUnsafeBytes { sqlite3_bind_blob(find, 1, $0.baseAddress, Int32(surface.count), transient) }
    var token: Int64?
    var step = sqlite3_step(find)
    while step == SQLITE_ROW {
        let reading = sqlite3_column_blob(find, 1).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(find, 1))) } ?? Data()
        if matches(reading) { token = sqlite3_column_int64(find, 0); break }
        step = sqlite3_step(find)
    }
    sqlite3_finalize(find)
    if token == nil, step != SQLITE_DONE { return .failure(failure("詞表沒有讀完")) }
    guard let token else { return .success(nil) }

    var update: OpaquePointer?
    guard sqlite3_prepare_v2(db, "UPDATE Words SET ZhuyinReading = ?1, ZhuyinSyllableLengths = ?2 WHERE TokenID = ?3",
                             -1, &update, nil) == SQLITE_OK else { return .failure(failure("改不了 Words 表")) }
    defer { sqlite3_finalize(update) }
    _ = new.reading.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32(new.reading.count), transient) }
    _ = new.lengths.withUnsafeBytes { sqlite3_bind_blob(update, 2, $0.baseAddress, Int32(new.lengths.count), transient) }
    sqlite3_bind_int64(update, 3, token)
    guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return .failure(failure("詞號 \(token) 那一列改不進去")) }
    return .success(token)
}

func lexdbHasWord(_ lexdb: String, word: String) -> Result<Bool, LexdbReadFailure> {
    lexdbRows(lexdb).map { rows in rows.values.contains { $0.surface == word } }
}

func lexiconRowID(reading: String, surface: String) -> String { reading + "\u{0}" + surface }

struct LexiconRow {
    let reading: String
    let surface: String
    let syllables: [String]?

    init(reading: String, surface: String, syllableLengths: String?) {
        self.reading = reading
        self.surface = surface
        var parts: [String] = []
        var rest = Substring(reading)
        for digit in syllableLengths ?? "" {
            guard let n = digit.wholeNumberValue, n > 0, rest.count >= n else { parts = []; rest = "x"; break }
            parts.append(String(rest.prefix(n)))
            rest = rest.dropFirst(n)
        }
        syllables = rest.isEmpty && !parts.isEmpty && parts.count == surface.count ? parts : nil
    }
}

func rowsCarrying(_ word: String, syllables: [String], in rows: [LexiconRow], keep: Set<String>) -> [LexiconRow] {
    let w = Array(word)
    return rows.filter { row in
        guard !w.isEmpty, !keep.contains(lexiconRowID(reading: row.reading, surface: row.surface)) else { return false }
        let text = Array(row.surface)
        guard text.count >= w.count else { return false }
        return (0...(text.count - w.count)).contains { i in
            guard Array(text[i..<(i + w.count)]) == w else { return false }
            if syllables.isEmpty { return true }
            guard let s = row.syllables else { return false }
            return Array(s[i..<(i + w.count)]) == syllables
        }
    }
}

func rowsWithUnknownSyllables(_ word: String, in rows: [LexiconRow]) -> Int {
    rows.filter { $0.syllables == nil && $0.surface.contains(word) }.count
}

func zyfixerWrittenRowKeys(runDir: String) -> Set<String> {
    Set(handledRecords(runDir: runDir).compactMap { record -> String? in
        guard record["結果"] as? String == "寫進詞庫了", let word = record["詞"] as? String else { return nil }
        return lexiconRowID(reading: toneMarkedSyllables(record["注音"] as? String ?? "").joined(), surface: word)
    })
}

func carryLexdbMarks(from current: String, into staged: String) -> Result<[String], LexdbReadFailure> {
    lexdbRows(current).flatMap { now in lexdbRows(staged).map { (now, $0) } }.flatMap { now, before in
        let pending = now.filter { id, row in
            guard row.columns[4] == lexdbNoReading, let old = before[id] else { return false }
            return old.surface == row.surface && old.columns[4] != lexdbNoReading
        }.sorted { $0.key < $1.key }
        guard !pending.isEmpty else { return .success([]) }
        var db: OpaquePointer?
        guard sqlite3_open_v2(staged, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return .failure(LexdbReadFailure(why: "打不開"))
        }
        defer { sqlite3_close(db) }
        var update: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE Words SET ZhuyinReading = ?1, ZhuyinSyllableLengths = ?1 WHERE TokenID = ?2",
                                 -1, &update, nil) == SQLITE_OK else {
            return .failure(LexdbReadFailure(why: "改不了 Words 表（\(String(cString: sqlite3_errmsg(db)))）"))
        }
        defer { sqlite3_finalize(update) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (id, _) in pending {
            sqlite3_reset(update)
            _ = lexdbNoReading.withUnsafeBytes { sqlite3_bind_blob(update, 1, $0.baseAddress, Int32(lexdbNoReading.count), transient) }
            sqlite3_bind_int64(update, 2, id)
            guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
                return .failure(LexdbReadFailure(why: "詞號 \(id) 那一列改不進去（\(String(cString: sqlite3_errmsg(db)))）"))
            }
        }
        return .success(pending.map { $0.value.surface })
    }
}

func checkRemoveCopyBeforeSwap(backup: String, staging: String, removed: [(word: String, syllables: [String])],
                               keep: Set<String> = []) -> [String] {
    var tampered: [String] = []
    let bkLM = backup + "/" + UserDictionaryStore.modelInBackup + "/"
    let stLM = staging + "/" + UserDictionaryStore.modelInCopy + "/"
    func removes(surface: String, zhuyin: Data?) -> Bool {
        removed.contains { $0.word == surface && ($0.syllables.isEmpty || lexdbZhuyin($0.syllables)?.reading == zhuyin) }
    }
    var newWords: Set<String> = []
    func removesAsCarrier(_ row: LexiconRow) -> Bool {
        removed.contains { job in
            newWords.contains(job.word) && !rowsCarrying(job.word, syllables: job.syllables, in: [row], keep: keep).isEmpty
        }
    }

    switch lexdbRows(bkLM + "lexdb.dat").flatMap({ before in lexdbRows(stLM + "lexdb.dat").map { (before, $0) } }) {
    case .failure(let e):
        tampered.append("lexdb.dat 讀不出來（\(e.why)）")
    case .success(let (before, after)):
        newWords = Set(before.values.map(\.surface))
        if Set(before.keys) != Set(after.keys) {
            tampered.append("lexdb.dat 的詞號變了（原本 \(before.count) 個、現在 \(after.count) 個）")
        } else {
            let wrong = before.filter { id, row in
                guard let now = after[id], now != row else { return false }
                let c = row.columns, n = now.columns
                let marked = n[2] == lexdbNoReading && n[4] == lexdbNoReading && c[4] != lexdbNoReading
                return !(marked && n[0] == c[0] && n[1] == c[1] && n[3] == c[3] && removes(surface: row.surface, zhuyin: c[4]))
            }
            if !wrong.isEmpty { tampered.append("lexdb.dat 有 \(wrong.count) 列不是這次要移除的詞、或改的不是注音") }
        }
    }
    for f in modelFiles where f != "lexdb.dat" && sha(bkLM + f) != sha(stLM + f) {
        tampered.append(f)
    }

    let bkLex = backup + "/" + UserDictionaryStore.lexiconInBackup
    let stLex = staging + "/" + UserDictionaryStore.lexiconInHome
    if let before = lexiconRows(bkLex), let after = lexiconRows(stLex) {
        var left: [String: Int] = [:]
        for row in after { left[row.reading + "\u{0}" + row.surface, default: 0] += 1 }
        var notRemoved = 0
        for row in before {
            let key = row.reading + "\u{0}" + row.surface
            if let n = left[key], n > 0 { left[key] = n - 1 }
            else if !removes(surface: row.surface, zhuyin: Data(row.reading.utf8)) && !removesAsCarrier(row) { notRemoved += 1 }
        }
        let gained = left.values.reduce(0, +)
        if gained > 0 { tampered.append("詞庫多了 \(gained) 列") }
        if notRemoved > 0 { tampered.append("詞庫少了 \(notRemoved) 列不是這次要移除的詞") }
    } else if FileManager.default.fileExists(atPath: bkLex) {
        tampered.append("詞庫讀不出來")
    }
    return tampered
}

func lexiconRows(_ lexicon: String) -> [LexiconRow]? {
    var database: OpaquePointer?
    guard FileManager.default.fileExists(atPath: lexicon),
          sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    var withSyllables = true
    if sqlite3_prepare_v2(database, "SELECT Reading, Surface, Syllables FROM Words", -1, &statement, nil) != SQLITE_OK {
        sqlite3_finalize(statement)
        statement = nil
        withSyllables = false
        guard sqlite3_prepare_v2(database, "SELECT Reading, Surface FROM Words", -1, &statement, nil) == SQLITE_OK else { return nil }
    }
    defer { sqlite3_finalize(statement) }
    func text(_ column: Int32) -> String? {
        guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return UserDictionaryStore.text(fromUTF16: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
    var rows: [LexiconRow] = []
    var step = sqlite3_step(statement)
    while step == SQLITE_ROW {
        rows.append(LexiconRow(reading: text(0) ?? "", surface: text(1) ?? "", syllableLengths: withSyllables ? text(2) : nil))
        step = sqlite3_step(statement)
    }
    guard step == SQLITE_DONE else { return nil }
    return rows
}

/// Rows Apple learned by itself for a stretch of the composition that ends with the framed word but holds other characters
/// where the word is: same reading as "the last words before the word + the word", same characters for those words,
/// different ones for the word. `segments` are Apple's words (`appleWords`), not the tracker's cells, so only cuts at word
/// boundaries are tried and a row that starts inside a word (新街口 after 更新, or the word's homophone on its own, like
/// 街口) is never matched. Rows Zyfixer wrote are kept.
/// Measured 2026-12-03 on copies of the user's data: while Apple's row 更新街口 (ㄍㄥˉㄒㄧㄣˉㄐㄧㄝˉㄎㄡˇ) was there, typing those
/// four syllables gave 更新街口 whatever was taught ([<s> 更新 接口] up to 10, [接口] up to 20); without it one teaching was enough.
func rowsBlocking(_ word: String, syllables: [String], after segments: [CompositionSegment], in rows: [LexiconRow],
                  keep: Set<String>) -> [LexiconRow] {
    let wordReading = syllables.joined()
    let tails = segments.indices.map { start -> (text: String, reading: String) in
        let tail = segments[start...]
        return (tail.map(\.text).joined(), tail.flatMap { toneMarkedSyllables($0.syllables.joined(separator: " ")) }.joined())
    }
    return rows.filter { row in
        guard !keep.contains(lexiconRowID(reading: row.reading, surface: row.surface)) else { return false }
        return tails.contains { tail in
            row.reading == tail.reading + wordReading && row.surface.hasPrefix(tail.text)
                && String(row.surface.dropFirst(tail.text.count)) != word
        }
    }
}

let droppedRowsFile = "寫詞時拿掉的詞庫列.json"

/// Takes the rows `rowsBlocking` finds out of the copy about to be swapped in, and notes them next to the backup so that
/// undoing this write puts them back (undo otherwise keeps out every row missing from the current lexicon). The note is
/// written first; when it cannot be written nothing is taken out, so an undo never loses a row.
func dropBlockingRows(jobs: [Job], leftWords: [[CompositionSegment]?], lexicon: String, backup: String, runDir: String) {
    guard leftWords.contains(where: { !($0 ?? []).isEmpty }), let rows = lexiconRows(lexicon) else { return }
    let keep = zyfixerWrittenRowKeys(runDir: runDir)
    var found: [(word: String, row: LexiconRow)] = []
    for (job, words) in zip(jobs, leftWords) {
        guard let segments = words, !segments.isEmpty else { continue }
        for row in rowsBlocking(job.word.word, syllables: toneMarkedSyllables(job.word.reading), after: segments, in: rows, keep: keep)
        where !found.contains(where: { $0.row.reading == row.reading && $0.row.surface == row.surface }) {
            found.append((job.word.word, row))
        }
    }
    guard !found.isEmpty else { return }
    let list = found.map { ["讀音": $0.row.reading, "字": $0.row.surface] }
    guard let data = try? JSONSerialization.data(withJSONObject: list),
          FileManager.default.createFile(atPath: (backup as NSString).appendingPathComponent(droppedRowsFile), contents: data) else {
        print("  記不下要拿掉哪幾列（備份資料夾 \(backup) 寫不進去），這次不拿掉蘋果自己記的列："
              + found.map { "「\($0.row.surface)」" }.joined(separator: "、"))
        return
    }
    for (word, row) in found where removeLearnedRows(lexicon: lexicon, reading: [row.reading], word: row.surface) > 0 {
        print("  「\(word)」：拿掉蘋果自己記的「\(row.surface)」那一列（讀音跟你框選的那一段一樣，框的位置卻是別的字；"
              + "留著它，同一段打起來永遠是它）")
    }
}

/// Lexicon keys (as `lexiconRowKeys` builds them) of the rows the write that made `backup` took out itself.
func droppedRowKeys(backup: String) -> Set<Data> {
    guard let data = FileManager.default.contents(atPath: (backup as NSString).appendingPathComponent(droppedRowsFile)),
          let list = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { return [] }
    return Set(list.compactMap { item -> Data? in
        guard let reading = item["讀音"], let surface = item["字"] else { return nil }
        return Data(UserDictionaryStore.utf16Bytes(reading)) + Data([0xFF, 0xFF, 0xFF, 0xFF]) + Data(UserDictionaryStore.utf16Bytes(surface))
    })
}
