import Foundation
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI

extension LogDrivenTracker {

    func getField(_ nameVal: String) -> FieldState? {
        if let hasItem = fieldsByClient[nameVal] { return hasItem }
        let (candidateOpt, cause) = MirrorZhuyinController.create()
        guard let thisField = candidateOpt, let engineRef = thisField.underlyingEngine else {
            writeLog?("我們那一層生不出來", ["為什麼": cause ?? "底下那顆引擎拿不到"])
            return nil
        }
        let updatedVal = FieldState(nameStr: nameVal, mirrorController: thisField, readSyllables: ZhuyinEngineBridge.wrapReadOnly(engineRef))
        thisField.markFakeDocTrustedOffline()
        updatedVal.convertedCompositionShown = { [weak self, weak updatedVal] in
            if let updatedVal, updatedVal.notZhuyinLayout == nil { self?.pendingLiveCommit = nil }
        }
        thisField.onEventNotice = { [weak self, weak updatedVal] eventVal in
            guard let self, let updatedVal else { return }
            self.ourLayerSaid(eventVal, updatedVal)
        }
        fieldsByClient[nameVal] = updatedVal
        appendItem("輸入框")
        return updatedVal
    }

    func field(of group: EventGroup, creating: Bool) -> FieldState? {
        switch group.Event.isMatch {
        case .activate(_, let c):
            if c == "0x0" { return group.field }
            return creating ? getField(c) : fieldsByClient[c]
        case .deactivate(_, let c), .finish(_, let c):
            return c == "0x0" ? nil : fieldsByClient[c]
        case .commitRequested:
            return currentItem
        default:
            return group.field
        }
    }

    func feedGroup() {
        reportHandled()   // a key or click whose handled line never came
        guard var group = currentGroup, group.stage == .collecting else { return }
        group.stage = .fed
        lastFedEventTime = max(lastFedEventTime, group.Event.timestamp)
        let boundary = min(group.linesBeforeHandled ?? group.lines.count, group.lines.count)
        let during = Array(group.lines[..<boundary]), after = Array(group.lines[boundary...])

        let target = field(of: group, creating: true)
        group.field = target
        let mirrorWasComposing = !(target?.mirrorController.composedText.isEmpty ?? true)

        let appleCompositionBefore = target?.appleComposition ?? ""
        let reportCommits = !group.handledReported
        let byEnter = isCommitEnter(group.Event.isMatch)
        for line in during {
            switch line {
            case .composition(let t, let previewing):
                target?.appleComposition = t; target?.appleCandidatePanelOpen = previewing
            case .commit(let t, _):
                group.appleCommit.append(t)
                target?.appleComposition = ""; target?.appleCandidatePanelOpen = false
                if reportCommits, let target { appleCommitted?(target, t, byEnter) }
            default: break
            }
        }
        currentGroup = group
        guard let field = target else { return }
        if isKeyOrMouse(group.Event.isMatch), field === currentItem { currentFieldIsActive = true }
        trackFraming(group.Event.isMatch, time: group.Event.timestamp, field: field)
        deliverAnswer(during, provide: field)

        switch group.Event.isMatch {
        case .activate(_, let c):
            activeClients.removeAll { $0 == c }
            activeClients.append(c)
            currentItem = field
            currentFieldIsActive = true
            if !logHasClientBundleID, field.mirrorController.fakeDocument.bundleIdentifier.isEmpty,
               let ask = resolveTypingApp, let id = ask() {
                field.mirrorController.fakeDocument.bundleIdentifier = id
            }
            field.mirrorController.followAppleActivate()
        case .deactivate(_, let c):
            field.mirrorController.followAppleDeactivate()
            field.appleCandidatePanelOpen = false
            field.lastCursorRect = nil
            activeClients.removeAll { $0 == c }
            if currentItem === field, !returnToStillActiveClient(leaving: field) { currentFieldIsActive = false }
        case .finish(_, let c):
            activeClients.removeAll { $0 == c }
            if currentItem === field {
                field.mirrorController.followAppleDeactivate()
                if !returnToStillActiveClient(leaving: field) {
                    currentItem = nil
                    currentFieldIsActive = false
                }
            }
            if !field.mirrorController.composedText.isEmpty {
                writeLog?("輸入框結束時我們還有組字區", ["我們的組字區": field.mirrorController.composedText,
                                            "蘋果的組字區": field.appleComposition])
            }
            fieldsByClient[c] = nil
        case .commitRequested(let silent):
            if let committed = currentGroup?.appleCommit.first, committed != appleCompositionBefore,
               let other = fieldsByClient.values.first(where: { $0 !== field && !$0.appleComposition.isEmpty && $0.appleComposition == committed }) {
                appendItem("要求上字可能送錯輸入框")
                let reason = "上字內容對應到另一個輸入框"
                writeLog?("要求上字可能送錯輸入框", ["原因": reason])
                if field.divergedInSegment == nil { field.divergedInSegment = reason }
                if other.divergedInSegment == nil { other.divergedInSegment = reason }
            }
            currentChangeCountsAsPick = false
            if silent {
                currentGroup?.silentCommitText = field.appleComposition
                field.appleComposition = ""
            }
            field.appleCandidatePanelOpen = false
            field.mirrorController.followAppleCommit()
        case .keyEvent where field.notZhuyinLayout != nil, .mouseDown where field.notZhuyinLayout != nil:
            appendItem("不是注音模式時的事件")
        case .keyEvent(let kind, let keyCode, let kmod, let chars, let originalText):
            let startedEmpty = field.mirrorController.composedText.isEmpty
            currentGroup?.startedWithEmptyComposition = startedEmpty
            currentChangeCountsAsPick = field.mirrorController.isCandidateWindowOpen
            if keyCode == 0x30, kind != 4, field.mirrorController.isCandidateWindowOpen {
                if !(currentGroup?.appleCommit.isEmpty ?? true) { field.mirrorController.setCandidatePanelExpandedFromAppleOutcome(false) }
                else if field.appleCandidatePanelOpen { field.mirrorController.setCandidatePanelExpandedFromAppleOutcome(true) }
            }
            field.mirrorController.appleCompositionAfterEvent = field.appleComposition
            field.mirrorController.applePreviewsInThisEvent = during.compactMap { line in
                if case .composition(let t, true) = line { return t }
                return nil
            }
            field.mirrorController.appleWroteCompositionInThisEvent = during.contains { line in
                switch line { case .composition, .commit: return true; default: return false }
            }
            field.mirrorController.appleCommittedInThisEvent = !(currentGroup?.appleCommit.isEmpty ?? true)
            if let ev = MirrorZhuyinController.replayAppleEvent(kind: kind, keyCode: keyCode, legacyModifiers: kmod,
                                              chars: chars, charsIgnoringModifiers: originalText) {
                let consumed = field.mirrorController.feedEvent(ev)
                currentGroup?.weConsumed = consumed
            }
            field.mirrorController.appleCompositionAfterEvent = nil
            field.mirrorController.applePreviewsInThisEvent = []
            field.mirrorController.appleWroteCompositionInThisEvent = false
            field.mirrorController.appleCommittedInThisEvent = false
            appendItem("按鍵")
        case .menuCommand:
            followMenuCommand(field, modifiers: group.modifiersAtCommand, during: during)
        case .setValueForTag:
            followSetInputMode(field, during: during)
        case .touchBarCandidateAction:
            appendItem("觸控列上的選字")
            let reason = "觸控列選字無法追蹤"
            writeLog?("觸控列選字", [:])
            if field.divergedInSegment == nil { field.divergedInSegment = reason }
        case .keyBindingCommand:
            appendItem("按鍵綁定指令")
            let changed = during.contains { line in
                switch line { case .composition, .commit: return true; default: return false }
            }
            if changed {
                appendItem("按鍵綁定指令之後蘋果改了組字區")
                let reason = "按鍵綁定指令改變了組字區"
                writeLog?("按鍵綁定指令改變組字區", ["蘋果組字區": field.appleComposition])
                if field.divergedInSegment == nil { field.divergedInSegment = reason }
            }
        case .mouseDown(let kind):
            currentChangeCountsAsPick = false
            if kind == 1 {
                field.mirrorController.followAppleMouseDown()
                field.appleCandidatePanelOpen = false
            }
            appendItem("滑鼠")
        default:
            break
        }
        for silent in group.nestedCommitRequests {
            appendItem("按鍵中途照做的要求上字")
            if field.divergedInSegment == nil {
                field.divergedInSegment = "按鍵處理中途收到上字要求"
            }
            if silent {
                currentGroup?.silentCommitText = field.appleComposition
                field.appleComposition = ""
            }
            field.mirrorController.followAppleCommit()
        }
        if group.nestedCommands > 0 {
            appendItem("指令夾在按鍵中間")
            let reason = "按鍵處理中途收到選單或綁定指令"
            writeLog?("按鍵處理中途收到指令", ["事件": describe(group.Event.isMatch), "數量": group.nestedCommands])
            if field.divergedInSegment == nil { field.divergedInSegment = reason }
        }
        let mayHaveCommitted = !(currentGroup?.appleCommit.isEmpty ?? true)
            || (mirrorWasComposing && field.mirrorController.composedText.isEmpty)
        let delayedCount = after.prefix { line in
            switch line { case .composition, .commit: return false; default: return true }
        }.count
        deliverAnswer(Array(after.prefix(delayedCount)), provide: field)
        if mayHaveCommitted { onAppleCommitted?() }
    }

    func followSetInputMode(_ field: FieldState, during: [AppleZhuyinDebugLog.Event]) {
        guard let appleLayout = during.compactMap({ line -> String? in
            if case .keyboardOverride(let name) = line { return name }
            return nil
        }).first else { return }
        appendItem("設定輸入模式")
        if !(currentGroup?.appleCommit.isEmpty ?? true), field.notZhuyinLayout == nil {
            currentChangeCountsAsPick = false
            field.mirrorController.followAppleCommit()
        }
        field.appleCandidatePanelOpen = false
        if field.notZhuyinLayout == nil {
            let ours = field.mirrorController.followAppleSetInputMode()
            if ours == appleLayout { return }
            appendItem("輸入模式不是注音")
            field.notZhuyinLayout = appleLayout
            writeLog?("輸入框切換至非注音模式", ["蘋果配置": appleLayout, "預期配置": ours ?? "無"])
            return
        }
        let fresh = getOrCreateField(field.nameStr)
        guard let fresh else { return }
        let ours = fresh.mirrorController.followAppleSetInputMode()
        if ours != appleLayout {
            fresh.notZhuyinLayout = appleLayout
            return
        }
        writeLog?("輸入框換回注音", ["蘋果要的鍵盤配置": appleLayout])
        if currentItem === field { currentItem = fresh }
    }

    func returnToStillActiveClient(leaving field: FieldState) -> Bool {
        guard let name = activeClients.last, let back = fieldsByClient[name] else { return false }
        currentItem = back
        currentFieldIsActive = true
        appendItem("回到仍啟用的輸入框")
        writeLog?("回到仍啟用的輸入框", ["離開的輸入框": field.nameStr, "回到": name, "仍啟用的輸入框": activeClients.joined(separator: "、")])
        return true
    }

    func getOrCreateField(_ nameVal: String) -> FieldState? {
        fieldsByClient[nameVal] = nil
        return getField(nameVal)
    }

    func followMenuCommand(_ field: FieldState, modifiers: UInt32, during: [AppleZhuyinDebugLog.Event]) {
        let ours = field.mirrorController
        currentChangeCountsAsPick = ours.isCandidateWindowOpen
        let marked = during.compactMap { line -> (String, Bool)? in
            if case .composition(let t, let previewing) = line { return (t, previewing) }
            return nil
        }
        let applePreview: String? = marked.last.flatMap { $0.1 ? $0.0 : nil }
        let placedPanel = during.contains { if case .markedRangeReply = $0 { return true }; return false }
        let modifiersText = String(modifiers, radix: 16)
        let tabsBefore = ours.sortingTabsForLog
        switch ours.followAppleMenuCommand(carbonModifiers: modifiers, applePreview: applePreview, applePlacedPanel: placedPanel) {
        case .applied(let tag, let title, let possible):
            appendItem("照蘋果的選單指令做了")
            writeLog?("蘋果收到輸入法選單的指令", ["我們判斷是": title, "編號": tag, "可能的項目": possible.joined(separator: "、"),
                                       "當時按著的修飾鍵": modifiersText, "指令之前": tabsBefore,
                                       "指令之後": ours.sortingTabsForLog])
        case .undetermined(let reason, let possible):
            appendItem("選單指令看不出是哪一項")
            writeLog?("蘋果收到輸入法選單的指令，我們沒有照做", ["為什麼": reason, "可能的項目": possible.joined(separator: "、"),
                                                "當時按著的修飾鍵": modifiersText, "指令之前": tabsBefore])
            if field.divergedInSegment == nil, !(ours.composedText.isEmpty && field.appleComposition.isEmpty) { field.divergedInSegment = reason }
        }
    }

    func deliverAnswer(_ answers: [AppleZhuyinDebugLog.Event], provide thatCopy: FieldState) {
        var engineRead: (selection: NSRange, left: String, right: String?)?
        var lastSelection: NSRange?
        var pendingLeft: String?
        var cursors: [NSRange?] = []
        for r in answers {
            switch r {
            case .cursorAnswer(let textRange):
                cursors.append(textRange)
                if textRange != lastSelection { pendingLeft = nil }
                lastSelection = textRange
            case .contextText(let textRange, let textVal):
                guard let s = lastSelection else { appendItem("不是引擎讀前後文的讀取"); continue }
                let needsLeft = (s.location | s.length) != 0
                let leftRange = NSRange(location: max(s.location - 15, 0), length: min(15, s.location))
                let rightRange = NSRange(location: s.location, length: 15)
                if needsLeft, pendingLeft == nil, textRange == leftRange {
                    pendingLeft = textVal ?? ""
                } else if textRange == rightRange, !needsLeft || pendingLeft != nil {
                    engineRead = (s, needsLeft ? pendingLeft ?? "" : "", textVal)
                    pendingLeft = nil
                    lastSelection = nil
                } else {
                    appendItem("不是引擎讀前後文的讀取")
                }
            case .clientBundleID(let id):
                logHasClientBundleID = true
                thatCopy.mirrorController.fakeDocument.bundleIdentifier = id
                thatCopy.appHasNoIdentifier = id.isEmpty
            case .incrementalSearchReply(let yes):
                thatCopy.mirrorController.clientSaysIncrementalSearch = yes
            default: break
            }
        }
        if let read = engineRead {
            if thatCopy.mirrorController.composedText.isEmpty {
                let document = thatCopy.mirrorController.fakeDocument
                let safeLoc = UInt(max(0, read.selection.location))
                let safeLen = UInt(max(0, read.selection.length))
                let difference = document.difference(fromLeft: read.left, right: read.right ?? "",
                                                     cursor: safeLoc)
                document.resetDocumentLeft(read.left, right: read.right ?? "", cursorAt: safeLoc,
                                selectionLength: safeLen)
                thatCopy.mirrorController.markFakeDocTrustedOffline()
                if let difference {
                    appendItem("打字程式回答的前後文跟我們手上的不一樣，整份換掉")
                    writeLog?("已同步前後文差異", ["差異": difference])
                } else {
                    appendItem("打字程式回答的前後文跟我們手上的一樣")
                }
            } else {
                writeLog?("蘋果問了前後文但我們的組字區不是空的", ["我們的組字區": thatCopy.mirrorController.composedText,
                                                  "蘋果的組字區": thatCopy.appleComposition])
                appendItem("蘋果問前後文時我們還在組字")
            }
        }
        thatCopy.mirrorController.fakeDocument.reportsCursorNotFound = !cursors.isEmpty && cursors.allSatisfy { $0 == nil }
    }

    func ourLayerSaid(_ eventVal: MirrorZhuyinController.happenedEvent, _ thatCopy: FieldState) {
        switch eventVal {
        case .compositionChanged:
            updateSyllables(thatCopy)
        case .commit(let textVal):
            let notZhuyin = thatCopy.notZhuyinLayout.map { "這個輸入框當時用的不是注音（蘋果要的鍵盤配置是「\($0)」），注音對不起來" }
            if thatCopy.divergedInSegment == nil && notZhuyin == nil { noteReadings(thatCopy, committed: textVal) }
            currentGroup?.ourCommit.append((textVal, thatCopy.syllableList, thatCopy.divergedInSegment ?? notZhuyin))
            thatCopy.syllableList = []
            thatCopy.divergedInSegment = nil
        case .didOpenCandidateWindow:
            let source = thatCopy.mirrorController.layoutDescription["排法從哪來"] as? String
            if source != MirrorZhuyinController.layoutIsFromApple, source != MirrorZhuyinController.layoutIsEmpty, source != MirrorZhuyinController.layoutIsVertical {
                appendItem("選字視窗沒有照蘋果的排版程式排")
            }
        case .lostSync(let cause):
            thatCopy.divergedInSegment = cause
            appendItem("跟丟了")
        case .highlightUnknownReason(let cause):
            writeLog?("算不出反白", ["為什麼": cause])
        case .onUnpreparedSelector(let issue, let targetRole):
            writeLog?("蘋果那段程式問了我們沒準備的事", ["問題": issue, "問誰": targetRole])
        case .panelExpandedOrCollapsed(let expanded, let key):
            let name = expanded ? "照蘋果的規則展開選字視窗" : "照蘋果的規則收起選字視窗"
            appendItem(name)
            writeLog?(name, ["選字視窗收到的指令": key])
        case .panelLinesDoNotMatchApple(let reason):
            appendItem("選字視窗的行對不上蘋果")
            writeLog?("選字視窗行數不符", ["原因": reason])
        }
    }

    func pairedCharacterReadings(of cell: ZhuyinSyllable) -> [String] {
        let characters = Array(cell.textVal)
        let syllables = cell.syllables.isEmpty ? [cell.zhuyinText] : cell.syllables
        let paired = cell.isRealSyllable && syllables.count == characters.count && !syllables.contains(where: \.isEmpty)
        return paired ? syllables : Array(repeating: "", count: characters.count)
    }

    func noteReadings(_ field: FieldState, committed text: String) {
        let document = field.mirrorController.fakeDocument
        let range = document.lastCommittedRange
        guard range.location != NSNotFound, range.length == (text as NSString).length else { return }
        var notes: [Any] = []
        for (number, cell) in field.syllableList.enumerated() {
            let characters = Array(cell.textVal)
            let readings = pairedCharacterReadings(of: cell)
            for (character, reading) in zip(characters, readings) {
                let note: Any = reading.isEmpty ? NSNull() : (["注音": reading, "是標點": false, "第幾格": number] as NSDictionary)
                for _ in 0..<String(character).utf16.count { notes.append(note) }
            }
        }
        guard notes.count == range.length else { return }
        document.setRange(range, notes: notes)
    }

    func readingsOfLeft(_ field: FieldState, left: String) -> [String]? {
        let document = field.mirrorController.fakeDocument
        let whole = document.documentText as NSString
        let notes = document.cellNotes
        let end = document.markedRange.location != NSNotFound
            ? min(document.markedRange.location, whole.length)
            : min(document.selection.location, whole.length)
        let start = end - (left as NSString).length
        guard notes.count == whole.length, start >= 0, end <= whole.length,
              whole.substring(with: NSRange(location: start, length: end - start)) == left else { return nil }
        var readings: [String] = []
        var unit = start
        for character in left {
            guard unit >= 0, unit < notes.count else { return nil }
            let note = notes[unit] as? NSDictionary
            readings.append((note?["注音"] as? String) ?? "")
            unit += String(character).utf16.count
        }
        return readings
    }

    func updateSyllables(_ thatCopy: FieldState) {
        let readVal = thatCopy.readSyllables
        let newSyllables = readVal.syllables
        let chineseStr = readVal.convertedChinesePart as NSString
        func slice(_ from: Int, _ to: Int) -> String {
            let a = max(0, min(from, chineseStr.length)), b = max(a, min(to, chineseStr.length))
            return chineseStr.substring(with: NSRange(location: a, length: b - a))
        }
        var cells: [ZhuyinSyllable] = []
        var posVal = 0
        let pendingStr = readVal.pendingSyllable.replacingOccurrences(of: "ˉ", with: "")
        let cursorPos = max(0, min(readVal.cursorCharIndex, chineseStr.length))
        let composedText = thatCopy.mirrorController.composedText
        let prevVal = slice(0, cursorPos), afterIdx = slice(cursorPos, chineseStr.length)
        let displayedPending: String = {
            let whole = composedText as NSString
            let prevLen = (prevVal as NSString).length
            let afterLen = (afterIdx as NSString).length
            guard composedText.hasPrefix(prevVal), composedText.hasSuffix(afterIdx),
                  prevLen >= 0, afterLen >= 0, whole.length >= prevLen + afterLen else { return pendingStr }
            return whole.substring(with: NSRange(location: prevLen,
                                                 length: whole.length - prevLen - afterLen))
        }()
        var insertedPending = displayedPending.isEmpty && pendingStr.isEmpty
        func insertPendingReading() {
            if !insertedPending {
                cells.append(ZhuyinSyllable(zhuyinText: pendingStr, textVal: displayedPending, autoComposedText: displayedPending, isPunctuation: false, hasIncompleteSyllable: true))
                insertedPending = true
            }
        }
        for syllableStr in newSyllables {
            if posVal >= cursorPos { insertPendingReading() }
            let n = max(0, syllableStr.charCount)
            let textVal = posVal + n <= chineseStr.length ? slice(posVal, posVal + n) : ""
            cells.append(ZhuyinSyllable(zhuyinText: syllableStr.zhuyinText, textVal: textVal, autoComposedText: textVal, isPunctuation: syllableStr.isPunctuation, syllables: syllableStr.syllables))
            posVal += n
        }
        if posVal < chineseStr.length {
            if posVal >= cursorPos { insertPendingReading() }
            let rest = slice(posVal, chineseStr.length)
            cells.append(ZhuyinSyllable(zhuyinText: "", textVal: rest, autoComposedText: rest, isPunctuation: false, withoutReading: true))
        }
        insertPendingReading()
        let joinedText = cells.map(\.textVal).joined()
        if joinedText != composedText, !thatCopy.mirrorController.isCandidateWindowOpen {
            appendItem("音節拆不出組字區")
            writeLog?("音節拆不出組字區", ["組字區": composedText, "拆出來接起來": joinedText,
                                  "格": cells.map { "\($0.zhuyinText)=\($0.textVal)" }.joined(separator: " ")])
        }
        let uncovered = readVal.uncoveredReading
        if !uncovered.isEmpty, thatCopy.divergedInSegment == nil {
            thatCopy.divergedInSegment = "蘋果自己的切法有注音沒有對到任何字（「\(uncovered)」），這一段每個字的注音對不起來"
            appendItem("注音有一部分沒有對到字")
        }
        let oldVal = thatCopy.syllableList
        let mapping = longestCommonSubsequence(oldVal.map { $0.zhuyinText + ($0.withoutReading ? "#" : "") }, cells.map { $0.zhuyinText + ($0.withoutReading ? "#" : "") })
        let merged = mergedSegments(old: oldVal, new: cells, matched: mapping)
        var resultVal: [ZhuyinSyllable] = []
        for (i, cell) in cells.enumerated() {
            if let j = mapping[i] {
                var s = oldVal[j]
                s.zhuyinText = cell.zhuyinText; s.isPunctuation = cell.isPunctuation; s.hasIncompleteSyllable = cell.hasIncompleteSyllable; s.withoutReading = cell.withoutReading
                s.syllables = cell.syllables
                if !currentChangeCountsAsPick && !s.wasUserPicked { s.autoComposedText = cell.textVal }
                s.textVal = cell.textVal
                resultVal.append(s)
            } else if let run = merged[i] {
                var s = cell
                let olds = oldVal[run]
                if currentChangeCountsAsPick || olds.contains(where: \.wasUserPicked) { s.autoComposedText = olds.map(\.autoComposedText).joined() }
                resultVal.append(s)
            } else {
                resultVal.append(cell)
            }
        }
        thatCopy.syllableList = resultVal
    }

    func mergedSegments(old: [ZhuyinSyllable], new: [ZhuyinSyllable], matched: [Int?]) -> [Int: Range<Int>] {
        func syllables(_ s: ZhuyinSyllable) -> [String] { s.syllables.isEmpty ? [s.zhuyinText] : s.syllables }
        let oldMatched = Set(matched.compactMap { $0 })
        var result: [Int: Range<Int>] = [:]
        var i = 0
        while i < new.count {
            guard matched[i] == nil else { i += 1; continue }
            let runStart = i
            while i < new.count, matched[i] == nil { i += 1 }
            let lowOld = (0..<runStart).reversed().lazy.compactMap { matched[$0] }.first.map { $0 + 1 } ?? 0
            let highOld = (i..<new.count).lazy.compactMap { matched[$0] }.first ?? old.count
            var from = lowOld
            for n in runStart..<i where new[n].isRealSyllable {
                let want = syllables(new[n])
                var found: Range<Int>?
                var start = from
                while start < highOld, found == nil {
                    var got: [String] = [], end = start
                    while end < highOld, got.count < want.count, !oldMatched.contains(end), old[end].isRealSyllable {
                        got += syllables(old[end]); end += 1
                        if got == want { found = start..<end }
                    }
                    if found == nil { start += 1 }
                }
                if let found, found.count > 1 { result[n] = found; from = found.upperBound }
            }
        }
        return result
    }

    func longestCommonSubsequence(_ a: [String], _ b: [String]) -> [Int?] {
        let n = a.count, m = b.count
        var dpTable = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    dpTable[i][j] = a[i] == b[j] ? dpTable[i + 1][j + 1] + 1 : max(dpTable[i + 1][j], dpTable[i][j + 1])
                }
            }
        }
        var mapping = [Int?](repeating: nil, count: m)
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] { mapping[j] = i; i += 1; j += 1 }
            else if dpTable[i + 1][j] >= dpTable[i][j + 1] { i += 1 } else { j += 1 }
        }
        return mapping
    }

    func flushCurrentGroup() {
        guard var groupItem = currentGroup else { return }
        currentGroup = nil
        let thatCopy = groupItem.field
        let boundary = min(groupItem.linesBeforeHandled ?? groupItem.lines.count, groupItem.lines.count)
        let afterLines = Array(groupItem.lines[boundary...])
        for (index, line) in afterLines.enumerated() {
            switch line {
            case .composition(let t, let previewing):
                guard let field = thatCopy else { continue }
                field.appleComposition = t; field.appleCandidatePanelOpen = previewing
                let rest = afterLines[(index + 1)...].prefix { next in
                    switch next { case .composition, .commit: return false; default: return true }
                }
                let placedAgain = previewing && rest.contains { if case .markedRangeReply = $0 { return true }; return false }
                applyKeylessPanelAction(field, panelPlacedAgain: placedAgain)
            case .commit(let t, _):
                groupItem.appleCommit.append(t)
                thatCopy?.appleComposition = ""; thatCopy?.appleCandidatePanelOpen = false
                if let thatCopy { appleCommitted?(thatCopy, t, isCommitEnter(groupItem.Event.isMatch)) }
            default: break
            }
        }
        defer {
            if let inspectDetail = diagnostics?.inspectDetail, let thatCopy {
                inspectDetail(describe(groupItem.Event.isMatch) + (groupItem.appleCommit.isEmpty ? "" : "　蘋果上字「\(groupItem.appleCommit.joined(separator: "／"))」"),
                   thatCopy.mirrorController.composedText, thatCopy.appleComposition, thatCopy.syllableList)
            }
        }
        if let thatCopy, groupItem.appleCommit.isEmpty, thatCopy.mirrorController.composedText != thatCopy.appleComposition, thatCopy.mirrorController.isCandidateWindowOpen,
           thatCopy.appleCandidatePanelOpen {
            currentChangeCountsAsPick = true
            if thatCopy.mirrorController.syncHighlightFromApplePreview(thatCopy.appleComposition) { appendItem("照蘋果的預覽跟上反白") }
            currentChangeCountsAsPick = false
        }
        if let field = thatCopy, field.mayHaveStartedBeforeCapture {
            field.mayHaveStartedBeforeCapture = false
            let committedOther = !groupItem.appleCommit.isEmpty && groupItem.appleCommit != groupItem.ourCommit.map(\.textVal)
            if committedOther || field.mirrorController.composedText != field.appleComposition {
                field.startedBeforeCapture = true
                appendItem("開始抓字之前就在組的那一段")
                writeLog?("開始抓字時這個輸入框正在組字", ["說明": "這一段的頭幾個鍵是開始讀紀錄之前按的，跟到它上字為止，不記、不框"])
            }
        }
        if let field = thatCopy, field.startedBeforeCapture {
            if !groupItem.appleCommit.isEmpty || groupItem.silentCommitText != nil || !groupItem.ourCommit.isEmpty {
                writeLog?("開始抓字之前就在組的那一段上字了，沒有記", ["字數": groupItem.appleCommit.joined().count])
            }
            if field.appleComposition.isEmpty {
                if !field.mirrorController.composedText.isEmpty { field.mirrorController.clearCompositionWithoutCommit() }
                field.syllableList = []
                field.divergedInSegment = nil
                field.startedBeforeCapture = false
                if framing?.field === field { framing = nil }
            }
            return
        }
        for resolved in resolvedSegments(of: groupItem, field: thatCopy) {
            resolved.items.forEach { appendItem($0) }
            if let line = resolved.log { writeLog?(line.event, line.fields) }
            record(resolved.segment)
        }
        if let thatCopy {
            let ourSide = thatCopy.mirrorController.composedText, appleSide = thatCopy.appleComposition
            if ourSide == appleSide {
                appendItem("組字區一樣")
                if appleSide.isEmpty, thatCopy.divergedInSegment != nil {
                    // Both sides deleted to nothing without a commit: the stretch that went out of sync is gone, so
                    // what is typed next is a new stretch (as when Apple alone ends up empty, below).
                    thatCopy.syllableList = []
                    thatCopy.divergedInSegment = nil
                    appendItem("對齊：兩邊都刪光，分岔標記清掉")
                }
            } else {
                appendItem("組字區不一樣")
                if thatCopy.divergedInSegment == nil {
                    thatCopy.divergedInSegment = "組字區分岔過：我們是「\(ourSide)」、蘋果是「\(appleSide)」"
                    writeLog?("我們的組字區跟蘋果不一樣", ["我們": ourSide, "蘋果": appleSide, "事件": describe(groupItem.Event.isMatch),
                                               "說明": "這一段記下來時會標成不可信"])
                }
                if appleSide.isEmpty {
                    thatCopy.mirrorController.clearCompositionWithoutCommit()
                    thatCopy.syllableList = []
                    thatCopy.divergedInSegment = nil
                    appendItem("對齊：清空不上字")
                }
            }
        }
        if case .keyEvent(_, 51, _, _, _) = groupItem.Event.isMatch, groupItem.startedWithEmptyComposition, groupItem.appleConsumed == false {
            appendItem("倒退刪掉已經上字的字")
        }
        if case .keyEvent = groupItem.Event.isMatch, let a = groupItem.appleConsumed, let b = groupItem.weConsumed, a != b {
            appendItem("吃下與否不一樣")
            writeLog?("同一個鍵兩邊吃下與否不一樣", ["事件": describe(groupItem.Event.isMatch), "蘋果吃下": a, "我們吃下": b])
        }
    }

    struct ResolvedSegment {
        let segment: CapturedSegment
        var items: [String] = []
        var log: (event: String, fields: [String: Any])? = nil
    }

    /// The segments `flushCurrentGroup` records for a fed group (Apple's commits paired with ours, each with the reason it
    /// cannot be trusted), with the diagnostics and log lines that go with them. Reads state only, so the last commit of a
    /// group not flushed yet can be worked out the same way (`currentPendingLiveCommit`).
    func resolvedSegments(of group: EventGroup, field thatCopy: FieldState?) -> [ResolvedSegment] {
        var out: [ResolvedSegment] = []
        var ourCommit = group.ourCommit
        let fieldName = thatCopy?.nameStr ?? "?"
        let time = group.Event.timestamp
        if let silentText = group.silentCommitText, group.appleCommit.isEmpty, let ours = ourCommit.first {
            out.append(ResolvedSegment(
                segment: CapturedSegment(textVal: silentText, syllableList: ours.syllableList, ourComputedText: ours.textVal, field: fieldName,
                                         timestamp: time,
                                         untrustedReason: "打字的程式要求輸入法上字，但它自己把這段字丟掉了（安靜上字），畫面上沒有出現這段字"),
                items: ["安靜上字"]))
            ourCommit.removeFirst()
        }
        let parseIntRange = max(ourCommit.count, group.appleCommit.count)
        for k in 0..<parseIntRange {
            let ours = k < ourCommit.count ? ourCommit[k] : nil
            let appleVal = k < group.appleCommit.count ? group.appleCommit[k] : nil
            if let appleVal, let ours {
                var cause = ours.didDiverge
                var items: [String] = []
                if ours.textVal != appleVal {
                    items.append("上字時兩邊的字不一樣")
                    cause = cause ?? "上字時我們算的是「\(ours.textVal)」，蘋果送出的是「\(appleVal)」"
                }
                out.append(ResolvedSegment(
                    segment: CapturedSegment(textVal: appleVal, syllableList: ours.syllableList, ourComputedText: ours.textVal, field: fieldName,
                                             timestamp: time, untrustedReason: cause),
                    items: items))
            } else if let appleVal, case .keyEvent = group.Event.isMatch, group.weConsumed == false, group.appleConsumed == true {
                var cause: String? = nil
                if appleVal != "。" {
                    cause = "蘋果上了「\(appleVal)」，但我們那一層沒有處理這一鍵；照機器碼只有「連按兩下空白換成句號」會這樣，這一次不是那一種"
                }
                if let diverged = thatCopy?.divergedInSegment { cause = cause.map { "\($0)；\(diverged)" } ?? diverged }
                out.append(ResolvedSegment(
                    segment: CapturedSegment(textVal: appleVal, syllableList: [ZhuyinSyllable(zhuyinText: appleVal, textVal: appleVal, autoComposedText: appleVal, isPunctuation: true)],
                                             ourComputedText: "", field: fieldName, timestamp: time, untrustedReason: cause),
                    items: ["輸入法框架自己上的字"]))
            } else if let appleVal, let layout = thatCopy?.notZhuyinLayout {
                out.append(ResolvedSegment(
                    segment: CapturedSegment(textVal: appleVal, syllableList: [], ourComputedText: "", field: fieldName, timestamp: time,
                                             untrustedReason: "這個輸入框當時用的不是注音（蘋果要的鍵盤配置是「\(layout)」），沒有這一段的注音"),
                    items: ["不是注音模式時蘋果上的字"]))
            } else if let appleVal {
                out.append(ResolvedSegment(
                    segment: CapturedSegment(textVal: appleVal, syllableList: [], ourComputedText: "", field: fieldName, timestamp: time,
                                             untrustedReason: "蘋果上了這段字，但我們那一層沒有同時上字，沒有這一段的注音"),
                    items: ["蘋果上了字但我們沒有"],
                    log: ("蘋果上了字但我們沒有對應的那一段", ["蘋果送出去的字": appleVal,
                                                 "我們的組字區": thatCopy?.mirrorController.composedText ?? ""])))
            } else if let ours {
                var cause = "沒看到蘋果上字的那一行（系統紀錄可能漏了這一行，也可能蘋果沒有上字），字是我們自己算的"
                if let diverged = ours.didDiverge { cause += "；\(diverged)" }
                out.append(ResolvedSegment(
                    segment: CapturedSegment(textVal: ours.textVal, syllableList: ours.syllableList, ourComputedText: ours.textVal, field: fieldName,
                                             timestamp: time, untrustedReason: cause),
                    items: ["我們上了字但蘋果沒有"],
                    log: ("我們上了字但蘋果沒有", ["我們算的字": ours.textVal, "蘋果的組字區": thatCopy?.appleComposition ?? ""])))
            }
        }
        return out
    }

    func applyKeylessPanelAction(_ field: FieldState, panelPlacedAgain: Bool) {
        let ours = field.mirrorController
        guard ours.isCandidateWindowOpen else { return }
        if field.appleCandidatePanelOpen, panelPlacedAgain {
            currentChangeCountsAsPick = true
            if ours.followAppleSortingTabClick(applePreview: field.appleComposition) {
                appendItem("照蘋果在選字視窗裡點了分頁")
            } else {
                appendItem("蘋果在選字視窗裡點了分頁但看不出是哪一頁")
                let reason = "在蘋果的選字視窗上用滑鼠點了分頁，我們看不出是哪一頁（沒有一頁、或不只一頁的第一個字預覽出來是「\(field.appleComposition)」）"
                writeLog?("蘋果在選字視窗裡點了分頁但看不出是哪一頁", ["說明": reason])
                if field.divergedInSegment == nil { field.divergedInSegment = reason }
            }
            currentChangeCountsAsPick = false
            return
        }
        if field.appleCandidatePanelOpen {
            guard ours.composedText != field.appleComposition else { return }
            currentChangeCountsAsPick = true
            if ours.syncHighlightFromApplePreview(field.appleComposition) { appendItem("照蘋果的預覽跟上反白") }
            else { appendItem("蘋果在選字視窗裡換了預覽但我們這一排對不到") }
            currentChangeCountsAsPick = false
        } else {
            currentChangeCountsAsPick = true
            if ours.selectCandidateMatchingAppleComposition(field.appleComposition) {
                appendItem("照蘋果在選字視窗裡點兩下選定")
            } else {
                appendItem("蘋果在選字視窗裡選定但對不到")
                ours.selectCurrentHighlightAfterLosingTrack(
                    "蘋果在選字視窗裡選定了一個字（沒有按鍵，應該是滑鼠點兩下），我們這一排裡沒有能變成「\(field.appleComposition)」的候選字")
            }
            currentChangeCountsAsPick = false
        }
    }

}
