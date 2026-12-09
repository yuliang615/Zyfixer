import Cocoa
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI

public final class TrackerDiagnostics {
    public var stats: [String: Int] = [:]
    public var inspectDetail: ((String, String, String, [LogDrivenTracker.ZhuyinSyllable]) -> Void)?

    public init() {}

    public func record(_ key: String, _ count: Int = 1) {
        stats[key, default: 0] += count
    }

    public func statusFields(droppedTimestamps: Int) -> [String: Any] {
        [
            "蘋果收到幾個按鍵": stats["按鍵"] ?? 0,
            "蘋果收到幾次滑鼠": stats["滑鼠"] ?? 0,
            "事件之後兩邊組字區一樣幾次": stats["組字區一樣"] ?? 0,
            "事件之後兩邊組字區不一樣幾次": stats["組字區不一樣"] ?? 0,
            "上字時兩邊的字不一樣幾次": stats["上字時兩邊的字不一樣"] ?? 0,
            "蘋果上了字但我們沒有幾次": stats["蘋果上了字但我們沒有"] ?? 0,
            "我們上了字但蘋果沒有幾次": stats["我們上了字但蘋果沒有"] ?? 0,
            "同一個鍵吃下與否不一樣幾次": stats["吃下與否不一樣"] ?? 0,
            "音節拆不出組字區幾次": stats["音節拆不出組字區"] ?? 0,
            "倒退刪掉已經上字的字幾次": stats["倒退刪掉已經上字的字"] ?? 0,
            "輸入法框架自己上的字幾次": stats["輸入法框架自己上的字"] ?? 0,
            "選字視窗沒有照蘋果的排版程式排幾次": stats["選字視窗沒有照蘋果的排版程式排"] ?? 0,
            "選字視窗的行對不上蘋果幾次": stats["選字視窗的行對不上蘋果"] ?? 0,
            "照蘋果在選字視窗裡點了分頁幾次": stats["照蘋果在選字視窗裡點了分頁"] ?? 0,
            "選字視窗點了分頁但看不出是哪一頁幾次": stats["蘋果在選字視窗裡點了分頁但看不出是哪一頁"] ?? 0,
            "跟丟了幾次": stats["跟丟了"] ?? 0,
            "紀錄時間戳讀不出來而丟掉幾行": droppedTimestamps,
        ]
    }
}

public final class LogDrivenTracker {
    public init(diagnostics: TrackerDiagnostics? = nil) {
        self.diagnostics = diagnostics
    }
    public typealias TimedEvent = AppleZhuyinDebugLog.TimedEvent

    public struct ZhuyinSyllable {
        public var zhuyinText: String
        public var textVal: String
        public var autoComposedText: String
        public var isPunctuation: Bool
        public var hasIncompleteSyllable = false
        public var withoutReading = false
        public var syllables: [String] = []
        public var wasUserPicked: Bool { textVal != autoComposedText }
        public var isRealSyllable: Bool { !isPunctuation && !hasIncompleteSyllable && !withoutReading }
    }

    public struct CapturedSegment {
        public let textVal: String
        public let syllableList: [ZhuyinSyllable]
        public let ourComputedText: String
        public let field: String
        public let timestamp: Double
        public let untrustedReason: String?
        public var charsMatchSyllables: Bool { syllableList.map(\.textVal).joined() == textVal }
        public var zhuyinText: String {
            syllableList.filter(\.isRealSyllable).flatMap { $0.syllables.isEmpty ? [$0.zhuyinText] : $0.syllables }.joined(separator: " ")
        }
        public var kind: String {
            if textVal.unicodeScalars.contains(where: String.isBopomofoScalar) { return "字裡面有注音符號，那幾個鍵沒有被轉成中文字，不能當考題" }
            if !syllableList.contains(where: { $0.isRealSyllable && $0.zhuyinText.unicodeScalars.contains(where: String.isBopomofoScalar) }) {
                if syllableList.contains(where: \.withoutReading) { return "沒有注音（這幾個字蘋果自己的切法裡沒有音對著它）" }
                if syllableList.isEmpty, untrustedReason != nil { return "沒有注音（原因寫在這一段可不可信那一欄）" }
                return "沒有注音（英文、數字、標點或符號，不是注音打出來的）"
            }
            return "正常的中文，有注音"
        }
    }

    final class FieldState {
        let nameStr: String
        let mirrorController: MirrorZhuyinController
        let readSyllables: ZhuyinEngineBridge
        var syllableList: [ZhuyinSyllable] = []
        var divergedInSegment: String?
        var appHasNoIdentifier = false
        var appleComposition = "" {
            didSet { if LogDrivenTracker.hasConvertedComposition(appleComposition) { convertedCompositionShown?() } }
        }
        var convertedCompositionShown: (() -> Void)?
        var appleCandidatePanelOpen = false
        var lastCursorRect: NSRect?
        var notZhuyinLayout: String?
        var mayHaveStartedBeforeCapture = false
        var startedBeforeCapture = false
        init(nameStr: String, mirrorController: MirrorZhuyinController, readSyllables: ZhuyinEngineBridge) {
            self.nameStr = nameStr; self.mirrorController = mirrorController; self.readSyllables = readSyllables
        }
    }

    public var resolveTypingApp: (() -> String?)?
    public var onSegmentCaptured: ((CapturedSegment) -> Void)?
    public var writeLog: ((String, [String: Any]) -> Void)?
    /// Text Apple logged as committed into a field's document; `byEnter` when the Return or keypad Enter key made it.
    var appleCommitted: ((FieldState, String, _ byEnter: Bool) -> Void)?
    /// A plain Esc pressed in a field while no candidate window was open there.
    var escapePressed: ((FieldState) -> Void)?
    /// Apple handled a key or click that left a field with no composition.
    var compositionEnded: ((FieldState) -> Void)?
    public var diagnostics: TrackerDiagnostics?
    func appendItem(_ k: String, _ n: Int = 1) { diagnostics?.record(k, n) }

    var fieldsByClient: [String: FieldState] = [:]
    var currentItem: FieldState?
    var activeClients: [String] = []
    var appleZhuyinPID: Int?

    enum GroupStage { case collecting, fed }
    struct EventGroup {
        let Event: TimedEvent
        var lines: [AppleZhuyinDebugLog.Event] = []
        var linesBeforeHandled: Int?
        var appleCommit: [String] = []
        var appleConsumed: Bool?
        var weConsumed: Bool?
        var ourCommit: [(textVal: String, syllableList: [ZhuyinSyllable], didDiverge: String?)] = []
        var stage: GroupStage = .collecting
        var startedWithEmptyComposition = false
        var field: FieldState?
        var silentCommitText: String?
        var nestedCommitRequests: [Bool] = []
        var modifiersAtCommand: UInt32 = 0
        var nestedCommands = 0
        /// Its commits and Esc were reported when Apple handled the key or click (reportHandled), not again when fed.
        var handledReported = false
    }
    var currentGroup: EventGroup?
    var currentChangeCountsAsPick = false
    var logHasClientBundleID = false
    var lastKeyModifiers: UInt32 = 0
    var appleInsertDepth = 0
    var lastFedEventTime: Double = 0

    @discardableResult
    public func receive(_ e: TimedEvent) -> Bool {
        if let oldVal = appleZhuyinPID, oldVal != e.processObj {
            if advancePendingGroup() { return false }
            onAppleZhuyinRestarted(oldVal: oldVal, newVal: e.processObj)
        }
        appleZhuyinPID = e.processObj
        switch e.isMatch {
        case .keyEvent, .mouseDown, .commitRequested, .activate, .deactivate, .finish, .menuCommand, .keyBindingCommand, .setValueForTag, .touchBarCandidateAction:
            let insideEvent: Bool = {
                guard let group = currentGroup else { return false }
                return group.stage == .collecting && group.linesBeforeHandled == nil && isKeyOrMouse(group.Event.isMatch)
            }()
            if case .commitRequested = e.isMatch, appleInsertDepth > 0 {
                if insideEvent {
                    appendItem("蘋果正在插字時丟掉的要求上字")
                    return true
                }
                appendItem("插字中收到要求上字但看不出是誰在插字")
                let reason = "插字中收到上字要求"
                writeLog?("插字中收到上字要求", [:])
                if let field = currentItem, field.divergedInSegment == nil { field.divergedInSegment = reason }
                return true
            }
            if !insideEvent, isKeyOrMouse(e.isMatch), appleInsertDepth > 0 {
                appendItem("插字沒有收到完成那一行")
                appleInsertDepth = 0
            }
            if insideEvent {
                switch e.isMatch {
                case .commitRequested(let silent):
                    currentGroup?.nestedCommitRequests.append(silent)
                    return true
                case .menuCommand, .keyBindingCommand:
                    currentGroup?.nestedCommands += 1
                    return true
                default: break
                }
            }
            if advancePendingGroup() { return false }
            settleFramingEnter(before: e)
            var newGroup = EventGroup(Event: e)
            switch e.isMatch {
            case .keyEvent, .mouseDown, .menuCommand, .keyBindingCommand, .touchBarCandidateAction:
                if currentItem == nil {
                    let nameVal = "一開始還不知道是哪個輸入框"
                    let updatedVal = fieldsByClient[nameVal] == nil
                    currentItem = getField(nameVal)
                    if updatedVal, case .keyEvent = e.isMatch { currentItem?.mayHaveStartedBeforeCapture = true }
                }
                newGroup.field = currentItem
            default: break
            }
            if case .setValueForTag = e.isMatch { newGroup.field = currentItem }
            if case .keyEvent(_, _, let kmod, _, _) = e.isMatch { lastKeyModifiers = kmod }
            if case .menuCommand = e.isMatch { newGroup.modifiersAtCommand = lastKeyModifiers }
            currentGroup = newGroup
            switch e.isMatch {
            case .deactivate, .finish:
                feedGroup()
            default: break
            }
        case .handle(let consumed):
            guard var group = currentGroup else { return true }
            if group.linesBeforeHandled != nil {
                if isKeyOrMouse(group.Event.isMatch) {
                    appendItem("紀錄漏了一個事件的開頭那一行")
                    writeLog?("系統紀錄漏失按鍵事件", [:])
                    if let field = group.field {
                        if field.divergedInSegment == nil {
                            field.divergedInSegment = "系統紀錄漏失按鍵"
                        }
                        if framing?.field === field, framing?.refusal == nil {
                            framing?.refusal = "框選時漏失按鍵"
                        }
                    }
                }
                return true
            }
            switch group.Event.isMatch {
            case .keyEvent, .mouseDown:
                group.appleConsumed = consumed
                group.linesBeforeHandled = group.lines.count
                currentGroup = group
                reportHandled()
                if group.nestedCommitRequests.isEmpty, group.nestedCommands == 0,
                   !appleComposition(afterHandling: group).isEmpty {
                    appendItem("蘋果處理完還在組字就先交給我們那一層")
                    feedGroup()
                    settleFramingEnterIfAllShown()
                }
            default: break
            }
        default:
            switch e.isMatch {
            case .commit(_, opensInsertWindow: true): appleInsertDepth += 1
            case .insertFinished: appleInsertDepth = max(0, appleInsertDepth - 1)
            case .attributesReply(let vertical, let rect):
                if let rect, let field = currentItem {
                    field.lastCursorRect = rect
                }
                if vertical {
                    appendItem("直書的輸入框")
                    if let field = currentItem, field.divergedInSegment == nil {
                        field.divergedInSegment = "直書輸入框不支援"
                        writeLog?("直書輸入框", [:])
                    }
                }
            default: break
            }
            if currentGroup != nil {
                currentGroup?.lines.append(e.isMatch)
            } else if case .composition(let t, let previewing) = e.isMatch, let field = currentItem {
                field.appleComposition = t; field.appleCandidatePanelOpen = previewing
            } else if case .commit(let t, _) = e.isMatch {
                appendItem("開始讀紀錄之前就在組的字")
                writeLog?("略過啟動前已開始組的字", ["字數": t.count])
            }
        }
        return true
    }

    func isKeyOrMouse(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        switch e { case .keyEvent, .mouseDown: return true; default: return false }
    }

    func appleComposition(afterHandling group: EventGroup) -> String {
        var composition = group.field?.appleComposition ?? ""
        let boundary = min(group.linesBeforeHandled ?? group.lines.count, group.lines.count)
        for line in group.lines[..<boundary] {
            switch line {
            case .composition(let t, _): composition = t
            case .commit: composition = ""
            default: break
            }
        }
        return composition
    }

    var currentFieldCompositionJustEmptied: Bool {
        guard let group = currentGroup, group.stage == .collecting, group.linesBeforeHandled != nil, isKeyOrMouse(group.Event.isMatch),
              let field = group.field, field === currentItem else { return false }
        return appleComposition(afterHandling: group).isEmpty
    }

    var statusComposition: String { currentFieldCompositionJustEmptied ? "" : currentComposition }
    var statusZhuyin: String { currentFieldCompositionJustEmptied ? "" : currentReading }

    func advancePendingGroup() -> Bool {
        guard let group = currentGroup else { return false }
        switch group.stage {
        case .collecting: feedGroup()
        case .fed: flushCurrentGroup(); currentGroup = nil
        }
        return true
    }

    @discardableResult
    public func finalize() -> Bool {
        if advancePendingGroup() { return true }
        settleFramingEnter(before: nil)
        return false
    }

    var currentFieldIsActive = false

    public var framedWordTaken: ((FramedWord) -> Void)?
    public var framedWordRefused: ((String, Int, FramingRefusalKind) -> Void)?
    /// A swallowed Enter's framing was given up (settleFramingEnter): the tap takes its counts back.
    public var framingAbandoned: ((FramingEnter) -> Void)?
    var framing: Framing?
    var pendingFramingEnter: FramingEnter?
    var framingEndedByEnter: (framing: Framing, time: Double)?
    var isSecureInputOn: () -> Bool = { false }
    public var onDiagnosticNote: ((String) -> Void)?
    public var onAppleCommitted: (() -> Void)?
    /// The end of the last trusted commit, whose lexicon row Apple Zhuyin still holds in memory only (`PendingRowSync`).
    var pendingLiveCommit: PendingLiveCommit?
}
