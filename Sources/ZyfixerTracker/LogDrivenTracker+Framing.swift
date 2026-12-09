import Foundation
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI

extension LogDrivenTracker {

    public struct FramedWord {
        public struct Cell {
            public let syllables: [String]
            public let original: String
            public let final: String
            public var changed: Bool { original != final }
        }
        public let text: String
        public let cells: [Cell]
        public let app: String
        public let leftContext: String
        public let leftContextTrusted: Bool
        public var leftReadings: [String]? = nil
        public var extendsPrevious = false
        /// Text already committed to the document left of the composition (at most 15 UTF-16 units); empty when the
        /// composition starts a sentence after punctuation inside it, or when the document mirror is not trusted.
        public var documentLeft = ""
        /// The part of the same composition left of the framed word, cut the way Apple's Zhuyin cut it: one entry per
        /// segment (the text Apple shows for it and its syllables). Empty when the framed word starts the composition.
        public var compositionLeft: [(text: String, syllables: [String])] = []
        public var zhuyin: String { cells.flatMap(\.syllables).joined(separator: " ") }
    }

    public enum FramingRefusalKind: String {
        case tooShort
        case punctuation
        case notFramed
        case unfinished
        case lostTrack
        case candidatePanelOpen
        case secureInput
        case notZhuyin
        case noReading
        case splitSegment
        case outOfSync

        public var note: String {
            switch self {
            case .tooShort: return "至少要框兩個字"
            case .punctuation: return "不能包含標點符號"
            case .notFramed: return "請先框住詞再按 Enter"
            case .unfinished: return "請先打完注音再框"
            case .lostTrack: return "沒有偵測到框選，請重新框一次"
            case .candidatePanelOpen: return "選字視窗開著時框不到字：先選好字或按 Esc，再框"
            case .secureInput: return "這個欄位受系統保護，無法記詞"
            case .notZhuyin: return "請先切回注音輸入法"
            case .noReading: return "框到的內容沒有注音，無法記詞"
            case .splitSegment: return "框到詞的一半，請框住整個詞再試"
            case .outOfSync: return "這一段沒有跟上，請重打再框"
            }
        }
    }

    struct Framing {
        let field: FieldState
        let inComposition: Bool
        let anchor: Int
        var keys = 0
        var events = 0
        var refusal: String?
        var refusalKind: FramingRefusalKind = .lostTrack
        var eventsAtLastEnter: Int?
        var recordedWord = false
    }

    public struct FramingEnter {
        public let keys: Int
        public let events: Int
        public let time: Double
        public let swallowed: Bool
        /// The tap's framing round this Enter closed (LogCollector.tapSession).
        public let session: Int
        public init(keys: Int, events: Int, time: Double, swallowed: Bool, session: Int = 0) {
            self.keys = keys; self.events = events; self.time = time; self.swallowed = swallowed; self.session = session
        }
    }

    var candidatePanelOpenInCurrentField: Bool { currentItem?.mirrorController.isCandidateWindowOpen ?? false }

    public var appleComposingInCurrentField: Bool { !(currentItem?.appleComposition.isEmpty ?? true) && currentItem?.startedBeforeCapture != true }

    var framedTextNow: String {
        guard let f = framing, f.keys != 0, f.inComposition, f.refusal == nil else { return "" }
        let ours = f.field.mirrorController
        let composition = ours.composedText as NSString
        let low = min(ours.cursorOffset, f.anchor), high = max(ours.cursorOffset, f.anchor)
        guard low >= 0, high > low, high <= composition.length else { return "" }
        return composition.substring(with: NSRange(location: low, length: high - low))
    }

    public func framingEnter(_ enter: FramingEnter) {
        if pendingFramingEnter != nil { settleFramingEnter(before: nil) }
        pendingFramingEnter = enter
        settleFramingEnterIfAllShown()
    }

    func settleFramingEnterIfAllShown() {
        guard let enter = pendingFramingEnter, enter.swallowed, let f = framing, f.events >= enter.events else { return }
        if let group = currentGroup {
            guard group.stage == .fed else { return }
            flushCurrentGroup()
            currentGroup = nil
        }
        settleFramingEnter(before: nil)
    }

    func isFramingKey(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        guard case .keyEvent(let kind, let keyCode, let modifiers, _, _) = e else { return false }
        return (kind == 1 || kind == 2) && (keyCode == 0x7B || keyCode == 0x7C)
            && modifiers & 0x2200 != 0 && modifiers & 0xD900 == 0
    }

    func endsFraming(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        switch e {
        case .keyEvent(let kind, _, _, _, _): return (kind == 1 || kind == 2) && !isFramingKey(e)
        case .mouseDown, .menuCommand, .commitRequested, .touchBarCandidateAction, .activate, .deactivate, .finish: return true
        default: return false
        }
    }

    func trackFraming(_ e: AppleZhuyinDebugLog.Event, time: Double, field: FieldState) {
        if field.startedBeforeCapture { framing = nil; return }
        if isFramingKey(e), case .keyEvent(_, let keyCode, _, _, _) = e {
            var current: Framing
            if let existing = framing, existing.field === field {
                current = existing
            } else {
                let ours = field.mirrorController
                current = Framing(field: field, inComposition: !field.appleComposition.isEmpty, anchor: ours.cursorOffset)
                if ours.isCandidateWindowOpen {
                    current.refusal = "選字視窗開著"
                    current.refusalKind = .candidatePanelOpen
                }
            }
            current.keys += keyCode == 0x7B ? 1 : -1
            current.events += 1
            framing = current.keys == 0 ? nil : current
        } else if endsFraming(e) {
            if let f = framing, isGestureEnter(e) { framingEndedByEnter = (f, time) }
            framing = nil
        }
    }

    func isGestureEnter(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        guard case .keyEvent(let kind, let keyCode, let modifiers, _, _) = e else { return false }
        return kind == 1 && (keyCode == 36 || keyCode == 76) && modifiers & 0xD900 == 0
    }

    /// Return or keypad Enter (pressed or repeating), with nothing but Shift or Caps Lock held: the key whose commit
    /// confirms a framed word.
    func isCommitEnter(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        guard case .keyEvent(let kind, let keyCode, let modifiers, _, _) = e else { return false }
        return (kind == 1 || kind == 2) && (keyCode == 36 || keyCode == 76) && modifiers & 0xD900 == 0
    }

    /// Esc (pressed or repeating) with no modifier but Caps Lock.
    func isPlainEscape(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        guard case .keyEvent(let kind, let keyCode, let modifiers, _, _) = e else { return false }
        return (kind == 1 || kind == 2) && keyCode == 53 && modifiers & 0xFB00 == 0
    }

    /// Apple has handled the key or click of the current group: what it committed, and whether the composition is gone,
    /// are known now. The group itself is fed only when the next event starts, which may be long after the last key, so
    /// framed words are confirmed or let go here.
    func reportHandled() {
        guard var group = currentGroup, group.stage == .collecting, !group.handledReported,
              isKeyOrMouse(group.Event.isMatch), let field = group.field else { return }
        group.handledReported = true
        currentGroup = group
        // The group is not fed yet, so these still describe the field before this key.
        let panelOpenBefore = field.appleCandidatePanelOpen || field.mirrorController.isCandidateWindowOpen
        let byEnter = isCommitEnter(group.Event.isMatch)
        let boundary = min(group.linesBeforeHandled ?? group.lines.count, group.lines.count)
        for case .commit(let text, _) in group.lines[..<boundary] { appleCommitted?(field, text, byEnter) }
        if isPlainEscape(group.Event.isMatch), !panelOpenBefore { escapePressed?(field) }
        if appleComposition(afterHandling: group).isEmpty { compositionEnded?(field) }
    }

    func refuseUnannouncedFramingEnter(_ f: Framing) {
        guard f.refusal == nil, f.inComposition, f.keys != 0, f.eventsAtLastEnter != f.events else { return }
        let why: String, kind: FramingRefusalKind
        if f.field.notZhuyinLayout != nil {
            (why, kind) = ("輸入法不是注音", .notZhuyin)
        } else if isSecureInputOn() {
            (why, kind) = ("安全輸入啟用中", .secureInput)
        } else {
            (why, kind) = ("鍵盤監聽未攔截", .lostTrack)
        }
        appendItem("框選之後的 Enter 監聽沒有攔")
        refuseFramedWord("未攔截 Enter（\(why)）", keys: f.keys, kind: kind)
    }

    func settleFramingEnter(before next: TimedEvent?) {
        guard let enter = pendingFramingEnter else {
            if let ended = framingEndedByEnter {
                framingEndedByEnter = nil
                refuseUnannouncedFramingEnter(ended.framing)
            }
            return
        }
        let endedByThisEnter = framingEndedByEnter.flatMap { $0.time >= enter.time - 0.05 ? $0.framing : nil }
        let current = framing ?? endedByThisEnter
        if let next {
            let shown = current?.events ?? 0
            if shown < enter.events {
                if isFramingKey(next.isMatch) || !endsFraming(next.isMatch) { return }
                if next.timestamp < enter.time { return }
            }
        }
        pendingFramingEnter = nil
        framingEndedByEnter = nil
        let f = current
        let stillFraming = framing != nil
        framing = nil
        var recordedNow = false
        // The swallowed Enter left both sides out of step for good (counts that differ, a key missed while framing, a
        // framing never seen): the framing is not kept, and the tap takes this Enter's counts back, so the next Shift
        // and arrow starts a new frame on both sides. A frame refused for what it covers (too short, half a segment) is
        // kept, so one more Shift and arrow and Enter fixes it.
        var abandoned = false
        defer {
            if abandoned {
                framingAbandoned?(enter)
            } else if stillFraming, enter.swallowed, var kept = f, kept.inComposition {
                kept.eventsAtLastEnter = kept.events
                kept.recordedWord = kept.recordedWord || recordedNow
                framing = kept
            }
        }
        guard enter.swallowed else {
            if let f, f.refusal == nil, f.inComposition {
                refuseFramedWord("選字視窗狀態未同步，Enter 已放行", keys: f.keys)
            } else if f == nil {
                refuseFramedWord("紀錄缺少框選按鍵，Enter 已放行", keys: enter.keys)
            }
            return
        }
        guard let f else {
            abandoned = true
            refuseFramedWord("紀錄缺少框選按鍵", keys: enter.keys)
            return
        }
        if !f.inComposition {
            abandoned = true
            refuseFramedWord("非組字狀態，未記詞", keys: enter.keys, kind: .notFramed)
            return
        }
        if f.keys != enter.keys || f.events != enter.events {
            abandoned = true
            refuseFramedWord("框選次數對不上（監聽 \(enter.keys)/\(enter.events)，紀錄 \(f.keys)/\(f.events)）", keys: enter.keys)
            return
        }
        if let reason = f.refusal {
            abandoned = true
            refuseFramedWord(reason, keys: enter.keys, kind: f.refusalKind)
            return
        }
        switch wordInComposition(f) {
        case .success(var word):
            word.extendsPrevious = f.recordedWord
            recordedNow = true
            appendItem("框選記了一個詞")
            writeLog?("框選記了一個詞", ["詞": word.text, "注音": word.zhuyin])
            framedWordTaken?(word)
        case .failure(let refusal):
            refuseFramedWord(refusal.reason, keys: enter.keys, kind: refusal.kind)
        }
    }

    struct Refusal: Error {
        let reason: String
        var kind: FramingRefusalKind = .lostTrack
    }

    func refuseFramedWord(_ reason: String, keys: Int, kind: FramingRefusalKind = .lostTrack) {
        appendItem("框選了但沒有記")
        writeLog?("框選了但沒有記", ["框了幾格（往左為正、往右為負）": keys, "為什麼": reason])
        framedWordRefused?(reason, keys, kind)
    }

    func wordInComposition(_ f: Framing) -> Result<FramedWord, Refusal> {
        let field = f.field, ours = f.field.mirrorController
        let composition = ours.composedText as NSString
        guard composition.length > 0 else { return .failure(Refusal(reason: "框選之後組字區已經空了")) }
        if let reason = field.divergedInSegment {
            return .failure(Refusal(reason: "這一段我們跟蘋果對不上：\(reason)", kind: .outOfSync))
        }
        guard ours.composedText == field.appleComposition else {
            return .failure(Refusal(reason: "我們的組字區「\(ours.composedText)」跟蘋果的「\(field.appleComposition)」不一樣",
                                    kind: .outOfSync))
        }
        let low = min(ours.cursorOffset, f.anchor), high = max(ours.cursorOffset, f.anchor)
        guard low >= 0, high > low, high <= composition.length else {
            let unfinished = field.syllableList.contains(where: \.hasIncompleteSyllable)
            return .failure(Refusal(reason: unfinished ? "組字區裡有還沒拼完的注音，蘋果的游標沒有移動，沒有框到字"
                                                       : "蘋果的游標沒有移動，沒有框到字",
                                    kind: unfinished ? .unfinished : .notFramed))
        }
        guard field.syllableList.map(\.textVal).joined() == ours.composedText else {
            return .failure(Refusal(reason: "組字區拆不出蘋果的每一段", kind: .outOfSync))
        }
        let framed = composition.substring(with: NSRange(location: low, length: high - low))
        var position = 0
        var beforeInComposition: [ZhuyinSyllable] = []
        var covered: [ZhuyinSyllable] = []
        for cell in field.syllableList {
            let start = position, end = position + (cell.textVal as NSString).length
            position = end
            if end <= low {
                beforeInComposition.append(cell)
                continue
            }
            guard end > low, start < high else { continue }
            guard start >= low, end <= high else {
                return .failure(Refusal(reason: "框選的邊界切在蘋果的一段中間（那一段是「\(cell.textVal)」），拆不開",
                                        kind: .splitSegment))
            }
            covered.append(cell)
        }
        return word(from: covered.map { cell in
            (syllables: cell.syllables.isEmpty ? [cell.zhuyinText] : cell.syllables, original: cell.autoComposedText, final: cell.textVal,
             punctuation: cell.isPunctuation, unfinished: cell.hasIncompleteSyllable, noZhuyin: cell.withoutReading)
        }, beforeInComposition: beforeInComposition, framed: framed, field: field)
    }

    func word(from cells: [(syllables: [String], original: String, final: String, punctuation: Bool, unfinished: Bool, noZhuyin: Bool)],
                      beforeInComposition: [ZhuyinSyllable], framed: String, field: FieldState) -> Result<FramedWord, Refusal> {
        for cell in cells {
            if cell.punctuation {
                return .failure(Refusal(reason: "框到的範圍裡有標點「\(cell.final)」，標點沒有注音，不能造詞", kind: .punctuation))
            }
            if cell.unfinished { return .failure(Refusal(reason: "框到還沒拼完的注音「\(cell.final)」，先拼完再框", kind: .unfinished)) }
            if cell.noZhuyin || cell.syllables.isEmpty || cell.syllables.contains(where: \.isEmpty) {
                return .failure(Refusal(reason: "框到的「\(cell.final)」在蘋果的切法裡沒有對應的注音", kind: .noReading))
            }
        }
        if framed.count < 2 {
            return .failure(Refusal(reason: "只框了一個字「\(framed)」，一次至少要框兩個字", kind: .tooShort))
        }
        let inCompLeft = beforeInComposition.map(\.textVal).joined()
        let inCompReadings = beforeInComposition.flatMap { pairedCharacterReadings(of: $0) }
        let fullLeft: String
        let fullReadings: [String]?
        let leftTrusted: Bool
        if !field.mirrorController.fakeDocumentUntrusted {
            let docBefore = field.mirrorController.fakeDocLeftBeforeComposition
            let docReadings = readingsOfLeft(field, left: docBefore)
            fullLeft = docBefore + inCompLeft
            fullReadings = docReadings.map { $0 + inCompReadings }
            leftTrusted = true
        } else if !inCompLeft.isEmpty {
            fullLeft = inCompLeft
            fullReadings = inCompReadings
            leftTrusted = true
        } else {
            fullLeft = field.mirrorController.fakeDocLeftBeforeComposition
            fullReadings = readingsOfLeft(field, left: fullLeft)
            leftTrusted = false
        }
        let before = fullLeft as NSString
        var start = max(0, before.length - 15)
        if start > 0, start < before.length, UTF16.isTrailSurrogate(before.character(at: start)) { start += 1 }
        let left = start <= before.length ? before.substring(from: start) : ""
        let leftReadings: [String]? = fullReadings.flatMap { all in
            guard all.count == fullLeft.count, left.count <= all.count else { return nil }
            return Array(all.suffix(left.count))
        }
        var taken = FramedWord(text: framed,
                               cells: cells.map { FramedWord.Cell(syllables: $0.syllables, original: $0.original, final: $0.final) },
                               app: field.mirrorController.fakeDocument.bundleIdentifier,
                               leftContext: left, leftContextTrusted: leftTrusted,
                               leftReadings: leftReadings)
        (taken.documentLeft, taken.compositionLeft) = splitLeft(beforeInComposition: beforeInComposition, field: field)
        return .success(taken)
    }

    /// Keeps the composition's own segments apart from the committed text, so the word can later be taught and checked
    /// inside the composition it was framed in. Apple counts what follows punctuation as a new sentence, so segments after
    /// the last punctuation inside the composition stand alone. A segment Apple has no full reading for makes the whole
    /// composition part unusable; it is then left empty and the word is handled with `leftContext` as before.
    func splitLeft(beforeInComposition: [ZhuyinSyllable], field: FieldState)
        -> (documentLeft: String, compositionLeft: [(text: String, syllables: [String])]) {
        let afterPunctuation = beforeInComposition.lastIndex(where: \.isPunctuation)
        let segments = beforeInComposition[(afterPunctuation.map { $0 + 1 } ?? 0)...]
        var documentLeft = ""
        if afterPunctuation == nil, !field.mirrorController.fakeDocumentUntrusted {
            let before = field.mirrorController.fakeDocLeftBeforeComposition as NSString
            var start = max(0, before.length - 15)
            if start > 0, start < before.length, UTF16.isTrailSurrogate(before.character(at: start)) { start += 1 }
            documentLeft = before.substring(from: start)
        }
        var out: [(text: String, syllables: [String])] = []
        for cell in segments {
            let syllables = cell.syllables.isEmpty ? [cell.zhuyinText] : cell.syllables
            guard cell.isRealSyllable, !cell.textVal.isEmpty, !syllables.contains(where: \.isEmpty) else { return (documentLeft, []) }
            out.append((cell.textVal, syllables))
        }
        return (documentLeft, out)
    }

    /// The segment as `record` keeps it: untrusted when its characters do not match its syllables.
    func checked(_ originalVal: CapturedSegment) -> CapturedSegment {
        var segment = originalVal
        if segment.untrustedReason == nil, !segment.syllableList.isEmpty, !segment.charsMatchSyllables {
            let isAllBopomofo = !segment.textVal.isEmpty && segment.textVal.unicodeScalars.allSatisfy(String.isBopomofoScalar)
            segment = CapturedSegment(textVal: segment.textVal, syllableList: segment.syllableList, ourComputedText: segment.ourComputedText, field: segment.field, timestamp: segment.timestamp,
                    untrustedReason: isAllBopomofo
                        ? "送出內容為完整注音（\(segment.textVal)）"
                        : "字與音節對不上（\(segment.syllableList.map(\.textVal).joined()) ≠ \(segment.textVal)）")
        }
        return segment
    }

    func record(_ originalVal: CapturedSegment) {
        let segment = checked(originalVal)
        pendingLiveCommit = Self.liveCommit(after: segment, pid: appleZhuyinPID)
        appendItem("記了幾段")
        if segment.untrustedReason != nil { appendItem("不可信的段") }
        if !segment.charsMatchSyllables && !segment.syllableList.isEmpty { appendItem("字跟音節對不上的段") }
        onSegmentCaptured?(segment)
    }

    var composingDescription: String {
        fieldsWithAppleComposition.map { "「\(AppNames.display($0.app))」裡的「\($0.text)」" }.joined(separator: "、")
    }

    func onAppleZhuyinRestarted(oldVal: Int, newVal: Int) {
        flushCurrentGroup()
        pendingLiveCommit = nil
        settleFramingEnter(before: nil)
        var messageLine = "蘋果注音已重開（\(oldVal) → \(newVal)）"
        if !composingDescription.isEmpty { messageLine += "，未上字內容中斷：\(composingDescription)" }
        onDiagnosticNote?(messageLine)
        writeLog?("蘋果注音重開", ["舊行程": oldVal, "新行程": newVal])
        fieldsByClient = [:]
        activeClients = []
        currentItem = nil
        currentFieldIsActive = false
        appendItem("蘋果注音重開")
    }

    func describe(_ e: AppleZhuyinDebugLog.Event) -> String {
        switch e {
        case .keyEvent(let kind, let keyCode, let kmod, _, _): return "按鍵（種類 \(kind)、鍵碼 \(keyCode)、修飾鍵 \(String(kmod, radix: 16))）"
        case .mouseDown(let kind): return "滑鼠（種類 \(kind)）"
        case .commitRequested: return "打字的程式要求上字"
        case .activate: return "輸入框啟用"
        case .deactivate: return "輸入框停用"
        case .finish: return "輸入框結束"
        case .menuCommand: return "輸入法選單的指令"
        case .keyBindingCommand: return "按鍵綁定的指令"
        case .setValueForTag: return "設定輸入法的值"
        case .touchBarCandidateAction: return "觸控列上的選字"
        default: return "其他"
        }
    }

    var currentComposition: String { currentItem?.mirrorController.composedText ?? "" }
    var fieldsWithAppleComposition: [(app: String, text: String)] {
        var pendingField: FieldState?
        var pendingComposition = ""
        if let group = currentGroup, let field = field(of: group, creating: false) {
            pendingField = field
            var composition = field.appleComposition
            func apply(_ line: AppleZhuyinDebugLog.Event) {
                switch line {
                case .composition(let t, _): composition = t
                case .commit: composition = ""
                default: break
                }
            }
            let boundary = min(group.linesBeforeHandled ?? group.lines.count, group.lines.count)
            if group.stage == .collecting {
                group.lines[..<boundary].forEach(apply)
                if case .commitRequested(silent: true) = group.Event.isMatch { composition = "" }
                if group.nestedCommitRequests.contains(true) { composition = "" }
            }
            group.lines[boundary...].forEach(apply)
            pendingComposition = composition
        }
        return fieldsByClient.values.compactMap { field in
            let text = field === pendingField ? pendingComposition : field.appleComposition
            return text.isEmpty ? nil : (field.mirrorController.fakeDocument.bundleIdentifier, text)
        }
    }
    var currentFieldApp: String { currentItem?.mirrorController.fakeDocument.bundleIdentifier ?? "" }
    var currentFieldAppHasNoIdentifier: Bool { currentItem?.appHasNoIdentifier ?? false }
    var currentFieldUsesZhuyin: Bool { currentFieldIsActive && currentItem?.notZhuyinLayout == nil }
    var currentReading: String { currentItem?.readSyllables.syllableReadings.joined(separator: " ") ?? "" }
    var currentCursorRect: NSRect? { currentItem?.lastCursorRect }
}
