import Foundation
import SQLite3
import ZyfixerCore

/// The user-lexicon row a word already had before Zyfixer wrote it (Apple learned it from the user's own typing).
/// Writing only moves such a row's Seed to the newest; removing the word puts these values back instead of deleting it.
struct OriginalLexiconRow: Equatable {
    var seed: Int64
    var syllables: Data?
    var wordLengths: Data?
    var reservedString: Data?
    var reservedInteger: Int64

    var json: [String: Any] {
        var out: [String: Any] = ["Seed": seed, "ReservedInteger": reservedInteger]
        if let syllables { out["Syllables"] = syllables.base64EncodedString() }
        if let wordLengths { out["WordLengths"] = wordLengths.base64EncodedString() }
        if let reservedString { out["ReservedString"] = reservedString.base64EncodedString() }
        return out
    }

    init(seed: Int64, syllables: Data?, wordLengths: Data?, reservedString: Data?, reservedInteger: Int64) {
        self.seed = seed; self.syllables = syllables; self.wordLengths = wordLengths
        self.reservedString = reservedString; self.reservedInteger = reservedInteger
    }

    init?(json: Any?) {
        guard let o = json as? [String: Any], let seed = (o["Seed"] as? NSNumber)?.int64Value else { return nil }
        func blob(_ key: String) -> Data? { (o[key] as? String).flatMap { Data(base64Encoded: $0) } }
        self.init(seed: seed, syllables: blob("Syllables"), wordLengths: blob("WordLengths"),
                  reservedString: blob("ReservedString"), reservedInteger: (o["ReservedInteger"] as? NSNumber)?.int64Value ?? 0)
    }
}

/// What a word had before Zyfixer's first write of it that is still in effect.
struct WriteOrigin: Equatable {
    var row: OriginalLexiconRow?
    var inNewWordTable: Bool
}

let originalRowField = "原本詞庫列"
let originalInNewWordTableField = "原本在新詞表"

extension WriteOrigin {
    var fields: [String: Any] {
        var out: [String: Any] = [originalInNewWordTableField: inNewWordTable]
        if let row { out[originalRowField] = row.json }
        return out
    }

    /// nil for records written before these fields existed.
    init?(record: [String: Any]) {
        guard let inTable = record[originalInNewWordTableField] as? Bool else { return nil }
        self.init(row: OriginalLexiconRow(json: record[originalRowField]), inNewWordTable: inTable)
    }

    /// Reads the state before a write from that write's backup folder.
    init?(backup: String, word: String, syllables: [String]) {
        let lexicon = (backup as NSString).appendingPathComponent(UserDictionaryStore.lexiconInBackup)
        guard case .success(let rows) = lexdbRows(backup + "/" + UserDictionaryStore.modelInBackup + "/lexdb.dat") else { return nil }
        guard let row = lexiconRowValues(lexicon: lexicon, reading: syllables, word: word) else { return nil }
        let zhuyin = lexdbZhuyin(syllables)?.reading
        self.init(row: row, inNewWordTable: zhuyin != nil && rows.values.contains { $0.surface == word && $0.columns[4] == zhuyin })
    }
}

private func sameReading(_ a: String, _ b: String) -> Bool { toneMarkedSyllables(a) == toneMarkedSyllables(b) }

/// The state a word had before Zyfixer touched it, for the write record at `index` of 已經寫進詞庫的.jsonl.
/// Records without the fields (written by older versions) are read from their backup folder when no earlier write of
/// the same word could have changed what that backup holds; otherwise nil, and removing them deletes as before.
func writeOrigin(at index: Int, in records: [[String: Any]]) -> WriteOrigin? {
    guard records.indices.contains(index) else { return nil }
    let record = records[index]
    if let origin = WriteOrigin(record: record) { return origin }
    guard let word = record["詞"] as? String, let reading = record["注音"] as? String,
          let backup = (record["備份"] as? String).flatMap({ resolveBackupFolder($0) }) else { return nil }
    let writtenBefore = records[..<index].contains { o in
        o["結果"] as? String == "寫進詞庫了" && o["詞"] as? String == word && sameReading(o["注音"] as? String ?? "", reading)
    }
    return writtenBefore ? nil : WriteOrigin(backup: backup, word: word, syllables: toneMarkedSyllables(reading))
}

/// The origin to note for a word written now: the one of the latest write of it still in effect (not undone, not
/// removed), since that write's row is Zyfixer's; when there is none, what `backup` (taken just before this write) holds.
func originForNewWrite(word: String, reading: String, backup: String, runDir: String) -> WriteOrigin? {
    let records = handledRecords(runDir: runDir)
    let undone = undoneBackupList(runDir: runDir)
    let removed = Set(((try? String(contentsOfFile: (runDir as NSString).appendingPathComponent(Phase2Files.removedHistory),
                                    encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
    for (i, o) in records.enumerated().reversed() {
        guard o["結果"] as? String == "寫進詞庫了", o["詞"] as? String == word,
              sameReading(o["注音"] as? String ?? "", reading), let t = o["時間"] as? String,
              let b = o["備份"] as? String, !writeWasUndone(b, listed: undone),
              !removed.contains(t + "\u{1}" + word + "\u{1}" + "\(i)") else { continue }
        return writeOrigin(at: i, in: records)
    }
    return WriteOrigin(backup: backup, word: word, syllables: toneMarkedSyllables(reading))
}

/// The row of `word` read as `reading` in a user lexicon: `.some(nil)` when it has none, nil when it cannot be read.
func lexiconRowValues(lexicon: String, reading: [String], word: String) -> OriginalLexiconRow?? {
    guard FileManager.default.fileExists(atPath: lexicon) else { return .some(nil) }
    var database: OpaquePointer?
    guard sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return nil
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT Seed, Syllables, WordLengths, ReservedString, ReservedInteger FROM Words "
                             + "WHERE Reading = ?1 AND Surface = ?2 ORDER BY Seed DESC LIMIT 1", -1, &statement, nil) == SQLITE_OK
    else { return nil }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let readingBytes = UserDictionaryStore.utf16Bytes(reading.joined()), surfaceBytes = UserDictionaryStore.utf16Bytes(word)
    _ = readingBytes.withUnsafeBufferPointer { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(readingBytes.count), transient) }
    _ = surfaceBytes.withUnsafeBufferPointer { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(surfaceBytes.count), transient) }
    switch sqlite3_step(statement) {
    case SQLITE_DONE: return .some(nil)
    case SQLITE_ROW: break
    default: return nil
    }
    func blob(_ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
    return .some(OriginalLexiconRow(seed: sqlite3_column_int64(statement, 0), syllables: blob(1), wordLengths: blob(2),
                                    reservedString: blob(3), reservedInteger: sqlite3_column_int64(statement, 4)))
}

/// Puts `row` back as the values of `word`'s row read as `reading`. Returns the number of rows changed (0 when the
/// row is gone), or nil when the lexicon cannot be written.
func restoreLexiconRow(lexicon: String, reading: [String], word: String, to row: OriginalLexiconRow) -> Int? {
    guard FileManager.default.fileExists(atPath: lexicon) else { return 0 }
    var database: OpaquePointer?
    guard sqlite3_open(lexicon, &database) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return nil
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "UPDATE Words SET Seed = ?1, Syllables = ?2, WordLengths = ?3, ReservedString = ?4, "
                             + "ReservedInteger = ?5 WHERE Reading = ?6 AND Surface = ?7", -1, &statement, nil) == SQLITE_OK
    else { return nil }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    func bind(_ index: Int32, _ data: Data?) {
        guard let data else { sqlite3_bind_null(statement, index); return }
        guard !data.isEmpty else { sqlite3_bind_zeroblob(statement, index, 0); return }
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
    }
    sqlite3_bind_int64(statement, 1, row.seed)
    bind(2, row.syllables); bind(3, row.wordLengths); bind(4, row.reservedString)
    sqlite3_bind_int64(statement, 5, row.reservedInteger)
    bind(6, Data(UserDictionaryStore.utf16Bytes(reading.joined()))); bind(7, Data(UserDictionaryStore.utf16Bytes(word)))
    guard sqlite3_step(statement) == SQLITE_DONE else { return nil }
    return Int(sqlite3_changes(database))
}
