import Foundation
import SQLite3
import ZyfixerApple
import ZyfixerCore

public enum UserDictionaryStore {
    public static let lexiconInHome = "Library/Dictionaries/DynamicPhraseLexicon_zh_Hant_zhuyin.db"
    public static let modelInCopy = "Library/LanguageModeling/zh_Hant-dynamic.lm"
    public static let modelInContainer = AppleEngineRuntime.modelInContainer
    static let lexiconInBackup = "Dictionaries/DynamicPhraseLexicon_zh_Hant_zhuyin.db"
    static let modelInBackup = "LanguageModeling/zh_Hant-dynamic.lm"

    public static func wordLengthsDigits(_ count: Int) -> String {
        guard count > 9 else { return String(count) }
        return String(repeating: "9", count: count / 9) + (count % 9 > 0 ? String(count % 9) : "")
    }

    static func utf16Bytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for unit in Array(text.utf16) { bytes.append(UInt8(unit & 0xFF)); bytes.append(UInt8(unit >> 8)) }
        return bytes
    }

    static func text(fromUTF16 bytes: UnsafeRawPointer, count: Int) -> String? {
        guard count % 2 == 0 else { return nil }
        let raw = UnsafeRawBufferPointer(start: bytes, count: count)
        let units = stride(from: 0, to: count, by: 2).map { UInt16(raw[$0]) | (UInt16(raw[$0 + 1]) << 8) }
        return String(decoding: units, as: UTF16.self)
    }
}

/// A reading as the user lexicon's Reading column holds it: cut at spaces, each syllable ending in its tone mark. Framing
/// records leave the first tone unmarked; Apple's rows always carry "ˉ", and a row read without it never matches.
func normalizeLexiconSyllables(_ reading: String) -> [String] {
    reading.split(separator: " ").map { s -> String in
        let t = String(s)
        return "ˉˊˇˋ˙".contains(t.last ?? " ") ? t : t + "ˉ"
    }
}

/// The columns of a row Zyfixer adds for `word` read `syllables` (already normalized), as Apple writes a row it learned:
/// UTF-16LE text, one digit per syllable, the word as one word, "N".
func learnedRowBlobs(syllables: [String], word: String)
    -> (reading: [UInt8], surface: [UInt8], syllables: [UInt8], lengths: [UInt8], reserved: [UInt8]) {
    func utf16(_ text: String) -> [UInt8] { UserDictionaryStore.utf16Bytes(text) }
    return (utf16(syllables.joined()), utf16(word), utf16(syllables.map { String($0.count) }.joined()),
            utf16(UserDictionaryStore.wordLengthsDigits(word.count)), utf16("N"))
}

func lexiconReading(of word: String, lexicon: String) -> [String]? {
    var database: OpaquePointer?
    guard FileManager.default.fileExists(atPath: lexicon),
          sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT Reading, Syllables FROM Words WHERE Surface = ? ORDER BY Seed DESC LIMIT 1",
                             -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    let surface = UserDictionaryStore.utf16Bytes(word)
    _ = surface.withUnsafeBufferPointer {
        sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(surface.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    func text(_ column: Int32) -> String? {
        guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return UserDictionaryStore.text(fromUTF16: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
    guard let reading = text(0), let lengths = text(1) else { return nil }
    let counts = lengths.compactMap { $0.wholeNumberValue }
    let characters = Array(reading)
    guard counts.count == lengths.count, counts.reduce(0, +) == characters.count, !counts.contains(0) else { return nil }
    var syllables: [String] = []
    var at = 0
    for n in counts { syllables.append(String(characters[at..<at + n])); at += n }
    return syllables
}

enum LexiconKeysRead {
    case missing
    case rows(Set<Data>)
    case failed(String)
}

func lexiconRowKeys(_ lexicon: String) -> LexiconKeysRead {
    guard FileManager.default.fileExists(atPath: lexicon) else { return .missing }
    var database: OpaquePointer?
    guard sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return .failed("打不開詞庫")
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT Reading, Surface FROM Words", -1, &statement, nil) == SQLITE_OK else {
        return .failed("讀不出詞庫（\(String(cString: sqlite3_errmsg(database)))）")
    }
    defer { sqlite3_finalize(statement) }
    var keys = Set<Data>()
    var step = sqlite3_step(statement)
    while step == SQLITE_ROW {
        keys.insert(lexiconRowKey(statement))
        step = sqlite3_step(statement)
    }
    guard step == SQLITE_DONE else { return .failed("詞庫沒有讀完（\(String(cString: sqlite3_errmsg(database)))）") }
    return .rows(keys)
}

private func lexiconRowKey(_ statement: OpaquePointer?) -> Data {
    func blob(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
    return blob(0) + Data([0xFF, 0xFF, 0xFF, 0xFF]) + blob(1)
}

func deleteRows(notIn keep: Set<Data>, lexicon: String) -> [String]? {
    var database: OpaquePointer?
    guard FileManager.default.fileExists(atPath: lexicon),
          sqlite3_open(lexicon, &database) == SQLITE_OK, let database else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT rowid, Reading, Surface FROM Words", -1, &statement, nil) == SQLITE_OK else { return nil }
    var doomed: [(Int64, String)] = []
    var step = sqlite3_step(statement)
    while step == SQLITE_ROW {
        defer { step = sqlite3_step(statement) }
        let reading = sqlite3_column_blob(statement, 1).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 1))) } ?? Data()
        let surface = sqlite3_column_blob(statement, 2).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 2))) } ?? Data()
        guard !keep.contains(reading + Data([0xFF, 0xFF, 0xFF, 0xFF]) + surface) else { continue }
        let word = surface.withUnsafeBytes { $0.baseAddress.flatMap { UserDictionaryStore.text(fromUTF16: $0, count: surface.count) } } ?? ""
        doomed.append((sqlite3_column_int64(statement, 0), word))
    }
    sqlite3_finalize(statement)
    guard step == SQLITE_DONE else { return nil }
    guard !doomed.isEmpty else { return [] }
    var delete: OpaquePointer?
    guard sqlite3_prepare_v2(database, "DELETE FROM Words WHERE rowid = ?1", -1, &delete, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(delete) }
    for (rowid, _) in doomed {
        sqlite3_reset(delete)
        sqlite3_bind_int64(delete, 1, rowid)
        guard sqlite3_step(delete) == SQLITE_DONE else { return nil }
    }
    return doomed.map(\.1)
}

func addLearnedRow(lexicon: String, reading: [String], word: String) -> Result<String, NSError> {
    func problem(_ why: String) -> Result<String, NSError> {
        .failure(NSError(domain: "Zyfixer", code: 1, userInfo: [NSLocalizedDescriptionKey: why]))
    }
    if !FileManager.default.fileExists(atPath: lexicon), let why = createEmptyLexicon(at: lexicon) { return problem(why) }
    var database: OpaquePointer?
    guard sqlite3_open(lexicon, &database) == SQLITE_OK, let database else { return problem("打不開副本的詞庫") }
    defer { sqlite3_close(database) }

    func one(_ sql: String) -> Int64 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW
        else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }
    let seed = max(one("SELECT COALESCE(MAX(Seed), 0) FROM Words"),
                   one("SELECT COALESCE(MAX(LastSeedValue), 0) FROM Assist")) + 1
    let identifier = one("SELECT COALESCE(MAX(Identifier), 0) FROM Words") + 1
    let reading = normalizeLexiconSyllables(reading.joined(separator: " "))
    let (readingBytes, surfaceBytes, syllableBytes, lengthBytes, reservedBytes) = learnedRowBlobs(syllables: reading, word: word)
    var existing: OpaquePointer?
    var alreadyThere = false
    if sqlite3_prepare_v2(database, "SELECT Identifier FROM Words WHERE Reading=? AND Surface=?", -1, &existing, nil) == SQLITE_OK {
        _ = readingBytes.withUnsafeBufferPointer { sqlite3_bind_blob(existing, 1, $0.baseAddress, Int32(readingBytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        _ = surfaceBytes.withUnsafeBufferPointer { sqlite3_bind_blob(existing, 2, $0.baseAddress, Int32(surfaceBytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        alreadyThere = sqlite3_step(existing) == SQLITE_ROW
    }
    sqlite3_finalize(existing)

    var statement: OpaquePointer?
    let sql = alreadyThere
        ? "UPDATE Words SET Seed = ?1, Syllables = ?2, WordLengths = ?3, ReservedString = ?4 WHERE Reading = ?5 AND Surface = ?6"
        : "INSERT INTO Words (Identifier, Seed, Reading, Surface, Syllables, WordLengths, ReservedString, ReservedInteger)"
          + " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0)"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return problem("詞庫那一列寫不進去（準備失敗）") }
    defer { sqlite3_finalize(statement) }
    func bind(_ index: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBufferPointer {
            sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }
    if alreadyThere {
        sqlite3_bind_int64(statement, 1, seed)
        bind(2, syllableBytes); bind(3, lengthBytes); bind(4, reservedBytes); bind(5, readingBytes); bind(6, surfaceBytes)
    } else {
        sqlite3_bind_int64(statement, 1, identifier)
        sqlite3_bind_int64(statement, 2, seed)
        bind(3, readingBytes); bind(4, surfaceBytes); bind(5, syllableBytes); bind(6, lengthBytes); bind(7, reservedBytes)
    }
    guard sqlite3_step(statement) == SQLITE_DONE else { return problem("詞庫那一列寫不進去（\(String(cString: sqlite3_errmsg(database)))）") }
    var update: OpaquePointer?
    defer { sqlite3_finalize(update) }
    if sqlite3_prepare_v2(database, "UPDATE Assist SET LastSeedValue = ? WHERE Identifier = 1", -1, &update, nil) == SQLITE_OK {
        sqlite3_bind_int64(update, 1, seed)
        if sqlite3_step(update) != SQLITE_DONE {
            writeQuietly("⚠ 更新詞庫 Assist.LastSeedValue 失敗（\(String(cString: sqlite3_errmsg(database)))）。\n", to: STDERR_FILENO)
        }
    }
    return .success((alreadyThere ? "這筆紀錄本來就有，不再多寫一列，只把學習順序更新成最新：" : "新增一筆紀錄：")
                    + "讀音 \(reading.joined(separator: " "))、字「\(word)」、當成一整個 \(word.count) 字的詞、學習順序 \(seed)（數字越大代表越新，蘋果會優先考慮越新的）")
}

func createEmptyLexicon(at path: String) -> String? {
    try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let database else {
        return "建不出空的詞庫（\(path)）"
    }
    defer { sqlite3_close(database) }
    let sql = """
        CREATE TABLE Words (Identifier INTEGER PRIMARY KEY, Seed INTEGER, Reading BLOB, Surface BLOB, Syllables BLOB, WordLengths BLOB, ReservedString BLOB, ReservedInteger INTEGER);
        CREATE TABLE Assist (Identifier INTEGER PRIMARY KEY, LastSeedValue INTEGER, LastUpdateTime REAL, Version INTEGER DEFAULT 0);
        INSERT INTO Assist (Identifier, LastSeedValue, LastUpdateTime, Version) VALUES (1, 0, \(CFAbsoluteTimeGetCurrent()), 1);
        """
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        let why = String(cString: sqlite3_errmsg(database))
        try? FileManager.default.removeItem(atPath: path)
        return "建不出空的詞庫（\(why)）"
    }
    return nil
}

@discardableResult
func removeLearnedRows(lexicon: String, reading: [String]?, word: String) -> Int {
    guard FileManager.default.fileExists(atPath: lexicon) else { return 0 }
    var database: OpaquePointer?
    guard sqlite3_open(lexicon, &database) == SQLITE_OK, let database else { return 0 }
    defer { sqlite3_close(database) }

    let surfaceBytes = UserDictionaryStore.utf16Bytes(word)
    var statement: OpaquePointer?
    if let reading, !reading.isEmpty {
        let readingBytes = UserDictionaryStore.utf16Bytes(reading.joined())
        if sqlite3_prepare_v2(database, "DELETE FROM Words WHERE Reading = ?1 AND Surface = ?2", -1, &statement, nil) == SQLITE_OK {
            _ = readingBytes.withUnsafeBufferPointer {
                sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(readingBytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            _ = surfaceBytes.withUnsafeBufferPointer {
                sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(surfaceBytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            if sqlite3_step(statement) != SQLITE_DONE {
                writeQuietly("⚠ 刪除詞庫列失敗（\(String(cString: sqlite3_errmsg(database)))）。\n", to: STDERR_FILENO)
            }
        }
        sqlite3_finalize(statement)
        return Int(sqlite3_changes(database))
    }

    if sqlite3_prepare_v2(database, "DELETE FROM Words WHERE Surface = ?1", -1, &statement, nil) == SQLITE_OK {
        _ = surfaceBytes.withUnsafeBufferPointer {
            sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(surfaceBytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        if sqlite3_step(statement) != SQLITE_DONE {
            writeQuietly("⚠ 刪除詞庫列失敗（\(String(cString: sqlite3_errmsg(database)))）。\n", to: STDERR_FILENO)
        }
    }
    sqlite3_finalize(statement)
    return Int(sqlite3_changes(database))
}
