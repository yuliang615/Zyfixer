import Cocoa
import ZyfixerFakes
import ZyfixerCore

public extension MirrorZhuyinController {

    enum MenuCommandOutcome {
        case applied(tag: Int, title: String, possible: [String])
        case undetermined(reason: String, possible: [String])
    }

    func appleMenuItems(options: UInt) -> [NSMenuItem] {
        guard let cls = NSClassFromString("CIMMenuController") as? NSObject.Type else { return [] }
        let sharedSel = NSSelectorFromString("sharedMenuControllerWithDataSource:")
        guard cls.responds(to: sharedSel),
              let menuController = cls.perform(sharedSel, with: controllerObj)?.takeUnretainedValue() as? NSObject else { return [] }
        _ = menuController.perform(NSSelectorFromString("setDataSource:"), with: controllerObj)
        controllerObj.menuOptions = options
        guard let menu = menuController.perform(NSSelectorFromString("menu"))?.takeUnretainedValue() as? NSMenu else { return [] }
        return menu.items.filter { !$0.isSeparatorItem }
    }

    func menuOptions(expanded: Bool) -> UInt {
        var options: UInt = 0
        if candidatePanel.panelType & ~1 == 2 { options |= 0x4 }
        if candidatePanel.visible { options |= 0x2 }
        if expanded { options |= 0x8 }
        let learnedSel = NSSelectorFromString("isLearningDictionaryCandidate")
        if let focused = candidatePanel.focusedCandidate as? NSObject, focused.responds(to: learnedSel),
           (focused.value(forKey: "isLearningDictionaryCandidate") as? Bool) == true { options |= 0x10 }
        if upperEngine.responds(to: NSSelectorFromString("supportsSubstitutionCandidates")),
           (upperEngine.value(forKey: "supportsSubstitutionCandidates") as? Bool) == true { options |= 0x20 }
        return options
    }

    enum MenuEffect: Hashable {
        case tab(String)
        case nothing
        case notRun(String, preview: PreviewOutcome)
    }

    enum PreviewOutcome: Hashable {
        case always
        case never
        case unknown
    }

    func zhTitle(_ item: NSMenuItem) -> String {
        switch item.tag {
        case 201: return "選取下一個候選字排序模式"
        case 202: return "選取上一個候選字排序模式"
        case 103: return "顯示拆字候選字"
        case 301: return "清除所選的記憶字詞"
        case 101: return "顯示表情與標點符號"
        case 203: return "選取上一個聲調"
        case 204: return "選取下一個聲調"
        case 401: return "尋找輸入碼"
        case 402: return "輸入筆畫順序"
        case 403: return "將文字轉換為繁體中文"
        case 404: return "將文字轉換為簡體中文"
        case 405: return "轉換成全寬文字"
        case 406: return "轉換成半寬文字"
        case 407: return "顯示替代候選字"
        case 501: return "使用半形標點符號"
        case 601: return "輔助說明"
        default: return "編號 \(item.tag) 的選單項目"
        }
    }

    func menuEffect(of item: NSMenuItem, startTab: Int) -> MenuEffect {
        let modes = candidatePanel.sortingModes ?? []
        switch item.tag {
        case 201, 202:
            guard !modes.isEmpty else { return .nothing }
            let i: Int
            if startTab == NSNotFound || startTab >= modes.count { i = 0 }
            else if item.tag == 201 { i = startTab + 1 >= modes.count ? 0 : startTab + 1 }
            else { i = startTab == 0 ? modes.count - 1 : startTab - 1 }
            return .tab("\(modes[i])")
        case 103:
            if candidatePanel.panelType == 2 && !appleWindowIsExpandable() { return .nothing }
            if !candidatePanel.hasSortingBar { return modes.first.map { .tab("\($0)") } ?? .nothing }
            guard let title = structuralTabTitle() else { return .notRun("問不到拆字那一頁的名字", preview: .always) }
            return .tab(title)
        case 401, 601:
            return .nothing
        case 301:
            return .notRun("「清除所選的記憶字詞」（Shift+Delete）會改學習資料，我們不照猜的做", preview: .always)
        case 403, 404, 405, 406:
            return .notRun("「\(zhTitle(item))」會把選取的字轉換後送回打字的程式，我們沒有照做", preview: .never)
        default:
            return .notRun("「\(zhTitle(item))」我們沒有照做", preview: .unknown)
        }
    }

    func followAppleMenuCommand(carbonModifiers: UInt32, applePreview: String?, applePlacedPanel: Bool) -> MenuCommandOutcome {
        var wanted: NSEvent.ModifierFlags = []
        if carbonModifiers & (0x0200 | 0x2000) != 0 { wanted.insert(.shift) }
        if carbonModifiers & (0x0800 | 0x4000) != 0 { wanted.insert(.option) }
        if carbonModifiers & (0x1000 | 0x8000) != 0 { wanted.insert(.control) }
        if carbonModifiers & 0x0100 != 0 { wanted.insert(.command) }
        let relevant: NSEvent.ModifierFlags = [.shift, .option, .control, .command]

        var possible: [NSMenuItem] = []
        for expanded in [false, true] {
            for item in appleMenuItems(options: menuOptions(expanded: expanded))
            where item.action != nil && !item.keyEquivalent.isEmpty
                && item.keyEquivalentModifierMask.intersection(relevant) == wanted
                && !possible.contains(where: { $0.tag == item.tag }) {
                possible.append(item)
            }
        }
        guard !possible.isEmpty else {
            return .undetermined(reason: "蘋果收到一個輸入法選單的指令，但當時按著的修飾鍵對不到任何一個開著的選單項目（可能是用滑鼠點的），不知道是哪一項",
                                 possible: [])
        }
        let startTab = Int(exactly: candidatePanel.sortingBarSelectedIndex) ?? 0
        let effects = possible.map { menuEffect(of: $0, startTab: startTab) }
        let titles: [String] = zip(possible, effects).map { item, effect in
            let does: String
            switch effect {
            case .tab(let t): does = "換到「\(t)」那一頁"
            case .nothing: does = "不改組字區"
            case .notRun: does = "我們不照做"
            }
            return "\(zhTitle(item))（編號 \(item.tag)，\(does)）"
        }
        let fitting = possible.indices.filter { i in
            switch effects[i] {
            case .tab(let title):
                guard applePlacedPanel else { return false }
                guard let list = candidates(ofTab: title) else { return true }
                return (applePreview != nil) == !list.isEmpty
            case .nothing: return applePreview == nil && !applePlacedPanel
            case .notRun(_, .always): return applePreview != nil
            case .notRun(_, .never): return applePreview == nil
            case .notRun(_, .unknown): return true
            }
        }
        guard !fitting.isEmpty else {
            return .undetermined(reason: applePreview == nil
                                 ? "蘋果收到輸入法選單的指令之後沒有換預覽，但可能的項目（\(titles.joined(separator: "、"))）都會換到有候選字的分頁、應該會預覽第一個字"
                                 : "蘋果收到輸入法選單的指令之後換了預覽，但可能的項目（\(titles.joined(separator: "、"))）都不會換分頁",
                                 possible: titles)
        }
        let distinct = Set(fitting.map { effects[$0] })
        if distinct.count == 1, let first = fitting.first {
            switch effects[first] {
            case .tab:
                runAppleMenuItem(possible[first])
                return .applied(tag: possible[first].tag, title: zhTitle(possible[first]), possible: titles)
            case .nothing:
                return .applied(tag: possible[first].tag, title: zhTitle(possible[first]), possible: titles)
            case .notRun(let why, _):
                return .undetermined(reason: why, possible: titles)
            }
        }
        guard let applePreview, fitting.allSatisfy({ if case .tab = effects[$0] { return true }; return false }) else {
            return .undetermined(reason: "蘋果收到輸入法選單的指令，可能的項目（\(titles.joined(separator: "、"))）做的事不一樣，紀錄裡看不出是哪一個",
                                 possible: titles)
        }
        var tries: [Int] = []
        for i in fitting where !tries.contains(where: { effects[$0] == effects[i] }) { tries.append(i) }
        var matching: [Int] = []
        let report = onEventNotice
        onEventNotice = nil
        let previewSel = NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:")
        for i in tries {
            guard case .tab(let title) = effects[i], let first = firstCandidate(ofTab: title) else { continue }
            _ = upperEngine.perform(previewSel, with: first, with: candidatePanel)
            if composedText == applePreview { matching.append(i) }
        }
        let highlighted = min(trackedAppleHighlight ?? 0, max(candidateObjects.count - 1, 0))
        if candidatePanel.visible, highlighted < candidateObjects.count { _ = upperEngine.perform(previewSel, with: candidateObjects[highlighted], with: candidatePanel) }
        onEventNotice = report
        guard matching.count == 1, let chosen = matching.first else {
            return .undetermined(reason: matching.isEmpty
                                 ? "蘋果收到輸入法選單的指令之後預覽了「\(applePreview)」，可能的項目（\(titles.joined(separator: "、"))）換到的分頁都不是這個字開頭"
                                 : "蘋果收到輸入法選單的指令，可能的項目（\(titles.joined(separator: "、"))）有好幾個換到的分頁都是「\(applePreview)」開頭，紀錄裡看不出是哪一個",
                                 possible: titles)
        }
        runAppleMenuItem(possible[chosen])
        return .applied(tag: possible[chosen].tag, title: zhTitle(possible[chosen]), possible: titles)
    }

    var sortingTabsForLog: String {
        let tabs = (candidatePanel.sortingModes ?? []).map { "\($0)" }.joined(separator: "、")
        let selected: String = candidatePanel.selectedSortingMode.map { mode -> String in
            let name = "\(mode)"
            if (candidatePanel.sortingModes ?? []).contains(where: { "\($0)" == name }) { return name }
            let sel = NSSelectorFromString("localizedTitleForSortingMethod:")
            if upperEngine.responds(to: sel), let title = upperEngine.perform(sel, with: mode)?.takeUnretainedValue() as? String,
               !title.isEmpty, title != name { return "\(title)（蘋果交來的內部名是 \(name)）" }
            return name
        } ?? "（沒有）"
        let selectedTabIndex = Int(exactly: candidatePanel.sortingBarSelectedIndex) ?? 0
        let bar = candidatePanel.hasSortingBar ? "分頁列停在第 \(selectedTabIndex + 1) 頁" : "還沒有分頁列（沒展開過）"
        return "分頁：\(tabs)；選的：\(selected)；\(bar)"
    }

    func firstCandidate(ofTab title: String) -> AnyObject? { candidates(ofTab: title)?.first }

    func candidates(ofTab title: String) -> [AnyObject]? {
        let internalSel = NSSelectorFromString("internalNameForLocalizedSortingMethod:")
        let listSel = NSSelectorFromString("candidateListDictionaryWithSortingMethod:")
        guard upperEngine.responds(to: internalSel), upperEngine.responds(to: listSel) else { return nil }
        let internalName = upperEngine.perform(internalSel, with: title)?.takeUnretainedValue()
        guard let dict = upperEngine.perform(listSel, with: internalName)?.takeUnretainedValue() as? NSObject,
              dict.responds(to: NSSelectorFromString("allCandidates")),
              let all = dict.perform(NSSelectorFromString("allCandidates"))?.takeUnretainedValue() as? [AnyObject] else { return nil }
        return all
    }

    func structuralTabTitle() -> String? {
        guard let symbol = AppleEngineRuntime.loadedSymbol("CIMCandidateSortingMethodComposition") else { return nil }
        let sel = NSSelectorFromString("localizedTitleForSortingMethod:")
        guard let method = symbol.assumingMemoryBound(to: NSString?.self).pointee, upperEngine.responds(to: sel) else { return nil }
        return upperEngine.perform(sel, with: method)?.takeUnretainedValue() as? String
    }

    func runAppleMenuItem(_ item: NSMenuItem) {
        func constant(_ name: String) -> String? {
            guard let symbol = AppleEngineRuntime.loadedSymbol(name) else { return nil }
            return symbol.assumingMemoryBound(to: NSString?.self).pointee as String?
        }
        guard let itemKey = constant("kIMKCommandMenuItemName") else {
            onEventNotice?(.highlightUnknownReason(cause: "找不到蘋果輸入法框架放選單項目的那個欄位名，選單指令沒有照做"))
            return
        }
        if (item.tag == 201 || item.tag == 202) && !panelIsVertical { candidatePanel.expanded = true }
        var userInfo: [String: Any] = [itemKey: item]
        if let clientKey = constant("kIMKCommandClientName") { userInfo[clientKey] = controllerObj.client }
        typealias Run = @convention(c) (AnyObject, Selector, Selector, NSDictionary) -> Void
        let sel = NSSelectorFromString("doCommandBySelector:withUserInfo:")
        guard upperEngine.responds(to: sel) else { return }
        unsafeBitCast(upperEngine.method(for: sel), to: Run.self)(upperEngine, sel, NSSelectorFromString("menuItemAction:"), userInfo as NSDictionary)
        if candidatePanel.expanded, let tracker = panelTracker, !tracker.expanded { tracker.expandedByEngine() }
    }

    func followPanelNavigation(_ command: String) {
        guard candidatePanel.visible, let tracker = panelTracker else { return }
        var previews = applePreviewsInThisEvent[...]
        let showsBefore = panelShows
        let expandedBefore = tracker.expanded
        tracker.appleChoice = { [unowned self] expected, among in
            guard let text = previews.popFirst() else { return nil }
            return self.candidateApplePreviewed(text, expected: expected, among: among)
        }
        tracker.willExpand = { [unowned self] in self.candidatePanel.expanded = true }
        tracker.willCollapse = { [unowned self] in self.candidatePanel.collapse() }
        defer { tracker.appleChoice = nil; tracker.willExpand = nil; tracker.willCollapse = nil }
        switch command {
        case "moveForward": tracker.moveForward()
        case "moveBackward": tracker.moveBackward()
        case "moveDown": tracker.moveDown()
        case "moveUp": tracker.moveUp()
        case "pageDown": tracker.pageDown()
        case "pageUp": tracker.pageUp()
        default: return
        }
        if !previews.isEmpty && panelShows == showsBefore {
            tracker.noteMismatch("蘋果這一鍵（\(command)）多換了 \(previews.count) 次反白，照它自己的規則不該換")
        }
        if tracker.expanded != expandedBefore {
            onEventNotice?(.panelExpandedOrCollapsed(expanded: tracker.expanded, key: command))
        }
    }

    func candidateApplePreviewed(_ text: String, expected: Int?, among: [Int]) -> Int? {
        guard !candidateObjects.isEmpty else { return nil }
        let previewSel = NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:")
        var order: [Int] = []
        var seen = Set<Int>()
        for k in [expected].compactMap({ $0 }) + among + Array(candidateObjects.indices) {
            if k >= 0, k < candidateObjects.count, seen.insert(k).inserted { order.append(k) }
        }
        let report = onEventNotice
        onEventNotice = nil
        var found: Int?
        for k in order {
            _ = upperEngine.perform(previewSel, with: candidateObjects[k], with: candidatePanel)
            if composedText == text { found = k; break }
        }
        if found == nil {
            let back = min(trackedAppleHighlight ?? 0, candidateObjects.count - 1)
            _ = upperEngine.perform(previewSel, with: candidateObjects[back], with: candidatePanel)
        }
        onEventNotice = report
        guard let k = found else { return nil }
        trackedAppleHighlight = k
        candidatePanel.focusedCandidate = candidateObjects[k]
        _ = upperEngine.perform(previewSel, with: candidateObjects[k], with: candidatePanel)
        return k
    }

    func followAppleSortingTabClick(applePreview: String) -> Bool {
        guard candidatePanel.visible, candidatePanel.hasSortingBar, let modes = candidatePanel.sortingModes, !modes.isEmpty else { return false }
        let previewSel = NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:")
        var matching: [Int] = []
        let report = onEventNotice
        onEventNotice = nil
        for (i, mode) in modes.enumerated() {
            guard let first = candidates(ofTab: "\(mode)")?.first else { continue }
            _ = upperEngine.perform(previewSel, with: first, with: candidatePanel)
            if composedText == applePreview { matching.append(i) }
        }
        let highlighted = min(trackedAppleHighlight ?? 0, max(candidateObjects.count - 1, 0))
        if highlighted < candidateObjects.count { _ = upperEngine.perform(previewSel, with: candidateObjects[highlighted], with: candidatePanel) }
        onEventNotice = report
        guard matching.count == 1, let tab = matching.first else { return false }
        candidatePanel.clickSortingBar(at: UInt(tab))
        return candidateApplePreviewed(applePreview, expected: 0, among: []) == 0
    }

    func setCandidatePanelExpandedFromAppleOutcome(_ expanded: Bool) {
        guard candidatePanel.visible, !panelIsVertical else { return }
        if let tracker = panelTracker, tracker.expanded != expanded {
            tracker.noteMismatch("按 Tab 時蘋果的選字視窗是\(expanded ? "展開" : "收著")的，照它的規則算的是\(tracker.expanded ? "展開" : "收著")的")
        }
        candidatePanel.expanded = expanded
    }

    var clientSaysIncrementalSearch: Bool {
        get { controllerObj.incrementalSearchContext }
        set { controllerObj.incrementalSearchContext = newValue }
    }

    func appleCandidateCommand(_ command: String, number n: Int) -> Bool {
        if let targetChars = appleCompositionAfterEvent, command == "number" || command == "selectFocused" {
            if !appleWroteCompositionInThisEvent { return command != "number" }
            if command == "number", let cells = highlightedRowCellCount(), n > cells { return false }
            let tryFirst: Int? = command == "number" ? guessNumberSelectionByLayout(n) : trackedAppleHighlight
            if appleCommittedInThisEvent, targetChars.isEmpty, let k = tryFirst, k < candidateObjects.count {
                trackedAppleHighlight = k
                pick(k)
                return true
            }
            if let k = findIndexMatchingPreview(targetChars, tryFirst: tryFirst) {
                trackedAppleHighlight = k
                pick(k)
                return true
            }
            if command == "number" {
                onEventNotice?(.lostSync(cause: "按數字 \(n) 挑字，蘋果的組字區變成「\(targetChars)」，我們這一排裡沒有能變成這個樣子的候選字"
                    + Self.missingContactsNotice))
                if let k = tryFirst, k < candidateObjects.count { pick(k) }
                else if n >= 1, n <= candidateObjects.count { pick(n - 1) }
                return true
            }
            onEventNotice?(.lostSync(cause: "按 Enter 選定時，蘋果的組字區變成「\(targetChars)」，我們這一排裡沒有能變成這個樣子的候選字"
                + Self.missingContactsNotice))
            if let k = trackedAppleHighlight, k < candidateObjects.count { pick(k) }
            return true
        }
        switch command {
        case "moveForward", "moveBackward", "moveDown", "moveUp", "pageDown", "pageUp":
            followPanelNavigation(command)
            return true
        default:
            onEventNotice?(.onUnpreparedSelector(issue: "選字視窗指令 \(command)", targetRole: "假選字視窗"))
            return false
        }
    }

    func markFakeDocTrustedOffline() { fakeDocumentUntrusted = false }

    var upperEngineReportsEmptyComposition: Bool {
        let selectorCmd = NSSelectorFromString("isInlineEmpty")
        typealias selectorName = @convention(c) (AnyObject, Selector) -> Bool
        guard let imp = appleMethod(upperEngine, selectorCmd) else {
            sayOnceAppleLacks(selectorCmd, consequence: "滑鼠按下時改用我們自己這份組字區判斷要不要上字")
            return composedText.isEmpty
        }
        return unsafeBitCast(imp, to: selectorName.self)(upperEngine, selectorCmd)
    }

    func sayOnceAppleLacks(_ selector: Selector, consequence: String) {
        let name = NSStringFromSelector(selector)
        guard reportedMissing.insert(name).inserted else { return }
        onEventNotice?(.lostSync(cause: "蘋果注音那一層沒有 \(name) 這個方法（macOS 改過了），\(consequence)"))
    }

    func followAppleMouseDown() {
        _ = upperEngine.perform(NSSelectorFromString("mouseClicked"))
        if upperEngineReportsEmptyComposition {
            _ = upperEngine.perform(NSSelectorFromString("hideCandidateWindowDirectly"))
        } else {
            followAppleCommit()
        }
    }

    func followAppleCommit() {
        var caught: NSString?
        let ok = ZFPerformCatchingException({
            _ = upperEngine.perform(NSSelectorFromString("commitComposition:"), with: controllerObj.client)
        }, &caught)
        if !ok {
            let reason = (caught as String?) ?? "未知例外"
            fakeDocumentUntrusted = true
            onEventNotice?(.lostSync(cause: "蘋果注音內部發生例外（\(reason)），這一段不記"))
        }
    }

    func followAppleActivate() {
        _ = upperEngine.perform(NSSelectorFromString("activateServer:"), with: controllerObj.client)
    }

    func followAppleDeactivate() {
        if candidatePanel.visible {
            candidatePanel.visible = false
            candidatePanel.expanded = false
            panelTracker?.hide()
        }
        _ = upperEngine.perform(NSSelectorFromString("deactivateServer:"), with: controllerObj.client)
    }

    func selectCandidateMatchingAppleComposition(_ appleComposition: String) -> Bool {
        guard candidatePanel.visible, !candidateObjects.isEmpty else { return false }
        guard let k = findIndexMatchingPreview(appleComposition, tryFirst: trackedAppleHighlight) else { return false }
        trackedAppleHighlight = k
        pick(k)
        return true
    }

    func selectCurrentHighlightAfterLosingTrack(_ reason: String) {
        guard candidatePanel.visible, !candidateObjects.isEmpty else { return }
        onEventNotice?(.lostSync(cause: reason))
        let k = min(trackedAppleHighlight ?? 0, candidateObjects.count - 1)
        pick(k)
    }

    func clearCompositionWithoutCommit() {
        _ = (underlyingEngine as? NSObject)?.perform(NSSelectorFromString("reset"))
        _ = upperEngine.perform(NSSelectorFromString("hideCandidateWindowDirectly"))
        composedText = ""; cursorOffset = 0
        candidatePanel.visible = false; candidatePanel.expanded = false
        panelTracker?.hide()
    }

    func highlightedRowCellCount() -> Int? {
        guard let tracker = panelTracker, tracker.notKnownBecause == nil else { return nil }
        return tracker.cellsInHighlightedLine
    }

    func guessNumberSelectionByLayout(_ n: Int) -> Int? {
        guard let tracker = panelTracker, tracker.notKnownBecause == nil else { return nil }
        return tracker.candidateForNumberKey(n)
    }

    func findIndexMatchingPreview(_ targetChars: String, tryFirst: Int?) -> Int? {
        guard !candidateObjects.isEmpty else { return nil }
        let originalVal = trackedAppleHighlight ?? 0
        let rulePointedElsewhere = tryFirst.map { $0 < candidateObjects.count && $0 != originalVal } ?? false
        if composedText == targetChars, originalVal < candidateObjects.count, !rulePointedElsewhere { return originalVal }
        let originalNoticeHandler = onEventNotice
        onEventNotice = nil
        defer { onEventNotice = originalNoticeHandler }
        var orderList = Array(candidateObjects.indices)
        if let firstVal = tryFirst, firstVal < candidateObjects.count { orderList.removeAll { $0 == firstVal }; orderList.insert(firstVal, at: 0) }
        for k in orderList {
            _ = upperEngine.perform(NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:"),
                            with: candidateObjects[k], with: candidatePanel)
            if composedText == targetChars { return k }
        }
        if originalVal < candidateObjects.count {
            _ = upperEngine.perform(NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:"),
                            with: candidateObjects[originalVal], with: candidatePanel)
        }
        return nil
    }

    @discardableResult
    func syncHighlightFromApplePreview(_ appleComposition: String) -> Bool {
        guard candidatePanel.visible, !candidateObjects.isEmpty else { return false }
        if composedText == appleComposition { return true }
        guard let k = findIndexMatchingPreview(appleComposition, tryFirst: nil) else { return false }
        trackedAppleHighlight = k
        panelTracker?.highlightChangedWithoutKey(to: k)
        candidatePanel.focusedCandidate = candidateObjects[k]
        _ = upperEngine.perform(NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:"),
                                with: candidateObjects[k], with: candidatePanel)
        return true
    }

    var isCandidateWindowOpen: Bool { candidatePanel.visible }

    func pick(_ itemIndex: Int) {
        guard itemIndex < candidateObjects.count else { return }
        _ = upperEngine.perform(NSSelectorFromString("didHandleCandidateSelected:candidateController:"),
                        with: candidateObjects[itemIndex], with: candidatePanel)
    }

    func appleAskedUnprepared(_ selectorName: String, asked whom: String) {
        onEventNotice?(.onUnpreparedSelector(issue: selectorName, targetRole: whom))
    }
}
