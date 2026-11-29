import AppKit
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

public struct FramingDemoView: View {
    let time: Double?
    var lesson: PracticeLesson = .default
    var vertical: Bool? = nil
    var lockedStage: Int? = nil
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var startedAt = Date()

    public static let height: CGFloat = DemoLayout.pictureHeight

    public static func renderPNG(to path: String, time: Double, width: Double = 640, vertical: Bool? = nil) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let size = NSSize(width: width, height: Double(FramingDemoView.height))
        let view = NSHostingView(rootView: FramingDemoView(time: time, vertical: vertical)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.controlActiveState, .key))
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            writeQuietly("畫不出示範圖\n", to: STDERR_FILENO); exit(1)
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            writeQuietly("寫不出示範圖：無法轉成 PNG\n", to: STDERR_FILENO); exit(1)
        }
        do { try png.write(to: URL(fileURLWithPath: path)) }
        catch { writeQuietly("寫不出示範圖：\(error.localizedDescription)\n", to: STDERR_FILENO); exit(1) }
        exit(0)
    }

    public static func schedule(vertical: Bool? = nil) -> String {
        let tl = FramingDemoTimeline.of(vertical: vertical ?? CandidateWindowLayout.isVertical)
        var lines: [String] = [String(format: "cycle=%.2fs", tl.clockCycle)]
        for (s, stage) in tl.stages.enumerated() {
            lines.append(String(format: "[%d] %@ (clock=%.2fs)", s + 1, stage.title, tl.clockStart[s]))
            for (i, press) in stage.presses.enumerated() {
                let t = tl.pressTime[s][i]
                lines.append(String(format: "    t=%.2fs  key=%@  text=「%@」", t, press.key.label, press.shows.text))
            }
        }
        return lines.joined(separator: "\n")
    }

    public init(time: Double? = nil, lesson: PracticeLesson = .default, vertical: Bool? = nil, lockedStage: Int? = nil) {
        self.time = time
        self.lesson = lesson
        self.vertical = vertical
        self.lockedStage = lockedStage
    }

    public var body: some View {
        let timeline = FramingDemoTimeline.of(lesson: lesson, vertical: vertical ?? CandidateWindowLayout.isVertical)
        Group {
            if let time {
                DemoPicture(moment: timeline.moment(at: time, reduceMotion: systemReduceMotion), timeline: timeline)
            } else if systemReduceMotion {
                TimelineView(.periodic(from: startedAt, by: 0.5)) { context in
                    let elapsed = context.date.timeIntervalSince(startedAt)
                    let moment = lockedStage.map { timeline.moment(at: elapsed, stage: $0, reduceMotion: true) }
                        ?? timeline.moment(at: elapsed, reduceMotion: true)
                    DemoPicture(moment: moment, timeline: timeline)
                }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: controlActiveState == .inactive)) { context in
                    let elapsed = context.date.timeIntervalSince(startedAt)
                    let moment = lockedStage.map { timeline.moment(at: elapsed, stage: $0, reduceMotion: false) }
                        ?? timeline.moment(at: elapsed, reduceMotion: false)
                    DemoPicture(moment: moment, timeline: timeline)
                }
            }
        }
        .frame(height: Self.height)
        .onChange(of: lockedStage) { _ in
            startedAt = Date()
        }
        .onChange(of: lesson) { _ in
            startedAt = Date()
        }
        .accessibilityLabel("示範：打錯字時把字挑對，按住 Shift 加 ← 框住那個詞，再連按兩下 Enter，Zyfixer 就記住這個詞。")
    }
}

func isToneMark(_ c: Character) -> Bool {
    guard c.unicodeScalars.count == 1, let firstScalar = c.unicodeScalars.first else { return false }
    return (0x02B0...0x02FF).contains(firstScalar.value)
}

func toneMarkFont(size: CGFloat, weight: Font.Weight) -> NSFont {
    NSFont(name: weight == .regular ? "STHeitiTC-Light" : "STHeitiTC-Medium", size: size) ?? .systemFont(ofSize: size)
}

private let inkDropLock = NSLock()
private var inkDropCache: [String: CGFloat] = [:]

func inkDrop(_ label: String, font: NSFont) -> CGFloat {
    let key = "\(label)\u{1}\(font.fontName)\u{1}\(font.pointSize)"
    inkDropLock.lock()
    if let cached = inkDropCache[key] {
        inkDropLock.unlock()
        return cached
    }
    inkDropLock.unlock()
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: [.font: font]))
    let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
    let value: CGFloat = (!ink.isNull && !ink.isEmpty) ? (ink.midY - (ascent - descent) / 2) : 0
    inkDropLock.lock()
    inkDropCache[key] = value
    inkDropLock.unlock()
    return value
}

func demoText(_ string: String, size: CGFloat, weight: Font.Weight = .regular) -> Text {
    var result = Text(verbatim: "")
    var run = "", runIsTone = false
    func flush() {
        guard !run.isEmpty else { return }
        let font = runIsTone ? Font(toneMarkFont(size: size, weight: weight) as CTFont) : Font.system(size: size, weight: weight)
        result = result + Text(verbatim: run).font(font)
        run = ""
    }
    for c in string {
        if isToneMark(c) != runIsTone { flush(); runIsTone.toggle() }
        run.append(c)
    }
    flush()
    return result
}

enum DemoLayout {
    static let cell: CGFloat = 21
    static let textSize: CGFloat = 18
    static let inset: CGFloat = 10
    static let toastHeight: CGFloat = 24
    static let fieldHeight: CGFloat = 28
    static let menuRow: CGFloat = 14
    static let menuRows = 8
    static let menuPad: CGFloat = 3
    static let candidateSize: CGFloat = 12.5
    static let columnGap: CGFloat = 24
    static var menuTop: CGFloat { fieldHeight + 2 }
    static var toastTop: CGFloat { fieldHeight + 14 }
    static var screenHeight: CGFloat { menuTop + CGFloat(menuRows) * menuRow + menuPad * 2 }
    static var pictureHeight: CGFloat {
        (18 + max(screenHeight + 26, DemoKeyboard.size.height + 26)).rounded(.up)
    }
}

struct DemoPicture: View {
    let moment: DemoMoment
    let timeline: FramingDemoTimeline

    var body: some View {
        HStack(alignment: .top, spacing: DemoLayout.columnGap) {
            VStack(alignment: .leading, spacing: 10) {
                demoText(moment.caption, size: 13.5, weight: .semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(height: 20, alignment: .leading)
                    .opacity(moment.panelOpacity)

                ZStack(alignment: .topLeading) {
                    DemoScreen(moment: moment)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    let menuVisible = moment.scene.menu != nil
                        || (moment.previous.menu != nil && moment.sinceChange < FramingDemoTimeline.menuFade)
                    if !menuVisible && (moment.toast == nil || moment.toastOpacity <= 0.01) {
                        ModernActiveKeysStrip(moment: moment)
                            .offset(y: DemoLayout.fieldHeight + 18)
                            .opacity(moment.panelOpacity)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                Text("按鍵示範")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(height: 20, alignment: .leading)
                ModernDemoKeyboardView(moment: moment, zhuyinUsed: timeline.zhuyinUsed, legendUsed: timeline.legendUsed)
            }
            .frame(width: DemoKeyboard.size.width, alignment: .leading)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct DemoScreen: View {
    let moment: DemoMoment

    var body: some View {
        ZStack(alignment: .topLeading) {
            DemoField(moment: moment)
                .frame(height: DemoLayout.fieldHeight)
            menu
            if let toast = moment.toast, moment.toastOpacity > 0 {
                DemoToast(text: toast)
                    .opacity(moment.toastOpacity)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .offset(y: DemoLayout.toastTop)
            }
        }
        .frame(height: DemoLayout.screenHeight, alignment: .topLeading)
    }

    var menuState: (DemoMenu, Double, Double)? {
        let now = moment.scene.menu, before = moment.previous.menu
        let since = moment.sinceChange, fade = FramingDemoTimeline.menuFade
        if let now {
            if let before, before.cell == now.cell, before.candidates == now.candidates {
                let e = FramingDemoTimeline.ease(since / FramingDemoTimeline.highlightMove)
                return (now, 1, Double(before.highlighted) + (Double(now.highlighted - before.highlighted)) * e)
            }
            return (now, FramingDemoTimeline.ease(since / fade), Double(now.highlighted))
        }
        if let before, since < fade { return (before, 1 - FramingDemoTimeline.ease(since / fade), Double(before.highlighted)) }
        return nil
    }

    @ViewBuilder private var menu: some View {
        if let state = menuState, !state.0.candidates.isEmpty, state.0.horizontal {
            menuRow(state.0, opacity: state.1, highlight: state.2)
        } else if let state = menuState, !state.0.candidates.isEmpty {
            let (menu, opacity, highlight) = state
            let size = DemoLayout.candidateSize
            let rows = min(DemoLayout.menuRows, menu.candidates.count)
            let top = min(max(0, menu.highlighted - (rows - 1)), menu.candidates.count - rows)
            let longest = menu.candidates.map(\.count).max() ?? 1
            let width = max(44, 24 + size * CGFloat(longest))
            let x = max(0, DemoLayout.inset + CGFloat(menu.cell) * DemoLayout.cell + DemoLayout.cell / 2 - 21 - size / 2)
            let bar = RoundedRectangle(cornerRadius: 4, style: .continuous)
                .frame(height: DemoLayout.menuRow)
                .offset(y: CGFloat(min(Double(rows - 1), max(0, highlight - Double(top)))) * DemoLayout.menuRow)
            ZStack(alignment: .topLeading) {
                bar.foregroundStyle(Color.accentColor)
                menuRows(menu, top: top, rows: rows, number: Color.secondary, candidate: Color.primary)
                menuRows(menu, top: top, rows: rows, number: Color(nsColor: .alternateSelectedControlTextColor),
                         candidate: Color(nsColor: .alternateSelectedControlTextColor))
                    .mask(ZStack(alignment: .topLeading) { Color.clear; bar })
            }
            .frame(width: width)
            .padding(DemoLayout.menuPad)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor)))
            .compositingGroup()
            .shadow(color: Color(nsColor: .shadowColor).opacity(0.16), radius: 3, y: 1)
            .opacity(opacity)
            .offset(x: x, y: DemoLayout.menuTop)
        }
    }

    @ViewBuilder
    func menuRow(_ menu: DemoMenu, opacity: Double, highlight: Double) -> some View {
        let size = DemoLayout.candidateSize, height = DemoLayout.menuRow + 5
        let widths = menu.candidates.map { 21 + size * CGFloat($0.count) }
        if !widths.isEmpty {
            let starts = widths.indices.map { widths[..<$0].reduce(0, +) }
            let safeHighlight = highlight.isFinite ? highlight : 0
            let lower = min(max(Int(safeHighlight.rounded(.down)), 0), widths.count - 1)
            let upper = min(lower + 1, widths.count - 1)
            let part = CGFloat(min(max(safeHighlight - Double(lower), 0), 1))
            let bar = RoundedRectangle(cornerRadius: 4, style: .continuous)
                .frame(width: widths[lower] + (widths[upper] - widths[lower]) * part, height: height)
                .offset(x: starts[lower] + (starts[upper] - starts[lower]) * part)
            ZStack(alignment: .topLeading) {
                bar.foregroundStyle(Color.accentColor)
                menuRowItems(menu, widths: widths, size: size, height: height, number: Color.secondary, candidate: Color.primary)
                menuRowItems(menu, widths: widths, size: size, height: height,
                             number: Color(nsColor: .alternateSelectedControlTextColor),
                             candidate: Color(nsColor: .alternateSelectedControlTextColor))
                    .mask(ZStack(alignment: .topLeading) { Color.clear; bar })
            }
            .frame(width: widths.reduce(0, +), height: height, alignment: .topLeading)
            .padding(DemoLayout.menuPad)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(nsColor: .separatorColor)))
            .compositingGroup()
            .shadow(color: Color(nsColor: .shadowColor).opacity(0.16), radius: 3, y: 1)
            .opacity(opacity)
            .offset(x: 0, y: DemoLayout.menuTop)
        }
    }

    private func menuRowItems(_ menu: DemoMenu, widths: [CGFloat], size: CGFloat, height: CGFloat,
                              number: Color, candidate: Color) -> some View {
        HStack(spacing: 0) {
            ForEach(menu.candidates.indices, id: \.self) { i in
                if i < widths.count {
                    HStack(spacing: 3) {
                        Text("\(i + 1)").font(.system(size: 9).monospacedDigit()).foregroundStyle(number).frame(width: 8)
                        demoText(menu.candidates[i], size: size).foregroundStyle(candidate).lineLimit(1).fixedSize()
                    }
                    .frame(width: widths[i], height: height)
                }
            }
        }
    }

    func menuRows(_ menu: DemoMenu, top: Int, rows: Int, number: Color, candidate: Color) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<max(0, rows), id: \.self) { i in
                if top + i >= 0, top + i < menu.candidates.count {
                    HStack(spacing: 4) {
                        Text("\(top + i + 1)").font(.system(size: 9).monospacedDigit())
                            .foregroundStyle(number)
                            .frame(width: 8)
                        demoText(menu.candidates[top + i], size: DemoLayout.candidateSize)
                            .foregroundStyle(candidate)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .padding(.horizontal, 6)
                    .frame(height: DemoLayout.menuRow, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

struct DemoField: View {
    let moment: DemoMoment

    var body: some View {
        let scene = moment.scene
        let chars = Array(scene.text)
        let cell = DemoLayout.cell, x0 = DemoLayout.inset, mid = DemoLayout.fieldHeight / 2
        let field = RoundedRectangle(cornerRadius: 6, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            let framed = framedCells
            if framed > 0 {
                Rectangle().fill(Color(nsColor: .selectedTextBackgroundColor))
                    .frame(width: CGFloat(framed) * cell, height: 22)
                    .offset(x: x0 + (CGFloat(scene.caret) - CGFloat(framed)) * cell, y: mid - 11)
            }
            HStack(spacing: 0) {
                ForEach(0..<chars.count, id: \.self) { i in
                    demoText(String(chars[i]), size: DemoLayout.textSize)
                        .foregroundStyle(Color.primary)
                        .frame(width: cell, height: DemoLayout.fieldHeight)
                }
            }
            .offset(x: x0)
            if !scene.sent, !chars.isEmpty {
                Rectangle().fill(Color.primary.opacity(0.75))
                    .frame(width: CGFloat(chars.count) * cell - 2, height: 1)
                    .offset(x: x0 + 1, y: mid + 11)
                if let menu = scene.menu {
                    Rectangle().fill(Color.primary)
                        .frame(width: cell - 3, height: 2)
                        .offset(x: x0 + CGFloat(menu.cell) * cell + 1.5, y: mid + 10.5)
                }
            }
            if scene.framed == 0, moment.caretOn {
                Rectangle().fill(Color.primary)
                    .frame(width: 1.5, height: 19)
                    .offset(x: x0 + CGFloat(scene.caret) * cell - 0.75, y: mid - 9.5)
            }
        }
        .opacity(moment.textOpacity)
        .background(field.fill(Color(nsColor: .textBackgroundColor)))
        .overlay(field.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
    }

    var framedCells: Double {
        let now = Double(moment.scene.framed), before = Double(moment.previous.framed)
        guard !moment.scene.sent, moment.previous.text == moment.scene.text, before != now else { return now }
        return before + (now - before) * FramingDemoTimeline.ease(moment.sinceChange / FramingDemoTimeline.framingGrow)
    }
}

struct DemoToast: View {
    let text: String
    var body: some View {
        demoText(text, size: 12, weight: .semibold)
            .foregroundStyle(Color.white)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: DemoLayout.toastHeight)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(white: 0.14).opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12))
            )
            .compositingGroup()
            .shadow(color: Color.black.opacity(0.18), radius: 5, y: 2)
    }
}

struct ModernActiveKeysStrip: View {
    let moment: DemoMoment

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<moment.keys.count, id: \.self) { i in
                keyPill(at: i)
            }
        }
    }

    @ViewBuilder
    func keyPill(at i: Int) -> some View {
        let key = moment.keys[i]
        let depth = i < moment.depth.count ? moment.depth[i] : 0
        let active = depth > 0.15
        let single = key.label.count == 1
        let isTone = single && (key.label.first.map(isToneMark) ?? false)
        let nsFont: NSFont = isTone
            ? toneMarkFont(size: 18, weight: .medium)
            : .systemFont(ofSize: single ? 13.5 : 11.5, weight: .semibold)
        let drop = single ? inkDrop(key.label, font: nsFont) : 0
        let bgColor: Color = active ? Color.accentColor : Color.primary.opacity(0.055)
        let strokeColor: Color = active ? Color.clear : Color.black.opacity(0.08)

        Text(verbatim: key.label)
            .font(Font(nsFont as CTFont))
            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.75))
            .offset(y: drop)
            .padding(.horizontal, single ? 0 : 9)
            .frame(minWidth: single ? 28 : 44, minHeight: 28, maxHeight: 28)
            .background(RoundedRectangle(cornerRadius: 6.5, style: .continuous).fill(bgColor))
            .overlay(RoundedRectangle(cornerRadius: 6.5, style: .continuous).strokeBorder(strokeColor, lineWidth: 0.5))

        if key == moment.heldKeycap {
            Text("+")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

struct ModernDemoKeyboardView: View {
    let moment: DemoMoment
    let zhuyinUsed: Set<String>
    let legendUsed: Set<String>

    var body: some View {
        ZStack(alignment: .topLeading) {
            ModernDemoKeyboardBase(zhuyinUsed: zhuyinUsed, legendUsed: legendUsed).equatable()
            ForEach(moment.board.keys.sorted(), id: \.self) { id in
                if let key = DemoKeyboard.key(id) {
                    ModernBoardKey(key: key, zhuyinStrong: zhuyinUsed.contains(id), legendStrong: legendUsed.contains(id),
                                   depth: moment.board[id] ?? 0, held: moment.heldBoardKey == id)
                }
            }
            ForEach(0..<moment.ripples.count, id: \.self) { i in
                let ripple = moment.ripples[i], spread = 1 + 4.5 * CGFloat(ripple.progress)
                let ring = ripple.frame.insetBy(dx: -spread, dy: -spread)
                RoundedRectangle(cornerRadius: 4.5 + spread * 0.5, style: .continuous)
                    .stroke(Color.accentColor.opacity(0.55 * (1 - ripple.progress)), lineWidth: 1.5)
                    .frame(width: ring.width, height: ring.height)
                    .offset(x: ring.minX, y: ring.minY)
            }
            if let left = moment.leftHand, left.opacity > 0 {
                DemoFinger(hand: left, leftHand: true)
            }
            if let held = moment.heldBoardKey, moment.holdTag > 0, let key = DemoKeyboard.key(held) {
                Text("按住")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 6)
                    .frame(height: 15)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.accentColor))
                    .fixedSize()
                    .frame(width: key.frame.width, alignment: .leading)
                    .offset(x: key.frame.minX + 1, y: key.frame.minY - 17)
                    .opacity(moment.holdTag * moment.panelOpacity)
            }
            if let right = moment.rightHand, right.opacity > 0 {
                DemoFinger(hand: right, leftHand: false)
            }
        }
        .frame(width: DemoKeyboard.size.width, height: DemoKeyboard.size.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

struct ModernDemoKeyboardBase: View, Equatable {
    let zhuyinUsed: Set<String>
    let legendUsed: Set<String>

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
                )
                .frame(width: DemoKeyboard.size.width, height: DemoKeyboard.size.height)
            ForEach(DemoKeyboard.keys, id: \.id) { key in
                ModernBoardKey(key: key, zhuyinStrong: zhuyinUsed.contains(key.id), legendStrong: legendUsed.contains(key.id),
                               depth: 0, held: false)
            }
        }
    }
}

struct ModernBoardKey: View {
    let key: BoardKey
    let zhuyinStrong: Bool
    let legendStrong: Bool
    let depth: Double
    let held: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4.5, style: .continuous)
        let f = key.frame
        let active = depth > 0.15
        ZStack(alignment: .topLeading) {
            shape.fill(active ? Color.accentColor.opacity(0.18 + 0.82 * depth) : Color.white)
            if !active {
                shape.strokeBorder(Color.black.opacity(0.11), lineWidth: 0.5)
            }
            labels(active: active)
        }
        .scaleEffect(active && !held ? 0.96 : 1.0)
        .frame(width: f.width, height: f.height)
        .offset(x: f.minX, y: f.minY)
    }

    func labelColor(strong: Bool, active: Bool) -> Color {
        if active { return .white }
        return strong ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.32)
    }

    @ViewBuilder private func labels(active: Bool) -> some View {
        let f = key.frame
        if let zhuyin = key.zhuyin {
            let tone = zhuyin.count == 1 && (zhuyin.first.map(isToneMark) ?? false)
            let font: NSFont = tone ? toneMarkFont(size: 13, weight: (zhuyinStrong || active) ? .medium : .regular)
                : .systemFont(ofSize: 10.5, weight: (zhuyinStrong || active) ? .semibold : .regular)
            let drop = inkDrop(zhuyin, font: font)
            let shift: CGFloat = key.legend == nil ? 0 : 2.5
            Text(verbatim: zhuyin).font(Font(font as CTFont))
                .foregroundStyle(labelColor(strong: zhuyinStrong, active: active))
                .offset(x: shift, y: drop + shift * 0.2)
                .frame(width: f.width, height: f.height)
            if let digit = key.legend {
                Text(verbatim: digit).font(.system(size: 7.5, weight: (legendStrong || active) ? .bold : .regular))
                    .foregroundStyle(labelColor(strong: legendStrong, active: active))
                    .padding(.leading, 2.5)
                    .frame(width: f.width, height: f.height * 0.55, alignment: .leading)
            }
        } else if let legend = key.legend {
            let arrow = legend.count == 1
            Text(verbatim: legend)
                .font(.system(size: arrow ? (f.height < DemoKeyboard.keyHeight ? 7 : 9.5) : 8,
                              weight: (legendStrong || active) ? .semibold : .regular))
                .foregroundStyle(labelColor(strong: legendStrong, active: active))
                .padding(.horizontal, 4)
                .frame(width: f.width, height: f.height,
                       alignment: Alignment(horizontal: key.legendAlign, vertical: .center))
        }
    }
}

struct DemoFinger: View {
    let hand: DemoHand
    let leftHand: Bool

    var body: some View {
        let w = DemoFingerSize.width, l = DemoFingerSize.length
        let lift = CGFloat(hand.lift)
        let skin = Color(red: 0.97, green: 0.85, blue: 0.75)
        let edge = Color(red: 0.62, green: 0.45, blue: 0.36)
        let finger = RoundedRectangle(cornerRadius: w / 2, style: .continuous)
        let tipAnchor = UnitPoint(x: 0.5, y: w / 2 / l)
        ZStack(alignment: .top) {
            finger.fill(skin)
            finger.strokeBorder(edge.opacity(0.8), lineWidth: 1)
            RoundedRectangle(cornerRadius: 2.6, style: .continuous)
                .fill(Color.white.opacity(0.7))
                .overlay(RoundedRectangle(cornerRadius: 2.6, style: .continuous).strokeBorder(edge.opacity(0.35), lineWidth: 0.6))
                .frame(width: w * 0.52, height: w * 0.58)
                .offset(y: 2)
            Capsule().fill(edge.opacity(0.3)).frame(width: w * 0.5, height: 0.8).offset(y: w * 1.25)
            Capsule().fill(edge.opacity(0.3)).frame(width: w * 0.4, height: 0.8).offset(y: w * 1.25 + 2.2)
        }
        .frame(width: w, height: l)
        .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.5),
                                     .init(color: .black.opacity(0), location: 1)],
                             startPoint: .top, endPoint: .bottom))
        .shadow(color: Color.black.opacity(0.24 - 0.08 * lift), radius: 0.8 + 1.5 * lift, x: 0, y: 0.8 + 2.5 * lift)
        .scaleEffect(1 + 0.08 * lift, anchor: tipAnchor)
        .rotationEffect(.degrees(leftHand ? 14 : -14), anchor: tipAnchor)
        .offset(x: hand.point.x - w / 2, y: hand.point.y - w / 2)
        .opacity(0.9 * hand.opacity)
        .allowsHitTesting(false)
    }
}

extension FramingDemoView {
    static func widestLayout(lesson: PracticeLesson, vertical: Bool = CandidateWindowLayout.isVertical) -> CGFloat {
        let timeline = FramingDemoTimeline.of(lesson: lesson, vertical: vertical)
        let rows = ([timeline.start] + timeline.changes.map(\.scene)).compactMap(\.menu)
            .filter { $0.horizontal && !$0.candidates.isEmpty }
        var row: CGFloat = 0
        for menu in rows {
            var width: CGFloat = DemoLayout.menuPad * 2
            for candidate in menu.candidates { width += 21 + DemoLayout.candidateSize * CGFloat(candidate.count) }
            row = max(row, width)
        }
        return DemoLayout.columnGap + row + DemoKeyboard.size.width
    }
}

struct FittedFramingDemo: View {
    var lesson: PracticeLesson = .default
    var lockedStage: Int? = nil
    @State private var room: CGFloat = 0

    var body: some View {
        let natural = PracticeLesson.allCases.map { FramingDemoView.widestLayout(lesson: $0) }.max() ?? 0
        let scale = room > 0 ? min(1, room / natural) : 1
        let baseHeight = FramingDemoView.height
        FramingDemoView(time: nil, lesson: lesson, lockedStage: lockedStage)
            .frame(width: scale < 1 ? natural : nil)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: scale < 1 ? room : nil, height: baseHeight * scale, alignment: .topLeading)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .background(GeometryReader { area in
                Color.clear.preference(key: DemoRoomKey.self, value: area.size.width)
            })
            .onPreferenceChange(DemoRoomKey.self) { room = $0 }
    }
}

private struct DemoRoomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
