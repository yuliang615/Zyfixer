import Foundation
import SQLite3

/// A lexicon row with its columns as Apple wrote them (UTF-16LE blobs), to move a row from one lexicon into another.
/// Identifier and Seed are left behind: they belong to the lexicon the row is put in.
public struct RawLexiconRow: Codable, Equatable {
    public let reading: Data
    public let surface: Data
    public let syllables: Data
    public let wordLengths: Data
    public let reservedString: Data?
    public let reservedInteger: Int64

    static func text(_ data: Data) -> String {
        data.withUnsafeBytes { $0.baseAddress.flatMap { UserDictionaryStore.text(fromUTF16: $0, count: data.count) } } ?? ""
    }
    public var surfaceText: String { Self.text(surface) }
    public var readingText: String { Self.text(reading) }
    /// The reading cut into syllables by the Syllables column, or nil when the two do not add up.
    public var readingSyllables: [String]? {
        let counts = Self.text(syllables).compactMap(\.wholeNumberValue)
        let characters = Array(readingText)
        guard !counts.isEmpty, !counts.contains(0), counts.reduce(0, +) == characters.count else { return nil }
        var out: [String] = []
        var at = 0
        for n in counts { out.append(String(characters[at..<at + n])); at += n }
        return out
    }
    /// As `lexiconRowKeys` and `droppedRowKeys` build it.
    var key: Data { reading + Data([0xFF, 0xFF, 0xFF, 0xFF]) + surface }
    func sameWord(as other: RawLexiconRow) -> Bool { reading == other.reading && surface == other.surface }
}

/// The collector's reply to `PendingRowSync.ask`: the row of the last commit (none when there is nothing to add) and why.
public struct PendingRowReply: Codable {
    public let token: String
    public let pid: Int32
    public let rows: [RawLexiconRow]
    public let why: String
    public init(token: UInt64, pid: Int32, rows: [RawLexiconRow], why: String) {
        self.token = String(token); self.pid = pid; self.rows = rows; self.why = why
    }
}

/// The row with the highest Seed: the one Apple learned last.
public func newestLexiconRow(lexicon: String) -> RawLexiconRow? {
    var database: OpaquePointer?
    guard FileManager.default.fileExists(atPath: lexicon),
          sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    let sql = "SELECT Reading, Surface, Syllables, WordLengths, ReservedString, ReservedInteger FROM Words ORDER BY Seed DESC LIMIT 1"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    func blob(_ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
    guard let reading = blob(0), let surface = blob(1), !reading.isEmpty, !surface.isEmpty else { return nil }
    return RawLexiconRow(reading: reading, surface: surface, syllables: blob(2) ?? Data(), wordLengths: blob(3) ?? Data(),
                         reservedString: blob(4), reservedInteger: sqlite3_column_int64(statement, 5))
}

/// Puts `row` in `lexicon` as the newest row, the way Apple adds a row it learned: a row with the same reading and
/// characters gets the new Seed (and the row's other columns), otherwise a new row is added. Returns the Seed.
func upsertRawLexiconRow(lexicon: String, row: RawLexiconRow) -> Result<Int64, NSError> {
    func problem(_ why: String) -> Result<Int64, NSError> {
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
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    func bind(_ statement: OpaquePointer?, _ index: Int32, _ data: Data?) {
        guard let data else { sqlite3_bind_null(statement, index); return }
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
    }
    var existing: OpaquePointer?
    var alreadyThere = false
    if sqlite3_prepare_v2(database, "SELECT Identifier FROM Words WHERE Reading=? AND Surface=?", -1, &existing, nil) == SQLITE_OK {
        bind(existing, 1, row.reading); bind(existing, 2, row.surface)
        alreadyThere = sqlite3_step(existing) == SQLITE_ROW
    }
    sqlite3_finalize(existing)

    var statement: OpaquePointer?
    let sql = alreadyThere
        ? "UPDATE Words SET Seed = ?1, Syllables = ?2, WordLengths = ?3, ReservedString = ?4, ReservedInteger = ?5 WHERE Reading = ?6 AND Surface = ?7"
        : "INSERT INTO Words (Identifier, Seed, Reading, Surface, Syllables, WordLengths, ReservedString, ReservedInteger)"
          + " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return problem("詞庫那一列寫不進去（準備失敗）") }
    defer { sqlite3_finalize(statement) }
    if alreadyThere {
        sqlite3_bind_int64(statement, 1, seed)
        bind(statement, 2, row.syllables); bind(statement, 3, row.wordLengths); bind(statement, 4, row.reservedString)
        sqlite3_bind_int64(statement, 5, row.reservedInteger)
        bind(statement, 6, row.reading); bind(statement, 7, row.surface)
    } else {
        sqlite3_bind_int64(statement, 1, identifier)
        sqlite3_bind_int64(statement, 2, seed)
        bind(statement, 3, row.reading); bind(statement, 4, row.surface); bind(statement, 5, row.syllables)
        bind(statement, 6, row.wordLengths); bind(statement, 7, row.reservedString)
        sqlite3_bind_int64(statement, 8, row.reservedInteger)
    }
    guard sqlite3_step(statement) == SQLITE_DONE else { return problem("詞庫那一列寫不進去（\(String(cString: sqlite3_errmsg(database)))）") }
    var update: OpaquePointer?
    defer { sqlite3_finalize(update) }
    guard sqlite3_prepare_v2(database, "UPDATE Assist SET LastSeedValue = ? WHERE Identifier = 1", -1, &update, nil) == SQLITE_OK else {
        return problem("詞庫的學習順序記不上去（準備失敗）")
    }
    sqlite3_bind_int64(update, 1, seed)
    guard sqlite3_step(update) == SQLITE_DONE else {
        return problem("詞庫的學習順序記不上去（\(String(cString: sqlite3_errmsg(database)))）")
    }
    return .success(seed)
}
