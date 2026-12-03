import Foundation
import ObjectiveC
import SQLite3
import ZyfixerCore
import ZyfixerApple

public struct TeachJob: Codable {
    public let reading: String
    public let word: String
    public let left: String
    public var leftReadings: [String]? = nil
    /// When the framed word had part of its own composition on its left: the committed text before that composition
    /// and the words Apple makes of that composition's part (`appleWords`; the record has Apple's cells, one per
    /// syllable unless the user picked a longer candidate). The word is then taught inside that composition (see
    /// `handOverInComposition`) instead of after `left` taken as committed text.
    public var documentLeft: String? = nil
    public var compositionLeft: [CompositionSegment]? = nil

    public init(reading: String, word: String, left: String = "", leftReadings: [String]? = nil,
                documentLeft: String? = nil, compositionLeft: [CompositionSegment]? = nil) {
        self.reading = reading
        self.word = word
        self.left = left
        self.leftReadings = leftReadings
        self.documentLeft = documentLeft
        self.compositionLeft = compositionLeft
    }
}

struct TaughtOnCopy {
    var lines: [String] = []
    var taught: Set<Int> = []
    var finished = false
    var introduced: [String] = []
}

func teachOnCopy(jobsFile: String, staging: String, extra: [String] = []) -> TaughtOnCopy {
    var result = TaughtOnCopy()
    for line in runSelf(["--teach-words", jobsFile, "--staging", staging] + extra).split(separator: "\n").map(String.init) {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        switch parts.first {
        case "teach-result":
            if parts.count == 3, parts[2] == "ok", let i = Int(parts[1]) { result.taught.insert(i) }
        case "teach-introduced":
            if parts.count == 3 { result.introduced.append(parts[2]) }
        case "teach-words-finished":
            result.finished = true
        default:
            result.lines.append(line)
        }
    }
    return result
}

public func teachWords(_ jobs: [TeachJob], staging stagingArg: String?, reuseHome: Bool, times: Int?, restAtLineStart: Bool,
                       headers: Bool, reportResults reportsResults: Bool = false) {
    let staging = stagingArg ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("zyfixer-teach-word-home")
    if reuseHome {
        guard AppleEngineRuntime.useHome(staging) else {
            print("沒能把家目錄換成那份副本（\(NSHomeDirectory())）"); return
        }
    } else if let problem = ZhuyinEngineBridge.prepareAndSwitchEngineHome(at: staging) { print("這顆引擎在這台電腦上用不了：\(problem)"); return }
    let lexicon = (staging as NSString).appendingPathComponent(UserDictionaryStore.lexiconInHome)

    struct Prepared { let job: TeachJob; let syllables: [String]; var lines: [String]; var ready: Bool; var introduced: String? = nil }
    var prepared: [Prepared] = []
    for job in jobs {
        let (reading, word) = (job.reading, job.word)
        let syllables = reading.split(separator: " ").map { s -> String in
            let t = String(s); return "ˉˊˇˋ˙".contains(t.last ?? " ") ? t : t + "ˉ"
        }
        guard !word.isEmpty, !syllables.isEmpty else {
            prepared.append(Prepared(job: job, syllables: [], lines: ["要給讀音和要的詞"], ready: false)); continue
        }
        guard Keys.typingKeys(forReading: syllables.joined(separator: " ")) != nil else {
            prepared.append(Prepared(job: job, syllables: syllables, lines: ["這個讀音（\(reading)）裡有注音鍵盤上打不出來的符號"],
                                     ready: false)); continue
        }
        switch addLearnedRow(lexicon: lexicon, reading: syllables, word: word) {
        case .failure(let why):
            prepared.append(Prepared(job: job, syllables: syllables, lines: ["沒能在詞庫新增這筆紀錄：\(why)"], ready: false)); continue
        case .success(let note):
            prepared.append(Prepared(job: job, syllables: syllables, lines: ["詞庫（副本）：\(note)"], ready: true))
        }
    }
    func reportResults() {
        guard reportsResults else { return }
        for (index, p) in prepared.enumerated() {
            print("teach-result\t\(index)\t\(p.ready ? "ok" : "failed")")
            if let introduced = p.introduced { print("teach-introduced\t\(index)\t\(introduced)") }
        }
        print("teach-words-finished\t\(prepared.count)")
    }
    guard prepared.contains(where: \.ready) else {
        for p in prepared {
            if headers { print("── 寫「\(p.job.word)」") }
            for line in p.lines { print(line) }
        }
        reportResults()
        return
    }

    let (made, why) = ZhuyinEngineBridge.create()
    guard let engine = made else { print("這顆引擎在這台電腦上用不了：\(why ?? "不知道為什麼")"); return }
    typealias Getter = @convention(c) (AnyObject, Selector) -> OpaquePointer?
    typealias Wait = @convention(c) (OpaquePointer?) -> Void
    typealias Flush = @convention(c) (OpaquePointer?, Int32) -> Void
    let engineSelector = NSSelectorFromString("zhuyinEngine")
    var mecabra: OpaquePointer?
    if let imp = appleMethod(engine.rawEngineObject, engineSelector) {
        mecabra = unsafeBitCast(imp, to: Getter.self)(engine.rawEngineObject, engineSelector)
        if let wait = AppleEngineRuntime.mecabraSymbol("MecabraWaitForAsyncDataLoading") {
            unsafeBitCast(wait, to: Wait.self)(mecabra)
        }
    }

    func teachOne(_ job: TeachJob, syllables: [String]) -> String? {
        let (word, left) = (job.word, job.left)

        func typeTheReading() {
            for syllable in syllables {
                for character in syllable {
                    _ = engine.feedBopomofo(character == "ˉ" ? " " : String(character))
                }
            }
        }

        func count() -> Float { mecabra.flatMap { ownUsageCount(of: word, mecabra: UnsafeMutableRawPointer($0)) } ?? 0 }
        var handed = 0
        var notes: [String] = []
        var introduced: String? = nil
        func leftPieces(of text: String) -> [AnyObject] {
            giveLeft(text)
            guard !text.isEmpty, let environment = (engine.rawEngineObject as AnyObject)
                    .perform(NSSelectorFromString("mecabraEnvironment"))?.takeUnretainedValue(),
                  let wrapper = (environment as AnyObject).perform(NSSelectorFromString("mecabraContextWrapper"))?.takeUnretainedValue()
            else { return [] }
            return (wrapper as AnyObject).perform(NSSelectorFromString("contextCandidates"))?.takeUnretainedValue() as? [AnyObject] ?? []
        }
        func giveLeft(_ text: String) {
            for _ in 0..<2 { _ = engine.setSurroundingText(left: text, right: "", contextActionCode: text.isEmpty ? 2 : 1) }
        }
        func handOver(after here: String) -> Bool {
            giveLeft("")
            typeTheReading()
            guard let index = engine.visibleCandidates.firstIndex(of: word) else {
                print("「\(word)」不在選字視窗挑得到的那些字裡（\(here.isEmpty ? "游標左邊沒有字" : "游標左邊是「\(shownLeft(here))」")時蘋果打出的是「\(engine.composedText)」）："
                      + "詞庫紀錄已經寫了，但這裡沒辦法照你挑字的方式交給蘋果學")
                engine.resetSameInstance()
                return false
            }
            _ = engine.selectCandidateAt(index)
            if !here.isEmpty { _ = leftPieces(of: here) }
            if let problem = handPickedCandidateToLearning(engine: engine, word: word) {
                print("把「\(word)」交給蘋果學的時候出了問題：\(problem)"); engine.resetSameInstance(); return false
            }
            engine.resetSameInstance()
            handed += 1
            return true
        }
        func introduceLastWord(of text: String) -> String? {
            guard let piece = leftPieces(of: text).last, let lastWord = lastWordOfCandidate(piece), !lastWord.isEmpty else {
                return "蘋果沒有把你框選時游標左邊的字切成前文"
            }
            let units = Array(text.utf16), tail = Array(lastWord.utf16)
            guard units.count >= tail.count, Array(units.suffix(tail.count)) == tail else {
                return "蘋果切出來的最後一個詞（「\(shownLeft(lastWord))」）跟你框選時游標左邊的字接不起來"
            }
            let earlier = String(decoding: units.dropLast(tail.count), as: UTF16.self)
            if earlier.isEmpty && units.count >= 15 {
                return "你框選時游標左邊那 15 個字蘋果只當成一個詞，不知道它前面是什麼，所以不替它記"
            }
            var tried: [String] = []
            for (source, syllables) in lastWordReadings(lastWord, left: text, readings: job.leftReadings, lexicon: lexicon) {
                giveLeft(earlier)
                for syllable in syllables { for character in syllable { _ = engine.feedBopomofo(character == "ˉ" ? " " : String(character)) } }
                guard let index = engine.visibleCandidates.firstIndex(of: lastWord) else {
                    engine.resetSameInstance()
                    tried.append("照\(source)「\(syllables.joined(separator: " "))」打，選字視窗裡沒有「\(lastWord)」")
                    continue
                }
                _ = engine.selectCandidateAt(index)
                if let problem = handPickedCandidateToLearning(engine: engine, word: lastWord) { engine.resetSameInstance(); return problem }
                engine.resetSameInstance()
                print("「\(lastWord)」照\(source)「\(syllables.joined(separator: " "))」打")
                return nil
            }
            return tried.isEmpty ? "轉不出「\(lastWord)」的注音" : tried.joined(separator: "；")
        }
        /// Teaches the word the way Apple learns it when the user commits that composition: the segments left of the word
        /// go into the learning context as Apple's own candidates (`MecabraContextAddCandidate`, not learned again), after
        /// the committed text before the composition (`giveLeft`, empty = line start), then the word is handed to the
        /// context wrapper once. Handing it to the environment instead would cut the context again from the document text
        /// (`adjustEnvironment:4`), which is what turned 更新 into 更｜新 before. Returns the word right before the framed
        /// word; when Apple has never counted it, that segment is learned once instead of only added (same rule as
        /// `introduceLastWord`), because "X then word" is not stored after an X without its own count.
        func handOverInComposition(_ segments: [CompositionSegment], documentLeft: String) -> Result<String, InCompositionFailure> {
            typealias ContextAdd = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
            typealias ContextGetter = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
            typealias Give = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Void
            guard let addSymbol = AppleEngineRuntime.mecabraSymbol("MecabraContextAddCandidate") else {
                return .failure(InCompositionFailure(why: "這台的蘋果引擎沒有 MecabraContextAddCandidate"))
            }
            let contextAdd = unsafeBitCast(addSymbol, to: ContextAdd.self)
            var kept: [AnyObject] = []
            defer { withExtendedLifetime(kept) {} }
            func pickedReference(_ text: String) -> UnsafeMutableRawPointer? {
                let candidate: AnyObject?
                if let index = engine.visibleCandidates.firstIndex(of: text) {
                    _ = engine.selectCandidateAt(index)
                    candidate = confirmedCandidates(of: engine).last
                } else {
                    // Typed alone, a segment can come out cut into pieces (ㄅㄨˋ ㄓ ㄉㄠˋ: the window lists only the last
                    // piece's candidates); Apple's candidates for the whole reading still hold it as one candidate.
                    candidate = wholeReadingCandidates(of: engine).first { ($0.value(forKey: "surface") as? String) == text }
                }
                guard let candidate, let reference = mecabraReference(of: candidate) else { return nil }
                kept.append(candidate)
                return reference
            }
            giveLeft("")
            var segmentReferences: [UnsafeMutableRawPointer] = []
            for segment in segments {
                let syllables = toneMarkedSyllables(segment.syllables.joined(separator: " "))
                for syllable in syllables { for character in syllable { _ = engine.feedBopomofo(character == "ˉ" ? " " : String(character)) } }
                guard let reference = pickedReference(segment.text) else {
                    let composed = engine.composedText
                    engine.resetSameInstance()
                    return .failure(InCompositionFailure(
                        why: "照「\(syllables.joined(separator: " "))」打，蘋果打出「\(composed)」，選字視窗裡沒有「\(segment.text)」"))
                }
                segmentReferences.append(reference)
                engine.resetSameInstance()
            }
            let lastSegment = segments[segments.count - 1], lastReference = segmentReferences[segmentReferences.count - 1]
            let candidateWordBefore = lastWordOfCandidate(Unmanaged<AnyObject>.fromOpaque(lastReference).takeUnretainedValue())
                .flatMap { $0.isEmpty ? nil : $0 } ?? lastSegment.text
            var wordBefore = candidateWordBefore
            var unknownBefore = false
            if let m = mecabra.map({ UnsafeMutableRawPointer($0) }) {
                wordBefore = languageModelLastWord(of: candidateWordBefore, mecabra: m)
                let token = languageModelToken(of: wordBefore, mecabra: m)
                unknownBefore = token == 0 || usageCount(ofTokens: [token], mecabra: m) <= 0
            }
            // The one-time count goes to the word Apple's model files the segment under. When that is only its ending
            // (全世界 is filed under 世界), the ending is typed alone: committing 全世界 itself also counted 全 and turned
            // ㄑㄩㄢˊ ㄩˋ into 全域 on an empty home (2026-12-03), which the old way (世界 alone) never did.
            var countOnce: UnsafeMutableRawPointer? = nil
            if unknownBefore {
                if wordBefore == lastSegment.text, candidateWordCount(lastReference) == 1 {
                    countOnce = lastReference
                } else if lastSegment.text.hasSuffix(wordBefore), lastSegment.text.count == lastSegment.syllables.count {
                    let tail = toneMarkedSyllables(lastSegment.syllables.suffix(wordBefore.count).joined(separator: " "))
                    for syllable in tail { for character in syllable { _ = engine.feedBopomofo(character == "ˉ" ? " " : String(character)) } }
                    if let own = pickedReference(wordBefore), candidateWordCount(own) == 1 { countOnce = own }
                    engine.resetSameInstance()
                }
            }
            typeTheReading()
            guard let wordReference = pickedReference(word) else {
                let composed = engine.composedText
                engine.resetSameInstance()
                return .failure(InCompositionFailure(why: "「\(word)」不在選字視窗挑得到的那些字裡（蘋果打出的是「\(composed)」）"))
            }
            guard candidateWordCount(wordReference) == 1 else {
                engine.resetSameInstance()
                return .failure(InCompositionFailure(why: "蘋果給的「\(word)」是 \(candidateWordCount(wordReference)) 個詞拼起來的"))
            }
            giveLeft(documentLeft)
            let wrapperSelector = NSSelectorFromString("mecabraContextWrapper"), contextSelector = NSSelectorFromString("mecabraContext")
            let giveSelector = NSSelectorFromString("completelyCommitInlineCandidate:")
            guard let environment = (engine.rawEngineObject as AnyObject).perform(NSSelectorFromString("mecabraEnvironment"))?
                    .takeUnretainedValue() as AnyObject?,
                  let wrapper = environment.perform(wrapperSelector)?.takeUnretainedValue() as AnyObject?,
                  let contextImp = appleMethod(wrapper, contextSelector),
                  let context = unsafeBitCast(contextImp, to: ContextGetter.self)(wrapper, contextSelector),
                  let giveImp = appleMethod(wrapper, giveSelector) else {
                engine.resetSameInstance()
                return .failure(InCompositionFailure(why: "拿不到蘋果學習用的前後文"))
            }
            func commit(_ reference: UnsafeMutableRawPointer) { unsafeBitCast(giveImp, to: Give.self)(wrapper, giveSelector, reference) }
            for (index, reference) in segmentReferences.enumerated() {
                guard index == segmentReferences.count - 1, unknownBefore else { contextAdd(context, reference); continue }
                if let countOnce {
                    commit(countOnce)
                    introduced = wordBefore
                    notes.append("已補記前文詞「\(wordBefore)」")
                } else {
                    notes.append("前文詞「\(wordBefore)」無法補記（單獨打挑不出只有一個詞的「\(wordBefore)」）")
                    contextAdd(context, reference)
                }
            }
            let sentenceBefore = sentenceCount(after: wordBefore)
            commit(wordReference)
            handed += 1
            if sentenceCount(after: wordBefore) <= sentenceBefore {
                notes.append("「\(wordBefore)」接「\(word)」學習次數未增加")
            }
            engine.resetSameInstance()
            return .success(wordBefore)
        }
        func sentenceCount(after wordBefore: String?) -> Float {
            guard let m = mecabra.map({ UnsafeMutableRawPointer($0) }) else { return 0 }
            let first: UInt32 = wordBefore.map { languageModelToken(of: $0, mecabra: m) } ?? 1
            return usageCount(ofTokens: [first, languageModelToken(of: word, mecabra: m)], mecabra: m)
        }

        var inComposition: String? = nil
        if times == nil, let segments = job.compositionLeft, !segments.isEmpty {
            switch handOverInComposition(segments, documentLeft: job.documentLeft ?? "") {
            case .success(let wordBefore):
                inComposition = wordBefore
            case .failure(let failure):
                notes.append("沒能照同一段組字教（\(failure.why)），改照游標左邊的字教")
            }
        }
        let lastWord = inComposition
            ?? (left.isEmpty ? nil : leftPieces(of: left).last.flatMap { lastWordOfCandidate($0) }.flatMap { $0.isEmpty ? nil : $0 })
        let beforeSpaces = inComposition == nil && (lastWord?.unicodeScalars.last.map { CharacterSet.whitespaces.contains($0) } ?? false)
        if inComposition != nil {
            // taught above, inside the composition
        } else if let times {
            while handed < times, handOver(after: handed == 0 || !restAtLineStart ? left : "") {}
        } else if beforeSpaces {
            notes.append("前文結尾為空白，直接學習一次")
            _ = handOver(after: left)
        } else if let lastWord {
            if let m = mecabra.map({ UnsafeMutableRawPointer($0) }) {
                let token = languageModelToken(of: lastWord, mecabra: m)
                if token == 0 || usageCount(ofTokens: [token], mecabra: m) <= 0 {
                    if let why = introduceLastWord(of: left) {
                        notes.append("前文詞「\(shownLeft(lastWord))」無法補記（\(why)）")
                    } else {
                        introduced = lastWord
                        notes.append("已補記前文詞「\(lastWord)」")
                    }
                }
            }
            let sentenceBefore = sentenceCount(after: lastWord)
            if handOver(after: left), sentenceCount(after: lastWord) <= sentenceBefore {
                notes.append("「\(shownLeft(lastWord))」接「\(word)」學習次數未增加")
            }
        } else {
            if !left.isEmpty {
                notes.append("前文結尾為標點或換行，以句首學習")
            }
            _ = handOver(after: "")
        }
        var raised: (before: Float, after: Float, steps: Int)? = nil
        if times == nil, handed > 0, let m = mecabra.map({ UnsafeMutableRawPointer($0) }), isLearnedOnlyWord(word, mecabra: m) == true,
           count() < newWordOwnCountTarget {
            raised = raiseOwnUsageCount(of: word, to: newWordOwnCountTarget, mecabra: m, insideHome: staging)
            if raised == nil { notes.append("無法補足新詞「\(word)」的學習次數") }
        }
        if handed > 0 || introduced != nil {
            typeTheReading()
            engine.resetSameInstance()
        }
        if handed > 0 || introduced != nil, let flush = AppleEngineRuntime.mecabraSymbol("MecabraFlushDynamicData") {
            unsafeBitCast(flush, to: Flush.self)(mecabra, 1)
        }
        if handed > 0 {
            let inSentence = beforeSpaces ? ""
                : "，\(lastWord.map { "「\(shownLeft($0))」後" } ?? "句首") \(String(format: "%.2f", sentenceCount(after: lastWord))) 次"
            print("已學習「\(word)」\(handed) 次（累計 \(String(format: "%.2f", count())) 次\(inSentence)）")
        }
        if let raised, raised.steps > 0 {
            print("已補足新詞「\(word)」次數：\(String(format: "%.2f", raised.before)) → \(String(format: "%.2f", raised.after))")
        }
        for note in notes { print(note) }
        return introduced
    }

    for i in prepared.indices {
        let p = prepared[i]
        if headers { print("── 寫「\(p.job.word)」") }
        for line in p.lines { print(line) }
        if p.ready { prepared[i].introduced = teachOne(p.job, syllables: p.syllables) }
    }
    print("副本在 \(staging)")
    reportResults()
}

public func shownLeft(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "↵") }

struct InCompositionFailure: Error { let why: String }

func confirmedCandidates(of engine: ZhuyinEngineBridge) -> [AnyObject] {
    let selector = NSSelectorFromString("confirmedCandidates")
    let object = engine.rawEngineObject
    guard object.responds(to: selector) else { return [] }
    return object.perform(selector)?.takeUnretainedValue() as? [AnyObject] ?? []
}

/// Apple's candidates for everything typed so far, the whole composition first.
func wholeReadingCandidates(of engine: ZhuyinEngineBridge) -> [AnyObject] {
    let object = engine.rawEngineObject
    let buffer = object.value(forKey: "inputBuffer")
    let length = (buffer as? NSString)?.length ?? (buffer as? NSAttributedString)?.length ?? 0
    typealias Aggregate = @convention(c) (AnyObject, Selector, NSRange, UInt) -> AnyObject?
    let selector = NSSelectorFromString("aggregateCandidatesForReadingAtRange:withCandidatesCapacity:")
    guard length > 0, let imp = appleMethod(object, selector) else { return [] }
    return unsafeBitCast(imp, to: Aggregate.self)(object, selector, NSRange(location: 0, length: length), 50) as? [AnyObject] ?? []
}

/// The word Apple's language model files `text` under when something follows it: `text` itself when the model has a
/// token for it, otherwise its longest ending that has one. Measured 2026-12-03 on copies: after the dictionary words
/// 最新、全世界、便利商店、注音符號 (no token of their own) Apple stored [新,W]、[世界,W]、[商店,W]、[符號,W].
func languageModelLastWord(of text: String, mecabra: UnsafeMutableRawPointer) -> String {
    for start in text.indices {
        let ending = String(text[start...])
        if languageModelToken(of: ending, mecabra: mecabra) != 0 { return ending }
    }
    return text
}

func mecabraReference(of candidate: AnyObject) -> UnsafeMutableRawPointer? {
    typealias Reference = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
    let selector = NSSelectorFromString("mecabraCandidate")
    guard let imp = appleMethod(candidate, selector) else { return nil }
    return unsafeBitCast(imp, to: Reference.self)(candidate, selector)
}

let newWordOwnCountTarget: Float = 5

func lastWordReadings(_ lastWord: String, left: String, readings: [String]?, lexicon: String) -> [(String, [String])] {
    let bopomofo = Set(Keys.charToBopomofo.values)
    func withTones(_ syllables: [String]) -> [String]? {
        let marked = syllables.map { s -> String in "ˉˊˇˋ˙".contains(s.last ?? " ") ? s : s + "ˉ" }
        guard !marked.isEmpty, marked.allSatisfy({ !$0.isEmpty }),
              marked.joined().allSatisfy({ bopomofo.contains(String($0)) || "ˉˊˇˋ˙".contains($0) }) else { return nil }
        return marked
    }
    var out: [(String, [String])] = []
    func add(_ source: String, _ syllables: [String]?) {
        guard let s = syllables, let marked = withTones(s), !out.contains(where: { $0.1 == marked }) else { return }
        out.append((source, marked))
    }
    if let readings, readings.count == left.count, lastWord.count <= readings.count {
        let mine = Array(readings.suffix(lastWord.count))
        if !mine.contains(where: \.isEmpty) { add("你當時打的讀音", mine) }
    }
    add("你的詞庫記的讀音", lexiconReading(of: lastWord, lexicon: lexicon))
    if let converted = lastWord.applyingTransform(StringTransform("Han-Latin; Latin-Bopomofo"), reverse: false) {
        add("系統一個字一個字轉出來的讀音", converted.split(separator: " ").map(String.init))
    }
    return out
}

private func handPickedCandidateToLearning(engine: ZhuyinEngineBridge, word: String) -> String? {
    guard engine.composedText == word else { return "挑完之後組字區是「\(engine.composedText)」，不是「\(word)」" }
    typealias Reference = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
    let object = engine.rawEngineObject
    let listSelector = NSSelectorFromString("confirmedCandidates")
    guard object.responds(to: listSelector), let list = object.perform(listSelector)?.takeUnretainedValue() as? [AnyObject],
          let candidate = list.last else {
        return "蘋果手上沒有「使用者挑過的候選字」"
    }
    let referenceSelector = NSSelectorFromString("mecabraCandidate")
    guard let referenceImp = appleMethod(candidate, referenceSelector),
          let reference = unsafeBitCast(referenceImp, to: Reference.self)(candidate, referenceSelector) else {
        return "挑到的那個候選字不是底層引擎算出來的那一種（\(type(of: candidate))），交不過去"
    }
    let words = candidateWordCount(reference)
    guard words == 1 else {
        return "蘋果給的「\(word)」是 \(words) 個詞拼起來的，照挑字的方式交出去會學成 \(words) 個單獨的詞"
    }
    return commitToLearning(engine: engine, reference: reference)
}

private func commitToLearning(engine: ZhuyinEngineBridge, reference: UnsafeMutableRawPointer) -> String? {
    typealias Give = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer?) -> Void
    let environmentSelector = NSSelectorFromString("mecabraEnvironment")
    let object = engine.rawEngineObject
    guard object.responds(to: environmentSelector),
          let environment = object.perform(environmentSelector)?.takeUnretainedValue() else { return "拿不到蘋果那份學習環境" }
    let giveSelector = NSSelectorFromString("completelyCommitInlineCandidate:")
    guard let giveImp = appleMethod(environment, giveSelector) else {
        return "那份學習環境沒有 completelyCommitInlineCandidate:"
    }
    unsafeBitCast(giveImp, to: Give.self)(environment, giveSelector, reference)
    return nil
}

public func readTeachJobs(_ path: String) -> [TeachJob]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return try? JSONDecoder().decode([TeachJob].self, from: data)
}

nonisolated(unsafe) var enginesKeptUntilExit: [ZhuyinEngineBridge] = []

struct ComposeQuestion: Codable {
    let keys: String
    let left: String
    var word: String? = nil
    /// Keys of the part of the same composition left of the word: typed first, in the same composition, the way the
    /// user typed the sentence. `left` is then the committed text before that composition.
    var keysBefore: String? = nil
}

public func composeEach(questionsFile: String, home: String) {
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let data = FileManager.default.contents(atPath: questionsFile),
          let questions = try? JSONDecoder().decode([ComposeQuestion].self, from: data) else {
        print("讀不出要問的句子（\(questionsFile)）"); return
    }
    guard AppleEngineRuntime.useHome(home) else {
        print("沒能把家目錄換成那份副本（\(NSHomeDirectory())）"); return
    }
    typealias Getter = @convention(c) (AnyObject, Selector) -> OpaquePointer?
    typealias Wait = @convention(c) (OpaquePointer?) -> Void
    let wait = AppleEngineRuntime.mecabraSymbol("MecabraWaitForAsyncDataLoading")
    for (index, question) in questions.enumerated() {
        let (made, why) = ZhuyinEngineBridge.create()
        guard let engine = made else { print("composed\t\(index)\t?（引擎用不了：\(why ?? "不知道為什麼")）"); continue }
        enginesKeptUntilExit.append(engine)
        let engineSelector = NSSelectorFromString("zhuyinEngine")
        if let imp = appleMethod(engine.rawEngineObject, engineSelector), let wait {
            unsafeBitCast(wait, to: Wait.self)(unsafeBitCast(imp, to: Getter.self)(engine.rawEngineObject, engineSelector))
        }
        if !question.left.isEmpty { _ = engine.setSurroundingText(left: question.left, right: "", contextActionCode: 1) }
        let keys = [question.keysBefore, question.keys].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        for token in keys.split(separator: " ").map(String.init) {
            if token == "space" { _ = engine.feedBopomofo(" ") }
            else if let zhuyin = Keys.charToBopomofo[token] { _ = engine.feedBopomofo(zhuyin) }
            else { _ = engine.feedPunctuation(token) }
        }
        print("composed\t\(index)\t\(engine.composedText)")
        if let word = question.word {
            print("place\t\(index)\t\(engine.visibleCandidates.firstIndex(of: word).map { $0 + 1 } ?? 0)")
        }
        engine.resetSameInstance()
    }
}

final class BackgroundRun {
    private let process = Process()
    private var collected = Data()
    private let finished = DispatchSemaphore(value: 0)
    private(set) var started = false

    init(_ arguments: [String]) {
        process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { finished.signal(); return }
        started = true
        DispatchQueue.global().async { [self] in
            collected = pipe.fileHandleForReading.readDataToEndOfFile()
            finished.signal()
        }
    }

    func output() -> String {
        finished.wait()
        finished.signal()
        if started { process.waitUntilExit() }
        return String(decoding: collected, as: UTF8.self)
    }

    func stop() { if started && process.isRunning { process.terminate() } }
}
