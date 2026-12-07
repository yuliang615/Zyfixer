import Foundation
import ZyfixerApple

/// The tracker records Apple's composition cells, and Apple keeps one cell per syllable until the user picks a longer
/// candidate there: 更新 typed without picking arrives as 更 and 新 (real app, macOS 27.2.1, 2026-12-03). Apple learns
/// words, and its own row for that sentence was cut 更新｜街｜口, so before the word is taught (and before rows in its way
/// are looked for) the cells are joined back into the words Apple makes of them.
///
/// Runs in its own process on a throwaway copy and never saves: the teaching engine reads the lexicon when it starts,
/// so rows in the word's way must already be gone from the teaching copy by then, and finding them needs these words.
public func splitCompositionLeft(_ jobs: [TeachJob], home: String) {
    guard AppleEngineRuntime.useHome(home) else { print("沒能把家目錄換成那份副本（\(NSHomeDirectory())）"); return }
    let (made, why) = ZhuyinEngineBridge.create()
    guard let engine = made else { print("這顆引擎在這台電腦上用不了：\(why ?? "不知道為什麼")"); return }
    typealias Getter = @convention(c) (AnyObject, Selector) -> OpaquePointer?
    typealias Wait = @convention(c) (OpaquePointer?) -> Void
    let engineSelector = NSSelectorFromString("zhuyinEngine")
    if let imp = appleMethod(engine.rawEngineObject, engineSelector),
       let wait = AppleEngineRuntime.mecabraSymbol("MecabraWaitForAsyncDataLoading") {
        unsafeBitCast(wait, to: Wait.self)(unsafeBitCast(imp, to: Getter.self)(engine.rawEngineObject, engineSelector))
    }
    for (index, job) in jobs.enumerated() {
        guard let cells = job.compositionLeft, !cells.isEmpty else { continue }
        guard let words = appleWords(of: cells, engine: engine),
              let data = try? JSONEncoder().encode(words), let json = String(data: data, encoding: .utf8) else {
            print("split-left-failed\t\(index)")
            continue
        }
        print("split-left\t\(index)\t\(json)")
    }
}

/// From the end: the longest run of cells that Apple gives as one candidate with the same text, cut into that
/// candidate's words; then the same for the cells before that run. Nil when some cell cannot be typed back at all.
func appleWords(of cells: [CompositionSegment], engine: ZhuyinEngineBridge) -> [CompositionSegment]? {
    func type(_ syllables: [String]) {
        for syllable in toneMarkedSyllables(syllables.joined(separator: " ")) {
            for character in syllable { _ = engine.feedBopomofo(character == "ˉ" ? " " : String(character)) }
        }
    }
    func candidate(for text: String) -> AnyObject? {
        if let index = engine.visibleCandidates.firstIndex(of: text) {
            _ = engine.selectCandidateAt(index)
            return confirmedCandidates(of: engine).last
        }
        return wholeReadingCandidates(of: engine).first { (appleValue($0, forKey: "surface") as? String) == text }
    }
    var words: [CompositionSegment] = []
    var end = cells.count
    while end > 0 {
        var found: [CompositionSegment]? = nil
        for start in 0..<end {
            let run = cells[start..<end]
            let text = run.map(\.text).joined(), syllables = run.flatMap(\.syllables)
            type(syllables)
            let picked: [String]? = candidate(for: text).flatMap { object in
                withExtendedLifetime(object) { mecabraReference(of: object).map { candidateWords($0) ?? [text] } }
            }
            engine.resetSameInstance()
            guard let picked else { continue }
            found = cut(text: text, syllables: syllables, into: picked)
            end = start
            break
        }
        guard let found else { return nil }
        words.insert(contentsOf: found, at: 0)
    }
    return words
}

/// Gives each word its own syllables, one per character; a run whose characters and syllables do not pair up stays
/// one piece.
func cut(text: String, syllables: [String], into words: [String]) -> [CompositionSegment] {
    guard words.count > 1, text.count == syllables.count, words.joined() == text else {
        return [CompositionSegment(text: text, syllables: syllables)]
    }
    var out: [CompositionSegment] = [], at = 0
    for word in words {
        out.append(CompositionSegment(text: word, syllables: Array(syllables[at..<(at + word.count)])))
        at += word.count
    }
    return out
}

/// Runs `splitCompositionLeft` on a copy of the backup and returns Apple's words for each job that has composition
/// cells; a job missing from the result keeps its cells.
func appleWordsOnCopy(jobs: [TeachJob], backup: String, realLex: String, realLM: String) -> [Int: [CompositionSegment]] {
    guard jobs.contains(where: { !($0.compositionLeft ?? []).isEmpty }) else { return [:] }
    guard let home = try? makeCopy(named: "split", from: backup, lex: realLex, lm: realLM) else {
        print("  從備份複製不出切詞用的副本，同一段組字裡的前文照組字的格子教。")
        return [:]
    }
    defer { try? FileManager.default.removeItem(atPath: home) }
    let jobsFile = (home as NSString).appendingPathComponent("jobs.json")
    guard let data = try? JSONEncoder().encode(jobs), FileManager.default.createFile(atPath: jobsFile, contents: data) else {
        print("  寫不出切詞用的清單，同一段組字裡的前文照組字的格子教。")
        return [:]
    }
    var out: [Int: [CompositionSegment]] = [:]
    for line in runSelf(["--split-composition-left", jobsFile, "--staging", home]).split(separator: "\n").map(String.init) {
        let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let index = Int(parts[1]), jobs.indices.contains(index) else { continue }
        if parts[0] == "split-left", parts.count == 3, let data = parts[2].data(using: .utf8),
           let words = try? JSONDecoder().decode([CompositionSegment].self, from: data), !words.isEmpty {
            out[index] = words
        } else if parts[0] == "split-left-failed" {
            print("  「\(jobs[index].word)」：蘋果打不回同一段組字裡左邊的字，照組字的格子教。")
        }
    }
    return out
}
