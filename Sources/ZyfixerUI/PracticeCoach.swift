import AppKit
import Carbon
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

public enum PracticeLesson: String, CaseIterable, Equatable, Identifiable {
    case healedToGlobal
    case globalToHealed

    public static let `default`: PracticeLesson = .healedToGlobal

    public var id: String { rawValue }

    static let healed = "痊癒"
    static let global = "全域"
    public static let reading = "ㄑㄩㄢˊ ㄩˋ"

    static func askedApple(runDir: String) -> (lesson: PracticeLesson, answer: String)? {
        let path = (runDir as NSString).appendingPathComponent(Phase2Files.practiceAnswer)
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lesson = judged(firstComposed: answer) else { return nil }
        return (lesson, answer)
    }

    static func judged(firstComposed marked: String) -> PracticeLesson? {
        let chars = Array(marked)
        guard chars.count == 2, !chars.contains(where: PracticeCoach.isBopomofo) else { return nil }
        return marked == global ? .globalToHealed : .healedToGlobal
    }

    /// The same, for what the user typed in the practice field: only a composition that reads ㄑㄩㄢˊ ㄩˋ says which
    /// lesson it is. A wrong tone (全魚) says nothing, or correcting one character afterwards would land straight on the
    /// target of a lesson flipped by the mistake. `zhuyin` is the collector's reading of this same composition, or empty.
    static func judged(typed marked: String, zhuyin: String) -> PracticeLesson? {
        guard let lesson = judged(firstComposed: marked) else { return nil }
        let expected = reading.split(separator: " ").map { PracticeCoach.normalizedSyllable(String($0)) }
        return PracticeCoach.syllables(marked: marked, zhuyin: zhuyin) == expected ? lesson : nil
    }

    var wrong: String {
        switch self {
        case .healedToGlobal: return Self.healed
        case .globalToHealed: return Self.global
        }
    }

    var target: String {
        switch self {
        case .healedToGlobal: return Self.global
        case .globalToHealed: return Self.healed
        }
    }

    var readingDisplay: String { Self.reading }
    var firstSyllableReading: String { "ㄑㄩㄢˊ" }
    var secondSyllableReading: String { "ㄩˋ" }

    var wrongFirst: Character { Array(wrong)[0] }
    var wrongSecond: Character { Array(wrong)[1] }
    var targetFirst: Character { Array(target)[0] }
    var targetSecond: Character { Array(target)[1] }

    var keySequenceArrow: String { "ㄑ → ㄩ → ㄢ → ˊ → ㄩ → ˋ" }
    var secondSyllableKeys: String { "ㄩ → ˋ" }
    var firstSyllableToneHint: String { "ㄑ → ㄩ → ㄢ → ˊ（二聲）→ ㄩ → ˋ" }

    var stepTitles: [String] {
        [
            "打出「\(wrong)」",
            "把字挑成「\(target)」",
            "把游標移到最右邊",
            "按住 Shift + ← 框住「\(target)」",
            "連按兩下 Enter",
        ]
    }
}

enum TutorialSound {
    private static let queue = DispatchQueue(label: "zyfixer.tutorial.sound", qos: .userInteractive)
    private static var template: NSSound?
    private static var active: [NSSound] = []
    private static var warmed = false

    static func warmUp() {
        queue.async {
            guard !warmed else { return }
            warmed = true
            template = NSSound(named: "Tink")
        }
    }

    static func playSuccess() {
        queue.async {
            if template == nil {
                warmed = true
                template = NSSound(named: "Tink")
            }
            guard let instance = (template?.copy() as? NSSound) ?? NSSound(named: "Tink") else { return }
            active.removeAll { !$0.isPlaying }
            active.append(instance)
            instance.play()
        }
    }
}

struct PracticeSnapshot: Equatable {
    var lesson: PracticeLesson = .default
    var phase2Running: Bool = true
    var missingPermissions: Int = 0
    var fromApp: Bool = true
    var zhuyinOn: Bool = true
    var capsLockOn: Bool = false
    var shiftHeld: Bool = false
    var fieldFocused: Bool = true
    var marked: String = ""
    var zhuyin: String = ""
    var framed: String = ""
    var cursor: Int = 0
    var cursorWhenPanelOpened: Int? = nil
    var summaryWaitsForField: Bool = false
    var practicedWord: String? = nil
    var candidatePanelOpen: Bool = false
    var lastStableStage: Int = 0
}

enum PracticeTone: Equatable {
    case guide
    case warning
}

struct PracticeStateDiagnosis: Equatable {
    var stage: Int
    var tone: PracticeTone
    var title: String
    var detail: String
}

struct PracticeKeyOutcome: Equatable {
    var intercept: Bool
    var warningTitle: String? = nil
    var warningDetail: String? = nil
    var clearsEventWarning: Bool
    var shouldClearField: Bool = false
    var preserveAcrossRipple: Bool = false
}

enum PracticeCoach {
    static func zhuyinIsOn() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let id = safeCFString(fromOpaque: TISGetInputSourceProperty(source, kTISPropertyInputSourceID)) else { return true }
        return id == "com.apple.inputmethod.TCIM.Zhuyin"
    }

    @discardableResult
    static func switchToZhuyin() -> Bool {
        func source(_ id: String) -> TISInputSource? {
            let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
            return (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first
        }
        guard let src = source("com.apple.inputmethod.TCIM.Zhuyin") else { return false }
        if let method = source("com.apple.inputmethod.TCIM") { _ = TISEnableInputSource(method) }
        _ = TISEnableInputSource(src)
        return TISSelectInputSource(src) == noErr
    }

    static func prepareKeyboard() {
        if !zhuyinIsOn() { switchToZhuyin() }
        if CapsLockState.isOn { CapsLockState.turnOff() }
    }

    private enum SyllableMatch {
        case exact
        case wrongTone
        case different
    }

    private static let toneScalars: Set<Unicode.Scalar> = ["ˊ", "ˇ", "ˋ", "˙", "ˉ"]

    static func isBopomofo(_ ch: Character) -> Bool {
        guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x3105...0x312F).contains(v) || (0x31A0...0x31BF).contains(v) || toneScalars.contains(scalar)
    }

    private static func isPunctuation(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0)
        }
    }

    static func normalizedSyllable(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0 != "ˉ" && !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    private static func stripTone(_ syllable: String) -> String {
        String(syllable.unicodeScalars.filter { !toneScalars.contains($0) })
    }

    private static func appleReading(for ch: Character) -> String {
        let mutable = NSMutableString(string: String(ch))
        CFStringTransform(mutable, nil, "Han-Latin; Latin-Bopomofo" as CFString, false)
        return normalizedSyllable(mutable as String)
    }

    private static func syllables(for s: PracticeSnapshot) -> [String] {
        syllables(marked: s.marked, zhuyin: s.zhuyin)
    }

    static func syllables(marked: String, zhuyin: String) -> [String] {
        let fromStatus = zhuyin
            .split(whereSeparator: { $0.isWhitespace })
            .map { normalizedSyllable(String($0)) }
            .filter { !$0.isEmpty }
        let chars = Array(marked)
        if fromStatus.count == chars.count {
            return fromStatus
        }
        return chars.map { ch in
            isBopomofo(ch) ? normalizedSyllable(String(ch)) : appleReading(for: ch)
        }
    }

    private static func matchSyllable(_ actual: String, expected: String) -> SyllableMatch {
        let normActual = normalizedSyllable(actual)
        let normExpected = normalizedSyllable(expected)
        if normActual == normExpected { return .exact }
        if !normActual.isEmpty && stripTone(normActual) == stripTone(normExpected) { return .wrongTone }
        return .different
    }

    static func evaluateState(_ s: PracticeSnapshot) -> PracticeStateDiagnosis {
        let lesson = s.lesson
        let stage = inferredStage(s)

        if !s.phase2Running {
            if s.missingPermissions > 0 {
                return PracticeStateDiagnosis(
                    stage: stage,
                    tone: .warning,
                    title: "請先開啟系統權限",
                    detail: "前往「設定」開啟「輔助使用」與「注音詞庫資料夾」後即可練習"
                )
            }
            return PracticeStateDiagnosis(
                stage: stage,
                tone: .warning,
                title: s.fromApp ? "Zyfixer 啟動中" : "請先啟動 Zyfixer",
                detail: "開始運作後即可在下方練習框練習"
            )
        }
        if s.fieldFocused && !s.zhuyinOn {
            return PracticeStateDiagnosis(
                stage: stage,
                tone: .warning,
                title: "沒能自動切到蘋果注音",
                detail: "按右側「切換到注音」再試一次，或從選單列的輸入法選單選「注音」"
            )
        }
        if s.fieldFocused && s.capsLockOn && !s.summaryWaitsForField {
            return PracticeStateDiagnosis(
                stage: stage,
                tone: .warning,
                title: "沒能自動關掉 Caps Lock",
                detail: "按一下 Caps Lock 關掉大寫鎖定，注音才打得出來"
            )
        }

        if s.summaryWaitsForField {
            let word = s.practicedWord ?? lesson.target
            if s.shiftHeld {
                return PracticeStateDiagnosis(
                    stage: 4,
                    tone: .guide,
                    title: "放開 Shift，再按一下 Enter 完成",
                    detail: "先放開 Shift，再按一下 Enter 送出即完成練習"
                )
            }
            return PracticeStateDiagnosis(
                stage: 4,
                tone: .guide,
                title: "再按一下 Enter 完成",
                detail: "第一下已記住「\(word)」，再按一下 Enter 送出即完成練習"
            )
        }

        let marked = s.marked
        let framed = s.framed
        let target = lesson.target
        let wrong = lesson.wrong
        let targetFirst = String(lesson.targetFirst)
        let targetSecond = String(lesson.targetSecond)
        let pickStep = PracticeStateDiagnosis(stage: 1, tone: .guide, title: "把「\(wrong)」挑成「\(target)」", detail: "")

        if s.candidatePanelOpen && !marked.isEmpty && stage == 1 {
            return pickStep
        }
        if s.candidatePanelOpen && !marked.isEmpty && stage >= 1 {
            let needFirstChar = (s.cursorWhenPanelOpened ?? s.cursor) <= 1
            return PracticeStateDiagnosis(
                stage: stage,
                tone: .guide,
                title: needFirstChar ? "選出「\(targetFirst)」" : "選出「\(targetSecond)」",
                detail: needFirstChar
                    ? "在選字視窗移到「\(targetFirst)」，按 Enter 選定"
                    : "在選字視窗移到「\(targetSecond)」，按 Enter 選定"
            )
        }

        switch stage {
        case 4:
            if s.shiftHeld {
                return PracticeStateDiagnosis(
                    stage: 4,
                    tone: .guide,
                    title: "放開 Shift，連按兩下 Enter",
                    detail: "先放開 Shift，第一下 Zyfixer 記住「\(target)」，第二下照常送出即完成"
                )
            }
            return PracticeStateDiagnosis(
                stage: 4,
                tone: .guide,
                title: "連按兩下 Enter",
                detail: "第一下 Zyfixer 記住「\(target)」，第二下照常送出即完成"
            )

        case 3:
            if framed == targetSecond {
                return PracticeStateDiagnosis(
                    stage: 3,
                    tone: .guide,
                    title: "再按一下 ←，框住「\(target)」",
                    detail: "繼續按住 Shift，再按一下 ← 把「\(targetFirst)」也框成藍色"
                )
            }
            return PracticeStateDiagnosis(
                stage: 3,
                tone: .guide,
                title: "按住 Shift + ← 框住「\(target)」",
                detail: "按住 Shift 不放，連按兩下 ←，讓兩個字變成藍色"
            )

        case 2:
            if framed == targetFirst {
                return PracticeStateDiagnosis(
                    stage: 2,
                    tone: .warning,
                    title: "只框到「\(targetFirst)」，游標還在中間",
                    detail: "放開 Shift 按 → 把游標移到最右邊"
                )
            }
            if s.shiftHeld {
                return PracticeStateDiagnosis(
                    stage: 2,
                    tone: .guide,
                    title: "放開 Shift，把游標移到最右邊",
                    detail: "先放開 Shift，按 → 把游標移到「\(targetSecond)」後面"
                )
            }
            return PracticeStateDiagnosis(
                stage: 2,
                tone: .guide,
                title: "把游標移到最右邊",
                detail: "按 → 把游標移到「\(targetSecond)」後面"
            )

        case 1:
            let chars = Array(marked)
            guard chars.count == 2 else { return diagnoseStage0(s) }
            let c1 = chars[0]
            let c2 = chars[1]
            if !framed.isEmpty {
                return PracticeStateDiagnosis(
                    stage: 1,
                    tone: .warning,
                    title: "還沒挑成「\(target)」，先不要框選",
                    detail: "先放開 Shift，按 ↓ 把「\(marked)」挑成「\(target)」後再框"
                )
            }
            let c1Wrong = c1 != lesson.wrongFirst && c1 != lesson.targetFirst
            let c2Wrong = c2 != lesson.wrongSecond && c2 != lesson.targetSecond
            if c1Wrong && c2Wrong {
                return PracticeStateDiagnosis(
                    stage: 1,
                    tone: .warning,
                    title: "挑成「\(marked)」了，請改選「\(target)」",
                    detail: "用 ← / → 移動游標，按 ↓ 分別改選「\(targetFirst)」和「\(targetSecond)」"
                )
            }
            if c2Wrong {
                let detail = s.cursor <= 1
                    ? "按 → 移到「\(c2)」，再按 ↓ 打開選字視窗改選「\(targetSecond)」"
                    : "按 ↓ 打開選字視窗，改選「\(targetSecond)」後按 Enter"
                return PracticeStateDiagnosis(
                    stage: 1,
                    tone: .warning,
                    title: "第二個字挑成「\(c2)」了，請改選「\(targetSecond)」",
                    detail: detail
                )
            }
            if c1Wrong {
                let detail = s.cursor >= 2
                    ? "按 ← 移到「\(c1)」，再按 ↓ 打開選字視窗改選「\(targetFirst)」"
                    : "按 ↓ 打開選字視窗，改選「\(targetFirst)」後按 Enter"
                return PracticeStateDiagnosis(
                    stage: 1,
                    tone: .warning,
                    title: "第一個字挑成「\(c1)」了，請改選「\(targetFirst)」",
                    detail: detail
                )
            }
            return pickStep

        default:
            return diagnoseStage0(s)
        }
    }

    private static func diagnoseStage0(_ s: PracticeSnapshot) -> PracticeStateDiagnosis {
        let lesson = s.lesson
        let marked = s.marked
        let wrong = lesson.wrong
        let target = lesson.target
        let keys = lesson.keySequenceArrow

        if marked.isEmpty {
            if !s.fieldFocused {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .guide,
                    title: "打出「\(wrong)」",
                    detail: "點一下下方輸入框"
                )
            }
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .guide,
                title: "打出「\(wrong)」",
                detail: ""
            )
        }

        let firstSyllableKeys = lesson.firstSyllableReading.filter { !isToneMark($0) }
        if firstSyllableKeys.hasPrefix(marked) {
            return PracticeStateDiagnosis(stage: 0, tone: .guide, title: "打出「\(wrong)」", detail: "")
        }

        let chars = Array(marked)
        let secondSyllableStart = lesson.secondSyllableReading.first!
        let syls = syllables(for: s)
        let firstMatch: SyllableMatch = syls.indices.contains(0)
            ? matchSyllable(syls[0], expected: lesson.firstSyllableReading)
            : .different

        if chars.count == 1 {
            let c1 = chars[0]
            if !isBopomofo(c1), firstMatch == .exact {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .guide,
                    title: "打出「\(wrong)」",
                    detail: ""
                )
            }
            if c1 == secondSyllableStart {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .warning,
                    title: "少打了第一個音「\(lesson.firstSyllableReading)」",
                    detail: "按 Backspace 刪掉「\(c1)」，改按 \(keys)"
                )
            }
            if isBopomofo(c1) {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .warning,
                    title: "按錯注音符號「\(marked)」",
                    detail: "按 Backspace 刪掉，改按 \(keys)"
                )
            }
            if firstMatch == .wrongTone {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .warning,
                    title: "第一個字聲調不對（「\(marked)」）",
                    detail: "按 Backspace 刪掉，改按 \(lesson.firstSyllableToneHint)"
                )
            }
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .warning,
                title: "打成「\(marked)」了，請重打「\(wrong)」",
                detail: "按 Backspace 刪掉，改按 \(keys)"
            )
        }

        if chars.count == 2, !isBopomofo(chars[0]), firstMatch == .exact, chars[1] == secondSyllableStart {
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .guide,
                title: "打出「\(wrong)」",
                detail: ""
            )
        }

        if marked.contains(where: { isBopomofo($0) }) {
            if !isBopomofo(chars[0]), firstMatch == .exact {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .warning,
                    title: "第二個字注音按錯了",
                    detail: "按 Backspace 刪掉第二個音，改按 \(lesson.secondSyllableKeys)"
                )
            }
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .warning,
                title: "按錯注音符號「\(marked)」",
                detail: "按 Backspace 刪掉，改按 \(keys)"
            )
        }

        if chars.count > 2 {
            if marked.hasPrefix(target) || marked.hasPrefix(wrong) {
                return PracticeStateDiagnosis(
                    stage: 0,
                    tone: .warning,
                    title: "多出字了（「\(marked)」）",
                    detail: "按 Backspace 刪掉後面的字，只保留兩個字"
                )
            }
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .warning,
                title: "多打字了（「\(marked)」）",
                detail: "按 Backspace 全部刪掉，重新按 \(keys)"
            )
        }

        let secondMatch: SyllableMatch = syls.indices.contains(1)
            ? matchSyllable(syls[1], expected: lesson.secondSyllableReading)
            : .different
        if firstMatch == .exact && secondMatch == .wrongTone {
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .warning,
                title: "第二個字聲調不對（「\(marked)」）",
                detail: "按 Backspace 刪掉，改按 \(lesson.secondSyllableKeys)（四聲）"
            )
        }
        if firstMatch != .different && secondMatch != .different {
            return PracticeStateDiagnosis(
                stage: 0,
                tone: .warning,
                title: "聲調不是「\(lesson.readingDisplay)」（「\(marked)」）",
                detail: "按 Backspace 刪掉，改按 \(lesson.firstSyllableToneHint)"
            )
        }
        return PracticeStateDiagnosis(
            stage: 0,
            tone: .warning,
            title: "打成「\(marked)」了，請重打「\(wrong)」",
            detail: "按 Backspace 刪掉，改按 \(keys)"
        )
    }

    static func inferredStage(_ s: PracticeSnapshot) -> Int {
        if s.summaryWaitsForField { return 4 }
        if s.candidatePanelOpen && !s.marked.isEmpty {
            return min(max(s.lastStableStage, 0), 4)
        }
        let lesson = s.lesson
        let chars = Array(s.marked)
        guard chars.count == 2,
              !s.marked.contains(where: { isBopomofo($0) }) else {
            return 0
        }
        if s.marked == lesson.target {
            if s.framed == lesson.target { return 4 }
            if s.framed == String(lesson.targetSecond) { return 3 }
            if s.cursor < 2 { return 2 }
            return 3
        }
        let syls = syllables(for: s)
        if syls.count == 2,
           matchSyllable(syls[0], expected: lesson.firstSyllableReading) == .exact,
           matchSyllable(syls[1], expected: lesson.secondSyllableReading) == .exact {
            return 1
        }
        return 0
    }

    static func handleEvent(_ event: PracticeFieldEvent, snapshot s: PracticeSnapshot) -> PracticeKeyOutcome {
        let lesson = s.lesson
        let diag = evaluateState(s)
        let stage = diag.stage
        let tapHasActiveFraming = !s.framed.isEmpty && !s.summaryWaitsForField
        let target = lesson.target
        let wrong = lesson.wrong
        let targetSecond = String(lesson.targetSecond)
        let keys = lesson.keySequenceArrow

        switch event {
        case .capsLockChanged(let isOn):
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: !isOn)

        case .shiftChanged:
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: false)

        case .pasteAttempted:
            return PracticeKeyOutcome(
                intercept: true,
                warningTitle: "請用注音直接打字，不要貼上",
                warningDetail: "依序按 \(keys) 打出「\(wrong)」",
                clearsEventWarning: false
            )

        case .tabPressed:
            if s.candidatePanelOpen {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            if tapHasActiveFraming {
                return PracticeKeyOutcome(
                    intercept: true,
                    warningTitle: "按到 Tab，框選已取消",
                    warningDetail: "先按 → 移回最右邊，再按住 Shift 連按兩下 ←",
                    clearsEventWarning: false,
                    preserveAcrossRipple: true
                )
            }
            return PracticeKeyOutcome(intercept: true, clearsEventWarning: false)

        case .enterWithModifier(let mod):
            if s.summaryWaitsForField {
                return PracticeKeyOutcome(
                    intercept: true,
                    warningTitle: "不用按住 \(mod)",
                    warningDetail: "放開 \(mod)，直接單按一下 Enter 完成",
                    clearsEventWarning: false
                )
            }
            if tapHasActiveFraming {
                return PracticeKeyOutcome(
                    intercept: true,
                    warningTitle: "按到 \(mod) + Enter，框選已取消",
                    warningDetail: "放開 \(mod)，先按 → 移回最右邊，再按住 Shift 連按兩下 ←",
                    clearsEventWarning: false,
                    preserveAcrossRipple: true
                )
            }
            return PracticeKeyOutcome(
                intercept: true,
                warningTitle: "這裡不需要按 \(mod) + Enter",
                warningDetail: diag.detail,
                clearsEventWarning: false
            )

        case .enter(let panelOpen):
            if panelOpen || s.candidatePanelOpen {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            if s.summaryWaitsForField || stage == 4 || s.marked.isEmpty {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            let detail: String
            if stage == 0 {
                detail = "字底下要留著底線！繼續按 \(keys) 打完「\(wrong)」"
            } else if stage == 1 {
                detail = "先按 ↓ 打開選字視窗，把「\(s.marked)」挑成「\(target)」"
            } else if stage == 2 {
                detail = "先按 → 把游標移到最右邊，再按住 Shift 連按兩下 ←"
            } else if s.framed == targetSecond {
                detail = "目前只框到「\(targetSecond)」，按住 Shift 再按一下 ← 後再按 Enter"
            } else {
                detail = "還沒框選！先按住 Shift 連按兩下 ← 把「\(target)」變藍再按 Enter"
            }
            return PracticeKeyOutcome(
                intercept: true,
                warningTitle: "先別按 Enter",
                warningDetail: detail,
                clearsEventWarning: false
            )

        case .wrongModifierWithArrow(let mod):
            return PracticeKeyOutcome(
                intercept: false,
                warningTitle: "框詞要按住 Shift，不是 \(mod)",
                warningDetail: "請按住 Shift 搭配左方向鍵 ←",
                clearsEventWarning: false,
                preserveAcrossRipple: tapHasActiveFraming
            )

        case .shiftWithArrow(let arrow):
            if s.summaryWaitsForField {
                return PracticeKeyOutcome(
                    intercept: false,
                    warningTitle: "不用再框選了",
                    warningDetail: "直接再按一下 Enter 送出即完成",
                    clearsEventWarning: false
                )
            }
            if arrow == "←" {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            if arrow == "→" && !s.framed.isEmpty {
                return PracticeKeyOutcome(
                    intercept: false,
                    warningTitle: "方向反了，要往左按 ←",
                    warningDetail: "按住 Shift 往左按 ←，把「\(target)」兩個字都框成藍色",
                    clearsEventWarning: false,
                    preserveAcrossRipple: true
                )
            }
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: false)

        case .arrowWithoutShift(let arrow):
            if s.candidatePanelOpen {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            if stage == 4 {
                return PracticeKeyOutcome(
                    intercept: false,
                    warningTitle: "剛才按了方向鍵，框選已取消",
                    warningDetail: "先按 → 移回最右邊，再按住 Shift 連按兩下 ←",
                    clearsEventWarning: false,
                    preserveAcrossRipple: true
                )
            }
            if stage == 3 && arrow == "←" {
                return PracticeKeyOutcome(
                    intercept: false,
                    warningTitle: "要按住 Shift 再按 ← 才會框選",
                    warningDetail: "先按 → 移回最右邊，再按住 Shift 連按兩下 ←",
                    clearsEventWarning: false,
                    preserveAcrossRipple: true
                )
            }
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)

        case .space(let panelOpen):
            if panelOpen || s.candidatePanelOpen {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            if stage == 4 || (stage == 3 && tapHasActiveFraming) {
                return PracticeKeyOutcome(
                    intercept: false,
                    warningTitle: "按到空白鍵，框選已取消",
                    warningDetail: "重新按住 Shift 連按兩下 ← 框住「\(target)」",
                    clearsEventWarning: false,
                    preserveAcrossRipple: true
                )
            }
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)

        case .escapePressed:
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)

        case .backspacePressed:
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)

        case .printableKey:
            return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)

        case .prematureCommit(let committed, let capsLock):
            if s.summaryWaitsForField {
                return PracticeKeyOutcome(intercept: false, clearsEventWarning: true)
            }
            let title: String
            let detail: String
            if capsLock {
                title = "Caps Lock 開著，打出了「\(committed)」"
                detail = "請關閉 Caps Lock，再按 \(keys) 重打「\(wrong)」"
            } else if committed.unicodeScalars.allSatisfy({ $0.isASCII }) {
                title = "剛才打成英文「\(committed)」"
                detail = "請確認已切回蘋果注音，再按 \(keys) 打「\(wrong)」"
            } else if isPunctuation(committed) {
                title = "已清空標點符號"
                detail = "請依序按 \(keys) 打出「\(wrong)」"
            } else {
                title = "字已送出並清空，請重打「\(wrong)」"
                detail = "依序按 \(keys)，框好「\(target)」後再按 Enter"
            }
            return PracticeKeyOutcome(
                intercept: false,
                warningTitle: title,
                warningDetail: detail,
                clearsEventWarning: false,
                shouldClearField: true,
                preserveAcrossRipple: false
            )
        }
    }
}
