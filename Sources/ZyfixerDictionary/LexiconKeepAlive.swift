import Foundation
import SQLite3
import ZyfixerCore

// Keeping the added words alive in Apple's user lexicon.
// Measured 2026-12-19/20: past 3,000 rows Apple cuts the lexicon down to the 2,500 rows with the newest Seed when its
// engine writes back (and renumbers Identifier and Seed 1...2500); it adds 400-500 rows a day by itself, so a row not
// used again goes in about 6 days. A word Apple's model already knows (避免, 權限) lives only in its row, and goes back to
// the old characters once the row is cut. Putting the rows of the words still in 已加入的詞 back, and moving the ones
// past the newest 1,500 rows to the top, keeps them out of the next cut.

/// Rows of the user lexicon past this many from the newest are moved to the top before Apple's next cut reaches them.
let keepAliveNewestRows = 1500

struct LexiconWordRow: Equatable {
    let identifier: Int64
    let seed: Int64
    let reading: String
    let surface: String
    var key: String { reading + "\u{0}" + surface }
}

/// The lexicon's rows (nil when there is no lexicon or it cannot be read through).
func lexiconWordRows(_ lexicon: String) -> [LexiconWordRow]? {
    var database: OpaquePointer?
    guard FileManager.default.fileExists(atPath: lexicon),
          sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return nil
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT Identifier, Seed, Reading, Surface FROM Words", -1, &statement, nil) == SQLITE_OK
    else { return nil }
    defer { sqlite3_finalize(statement) }
    func text(_ column: Int32) -> String {
        guard let bytes = sqlite3_column_blob(statement, column) else { return "" }
        return UserDictionaryStore.text(fromUTF16: bytes, count: Int(sqlite3_column_bytes(statement, column))) ?? ""
    }
    var rows: [LexiconWordRow] = []
    var step = sqlite3_step(statement)
    while step == SQLITE_ROW {
        rows.append(LexiconWordRow(identifier: sqlite3_column_int64(statement, 0), seed: sqlite3_column_int64(statement, 1),
                                   reading: text(2), surface: text(3)))
        step = sqlite3_step(statement)
    }
    return step == SQLITE_DONE ? rows : nil
}

/// How many rows the lexicon has and its newest Seed: both go down only when rows are cut or another lexicon is put in
/// place. A missing lexicon is (0, 0); nil when it cannot be read (Apple in the middle of writing it).
public func lexiconSize(_ lexicon: String) -> (count: Int, maxSeed: Int64)? {
    guard FileManager.default.fileExists(atPath: lexicon) else { return (0, 0) }
    var database: OpaquePointer?
    guard sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return nil
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "SELECT COUNT(*), COALESCE(MAX(Seed), 0) FROM Words", -1, &statement, nil) == SQLITE_OK
    else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return (Int(sqlite3_column_int64(statement, 0)), sqlite3_column_int64(statement, 1))
}

/// What keeping `words` alive does to a lexicon, in Seed order: each step takes the next Seed after the newest.
struct KeepAlivePlan: Equatable {
    enum Step: Equatable {
        /// A row for a word missing from the lexicon, as `addLearnedRow` writes it.
        case add(ActiveWord)
        /// A row moved to the top: only its Seed changes.
        case raise(Int64)
    }
    var steps: [Step] = []
    var added: [ActiveWord] = []
    var raised: [ActiveWord] = []
    /// Identifiers of the rows with a word's reading moved behind it, so they stay where they were relative to it.
    var pushed: [Int64] = []
    var isEmpty: Bool { steps.isEmpty }
}

/// `words` ordered by their last write (oldest first). A word missing from `rows` is added; a word whose row is past the
/// newest `newest` rows (by the Seed of `rows`) is raised. The words of one reading are added or raised oldest first.
/// The other rows of that reading that were ahead of one of them keep their places ahead of it, in their own order: when
/// adding, every row of the reading already there; when raising, the rows with a Seed above the lowest raised one. Each
/// such row goes right after the last of those words that was behind it (an added word was behind every row), so a
/// homophone the user picked after Zyfixer wrote the word (全縣 over 權限) still comes first afterwards.
/// A word of the reading framed earlier but still in the lexicon is not an exception and goes after the row put back
/// too: Apple cut the other word and kept this one, so this one was used more recently than the word that is gone.
func planKeepAlive(rows: [LexiconWordRow], words: [ActiveWord], newest: Int = keepAliveNewestRows) -> KeepAlivePlan {
    var rowOfKey: [String: LexiconWordRow] = [:]
    for row in rows where rowOfKey[row.key].map({ row.seed > $0.seed }) ?? true { rowOfKey[row.key] = row }
    let seeds = rows.map(\.seed)
    func rankFromNewest(_ seed: Int64) -> Int { seeds.reduce(1) { $1 > seed ? $0 + 1 : $0 } }
    var acting: [(word: ActiveWord, row: LexiconWordRow?)] = []
    for word in words {
        let row = rowOfKey[word.lexiconKey]
        if let row, rankFromNewest(row.seed) <= newest { continue }
        acting.append((word, row))
    }
    func seedBefore(_ i: Int) -> Int64 { acting[i].row?.seed ?? Int64.min }
    var behind: [Int: [LexiconWordRow]] = [:]
    for reading in Set(acting.map(\.word.lexiconReading)) {
        let members = acting.indices.filter { acting[$0].word.lexiconReading == reading }
        let moving = Set(members.compactMap { acting[$0].row?.identifier })
        let above = members.map(seedBefore).min() ?? Int64.min
        for row in rows where row.reading == reading && !moving.contains(row.identifier) && row.seed > above {
            if let after = members.last(where: { seedBefore($0) < row.seed }) { behind[after, default: []].append(row) }
        }
    }
    var plan = KeepAlivePlan()
    for (i, a) in acting.enumerated() {
        if let row = a.row {
            plan.steps.append(.raise(row.identifier))
            plan.raised.append(a.word)
        } else {
            plan.steps.append(.add(a.word))
            plan.added.append(a.word)
        }
        for row in (behind[i] ?? []).sorted(by: { $0.seed < $1.seed }) {
            plan.steps.append(.raise(row.identifier))
            plan.pushed.append(row.identifier)
        }
    }
    return plan
}

/// Carries `plan` out on `lexicon` in one transaction: Seeds go on from max(MAX(Seed), Assist.LastSeedValue) + 1, new
/// rows take the next Identifiers, and Assist.LastSeedValue ends at the last Seed. Nothing changes when it fails.
func applyKeepAlive(_ plan: KeepAlivePlan, lexicon: String) -> Result<Void, NSError> {
    func problem(_ why: String) -> Result<Void, NSError> {
        .failure(NSError(domain: "Zyfixer", code: 1, userInfo: [NSLocalizedDescriptionKey: why]))
    }
    var database: OpaquePointer?
    guard sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return problem("打不開副本的詞庫")
    }
    defer { sqlite3_close(database) }
    func why() -> String { String(cString: sqlite3_errmsg(database)) }
    func one(_ sql: String) -> Int64 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW
        else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }
    guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return problem("詞庫鎖不住（\(why())）") }
    var seed = max(one("SELECT COALESCE(MAX(Seed), 0) FROM Words"), one("SELECT COALESCE(MAX(LastSeedValue), 0) FROM Assist"))
    var identifier = one("SELECT COALESCE(MAX(Identifier), 0) FROM Words")
    var insert: OpaquePointer?, raise: OpaquePointer?, assist: OpaquePointer?
    defer { sqlite3_finalize(insert); sqlite3_finalize(raise); sqlite3_finalize(assist) }
    guard sqlite3_prepare_v2(database, "INSERT INTO Words (Identifier, Seed, Reading, Surface, Syllables, WordLengths, ReservedString,"
                             + " ReservedInteger) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0)", -1, &insert, nil) == SQLITE_OK,
          sqlite3_prepare_v2(database, "UPDATE Words SET Seed = ?1 WHERE Identifier = ?2", -1, &raise, nil) == SQLITE_OK,
          sqlite3_prepare_v2(database, "UPDATE Assist SET LastSeedValue = ?1 WHERE Identifier = 1", -1, &assist, nil) == SQLITE_OK
    else {
        let message = why()
        sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
        return problem("詞庫改不了（\(message)）")
    }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    func bind(_ statement: OpaquePointer?, _ index: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBufferPointer { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(bytes.count), transient) }
    }
    for step in plan.steps {
        seed += 1
        let statement: OpaquePointer?
        switch step {
        case .add(let word):
            identifier += 1
            let blobs = learnedRowBlobs(syllables: word.syllables, word: word.word)
            statement = insert
            sqlite3_reset(insert)
            sqlite3_bind_int64(insert, 1, identifier)
            sqlite3_bind_int64(insert, 2, seed)
            bind(insert, 3, blobs.reading); bind(insert, 4, blobs.surface); bind(insert, 5, blobs.syllables)
            bind(insert, 6, blobs.lengths); bind(insert, 7, blobs.reserved)
        case .raise(let id):
            statement = raise
            sqlite3_reset(raise)
            sqlite3_bind_int64(raise, 1, seed)
            sqlite3_bind_int64(raise, 2, id)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            let message = why()
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            return problem("詞庫那一列寫不進去（\(message)）")
        }
    }
    sqlite3_bind_int64(assist, 1, seed)
    guard sqlite3_step(assist) == SQLITE_DONE, sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else {
        let message = why()
        sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
        return problem("詞庫改不了（\(message)）")
    }
    return .success(())
}

/// Does the keeping alive on `lexicon` (a copy about to be swapped in) and says what it did. Nothing changes when it fails.
func keepAddedWordsAlive(lexicon: String, words: [ActiveWord]) -> Result<KeepAlivePlan, NSError> {
    guard let rows = lexiconWordRows(lexicon) else {
        return .failure(NSError(domain: "Zyfixer", code: 1, userInfo: [NSLocalizedDescriptionKey: "讀不出副本的詞庫"]))
    }
    let plan = planKeepAlive(rows: rows, words: words)
    guard !plan.isEmpty else { return .success(plan) }
    return applyKeepAlive(plan, lexicon: lexicon).map { plan }
}

func describeKeepAlive(_ plan: KeepAlivePlan) -> String {
    var parts: [String] = []
    if !plan.added.isEmpty {
        parts.append("補回被蘋果修剪掉的 \(plan.added.count) 個：" + plan.added.map { "「\($0.word)」" }.joined(separator: "、"))
    }
    if !plan.raised.isEmpty {
        parts.append("把排到最新 \(keepAliveNewestRows) 列以外的 \(plan.raised.count) 個移到最新：" + plan.raised.map { "「\($0.word)」" }.joined(separator: "、"))
    }
    if !plan.pushed.isEmpty { parts.append("同讀音原本排在它們前面的 \(plan.pushed.count) 列跟著往後挪，前後順序不變") }
    return parts.joined(separator: "；")
}

/// Whether the words still in 已加入的詞 are missing from `lexicon` or past its newest rows (false when there is none).
public func lexiconKeepAliveDue(runDir: String, lexicon: String) -> Bool {
    guard let rows = lexiconWordRows(lexicon) else { return false }
    return !planKeepAlive(rows: rows, words: activeWrittenWords(runDir: runDir)).isEmpty
}

/// A row with every column, to compare a lexicon before and after.
private struct FullLexiconRow: Equatable {
    let seed: Int64
    let reading: Data
    let surface: Data
    let rest: [Data?]
    var key: Data { reading + Data([0xFF, 0xFF, 0xFF, 0xFF]) + surface }
}

private func fullLexiconRows(_ lexicon: String) -> [Int64: FullLexiconRow]? {
    var database: OpaquePointer?
    guard FileManager.default.fileExists(atPath: lexicon),
          sqlite3_open_v2(lexicon, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
        sqlite3_close(database)
        return nil
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    let sql = "SELECT Identifier, Seed, Reading, Surface, Syllables, WordLengths, ReservedString, ReservedInteger FROM Words"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    func blob(_ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
    var rows: [Int64: FullLexiconRow] = [:]
    var step = sqlite3_step(statement)
    while step == SQLITE_ROW {
        rows[sqlite3_column_int64(statement, 0)] = FullLexiconRow(
            seed: sqlite3_column_int64(statement, 1), reading: blob(2) ?? Data(), surface: blob(3) ?? Data(),
            rest: [blob(4), blob(5), blob(6), Data("\(sqlite3_column_int64(statement, 7))".utf8)])
        step = sqlite3_step(statement)
    }
    return step == SQLITE_DONE ? rows : nil
}

/// The last check before the copy goes in: no row of the backup is gone or holds other characters, and every row added
/// or changed is one `plan` added or moved (only its Seed changed) or the last commit's row `addLastCommitRow` put in.
func checkKeepAliveCopyBeforeSwap(backupLexicon: String, stagingLexicon: String, plan: KeepAlivePlan,
                                  lastCommitRow: RawLexiconRow?) -> [String] {
    guard let before = fullLexiconRows(backupLexicon), let after = fullLexiconRows(stagingLexicon) else { return ["詞庫讀不出來"] }
    let moved = Set(plan.steps.compactMap { step -> Int64? in if case .raise(let id) = step { return id } else { return nil } })
    let added = Set(plan.added.map { word -> Data in
        let blobs = learnedRowBlobs(syllables: word.syllables, word: word.word)
        return Data(blobs.reading) + Data([0xFF, 0xFF, 0xFF, 0xFF]) + Data(blobs.surface)
    })
    var lost = 0, changed = 0, extra = 0
    for (id, row) in before {
        guard let now = after[id], now.key == row.key else { lost += 1; continue }
        if now == row || now.key == lastCommitRow?.key { continue }
        if now.rest != row.rest || !moved.contains(id) { changed += 1 }
    }
    for (id, row) in after where before[id] == nil && !added.contains(row.key) && row.key != lastCommitRow?.key { extra += 1 }
    var problems: [String] = []
    if lost > 0 { problems.append("詞庫原本的 \(lost) 列不見了或換成別的字") }
    if changed > 0 { problems.append("詞庫有 \(changed) 列不是這次要移的卻被改了") }
    if extra > 0 { problems.append("詞庫多了 \(extra) 列不是這次要補的") }
    return problems
}
