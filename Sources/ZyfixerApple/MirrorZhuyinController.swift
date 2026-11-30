import Carbon
import Cocoa
import ZyfixerCore
import ZyfixerFakes

public final class MirrorZhuyinController: NSObject, ZFFakeDelegate {

    public enum happenedEvent {
        case compositionChanged(String)
        case commit(String)
        case didOpenCandidateWindow(candidateList: [String])
        case onUnpreparedSelector(issue: String, targetRole: String)
        case highlightUnknownReason(cause: String)
        case lostSync(cause: String)
        case panelExpandedOrCollapsed(expanded: Bool, key: String)
        case panelLinesDoNotMatchApple(reason: String)
    }
    public var onEventNotice: ((happenedEvent) -> Void)?

    public let upperEngine: NSObject
    public let controllerObj: ZFFakeController
    public var composedText = ""
    public var cursorOffset = 0
    public var candidateObjects: [AnyObject] = []
    public var candidateList: [String] = []
    var panelLayout: PanelGeometry?
    var panelTracker: ApplePanelTracker?
    var trackerLayout: (collapsed: [[Int]], grid: [[Int]], oneLine: Bool)?
    public var panelShows = 0
    public var applePreviewsInThisEvent: [String] = []

    static func hasTouchBarLikeAppleZhuyin() {
        guard let clsObj = NSClassFromString("IMKUIInformation"), let engineClass = object_getClass(clsObj) else { return }
        let selectorCmd = NSSelectorFromString("isTouchBarAvailable")
        guard class_getInstanceMethod(engineClass, selectorCmd) != nil else { return }
        let replaceWith: @convention(block) (AnyObject) -> Bool = { _ in
            guard let touchBar = NSClassFromString("NSFunctionRow") as? NSObject.Type else { return false }
            let querySel = NSSelectorFromString("isDynamicFunctionRowAvailable")
            guard touchBar.responds(to: querySel) else { return false }
            typealias selectorName = @convention(c) (AnyObject, Selector) -> Bool
            return unsafeBitCast(touchBar.method(for: querySel), to: selectorName.self)(touchBar, querySel)
        }
        class_replaceMethod(engineClass, selectorCmd, imp_implementationWithBlock(replaceWith), "B@:")
    }

    public var fakeDocument: ZFFakeDocument { controllerObj.client }
    public var candidatePanel: ZFFakeCandidatePanel { controllerObj.candidatePanel }

    public var underlyingEngine: AnyObject? {
        upperEngine.perform(NSSelectorFromString("mecabraEngine"))?.takeUnretainedValue()
    }

    private init(upperEngine: NSObject, controllerObj: ZFFakeController) {
        self.upperEngine = upperEngine
        self.controllerObj = controllerObj
        super.init()
        controllerObj.delegate = self
    }

    static let inputMode = "com.apple.inputmethod.TCIM.Zhuyin"

    static func storeInputModeGlobally() {
        if let state = (NSClassFromString("CIMGlobalState") as? NSObject.Type)?
            .perform(NSSelectorFromString("sharedInstance"))?.takeUnretainedValue() as? NSObject,
           state.responds(to: NSSelectorFromString("setInputSourceIdentifier:")) {
            _ = state.perform(NSSelectorFromString("setInputSourceIdentifier:"), with: inputMode)
        }
    }

    public static func create() -> (mirrorController: MirrorZhuyinController?, creationError: String?) {
        guard AppleEngineRuntime.loadCoreChineseEngine() else {
            return (nil, "這台電腦上載不到系統的中文輸入引擎")
        }
        guard let clsObj = NSClassFromString("CIMZhuyinEngine") as? NSObject.Type else {
            return (nil, "這個版本的 macOS 裡沒有注音的上一層（系統改過了）")
        }
        guard ZhuyinEngineBridge.isUsingEngineHome() else {
            return (nil, "還沒把家目錄換成我們自己準備的那一份，為了不動到你真正的詞庫，這條路不走")
        }
        hasTouchBarLikeAppleZhuyin()
        AppleSharedData.prepare()
        storeInputModeGlobally()
        let selectorCmd = NSSelectorFromString("initWithScriptType:inputModeName:withInputController:")
        guard clsObj.instancesRespond(to: selectorCmd) else {
            return (nil, "注音的上一層沒有我們認得的建立方式（系統改過了）")
        }
        let fakeController = ZFFakeController()
        typealias createController = @convention(c) (AnyObject, Selector, UInt, NSString, AnyObject) -> Unmanaged<AnyObject>?
        let imp = class_getMethodImplementation(clsObj, selectorCmd)
        let initSel = unsafeBitCast(imp, to: createController.self)
        guard let builtInstance = initSel(clsObj.perform(NSSelectorFromString("alloc")).takeUnretainedValue(), selectorCmd, 1,
                          Self.inputMode as NSString, fakeController)?.takeRetainedValue() as? NSObject else {
            return (nil, "注音的上一層建不起來")
        }
        let mirrorController = MirrorZhuyinController(upperEngine: builtInstance, controllerObj: fakeController)
        let checkSettings = NSSelectorFromString("checkSettings:withClient:")
        if builtInstance.responds(to: checkSettings) {
            _ = builtInstance.perform(checkSettings, with: Self.inputMode, with: fakeController.client)
        }
        mirrorController.takeApplePanelType()
        _ = (mirrorController.underlyingEngine as? NSObject)?.perform(NSSelectorFromString("zhuyinEngine"))
        _ = builtInstance.perform(NSSelectorFromString("activateServer:"), with: fakeController.client)
        return (mirrorController, nil)
    }

    public var fakeDocumentUntrusted = true

    public var fakeDocLeftBeforeComposition: String {
        let wholeText = controllerObj.client.documentText as NSString
        let composedSegment = controllerObj.client.markedRange
        let rawLoc = composedSegment.location == NSNotFound
            ? controllerObj.client.selection.location
            : composedSegment.location
        let upToIdx = (rawLoc == NSNotFound || rawLoc < 0) ? 0 : min(rawLoc, wholeText.length)
        let padStart = min(Int(clamping: controllerObj.client.paddingLength), upToIdx)
        guard padStart >= 0, padStart <= upToIdx, upToIdx <= wholeText.length else { return "" }
        return wholeText.substring(with: NSRange(location: padStart, length: upToIdx - padStart))
    }

    @discardableResult
    public func feedEvent(_ ev: NSEvent) -> Bool {
        typealias handle = @convention(c) (AnyObject, Selector, NSEvent, AnyObject) -> Bool
        let selectorCmd = NSSelectorFromString("handleEvent:client:")
        guard let imp = appleMethod(upperEngine, selectorCmd) else {
            sayOnceAppleLacks(selectorCmd, consequence: "按鍵交不進去，這一段跟不上蘋果")
            fakeDocumentUntrusted = true
            return false
        }
        var caught: NSString?
        var consumed = false
        let ok = ZFPerformCatchingException({
            consumed = unsafeBitCast(imp, to: handle.self)(upperEngine, selectorCmd, ev, controllerObj.client)
        }, &caught)
        if !ok {
            let reason = (caught as String?) ?? "未知例外"
            fakeDocumentUntrusted = true
            onEventNotice?(.lostSync(cause: "蘋果注音內部發生例外（\(reason)），這一段不記"))
            return false
        }
        if !consumed && ev.type == .keyDown {
            if ev.modifierFlags.contains(.command) || ev.modifierFlags.contains(.control)
                || !controllerObj.client.applyUnhandledKey(ev.keyCode, characters: ev.characters ?? "",
                                                   shiftPressed: ev.modifierFlags.contains(.shift)) {
                fakeDocumentUntrusted = true
            }
        }
        return consumed
    }

    static let specialKeyChar: [UInt16: unichar] = [
        0x47: 0xf739,
        0x40: 0xf714, 0x4f: 0xf715, 0x50: 0xf716, 0x60: 0xf708, 0x61: 0xf709, 0x62: 0xf70a, 0x63: 0xf706,
        0x64: 0xf70b, 0x65: 0xf70c, 0x67: 0xf70e, 0x69: 0xf710, 0x6a: 0xf713, 0x6b: 0xf711, 0x6d: 0xf70d,
        0x6f: 0xf70f, 0x71: 0xf712, 0x72: 0xf746, 0x73: 0xf729, 0x74: 0xf72c, 0x75: 0xf728, 0x76: 0xf707,
        0x77: 0xf72b, 0x78: 0xf705, 0x79: 0xf72d, 0x7a: 0xf704, 0x7b: 0xf702, 0x7c: 0xf703, 0x7d: 0xf701,
        0x7e: 0xf700,
    ]

    public static var missingContactsNotice: String {
        guard let problem = AddressBookFile.problem else { return "" }
        return "（通訊錄沒讀成：\(problem)。蘋果注音會把聯絡人的名字放進候選字，我們這一排裡沒有，挑到聯絡人的名字就會這樣）"
    }

    public static func replayAppleEvent(kind: Int, keyCode: UInt16, legacyModifiers kmod: UInt32, chars kuni: String?,
                          charsIgnoringModifiers unmod: String?) -> NSEvent? {
        let m = UInt(kmod)
        var eventFlags = ((m << 12) & 0x100000) | ((m << 8) & 0xA0000) | ((m << 6) & 0x850000)
        if m & 0x30000 != 0 { eventFlags |= 0x200000 }
        let flags = NSEvent.ModifierFlags(rawValue: eventFlags)
        if kind == 4 {
            return NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                                    windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                    isARepeat: false, keyCode: keyCode)
        }
        guard kind == 1 || kind == 2 else { return nil }
        var textVal = kuni ?? ""
        if let c = specialKeyChar[keyCode] { textVal = String(utf16CodeUnits: [c], count: 1) }
        let originalText = specialKeyChar[keyCode] != nil ? textVal : (unmod ?? textVal)
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                windowNumber: 0, context: nil, characters: textVal, charactersIgnoringModifiers: originalText,
                                isARepeat: kind == 2, keyCode: keyCode)
    }

    public func appleSetMarkedText(_ text: String, selectedRange range: NSRange) {
        composedText = text
        cursorOffset = range.location
        onEventNotice?(.compositionChanged(text))
    }

    public func appleInsertText(_ text: String) {
        composedText = ""
        cursorOffset = 0
        onEventNotice?(.commit(text))
    }

    public func appleShowCandidates(_ candidates: [Any]) {
        let highlightedBefore: AnyObject? = panelTracker.flatMap { $0.highlight < candidateObjects.count ? candidateObjects[$0.highlight] : nil }
        candidateObjects = candidates.map { $0 as AnyObject }
        candidateList = candidateObjects.map { (($0 as? NSObject)?.value(forKey: "text") as? String) ?? "" }
        if !candidatePanel.visible { candidatePanel.expanded = false }
        candidatePanel.visible = true
        candidatePanel.focusedCandidate = candidateObjects.first
        trackedAppleHighlight = 0
        panelLayout = layoutCandidates()
        panelShows += 1
        showOnPanelTracker(firstWasHighlighted: highlightedBefore != nil && candidateObjects.first === highlightedBefore)
        onEventNotice?(.didOpenCandidateWindow(candidateList: candidateList))
        if !candidateObjects.isEmpty {
            DispatchQueue.main.async { [self] in
                guard candidatePanel.visible, let firstItem = candidateObjects.first else { return }
                _ = upperEngine.perform(NSSelectorFromString("didHandleCandidateSelectionChanged:candidateController:"),
                                with: firstItem, with: candidatePanel)
            }
        }
    }

    func layoutCandidates() -> PanelGeometry? {
        if candidateList.isEmpty {
            layoutDescription = ["排法從哪來": Self.layoutIsEmpty, "收起來第一行幾個": 0, "展開每一行幾個": ""]
            trackerLayout = ([], [], true)
            return nil
        }
        if panelIsVertical {
            layoutDescription = ["排法從哪來": Self.layoutIsVertical, "收起來第一行幾個": min(candidateList.count, ApplePanelTracker.verticalRows), "展開每一行幾個": ""]
            trackerLayout = nil
            return nil
        }
        let (appearance, sourceLabel) = layoutViaAppleThenRules()
        layoutDescription = [
            "排法從哪來": sourceLabel,
            "收起來第一行幾個": appearance?.collapsedFirstRowCount ?? 0,
            "展開每一行幾個": (appearance?.expandedRows ?? []).map { "\($0.count)" }.joined(separator: "、"),
        ]
        return appearance
    }

    public var layoutDescription: [String: Any] = [:]

    static func trackerLayout(fromApple layout: [String: Any], count: Int) -> (collapsed: [[Int]], grid: [[Int]], oneLine: Bool)? {
        func lines(_ key: String) -> [[Int]]? {
            guard let raw = layout[key] as? [[[String: Any]]] else { return nil }
            let out = raw.map { $0.compactMap { $0["index"] as? Int } }
            guard zip(raw, out).allSatisfy({ $0.count == $1.count }), out.joined().allSatisfy({ $0 >= 0 && $0 < count }) else { return nil }
            return out
        }
        guard let collapsed = lines("collapsedLines"), let grid = lines("gridLines"), let oneLine = layout["isOneLine"] as? Bool else { return nil }
        return (collapsed, grid, oneLine)
    }

    func showOnPanelTracker(firstWasHighlighted: Bool) {
        if panelIsVertical {
            let tracker = panelTracker ?? ApplePanelTracker(collapsedLayout: [], grid: [], isOneLine: true,
                                                            candidateCount: candidateList.count, incrementalSearch: false,
                                                            vertical: true)
            let isNew = panelTracker == nil
            tracker.onMismatch = { [unowned self] reason in self.onEventNotice?(.panelLinesDoNotMatchApple(reason: reason)) }
            tracker.show(collapsedLayout: [], grid: [], isOneLine: true, candidateCount: candidateList.count,
                         incrementalSearch: false, expanded: false, firstIsHighlightedObject: !isNew && firstWasHighlighted,
                         vertical: true)
            panelTracker = tracker
            return
        }
        guard let layout = trackerLayout else { panelTracker = nil; return }
        let tracker = panelTracker ?? ApplePanelTracker(collapsedLayout: layout.collapsed, grid: layout.grid,
                                                        isOneLine: layout.oneLine, candidateCount: candidateList.count,
                                                        incrementalSearch: controllerObj.incrementalSearchContext)
        let isNew = panelTracker == nil
        tracker.onMismatch = { [unowned self] reason in self.onEventNotice?(.panelLinesDoNotMatchApple(reason: reason)) }
        tracker.show(collapsedLayout: layout.collapsed, grid: layout.grid, isOneLine: layout.oneLine,
                     candidateCount: candidateList.count, incrementalSearch: controllerObj.incrementalSearchContext,
                     expanded: candidatePanel.expanded, firstIsHighlightedObject: !isNew && firstWasHighlighted)
        panelTracker = tracker
    }
    public static let layoutIsEmpty = "這一頁沒有候選字，沒有東西要排"
    public static let layoutIsVertical = "直式選字視窗（一個候選字一列，一次看得到 9 個）"
    public static let layoutIsFromApple = "蘋果的選字視窗排版程式"

    func layoutViaAppleThenRules() -> (PanelGeometry?, String) {
        let cause: String
        let panelFontSize = candidatePanel.fontSize > 0 ? candidatePanel.fontSize : CGFloat(CandidatePageLayout.currentCandidateFontSize)
        if let list = controllerObj.lastCandidateListDictionary {
            var why: NSString?
            if let layout = ZFAppleCandidateLayout.layoutListDictionary(list, fontSize: panelFontSize,
                                                                       titleAttributes: candidatePanel.titleAttributes as? [AnyHashable: Any],
                                                                       error: &why) {
                if let appearance = PanelGeometry(candidateList: candidateList, appleLaidOut: layout),
                   let tLayout = Self.trackerLayout(fromApple: layout, count: candidateList.count) {
                    trackerLayout = tLayout
                    return (appearance, Self.layoutIsFromApple)
                }
                cause = "蘋果的排版程式排出來了，但結果對不上這一排（蘋果說有 \(layout["candidateCount"] ?? "?") 個候選字、"
                    + "我們這一排 \(candidateList.count) 個，識別字重複 \(layout["duplicateIdentifiers"] ?? "?") 個）"
            } else {
                cause = "蘋果的排版程式沒有排出這一排（\(why ?? "原因不明")）"
            }
        } else {
            cause = "沒有拿到這一排的候選字清單物件，沒辦法交給蘋果的排版程式"
        }
        let laidOutByRules = PanelGeometry(candidateList: candidateList, fontSize: panelFontSize)
        trackerLayout = laidOutByRules.map { appearance in
            let first = appearance.collapsedFirstRow
            let more = first.count < candidateList.count
            return (more ? [first, [first.count]] : [first], appearance.expandedRows, !more)
        }
        onEventNotice?(.highlightUnknownReason(cause: cause + "，"
            + (laidOutByRules == nil ? "照機器碼寫的規則也排不出來（讀不到候選字大小）"
                               : "改用照機器碼寫的規則；標點候選字的說明文字這套規則不知道，那種選字視窗可能排錯")))
        return (laidOutByRules, "照機器碼寫的規則（" + cause + "）")
    }

    public func appleHideCandidates() {
        candidatePanel.visible = false
        candidatePanel.expanded = false
        panelTracker?.hide()
    }

    public func appleSelectSortingMode(_ mode: Any?) {
        _ = upperEngine.perform(NSSelectorFromString("didSelectSortingMode:"), with: mode)
    }

    public func appleWindowIsExpandable() -> Bool {
        if panelIsVertical { return false }
        guard let panelLayout else { return false }
        return panelLayout.collapsedFirstRow.count < candidateList.count
    }

    func takeApplePanelType() {
        guard upperEngine.responds(to: NSSelectorFromString("panelType")),
              let type = (upperEngine.value(forKey: "panelType") as? NSNumber)?.uintValue else { return }
        candidatePanel.panelType = UInt(type)
    }

    public var panelIsVertical: Bool { candidatePanel.panelType == 1 }

    public func followAppleSetInputMode() -> String? {
        Self.storeInputModeGlobally()
        candidatePanel.replaceWithFreshPanel()
        panelTracker = nil
        let checkSettings = NSSelectorFromString("checkSettings:withClient:")
        if upperEngine.responds(to: checkSettings) { _ = upperEngine.perform(checkSettings, with: Self.inputMode, with: controllerObj.client) }
        takeApplePanelType()
        let predict = NSSelectorFromString("updatePredictionCandidatesOnNextRunLoop")
        if upperEngine.responds(to: predict) { _ = upperEngine.perform(predict) }
        return controllerObj.client.lastKeyboardOverride
    }

    public var trackedAppleHighlight: Int?
    var reportedMissing: Set<String> = []
    public var appleCompositionAfterEvent: String?
    public var appleWroteCompositionInThisEvent = false
    public var appleCommittedInThisEvent = false
}
