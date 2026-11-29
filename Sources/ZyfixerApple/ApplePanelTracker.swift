import Foundation
import ZyfixerCore

final class ApplePanelTracker {
    struct Cell: Equatable {
        let candidate: Int
        var hidden: Bool
    }

    private var collapsedLayout: [[Int]]
    private var grid: [[Int]]
    private(set) var candidateCount: Int
    private(set) var isOneLine: Bool
    private var incrementalSearch: Bool

    private(set) var lines: [[Cell]] = []
    private(set) var firstLine = 0
    private(set) var highlight = 0
    private(set) var highlightedLine: Int? = 0
    private(set) var expanded = false
    private(set) var layoutState = 0
    private(set) var windowHidden = false
    private(set) var vertical = false
    static let verticalRows = 9

    var appleChoice: ((_ expected: Int?, _ among: [Int]) -> Int?)?
    var willExpand: (() -> Void)?
    var willCollapse: (() -> Void)?
    private(set) var mismatch: String? {
        didSet { if oldValue == nil, let mismatch { onMismatch?(mismatch) } }
    }
    private(set) var uncertain: String?
    var onMismatch: ((String) -> Void)?
    var notKnownBecause: String? { mismatch ?? uncertain }

    init(collapsedLayout: [[Int]], grid: [[Int]], isOneLine: Bool, candidateCount: Int, incrementalSearch: Bool,
         vertical: Bool = false) {
        self.collapsedLayout = collapsedLayout
        self.grid = grid
        self.isOneLine = isOneLine
        self.candidateCount = candidateCount
        self.incrementalSearch = incrementalSearch
        show(collapsedLayout: collapsedLayout, grid: grid, isOneLine: isOneLine, candidateCount: candidateCount,
             incrementalSearch: incrementalSearch, expanded: false, firstIsHighlightedObject: false, vertical: vertical)
    }

    func show(collapsedLayout: [[Int]], grid: [[Int]], isOneLine: Bool, candidateCount: Int, incrementalSearch: Bool,
              expanded: Bool, firstIsHighlightedObject: Bool, vertical: Bool = false) {
        self.vertical = vertical
        if vertical {
            self.candidateCount = candidateCount
            windowHidden = false
            self.expanded = false
            layoutState = 0
            lines = []
            highlight = 0
            highlightedLine = 0
            if !firstIsHighlightedObject {
                mismatch = nil
                uncertain = nil
            }
            firstLine = 0
            return
        }
        self.collapsedLayout = collapsedLayout
        self.grid = grid
        self.isOneLine = isOneLine
        self.candidateCount = candidateCount
        self.incrementalSearch = incrementalSearch
        windowHidden = false
        self.expanded = expanded
        layoutState = expanded ? 2 : 0
        lines = Self.cells(expanded ? grid : collapsedLayout)
        firstLine = 0
        highlight = 0
        if !firstIsHighlightedObject {
            mismatch = nil
            uncertain = nil
            recompute()
        }
        firstLine = 0
    }

    func hide() {
        windowHidden = true
        expanded = false
    }

    func moveForward() {
        if vertical { verticalNext(); return }
        let next = highlight + 1
        guard contains(next) else { return }
        guard takeAppleChoice(expected: next, among: [], required: true) else { return }
        let line = highlightedLine ?? Int.max
        if !expanded && !isOneLine && line != 0 { expand() }
        if line >= firstLine + 4 { scroll(line == Int.max ? Int.max : max(line - 4, 0)) }
    }

    func moveBackward() {
        if vertical { verticalPrevious(); return }
        if highlight == 0 {
            if !isOneLine && expanded { collapse() }
            return
        }
        guard takeAppleChoice(expected: highlight - 1, among: [], required: true) else { return }
        if let line = highlightedLine, line <= firstLine { scroll(max(line, 1) - 1) }
    }

    func moveDown() {
        if vertical { verticalNext(); return }
        if !isOneLine && !expanded { expand(); return }
        let row = lineOf(highlight)
        if row < lines.count - 1 {
            _ = takeAppleChoice(expected: nil, among: lines[row + 1].map(\.candidate), required: true)
        }
        let line = lineOf(highlight)
        if line >= firstLine + 4 { scroll(line == Int.max ? Int.max : max(line - 4, 0)) }
        else if line < firstLine { scroll(line) }
    }

    func moveUp() {
        if vertical { verticalPrevious(); return }
        let empty = candidateCount == 0
        if expanded {
            if lineOf(highlight) == 0 || empty {
                if firstLine != 0 { scroll(0) }
                collapse()
            }
        } else if incrementalSearch && !isOneLine {
            expand()
        }
        let row = lineOf(highlight)
        if !empty && row != 0 && row != Int.max {
            _ = takeAppleChoice(expected: nil, among: lines[row - 1].map(\.candidate), required: false)
        }
        let line = lineOf(highlight)
        if line > firstLine {
            if firstLine + 5 < line { scroll(min(line, lines.count - 5)) }
        } else {
            scroll(max(line, 1) - 1)
        }
    }

    func pageDown() {
        if vertical { verticalPageDown(); return }
        if !isOneLine && !expanded { expand(); return }
        let count = lines.count
        if 5 > count {
            let row = lineOf(highlight)
            if 5 > row { for _ in 0..<(5 - row) { moveDown() } }
            return
        }
        let row = lineOf(highlight)
        let offset = row == Int.max ? Int.max : row - firstLine
        for _ in 0..<5 { moveDown() }
        if 0 <= offset && offset < 5 { scroll(min(lineOf(highlight) - offset, count - 5)) }
    }

    func pageUp() {
        if vertical { verticalPageUp(); return }
        if expanded && lineOf(highlight) == 0 {
            if firstLine != 0 { scroll(0) }
            collapse()
            return
        }
        let row = lineOf(highlight)
        if 5 > row {
            if row < 1 { return }
            for _ in 0..<row { moveUp() }
            return
        }
        let offset = row == Int.max ? Int.max : row - firstLine
        for _ in 0..<5 { moveUp() }
        if 0 <= offset && offset < 5 { scroll(max(lineOf(highlight) - offset, 0)) }
    }

    func candidateForNumberKey(_ k: Int) -> Int? {
        if vertical { return k >= 1 && k <= cellsInHighlightedLine ? firstLine + k - 1 : nil }
        guard let line = highlightedLine, line < lines.count, k >= 1, k <= lines[line].count else { return nil }
        return lines[line][k - 1].candidate
    }

    var cellsInHighlightedLine: Int {
        if vertical { return max(0, min(Self.verticalRows, candidateCount - firstLine)) }
        guard let line = highlightedLine, line < lines.count else { return 0 }
        return lines[line].count
    }

    var visibleLines: [Int] {
        windowHidden ? [] : (firstLine..<(firstLine + 6)).filter { $0 >= 0 && $0 < lines.count }
    }

    func highlightChangedWithoutKey(to candidate: Int) {
        select(candidate)
        if uncertain == nil {
            uncertain = "蘋果的選字視窗沒有按鍵就換了反白（應該是滑鼠點的），滑鼠捲動看不到，之後反白在第幾行我們不確定"
        }
    }

    func expandedByEngine() { if !vertical { expand() } }

    func noteMismatch(_ reason: String) {
        if mismatch == nil { mismatch = reason }
    }

    private func takeAppleChoice(expected: Int?, among: [Int], required: Bool) -> Bool {
        guard let chosen = appleChoice?(expected, among) else {
            if required { noteMismatch("照規則蘋果這一步該換反白，但紀錄裡蘋果沒有換（或換到我們這一排找不到的字）") }
            return false
        }
        if let expected, chosen != expected {
            noteMismatch("照規則蘋果該反白第 \(expected + 1) 個，紀錄裡蘋果反白的是第 \(chosen + 1) 個")
        }
        select(chosen)
        return true
    }

    private func select(_ candidate: Int) {
        if candidate == highlight { return }
        highlight = candidate
        if !vertical { recompute() }
    }

    private func verticalNext() {
        guard highlight + 1 < candidateCount else { return }
        guard takeAppleChoice(expected: highlight + 1, among: [], required: true) else { return }
        if highlight > firstLine + Self.verticalRows - 1 { firstLine = highlight - (Self.verticalRows - 1) }
    }

    private func verticalPrevious() {
        guard highlight > 0 else { return }
        guard takeAppleChoice(expected: highlight - 1, among: [], required: true) else { return }
        if highlight <= firstLine { firstLine = max(highlight - 1, 0) }
    }

    private func verticalPageDown() {
        let target = firstLine + Self.verticalRows
        let next = target < candidateCount - 1 ? target : candidateCount - 1
        if next != highlight, next >= 0 {
            guard takeAppleChoice(expected: next, among: [], required: true) else { return }
        }
        if target < candidateCount - 1 { firstLine = target }
    }

    private func verticalPageUp() {
        let offset = highlight - firstLine
        let previous = max(highlight - Self.verticalRows, 0)
        if previous != highlight {
            guard takeAppleChoice(expected: previous, among: [], required: true) else { return }
        }
        if offset < Self.verticalRows { firstLine = max(firstLine - Self.verticalRows, 0) }
    }

    private func recompute() {
        for line in visibleLines where lines[line].contains(where: { $0.candidate == highlight && !$0.hidden }) {
            highlightedLine = line
            return
        }
        highlightedLine = nil
    }

    private func scroll(_ line: Int) {
        firstLine = line >= lines.count ? candidateCount - 1 : line
    }

    private func expand() {
        guard !expanded else { return }
        willExpand?()
        if layoutState == 0 {
            let firstGridLine = Set(grid.first ?? [])
            lines = [(collapsedLayout.first ?? []).map { Cell(candidate: $0, hidden: !firstGridLine.contains($0)) }]
                + Self.cells(Array(grid.dropFirst()))
            firstLine = 0
        } else if layoutState == 1, !lines.isEmpty {
            let onLine1 = Set(lines.count > 1 ? lines[1].map(\.candidate) : [])
            lines[0] = lines[0].map { Cell(candidate: $0.candidate, hidden: onLine1.contains($0.candidate)) }
        }
        expanded = true
        layoutState = 2
        recompute()
    }

    private func collapse() {
        willCollapse?()
        if expanded {
            layoutState = 1
            let fresh = Self.cells([collapsedLayout.first ?? []])
            if lines.isEmpty { lines = fresh } else { lines[0] = fresh[0] }
            expanded = false
        }
        recompute()
    }

    private func lineOf(_ candidate: Int) -> Int {
        lines.lastIndex(where: { $0.contains { $0.candidate == candidate } }) ?? Int.max
    }

    private func contains(_ candidate: Int) -> Bool {
        lines.contains { $0.contains { $0.candidate == candidate } }
    }

    private static func cells(_ layout: [[Int]]) -> [[Cell]] {
        layout.map { $0.map { Cell(candidate: $0, hidden: false) } }
    }
}
