import Foundation
import ZyfixerCore

/// A record of `已經寫進詞庫的.jsonl` still in effect, as the main window lists it under 已加入的詞: written, its write
/// not undone (`writeWasUndone`), and the record not removed since (`已經移除的紀錄.txt`).
public struct ActiveWrite {
    /// The record's line in `已經寫進詞庫的.jsonl`, counted from 0.
    public let index: Int
    /// `時間\u{1}詞\u{1}index`: how `已經移除的紀錄.txt` and `待移除的詞.json` name the record.
    public let key: String
    public let word: String
    public let record: [String: Any]
    public var reading: String { record["注音"] as? String ?? "" }
}

/// Every write still in effect, in the order of the file (not merged: the main window marks and removes them one by one).
public func activeWrites(runDir: String, backupRoot: String = backupsRoot()) -> [ActiveWrite] {
    let undone = undoneBackupList(runDir: runDir)
    let removed = Set(((try? String(contentsOfFile: (runDir as NSString).appendingPathComponent(Phase2Files.removedHistory),
                                    encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
    var out: [ActiveWrite] = []
    for (i, o) in handledRecords(runDir: runDir).enumerated() {
        guard let w = o["詞"] as? String, o["結果"] as? String == "寫進詞庫了",
              (o["備份"] as? String).map({ writeWasUndone($0, listed: undone, backupRoot: backupRoot) }) != true else { continue }
        let key = ((o["時間"] as? String) ?? "") + "\u{1}" + w + "\u{1}" + "\(i)"
        guard !removed.contains(key) else { continue }
        out.append(ActiveWrite(index: i, key: key, word: w, record: o))
    }
    return out
}

/// A word Zyfixer keeps in Apple's user lexicon: its characters and its reading as the lexicon's rows hold it.
public struct ActiveWord: Equatable {
    public let word: String
    public let syllables: [String]
    public init(word: String, reading: String) {
        self.word = word
        syllables = normalizeLexiconSyllables(reading)
    }
    var lexiconReading: String { syllables.joined() }
    var lexiconKey: String { lexiconReading + "\u{0}" + word }
}

/// The words of 已加入的詞 that are not waiting in `待移除的詞.json`, each once (by characters and reading with tones as the
/// lexicon writes it), ordered by their last write in effect: the word written longest ago first.
public func activeWrittenWords(runDir: String, backupRoot: String = backupsRoot()) -> [ActiveWord] {
    let queued = Set(queuedRemoveJobs(runDir: runDir).map(\.key))
    func written(_ w: ActiveWrite) -> Date {
        (w.record["處理時間"] as? String).flatMap(parseISO8601) ?? (w.record["時間"] as? String).flatMap(parseISO8601) ?? .distantPast
    }
    let ordered = activeWrites(runDir: runDir, backupRoot: backupRoot)
        .filter { !queued.contains($0.key) && !$0.reading.isEmpty }
        .map { ($0, written($0)) }
        .sorted { a, b in a.1 != b.1 ? a.1 < b.1 : a.0.index < b.0.index }
    var seen = Set<String>()
    var newestFirst: [ActiveWord] = []
    for (write, _) in ordered.reversed() {
        let word = ActiveWord(word: write.word, reading: write.reading)
        if seen.insert(word.lexiconKey).inserted { newestFirst.append(word) }
    }
    return newestFirst.reversed()
}
