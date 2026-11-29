import AppKit
import Foundation
import ObjectiveC
import ZyfixerCore

@objc private protocol AppleCandidateProtocol {
    @objc(surface) var surface: NSString? { get }
    @objc(isExtensionCandidate) var isExtensionCandidate: Bool { get }
    @objc(isEmojiCandidate) var isEmojiCandidate: Bool { get }
}

extension ZhuyinEngineBridge {

    public var visibleCandidates: [String] {
        let allItems = fetchCandidates()
        let filtered = allItems.filter { !$0.isExtensionCandidate }
        let promoted = promoteCurrentSegmentCandidate(filtered)
        return promoted.compactMap { $0.surface as String? }
    }

    private func fetchCandidates() -> [AppleCandidateProtocol] {
        var didReceive: [AppleCandidateProtocol] = []
        let completionBlock: @convention(block) (NSArray?, Bool) -> Void = { candList, _ in
            guard let candList = candList as? [AnyObject] else { return }
            didReceive = candList.map { unsafeBitCast($0, to: AppleCandidateProtocol.self) }
        }
        typealias LoadCandidatesFn = @convention(c) (AnyObject, Selector, UInt, Any) -> Bool
        let selectorCmd = NSSelectorFromString("loadCandidatesWithCapacity:completionHandler:")
        guard let methodImp = appleMethod(rawEngineObject, selectorCmd) else { return [] }
        let invokeFn = unsafeBitCast(methodImp, to: LoadCandidatesFn.self)
        _ = invokeFn(rawEngineObject, selectorCmd, UInt.max, completionBlock)
        return didReceive
    }

    @discardableResult
    public func selectCandidateAt(_ itemIndex: Int) -> String? {
        let candidateList = visibleCandidates
        guard itemIndex >= 0, itemIndex < candidateList.count else { return nil }
        let surface = candidateList[itemIndex]
        return confirmCandidateWithSurface(surface) ? surface : nil
    }

    private func confirmCandidateWithSurface(_ surface: String) -> Bool {
        guard let candObj = fetchCandidates().first(where: { ($0.surface as String?) == surface }) else { return false }
        typealias ConfirmCandidateFn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let selectorCmd = NSSelectorFromString("confirmCandidate:")
        guard let methodImp = appleMethod(rawEngineObject, selectorCmd) else { return false }
        unsafeBitCast(methodImp, to: ConfirmCandidateFn.self)(rawEngineObject, selectorCmd, candObj as AnyObject)
        return true
    }

    private func promoteCurrentSegmentCandidate(_ candList: [AppleCandidateProtocol]) -> [AppleCandidateProtocol] {
        guard let targetWord = currentSegmentDisplay, !targetWord.isEmpty, !candList.isEmpty else { return candList }
        guard let foundIdx = candList.firstIndex(where: { ($0.surface as String?) == targetWord }) else { return candList }
        let scalarCount = targetWord.unicodeScalars.count
        var insertPos = 0
        for (itemIndex, candidateItem) in candList.enumerated() {
            let surface = (candidateItem.surface as String?) ?? ""
            if surface.unicodeScalars.count != scalarCount { insertPos += 1; continue }
            if candidateItem.isEmojiCandidate { insertPos += 1; continue }
            if insertPos >= foundIdx { return candList }
            _ = itemIndex
            var reordered = candList
            let candObj = reordered.remove(at: foundIdx)
            reordered.insert(candObj, at: insertPos)
            return reordered
        }
        return candList
    }
}

enum CandidatePageLayout {

    static let maxItemsPerBar = 9

    private static func fixedHorizontalPadding(_ fontSizeVal: Int) -> CGFloat {
        return CGFloat(fontSizeVal).rounded(.up) + 8
    }

    private static let singleCJKCharWidth: [Int: CGFloat] = [
        10: 10, 12: 12, 14: 14, 15: 15, 16: 17, 18: 19, 24: 24, 36: 37,
    ]

    private static let singleEmojiWidth: [Int: CGFloat] = [
        10: 13, 12: 16, 14: 19, 15: 20, 16: 21, 18: 22, 24: 25, 36: 37,
    ]

    static var currentCandidateFontSize: Int {
        let prefsVal = UserDefaults(suiteName: "com.apple.inputmethod.CoreChineseEngineFramework")
        let rawValue = Int((prefsVal?.float(forKey: "FontSize") ?? 0).rounded())
        return rawValue > 0 ? rawValue : 16
    }

    private static func itemWidth(_ textVal: String, fontSizeVal: Int, uiFont: NSFont) -> CGFloat {
        return ceilToPixel(fixedHorizontalPadding(fontSizeVal) + textWidth(textVal, fontSizeVal: fontSizeVal, uiFont: uiFont))
    }

    private static func textWidth(_ textVal: String, fontSizeVal: Int, uiFont: NSFont) -> CGFloat {
        let scalarVal = Array(textVal.unicodeScalars)
        if scalarVal.count == 1 {
            if isCJKIdeograph(scalarVal[0]), let fixedVal = singleCJKCharWidth[fontSizeVal] { return fixedVal }
            if scalarVal[0].properties.isEmoji, let fixedVal = singleEmojiWidth[fontSizeVal] { return fixedVal }
        }
        return (textVal as NSString).size(withAttributes: [.font: uiFont]).width
    }

    static func collapsedWidth(_ textVal: String, fontSizeVal: Int) -> CGFloat {
        itemWidth(textVal, fontSizeVal: fontSizeVal, uiFont: NSFont.systemFont(ofSize: CGFloat(fontSizeVal)))
    }

    static func widthBeforeExpand(_ textVal: String, fontSizeVal: Int) -> CGFloat {
        let uiFont = NSFont.systemFont(ofSize: CGFloat(fontSizeVal))
        let leftSide = CGFloat(fontSizeVal).rounded(.up)
        let right = (leftSide * 0.5).rounded(.down)
        return ceilToPixel(leftSide + textWidth(textVal, fontSizeVal: fontSizeVal, uiFont: uiFont) + right)
    }

    static func ceilToPixel(_ widthVal: CGFloat) -> CGFloat {
        let scaleFactor = NSScreen.main?.backingScaleFactor ?? NSScreen.screens.first?.backingScaleFactor ?? 2
        return scaleFactor == 2 ? (widthVal * 2).rounded(.up) * 0.5 : widthVal.rounded(.up)
    }

    private static func isCJKIdeograph(_ u: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FA5).contains(u.value)
    }
}

struct PanelGeometry {
    let candidateList: [String]

    private typealias SingleRow = [(itemIndex: Int, left: CGFloat, right: CGFloat)]
    private let collapsedRow: [SingleRow]
    private let expandedGrid: [SingleRow]

    init?(candidateList: [String], fontSize: CGFloat? = nil) {
        guard !candidateList.isEmpty else { return nil }
        let resolvedFontSize = (fontSize.map { Int($0.rounded()) } ?? 0) > 0
            ? Int((fontSize ?? 0).rounded())
            : CandidatePageLayout.currentCandidateFontSize
        self.candidateList = candidateList
        let widths = candidateList.map { CandidatePageLayout.collapsedWidth($0, fontSizeVal: resolvedFontSize) }
        let rowCapacity = CandidatePageLayout.collapsedWidth("一", fontSizeVal: resolvedFontSize) * CGFloat(CandidatePageLayout.maxItemsPerBar)
        collapsedRow = Self.splitIntoRows(widths.map { min($0, rowCapacity) }, capacityVal: rowCapacity)
        let singleCell = CGFloat(resolvedFontSize) * 3.8125
        let expandedWidths = candidateList.map { textVal -> CGFloat in
            let originalVal = CandidatePageLayout.widthBeforeExpand(textVal, fontSizeVal: resolvedFontSize)
            let roundedVal = CandidatePageLayout.ceilToPixel(singleCell * (originalVal / singleCell).rounded(.up))
            return min(roundedVal, rowCapacity)
        }
        expandedGrid = Self.splitIntoRows(expandedWidths, capacityVal: rowCapacity)
    }

    init?(candidateList: [String], appleLaidOut layout: [String: Any]) {
        guard !candidateList.isEmpty,
              let first = layout["collapsedFirstLine"] as? [[String: Any]],
              let grid = layout["gridLines"] as? [[[String: Any]]],
              let oneLine = layout["isOneLine"] as? Bool,
              (layout["candidateCount"] as? Int) == candidateList.count,
              (layout["duplicateIdentifiers"] as? Int) == 0 else { return nil }
        let count = candidateList.count
        func row(_ cells: [[String: Any]]) -> SingleRow? {
            var r: SingleRow = []
            for c in cells {
                guard let i = c["index"] as? Int, i >= 0, i < count,
                      let left = c["left"] as? Double, let width = c["width"] as? Double else { return nil }
                r.append((i, CGFloat(left), CGFloat(left + width)))
            }
            return r
        }
        guard let firstRow = row(first), !firstRow.isEmpty, firstRow.map(\.itemIndex) == Array(0..<firstRow.count),
              !oneLine || firstRow.count == count else { return nil }
        let gridRows = grid.compactMap(row)
        guard gridRows.count == grid.count, gridRows.flatMap({ $0.map(\.itemIndex) }) == Array(0..<count) else { return nil }
        self.candidateList = candidateList
        let rest: SingleRow = (firstRow.count..<count).map { ($0, 0, 0) }
        collapsedRow = oneLine ? [firstRow] : [firstRow, rest]
        expandedGrid = gridRows
    }

    private static func splitIntoRows(_ widths: [CGFloat], capacityVal: CGFloat) -> [SingleRow] {
        var rowsList: [SingleRow] = []
        var thisRow: SingleRow = []
        var consumedWidth: CGFloat = 0
        for (i, widthVal) in widths.enumerated() {
            if !thisRow.isEmpty && (thisRow.count >= CandidatePageLayout.maxItemsPerBar || capacityVal - consumedWidth < widthVal) {
                rowsList.append(thisRow); thisRow = []; consumedWidth = 0
            }
            thisRow.append((i, consumedWidth, consumedWidth + widthVal))
            consumedWidth += widthVal
        }
        if !thisRow.isEmpty { rowsList.append(thisRow) }
        return rowsList
    }

    var collapsedFirstRow: [Int] { (collapsedRow.first ?? []).map { $0.itemIndex } }
    var expandedRows: [[Int]] { expandedGrid.map { $0.map { $0.itemIndex } } }
    var collapsedFirstRowCount: Int { collapsedRow.first?.count ?? 0 }
}
