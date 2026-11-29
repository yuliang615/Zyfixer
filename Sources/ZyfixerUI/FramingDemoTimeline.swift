import AppKit
import CoreText
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

enum DemoKeyPlace: Hashable {
    case key(String)
    case zhuyin(String)
}

struct DemoKey: Hashable {
    var label: String
    var width: Double = 1
    var place: DemoKeyPlace

    static func zhuyin(_ symbol: String) -> DemoKey { DemoKey(label: symbol, place: .zhuyin(symbol)) }
    static let space = DemoKey(label: "空白", width: 2, place: .key("space"))
    static let shift = DemoKey(label: "Shift", width: 1.8, place: .key("shiftLeft"))
    static let enter = DemoKey(label: "Enter", width: 1.8, place: .key("enter"))
    static let left = DemoKey(label: "←", place: .key("left"))
    static let right = DemoKey(label: "→", place: .key("right"))
    static let up = DemoKey(label: "↑", place: .key("up"))
    static let down = DemoKey(label: "↓", place: .key("down"))
}

struct DemoScene: Equatable {
    var text: String
    var caret: Int
    var framed: Int = 0
    var sent: Bool = false
    var menu: DemoMenu? = nil
}

struct DemoMenu: Equatable {
    var cell: Int
    var candidates: [String]
    var highlighted: Int
    var horizontal = false
}

enum CandidateWindowLayout {
    static let isVertical: Bool = {
        let value = CFPreferencesCopyAppValue("ZhuyinCandidateWindowDirection" as CFString,
                                              "com.apple.inputmethod.CoreChineseEngineFramework" as CFString)
        return (value as? NSNumber)?.intValue != 0
    }()
}

struct DemoPress {
    var key: DemoKey
    var caption: String? = nil
    var shows: DemoScene
    var settle: DemoScene? = nil
    var toast: String? = nil
    var beat: Double = 1.5
    var still: Bool = false
}

struct DemoStage {
    var title: String
    var summary: String
    var opening: DemoScene? = nil
    var holding: DemoKey? = nil
    var lead: Double = 0.8
    var speed: Double = 1
    var presses: [DemoPress]

    var keys: [DemoKey] {
        var keys: [DemoKey] = holding.map { [$0] } ?? []
        for press in presses where !keys.contains(press.key) { keys.append(press.key) }
        return keys
    }
}

enum FramingDemoScript {
    static let start = DemoScene(text: "", caret: 0)
    static let tail = 1.0

    static let yuCandidates = ["痊癒", "權慾", "痊愈", "玉", "欲", "預", "域", "育"]
    static let quanCandidates = ["痊", "全", "權", "泉", "拳"]

    static func stages(lesson: PracticeLesson = .default, vertical: Bool) -> [DemoStage] {
        switch lesson {
        case .healedToGlobal:
            return [typing(lesson), vertical ? quanYuPickingInColumn : quanYuPickingInRow,
                    moveRight(lesson), framing(lesson), entering(lesson)]
        case .globalToHealed:
            return [typing(lesson), vertical ? healedPickingInColumn : healedPickingInRow,
                    moveRight(lesson), framing(lesson), entering(lesson)]
        }
    }

    static func column(_ list: [String], cell: Int, _ highlighted: Int) -> DemoMenu {
        DemoMenu(cell: cell, candidates: list, highlighted: highlighted)
    }

    static func row(_ list: [String], cell: Int, _ highlighted: Int) -> DemoMenu {
        DemoMenu(cell: cell, candidates: list, highlighted: highlighted, horizontal: true)
    }

    static func typing(_ lesson: PracticeLesson) -> DemoStage {
        DemoStage(title: "打注音", summary: "依序按 ㄑ、ㄩ、ㄢ、ˊ、ㄩ、ˋ，打出「\(lesson.wrong)」", lead: 1.0, speed: 1.7, presses: [
            DemoPress(key: .zhuyin("ㄑ"), caption: "按 ㄑ", shows: DemoScene(text: "ㄑ", caret: 1), beat: 1.1),
            DemoPress(key: .zhuyin("ㄩ"), caption: "按 ㄩ", shows: DemoScene(text: "ㄑㄩ", caret: 2), beat: 1.1),
            DemoPress(key: .zhuyin("ㄢ"), caption: "按 ㄢ", shows: DemoScene(text: "ㄑㄩㄢ", caret: 3), beat: 1.1),
            DemoPress(key: .zhuyin("ˊ"), caption: "按 ˊ（二聲），變成「全」", shows: DemoScene(text: "全", caret: 1), beat: 1.3),
            DemoPress(key: .zhuyin("ㄩ"), caption: "按 ㄩ", shows: DemoScene(text: "全ㄩ", caret: 2), beat: 1.2),
            DemoPress(key: .zhuyin("ˋ"), caption: "按 ˋ，出現「\(lesson.wrong)」；字底下有底線，表示還沒送出",
                      shows: DemoScene(text: lesson.wrong, caret: 2), beat: 2.2),
        ])
    }

    static let quanYuPickingInColumn: DemoStage = {
        let first: [DemoPress] = [DemoPress(key: .down, caption: "按 ↓ 打開選字視窗",
                            shows: DemoScene(text: "痊癒", caret: 2, menu: column(yuCandidates, cell: 1, 0)), beat: 1.0)]
        let moves: [DemoPress] = (1...6).map { (i: Int) -> DemoPress in
                DemoPress(key: .down, caption: i == 1 ? "繼續按 ↓，移到「域」" : nil,
                          shows: DemoScene(text: "痊癒", caret: 2, menu: column(yuCandidates, cell: 1, i)), beat: i == 6 ? 1.4 : 0.6)
            }
        let rest: [DemoPress] = [
                DemoPress(key: .enter, caption: "按 Enter 選定「域」",
                          shows: DemoScene(text: "痊域", caret: 2, menu: column(yuCandidates, cell: 1, 6)),
                          settle: DemoScene(text: "痊域", caret: 2), beat: 1.6),
                DemoPress(key: .left, caption: "按 ← 換到前一個字", shows: DemoScene(text: "痊域", caret: 1), beat: 1.3),
                DemoPress(key: .down, caption: "按 ↓ 打開選字視窗",
                          shows: DemoScene(text: "痊域", caret: 1, menu: column(quanCandidates, cell: 0, 0)), beat: 1.0),
                DemoPress(key: .down, caption: "再按 ↓，移到「全」",
                          shows: DemoScene(text: "痊域", caret: 1, menu: column(quanCandidates, cell: 0, 1)), beat: 1.4),
                DemoPress(key: .enter, caption: "按 Enter 選定「全」",
                          shows: DemoScene(text: "全域", caret: 1, menu: column(quanCandidates, cell: 0, 1)),
                          settle: DemoScene(text: "全域", caret: 1), beat: 1.6, still: true),
        ]
        return DemoStage(title: "把字挑對", summary: "按 ↓ 打開選字視窗，移到要的字按 Enter，挑成「全域」", lead: 0.9, speed: 1.7, presses: first + moves + rest)
    }()

    static let yuRow = Array(yuCandidates.prefix(7))
    static let yuShown = ["痊癒", "權慾", "痊愈", "痊玉", "痊欲", "痊預", "痊域"]
    static let quanYuPickingInRow: DemoStage = {
        let first: [DemoPress] = [DemoPress(key: .down, caption: "按 ↓ 打開選字視窗",
                            shows: DemoScene(text: "痊癒", caret: 2, menu: row(yuRow, cell: 1, 0)), beat: 1.4)]
        let moves: [DemoPress] = (1...6).map { (i: Int) -> DemoPress in
                DemoPress(key: .right, caption: i == 1 ? "按 →，移到「域」" : nil,
                          shows: DemoScene(text: yuShown[i], caret: yuShown[i].count, menu: row(yuRow, cell: 1, i)),
                          beat: i == 6 ? 1.4 : 0.6)
            }
        let rest: [DemoPress] = [
                DemoPress(key: .enter, caption: "按 Enter 選定「域」",
                          shows: DemoScene(text: "痊域", caret: 2, menu: row(yuRow, cell: 1, 6)),
                          settle: DemoScene(text: "痊域", caret: 2), beat: 1.6),
                DemoPress(key: .left, caption: "按 ← 換到前一個字", shows: DemoScene(text: "痊域", caret: 1), beat: 1.3),
                DemoPress(key: .down, caption: "按 ↓ 打開選字視窗",
                          shows: DemoScene(text: "痊域", caret: 1, menu: row(quanCandidates, cell: 0, 0)), beat: 1.4),
                DemoPress(key: .right, caption: "按 →，移到「全」",
                          shows: DemoScene(text: "全域", caret: 1, menu: row(quanCandidates, cell: 0, 1)), beat: 1.4),
                DemoPress(key: .enter, caption: "按 Enter 選定「全」",
                          shows: DemoScene(text: "全域", caret: 1, menu: row(quanCandidates, cell: 0, 1)),
                          settle: DemoScene(text: "全域", caret: 1), beat: 1.6, still: true),
        ]
        return DemoStage(title: "把字挑對", summary: "按 ↓ 打開選字視窗，按 → 移到要的字，按 Enter，挑成「全域」", lead: 0.9, speed: 1.7, presses: first + moves + rest)
    }()

    static let healedCandidates = ["全域", "痊癒", "權慾", "域", "獝", "痊愈", "權域", "玉"]
    static let healedRow = ["全域", "痊癒", "權慾", "痊愈", "權域"]

    static let healedPickingInColumn: DemoStage = {
        let presses: [DemoPress] = [
            DemoPress(key: .down, caption: "按 ↓ 打開選字視窗",
                      shows: DemoScene(text: "全域", caret: 2, menu: column(healedCandidates, cell: 1, 0)), beat: 1.0),
            DemoPress(key: .down, caption: "再按 ↓，移到「痊癒」",
                      shows: DemoScene(text: "全域", caret: 2, menu: column(healedCandidates, cell: 1, 1)), beat: 1.4),
            DemoPress(key: .enter, caption: "按 Enter 選定「痊癒」",
                      shows: DemoScene(text: "痊癒", caret: 2, menu: column(healedCandidates, cell: 1, 1)),
                      settle: DemoScene(text: "痊癒", caret: 2), beat: 1.6, still: true),
        ]
        return DemoStage(title: "把字挑對", summary: "按 ↓ 打開選字視窗，移到要的詞按 Enter，挑成「痊癒」", lead: 0.9, speed: 1.7, presses: presses)
    }()

    static let healedPickingInRow: DemoStage = {
        let presses: [DemoPress] = [
            DemoPress(key: .down, caption: "按 ↓ 打開選字視窗",
                      shows: DemoScene(text: "全域", caret: 2, menu: row(healedRow, cell: 1, 0)), beat: 1.4),
            DemoPress(key: .right, caption: "按 →，移到「痊癒」",
                      shows: DemoScene(text: "痊癒", caret: 2, menu: row(healedRow, cell: 1, 1)), beat: 1.4),
            DemoPress(key: .enter, caption: "按 Enter 選定「痊癒」",
                      shows: DemoScene(text: "痊癒", caret: 2, menu: row(healedRow, cell: 1, 1)),
                      settle: DemoScene(text: "痊癒", caret: 2), beat: 1.6, still: true),
        ]
        return DemoStage(title: "把字挑對", summary: "按 ↓ 打開選字視窗，按 → 移到要的詞，按 Enter，挑成「痊癒」", lead: 0.9, speed: 1.7, presses: presses)
    }()

    static func moveRight(_ lesson: PracticeLesson) -> DemoStage {
        DemoStage(
            title: "移到最右邊",
            summary: "按 → 把游標移到「\(lesson.targetSecond)」後面",
            opening: DemoScene(text: lesson.target, caret: 1),
            lead: 1.0,
            speed: 1.4,
            presses: [
                DemoPress(key: .right, caption: "按 → 把游標移到最右邊",
                          shows: DemoScene(text: lesson.target, caret: 2), beat: 2.0, still: true),
            ]
        )
    }

    static func framing(_ lesson: PracticeLesson) -> DemoStage {
        DemoStage(title: "框住這個詞", summary: "按住 Shift 不放，按兩下 ← 框住「\(lesson.target)」", holding: .shift, lead: 1.8, presses: [
            DemoPress(key: .left, caption: "按住 Shift，按一下 ←，框住「\(lesson.targetSecond)」",
                      shows: DemoScene(text: lesson.target, caret: 2, framed: 1), beat: 2.2),
            DemoPress(key: .left, caption: "再按一下 ←，「\(lesson.target)」兩個字都框住了",
                      shows: DemoScene(text: lesson.target, caret: 2, framed: 2), beat: 2.8),
        ])
    }

    static func entering(_ lesson: PracticeLesson) -> DemoStage {
        DemoStage(title: "按兩下 Enter", summary: "連按兩下 Enter：第一下 Zyfixer 記住，第二下送出並加入", lead: 1.0, presses: [
            DemoPress(key: .enter, caption: "第一下 Enter：Zyfixer 記住「\(lesson.target)」，提示再按一下加入",
                      shows: DemoScene(text: lesson.target, caret: 2, framed: 2),
                      toast: "已框住「\(lesson.target)」　再按一下 Enter 加入", beat: 2.4),
            DemoPress(key: .enter, caption: "第二下 Enter：字送出並自動加入詞庫",
                      shows: DemoScene(text: lesson.target, caret: 2, sent: true),
                      toast: "✓ 已加入「\(lesson.target)」　·　緊接著按 Esc 可取消", beat: 2.2),
        ])
    }
}

struct BoardKey {
    let id: String
    let zhuyin: String?
    let legend: String?
    let legendAlign: HorizontalAlignment
    let frame: CGRect
}

enum DemoKeyboard {
    static let unit: CGFloat = 26
    static let keyHeight: CGFloat = 19
    static let gap: CGFloat = 2.5
    static let plate: CGFloat = 5
    static let rowUnits: CGFloat = 14.5

    struct Spec {
        var id: String
        var zhuyin: String? = nil
        var legend: String? = nil
        var units: CGFloat = 1
        var align: HorizontalAlignment = .center
    }

    static func letters(_ pairs: [(String, String)]) -> [Spec] { pairs.map { Spec(id: $0.0, zhuyin: $0.1) } }

    static let rows: [[Spec]] = [
        [Spec(id: "grave")]
            + [("1", "ㄅ"), ("2", "ㄉ"), ("3", "ˇ"), ("4", "ˋ"), ("5", "ㄓ"), ("6", "ˊ"), ("7", "˙"), ("8", "ㄚ"),
               ("9", "ㄞ"), ("0", "ㄢ")].map { Spec(id: $0.0, zhuyin: $0.1, legend: $0.0) }
            + [Spec(id: "minus", zhuyin: "ㄦ"), Spec(id: "equal"), Spec(id: "delete", units: 1.5)],
        [Spec(id: "tab", units: 1.5)]
            + letters([("q", "ㄆ"), ("w", "ㄊ"), ("e", "ㄍ"), ("r", "ㄐ"), ("t", "ㄔ"), ("y", "ㄗ"), ("u", "ㄧ"),
                       ("i", "ㄛ"), ("o", "ㄟ"), ("p", "ㄣ")])
            + [Spec(id: "bracketLeft"), Spec(id: "bracketRight"), Spec(id: "backslash")],
        [Spec(id: "caps", units: 1.75)]
            + letters([("a", "ㄇ"), ("s", "ㄋ"), ("d", "ㄎ"), ("f", "ㄑ"), ("g", "ㄕ"), ("h", "ㄘ"), ("j", "ㄨ"),
                       ("k", "ㄜ"), ("l", "ㄠ"), ("semicolon", "ㄤ")])
            + [Spec(id: "quote"), Spec(id: "enter", legend: "Enter", units: 1.75, align: .trailing)],
        [Spec(id: "shiftLeft", legend: "Shift", units: 2.25, align: .leading)]
            + letters([("z", "ㄈ"), ("x", "ㄌ"), ("c", "ㄏ"), ("v", "ㄒ"), ("b", "ㄖ"), ("n", "ㄙ"), ("m", "ㄩ"),
                       ("comma", "ㄝ"), ("period", "ㄡ"), ("slash", "ㄥ")])
            + [Spec(id: "shiftRight", legend: "Shift", units: 2.25, align: .trailing)],
        [Spec(id: "fn"), Spec(id: "control"), Spec(id: "option"), Spec(id: "command", units: 1.25),
         Spec(id: "space", legend: "空白", units: 5), Spec(id: "commandRight", units: 1.25), Spec(id: "optionRight"),
         Spec(id: "left", legend: "←"), Spec(id: "upDown"), Spec(id: "right", legend: "→")],
    ]

    static let keys: [BoardKey] = {
        var keys: [BoardKey] = []
        for (r, row) in rows.enumerated() {
            let y = plate + CGFloat(r) * (keyHeight + gap)
            var x = plate
            for spec in row {
                let width = spec.units * unit - gap
                if spec.id == "upDown" {
                    let half = (keyHeight - 1) / 2
                    keys.append(BoardKey(id: "up", zhuyin: nil, legend: "↑", legendAlign: .center,
                                         frame: CGRect(x: x, y: y, width: width, height: half)))
                    keys.append(BoardKey(id: "down", zhuyin: nil, legend: "↓", legendAlign: .center,
                                         frame: CGRect(x: x, y: y + half + 1, width: width, height: half)))
                } else {
                    keys.append(BoardKey(id: spec.id, zhuyin: spec.zhuyin, legend: spec.legend, legendAlign: spec.align,
                                         frame: CGRect(x: x, y: y, width: width, height: keyHeight)))
                }
                x += spec.units * unit
            }
        }
        return keys
    }()

    static let size = CGSize(width: plate * 2 + rowUnits * unit - gap,
                             height: plate * 2 + CGFloat(rows.count) * keyHeight + CGFloat(rows.count - 1) * gap)

    static let byID: [String: BoardKey] = Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0) })

    static func key(_ id: String) -> BoardKey? { byID[id] }
    static func key(typing zhuyin: String) -> BoardKey? { keys.first { $0.zhuyin == zhuyin } }

    static func touchPoint(_ id: String) -> CGPoint {
        guard let key = byID[id] else { return .zero }
        let f = key.frame
        let y = f.maxY - f.height * 0.3 + DemoFingerSize.width / 2
        guard f.width > unit * 1.5 else { return CGPoint(x: f.midX, y: y) }
        switch key.legendAlign {
        case .leading: return CGPoint(x: f.maxX - 13, y: y)
        case .trailing: return CGPoint(x: f.minX + 10, y: y)
        default: return CGPoint(x: f.midX + f.width * 0.25, y: y)
        }
    }

    static func frame(_ id: String) -> CGRect { byID[id]?.frame ?? .zero }
}

enum DemoFingerSize {
    static let width: CGFloat = 12
    static let length: CGFloat = 48
}

struct DemoHand: Equatable {
    var point: CGPoint
    var lift: Double
    var opacity: Double
}

struct DemoRipple: Equatable {
    var frame: CGRect
    var progress: Double
}

struct DemoMoment {
    var stage: Int
    var caption: String
    var keys: [DemoKey]
    var depth: [Double]
    var heldKeycap: DemoKey?
    var board: [String: Double]
    var rightHand: DemoHand?
    var leftHand: DemoHand?
    var ripples: [DemoRipple]
    var heldBoardKey: String?
    var holdTag: Double
    var scene: DemoScene
    var previous: DemoScene
    var sinceChange: Double
    var caretOn: Bool
    var textOpacity: Double
    var panelOpacity: Double
    var toast: String?
    var toastOpacity: Double
}

struct FramingDemoTimeline {
    let stages: [DemoStage]
    let start: DemoScene
    let tail: Double
    let stageStart: [Double]
    let stageEnd: [Double]
    let pressTime: [[Double]]
    let pressBoard: [[String]]
    let heldBoard: [String?]
    let zhuyinUsed: Set<String>
    let legendUsed: Set<String>
    let changes: [(time: Double, scene: DemoScene)]
    let cycle: Double
    let clockStart: [Double]
    let clockCycle: Double

    static let bottomOut = 0.08
    static let keyHeld = 0.36, keyUp = 0.5
    static let approach = 0.3, travel = 0.5
    static let settleDelay = 0.8
    static let holdDown = 0.75, holdUp = 0.3
    static let rippleSeconds = 0.5
    static let menuFade = 0.18, highlightMove = 0.3, framingGrow = 0.25
    static let stillSeconds = 4.0
    static let toastShown = FramingToast.keptSeconds, toastFade = 0.3
    static let restKey = "j"
    static var shortestBeat: Double { keyUp + travel + approach }
    static var shortestRepeat: Double { keyUp + 0.1 }

    static let globalColumn = FramingDemoTimeline(stages: FramingDemoScript.stages(lesson: .healedToGlobal, vertical: true),
                                                  start: FramingDemoScript.start, tail: FramingDemoScript.tail)
    static let globalRow = FramingDemoTimeline(stages: FramingDemoScript.stages(lesson: .healedToGlobal, vertical: false),
                                               start: FramingDemoScript.start, tail: FramingDemoScript.tail)
    static let healedColumn = FramingDemoTimeline(stages: FramingDemoScript.stages(lesson: .globalToHealed, vertical: true),
                                                  start: FramingDemoScript.start, tail: FramingDemoScript.tail)
    static let healedRow = FramingDemoTimeline(stages: FramingDemoScript.stages(lesson: .globalToHealed, vertical: false),
                                               start: FramingDemoScript.start, tail: FramingDemoScript.tail)
    static func of(lesson: PracticeLesson = .default, vertical: Bool) -> FramingDemoTimeline {
        switch lesson {
        case .healedToGlobal: return vertical ? globalColumn : globalRow
        case .globalToHealed: return vertical ? healedColumn : healedRow
        }
    }

    init(stages: [DemoStage], start: DemoScene, tail: Double) {
        self.stages = stages
        self.start = start
        self.tail = max(0, tail.isFinite ? tail : 0)
        var t = 0.0, starts: [Double] = [], ends: [Double] = [], presses: [[Double]] = [], boards: [[String]] = []
        var zhuyinUsed: Set<String> = [], legendUsed: Set<String> = []
        var changes: [(time: Double, scene: DemoScene)] = []
        for (s, stage) in stages.enumerated() {
            var safeLead = stage.lead.isFinite ? max(0, stage.lead) : 0
            if s == 0 { safeLead = max(safeLead, Self.travel + Self.approach) }
            if stage.holding != nil { safeLead = max(safeLead, Self.holdDown + Self.bottomOut + 0.01) }
            starts.append(t)
            if let opening = stage.opening { changes.append((t, opening)) }
            t += safeLead
            var times: [Double] = [], ids: [String] = []
            for (i, press) in stage.presses.enumerated() {
                let again = i + 1 < stage.presses.count && stage.presses[i + 1].key == press.key
                let minBeat = again ? Self.shortestRepeat : Self.shortestBeat
                let safeBeat = max(press.beat.isFinite ? press.beat : minBeat, minBeat)
                times.append(t)
                let id = Self.boardKey(press.key)
                ids.append(id)
                switch press.key.place {
                case .zhuyin: zhuyinUsed.insert(id)
                case .key: legendUsed.insert(id)
                }
                changes.append((t + Self.bottomOut, press.shows))
                if let settle = press.settle {
                    let delay = min(Self.settleDelay, safeBeat * 0.8)
                    changes.append((t + delay, settle))
                }
                t += safeBeat
            }
            presses.append(times)
            boards.append(ids)
            ends.append(t)
        }
        stageStart = starts
        stageEnd = ends
        pressTime = presses
        pressBoard = boards
        heldBoard = stages.map { stage in stage.holding.map { Self.boardKey($0) } }
        for case let id? in heldBoard { legendUsed.insert(id) }
        self.zhuyinUsed = zhuyinUsed
        self.legendUsed = legendUsed
        self.changes = changes.sorted { $0.time < $1.time }
        cycle = max(0.1, t + self.tail)
        var clock = 0.0, clockStarts: [Double] = []
        for (s, stage) in stages.enumerated() {
            let safeSpeed = (stage.speed.isFinite && stage.speed > 0) ? stage.speed : 1.0
            clockStarts.append(clock)
            clock += max(0, ends[s] - starts[s]) / safeSpeed
        }
        clockStart = clockStarts
        clockCycle = max(0.1, clock + self.tail)
    }

    private func safeSpeed(stage s: Int) -> Double {
        guard stages.indices.contains(s) else { return 1.0 }
        let sp = stages[s].speed
        return (sp.isFinite && sp > 0) ? sp : 1.0
    }

    func scriptTime(clock raw: Double) -> Double {
        guard !stages.isEmpty else { return 0 }
        let c = Self.wrap(raw, clockCycle)
        for s in stages.indices.reversed() where c >= clockStart[s] {
            let sp = safeSpeed(stage: s)
            let t = stageStart[s] + (c - clockStart[s]) * sp
            return t < stageEnd[s] ? t : stageEnd[s] + (c - clockStart[s] - (stageEnd[s] - stageStart[s]) / sp)
        }
        return 0
    }

    func clockStart(ofStage s: Int, reduceMotion: Bool) -> Double {
        guard !stages.isEmpty else { return 0 }
        let clamped = min(max(s, 0), stages.count - 1)
        return reduceMotion ? Double(clamped) * Self.stillSeconds : clockStart[clamped]
    }

    static func boardKey(_ key: DemoKey) -> String {
        switch key.place {
        case .key(let id):
            return DemoKeyboard.key(id) != nil ? id : Self.restKey
        case .zhuyin(let symbol):
            return DemoKeyboard.key(typing: symbol)?.id ?? Self.restKey
        }
    }

    var stillCycle: Double { max(Self.stillSeconds, Double(stages.count) * Self.stillSeconds) }

    func moment(at raw: Double, reduceMotion: Bool) -> DemoMoment {
        reduceMotion ? still(at: raw) : moving(at: raw)
    }

    func moment(at raw: Double, stage s: Int, reduceMotion: Bool) -> DemoMoment {
        guard !stages.isEmpty else { return emptyMoment() }
        let clamped = min(max(s, 0), stages.count - 1)
        if reduceMotion {
            return still(at: Double(clamped) * Self.stillSeconds)
        }
        let stageDuration = (stageEnd[clamped] - stageStart[clamped]) / safeSpeed(stage: clamped)
        let extra = clamped == stages.count - 1 ? tail : 0
        let local = Self.wrap(raw, max(0.1, stageDuration + extra))
        return moving(at: clockStart[clamped] + local)
    }

    static func wrap(_ t: Double, _ period: Double) -> Double {
        guard t.isFinite, period.isFinite, period > 0 else { return 0 }
        let r = t - floor(t / period) * period
        return r.isFinite ? r : 0
    }
    static func clamp(_ x: Double) -> Double {
        guard x.isFinite else { return 0 }
        return min(1, max(0, x))
    }
    static func ease(_ x: Double) -> Double { let x = clamp(x); return x * x * (3 - 2 * x) }

    static func lerp(_ a: CGPoint, _ b: CGPoint, _ e: Double) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e)
    }

    static func pressDepth(_ dt: Double) -> Double {
        if dt < 0 || dt >= keyUp { return 0 }
        if dt < bottomOut { return ease(dt / bottomOut) }
        if dt < keyHeld { return 1 }
        return 1 - ease((dt - keyHeld) / (keyUp - keyHeld))
    }

    func holdDepth(_ t: Double, stage s: Int) -> Double {
        let down = stageStart[s] + Self.holdDown, up = stageEnd[s] - Self.holdUp
        return min(Self.ease((t - down) / 0.08), 1 - Self.ease((t - up) / 0.1))
    }

    func toastAt(_ t: Double) -> (String?, Double) {
        var found: (String?, Double) = (nil, 0)
        for (s, stage) in stages.enumerated() {
            for (i, press) in stage.presses.enumerated() {
                guard let text = press.toast else { continue }
                let dt = t - (pressTime[s][i] + Self.bottomOut)
                guard dt >= 0, dt < Self.toastShown + Self.toastFade else { continue }
                found = (text, dt < Self.toastShown ? 1 : 1 - (dt - Self.toastShown) / Self.toastFade)
            }
        }
        return found
    }

    func pressingFinger(at t: Double) -> (CGPoint, Double) {
        var point = DemoKeyboard.touchPoint(Self.restKey), lift = 1.0
        var last: (id: String, at: Double)? = nil
        outer: for (s, ids) in pressBoard.enumerated() {
            for (i, id) in ids.enumerated() {
                let pressAt = pressTime[s][i], target = DemoKeyboard.touchPoint(id)
                let arrive = pressAt - Self.approach, leave = arrive - Self.travel
                let stays = last.map { $0.id == id && pressAt - $0.at < Self.shortestBeat } ?? false
                last = (id, pressAt)
                if stays {
                    if t < pressAt { break outer }
                } else if t < leave {
                    break outer
                } else if t < arrive {
                    let x = (t - leave) / Self.travel
                    point = Self.lerp(point, target, Self.ease(x))
                    lift = 1 + 1.2 * sin(.pi * x)
                    break outer
                }
                point = target
                lift = 1 - Self.pressDepth(t - pressAt)
            }
        }
        return (point, lift)
    }

    func holdingFinger(at t: Double) -> DemoHand? {
        for (s, held) in heldBoard.enumerated() {
            guard let held else { continue }
            let target = DemoKeyboard.touchPoint(held)
            let away = CGPoint(x: target.x - 24, y: target.y + 34)
            let in0 = stageStart[s] + 0.05, in1 = stageStart[s] + Self.holdDown - 0.15
            let out0 = stageEnd[s] - Self.holdUp + 0.15, out1 = out0 + 0.5
            guard t >= in0, t < out1 else { continue }
            var point = target, opacity = 1.0
            if t < in1 {
                let x = (t - in0) / (in1 - in0)
                point = Self.lerp(away, target, Self.ease(x))
                opacity = Self.ease(x / 0.6)
            } else if t >= out0 {
                let x = (t - out0) / (out1 - out0)
                point = Self.lerp(target, away, Self.ease(x))
                opacity = 1 - Self.ease((x - 0.3) / 0.7)
            }
            return DemoHand(point: point, lift: 1 - holdDepth(t, stage: s), opacity: opacity)
        }
        return nil
    }

    private func emptyMoment() -> DemoMoment {
        DemoMoment(stage: 0, caption: "", keys: [], depth: [], heldKeycap: nil,
                   board: [:], rightHand: nil, leftHand: nil, ripples: [], heldBoardKey: nil, holdTag: 0,
                   scene: start, previous: start, sinceChange: .infinity,
                   caretOn: true, textOpacity: 1, panelOpacity: 1, toast: nil, toastOpacity: 0)
    }

    func moving(at raw: Double) -> DemoMoment {
        guard !stages.isEmpty else { return emptyMoment() }
        let t = scriptTime(clock: raw)
        var scene = start, previous = start, changedAt = -Double.infinity, lastKey = 0.0
        for change in changes where change.time <= t {
            previous = scene; scene = change.scene; changedAt = change.time
        }
        for times in pressTime { for at in times where at <= t { lastKey = at } }
        let inTail = t >= (stageEnd.last ?? 0)
        let s = inTail ? stages.count - 1 : (stageStart.lastIndex(where: { $0 <= t }) ?? 0)
        let stage = stages[s]
        var caption = stage.summary
        for (i, press) in stage.presses.enumerated() where pressTime[s][i] <= t { caption = press.caption ?? caption }

        let keys = stage.keys
        let depth = keys.map { key -> Double in
            var d = 0.0
            for (i, press) in stage.presses.enumerated() where press.key == key {
                d = max(d, Self.pressDepth(t - pressTime[s][i]))
            }
            if key == stage.holding { d = max(d, holdDepth(t, stage: s)) }
            return d
        }

        var board: [String: Double] = [:], ripples: [DemoRipple] = []
        for (n, ids) in pressBoard.enumerated() {
            for (i, id) in ids.enumerated() {
                let at = pressTime[n][i], d = Self.pressDepth(t - at)
                if d > 0 { board[id] = max(board[id] ?? 0, d) }
                let p = (t - at - Self.bottomOut) / Self.rippleSeconds
                if p >= 0, p < 1 { ripples.append(DemoRipple(frame: DemoKeyboard.frame(id), progress: p)) }
            }
        }
        var heldKey: String? = nil, holdTag = 0.0
        for (n, held) in heldBoard.enumerated() {
            guard let held else { continue }
            let d = holdDepth(t, stage: n)
            if d > 0 { board[held] = max(board[held] ?? 0, d); heldKey = held; holdTag = d }
            let p = (t - stageStart[n] - Self.holdDown - Self.bottomOut) / Self.rippleSeconds
            if p >= 0, p < 1 { ripples.append(DemoRipple(frame: DemoKeyboard.frame(held), progress: p)) }
        }

        let tailTime = t - (stageEnd.last ?? 0)
        let textOpacity = inTail ? 1 - Self.ease((tailTime - 0.2) / 0.5) : 1
        let panelIn = Self.ease(t / 0.3)
        let panelOut = inTail ? 1 - Self.ease((tailTime - (tail - 0.45)) / 0.35) : 1
        let panelOpacity = min(panelIn, panelOut)
        let sinceKey = t - lastKey
        let caretOn = sinceKey < 0.5 || Self.wrap(sinceKey - 0.5, 1.06) >= 0.53
        let (toast, toastOpacity) = toastAt(t)
        let (fingerAt, fingerLift) = pressingFinger(at: t)
        var left = holdingFinger(at: t)
        left?.opacity *= panelOpacity
        return DemoMoment(stage: s,
                          caption: caption, keys: keys, depth: depth, heldKeycap: stage.holding,
                          board: board,
                          rightHand: DemoHand(point: fingerAt, lift: fingerLift, opacity: panelOpacity),
                          leftHand: left, ripples: ripples, heldBoardKey: heldKey, holdTag: holdTag,
                          scene: scene, previous: previous, sinceChange: t - changedAt,
                          caretOn: caretOn, textOpacity: textOpacity, panelOpacity: panelOpacity,
                          toast: toast, toastOpacity: toastOpacity)
    }

    func still(at raw: Double) -> DemoMoment {
        guard !stages.isEmpty else { return emptyMoment() }
        let wrapped = Self.wrap(raw, stillCycle)
        let ratio = Self.stillSeconds > 0 ? wrapped / Self.stillSeconds : 0
        let rawIndex = ratio.isFinite ? Int(ratio.rounded(.down)) : 0
        let s = min(max(0, rawIndex), stages.count - 1)
        let stage = stages[s]
        let shown = stage.presses.lastIndex(where: { $0.still }) ?? (stage.presses.count - 1)
        var scene = start
        for (n, earlier) in stages.enumerated() where n < s {
            if let last = earlier.presses.last { scene = last.settle ?? last.shows }
        }
        if shown >= 0, shown < stage.presses.count { scene = stage.presses[shown].shows }
        let toast = stage.presses.prefix(max(0, shown + 1)).last(where: { $0.toast != nil })?.toast
        var board: [String: Double] = [:]
        for id in pressBoard[s] { board[id] = 1 }
        if let held = heldBoard[s] { board[held] = 1 }
        let right = (shown >= 0 && shown < pressBoard[s].count)
            ? DemoHand(point: DemoKeyboard.touchPoint(pressBoard[s][shown]), lift: 0, opacity: 1) : nil
        let left = heldBoard[s].map { DemoHand(point: DemoKeyboard.touchPoint($0), lift: 0, opacity: 1) }
        return DemoMoment(stage: s, caption: stage.summary, keys: stage.keys,
                          depth: stage.keys.map { _ in 1 }, heldKeycap: stage.holding,
                          board: board, rightHand: right, leftHand: left, ripples: [],
                          heldBoardKey: heldBoard[s], holdTag: heldBoard[s] == nil ? 0 : 1,
                          scene: scene, previous: scene, sinceChange: .infinity,
                          caretOn: true, textOpacity: 1, panelOpacity: 1,
                          toast: toast, toastOpacity: toast == nil ? 0 : 1)
    }
}
