import Foundation
import ObjectiveC
import ZyfixerCore

@objc private protocol AppleZhuyinLayerProtocol {
    @objc(addZhuyinInput:) func feedReading(_ symbolStr: String) -> Bool
    @objc(addNonZhuyinInput:) func feedNonBopomofo(_ symbolStr: String) -> Bool
    @objc(reset) func resetAll()
    @objc(composedText) var composedText: NSObject? { get }
    @objc(inputBuffer) var fullReading: NSObject? { get }
    @objc(inputBufferSplittingLengths) var splitReading: [NSNumber]? { get }
    @objc(composedBufferSplittingLengths) var syllableCharCounts: [NSNumber]? { get }
    @objc(syllableBuffersAggregateString) var pendingSyllable: NSObject? { get }
    @objc(composedBufferCursorLocation) var cursorCharIndex: UInt { get }
    @objc(inputCursorLocation) var cursorReadingIndex: UInt { get }
    @objc(composedBuffer) var convertedChinesePart: NSObject? { get }
    @objc(bufferSplittingLengthsIndex) var editingSyllableIndex: UInt { get }
}

private final class EngineDelegateSink: NSObject {
    @objc(inputModeNameForMecabraEngine:)
    func currentInputMethodID(_ engineRef: Any) -> String { "com.apple.inputmethod.TCIM.Zhuyin" }

    @objc(mecabraEngine:didUpdateComposedText:withCursorLocation:)
    func compositionDidChange(_ engineRef: Any, _ content: Any, _ cursorPos: UInt) {}

    @objc(mecabraEngine:willDropComposedText:)
    func willDropComposition(_ engineRef: Any, _ content: Any) {}

    static func declareInputModeIdentity() -> Bool {
        guard let modeIdentity = objc_getProtocol("CIMMecabraZhuyinEngineDelegate") else { return false }
        if class_conformsToProtocol(self, modeIdentity) { return true }
        return class_addProtocol(self, modeIdentity)
    }
}

public struct ZhuyinSyllable {
    public var zhuyinText: String
    public var charCount: Int
    public var isPunctuation: Bool
    public var syllables: [String] = []
}

public final class ZhuyinEngineBridge {

    public static func create() -> (bridgeRef: ZhuyinEngineBridge?, creationError: String?) {
        guard AppleEngineRuntime.loadCoreChineseEngine() else {
            return (nil, "這台電腦上載不到系統的中文輸入引擎")
        }
        guard let clsObj = NSClassFromString("CIMMecabraZhuyinEngine") as? NSObject.Type else {
            return (nil, "這個版本的 macOS 裡沒有注音那一層（系統改過了）")
        }
        guard isUsingEngineHome() else {
            return (nil, "還沒把家目錄換成我們自己準備的那一份，為了不動到你真正的詞庫，這條路不走")
        }
        AppleSharedData.prepare()
        guard EngineDelegateSink.declareInputModeIdentity() else {
            return (nil, "這個版本的 macOS 裡找不到那顆引擎要的代理身分（系統改過了）")
        }
        let delegateObj = EngineDelegateSink()
        let emptyValue = clsObj.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        guard let emptyValue,
              let builtInstance = (emptyValue as AnyObject).perform(NSSelectorFromString("initWithDelegate:"),
                                                  with: delegateObj)?.takeUnretainedValue() else {
            return (nil, "注音那一層建不起來")
        }
        let bridgeRef = ZhuyinEngineBridge(inside: builtInstance, delegateObj: delegateObj)
        _ = (builtInstance as AnyObject).perform(NSSelectorFromString("zhuyinEngine"))
        guard bridgeRef.feedBopomofo("ㄊ"), bridgeRef.composedText == "ㄊ" else {
            return (nil, "注音那一層建起來了，但餵一個注音進去它算不出東西")
        }
        bridgeRef.resetSameInstance()
        return (bridgeRef, nil)
    }

    private static func flushAppleZhuyinToDisk() {
        _ = ZhuyinFlush.flushAndWait()
    }

    public static func realHomeDirectory() -> String {
        if let itemEntry = getpwuid(getuid()), let filePath = itemEntry.pointee.pw_dir {
            return String(cString: filePath)
        }
        return NSHomeDirectory()
    }

    public static func isUsingEngineHome() -> Bool {
        let currentlyShown = NSHomeDirectory()
        return !currentlyShown.isEmpty && currentlyShown != realHomeDirectory()
    }

    public static func prepareAndSwitchEngineHome(at: String) -> String? {
        flushAppleZhuyinToDisk()
        if let errMsg = copyDictionaryAndLearningData(at: at) { return errMsg }
        AppleEngineRuntime.pointHome(at: at)
        guard isUsingEngineHome() else {
            return "家目錄換不過去（系統已經先問過一次了）"
        }
        return nil
    }

    public static func recopyDictionaryAndLearningData(at: String) -> String? {
        copyDictionaryAndLearningData(at: at)
    }

    public static var missingOnLastCopy: [String] = []

    private enum FolderState {
        case hasItem([String])
        case missingItems
        case unreadable(Int32)
    }

    private static func listDir(_ folderPath: String) -> FolderState {
        do { return .hasItem(try FileManager.default.contentsOfDirectory(atPath: folderPath)) } catch let errMsg as NSError {
            let bridgeRef = errMsg.userInfo[NSUnderlyingErrorKey] as? NSError
            let errCode = (bridgeRef?.domain == NSPOSIXErrorDomain) ? Int32(clamping: bridgeRef?.code ?? 0) : 0
            if errCode == ENOENT || (errCode == 0 && errMsg.code == NSFileReadNoSuchFileError) { return .missingItems }
            return .unreadable(errCode)
        }
    }

    private static func copyDictionaryAndLearningData(at: String) -> String? {
        let fileMgr = FileManager.default
        let realHome = realHomeDirectory()
        let lexiconSource = (realHome as NSString).appendingPathComponent("Library/Dictionaries")
        let learningDataSource = (realHome as NSString)
            .appendingPathComponent("Library/Containers/com.apple.inputmethod.TCIM/Data/Library/LanguageModeling")
        let lexiconDest = (at as NSString).appendingPathComponent("Library/Dictionaries")
        let learningDataDest = (at as NSString).appendingPathComponent("Library/LanguageModeling")

        for folderPath in [lexiconDest, learningDataDest] {
            do { try fileMgr.createDirectory(atPath: folderPath, withIntermediateDirectories: true) }
            catch { return "建不出引擎要用的資料夾（\(folderPath)）" }
        }
        missingOnLastCopy = []
        let lexiconFolderState: [String]
        switch listDir(lexiconSource) {
        case .hasItem(let entryNames): lexiconFolderState = entryNames
        case .missingItems:
            lexiconFolderState = []
            missingOnLastCopy.append("詞庫")
            for nameStr in (try? fileMgr.contentsOfDirectory(atPath: lexiconDest)) ?? []
            where nameStr.hasSuffix(".db") || nameStr.hasSuffix(".dat") {
                try? fileMgr.removeItem(atPath: (lexiconDest as NSString).appendingPathComponent(nameStr))
            }
        case .unreadable(let errCode):
            return "讀不到你的詞庫資料夾（\(lexiconSource)，錯誤碼 \(errCode)）"
        }
        let appleEntries = Set(lexiconFolderState.filter { $0.hasSuffix(".db") || $0.hasSuffix(".dat") })
        for nameStr in (try? fileMgr.contentsOfDirectory(atPath: lexiconDest)) ?? []
        where [".db", ".dat", ".db-journal", ".db-wal", ".db-shm"].contains(where: { nameStr.hasSuffix($0) }) && !appleEntries.contains(nameStr) {
            try? fileMgr.removeItem(atPath: (lexiconDest as NSString).appendingPathComponent(nameStr))
        }
        if !appleEntries.contains("DynamicPhraseLexicon_zh_Hant_zhuyin.db"), !missingOnLastCopy.contains("詞庫") {
            missingOnLastCopy.append("詞庫")
        }
        for nameStr in appleEntries {
            let fromIdx = (lexiconSource as NSString).appendingPathComponent(nameStr)
            let toIdx = (lexiconDest as NSString).appendingPathComponent(nameStr)
            try? fileMgr.removeItem(atPath: toIdx)
            do { try fileMgr.copyItem(atPath: fromIdx, toPath: toIdx) } catch let errMsg as NSError {
                let bridgeRef = (errMsg.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
                if errMsg.code == NSFileReadNoSuchFileError || errMsg.code == NSFileNoSuchFileError || bridgeRef == Int(ENOENT) { continue }
                return "你的詞庫資料夾裡的「\(nameStr)」複製不過來（\(errMsg.localizedDescription)）"
            }
        }
        let learningFolderState: [String]
        switch listDir(learningDataSource) {
        case .hasItem(let entryNames): learningFolderState = entryNames
        case .missingItems:
            missingOnLastCopy.append("學習資料")
            for nameStr in (try? fileMgr.contentsOfDirectory(atPath: learningDataDest)) ?? [] where nameStr.hasSuffix(".lm") {
                try? fileMgr.removeItem(atPath: (learningDataDest as NSString).appendingPathComponent(nameStr))
            }
            return nil
        case .unreadable(let errCode) where errCode == EPERM || errCode == EACCES:
            return "系統不讓 Zyfixer 讀取蘋果注音容器裡的學習資料（「想取用其他 App 的資料」那一問可能按了「不允許」）。"
                + "請到「系統設定 → 隱私權與安全性 → 完整磁碟取用權限」把「Zyfixer」打開，並重新開啟 Zyfixer。"
                + "打開之後就不會再問，每次開機也不會"
        default:
            return "讀不到輸入法容器裡那份學習資料（\(learningDataSource)）"
        }
        let learningFolders = learningFolderState.filter { $0.hasSuffix(".lm") }
        if learningFolders.isEmpty {
            missingOnLastCopy.append("學習資料")
            for nameStr in (try? fileMgr.contentsOfDirectory(atPath: learningDataDest)) ?? [] where nameStr.hasSuffix(".lm") {
                try? fileMgr.removeItem(atPath: (learningDataDest as NSString).appendingPathComponent(nameStr))
            }
            return nil
        }
        for nameStr in (try? fileMgr.contentsOfDirectory(atPath: learningDataDest)) ?? []
        where nameStr.hasSuffix(".lm") && !learningFolders.contains(nameStr) {
            try? fileMgr.removeItem(atPath: (learningDataDest as NSString).appendingPathComponent(nameStr))
        }
        var copiedCount = 0
        for nameStr in learningFolders {
            let fromIdx = (learningDataSource as NSString).appendingPathComponent(nameStr)
            let toIdx = (learningDataDest as NSString).appendingPathComponent(nameStr)
            try? fileMgr.removeItem(atPath: toIdx)
            if (try? fileMgr.copyItem(atPath: fromIdx, toPath: toIdx)) != nil { copiedCount += 1 }
        }
        guard copiedCount > 0 else {
            return "輸入法容器裡那份學習資料一個都複製不過來"
        }
        return nil
    }

    private(set) var nsObj: AnyObject
    private let delegateObj: EngineDelegateSink
    private var engineLayer: AppleZhuyinLayerProtocol { unsafeBitCast(nsObj, to: AppleZhuyinLayerProtocol.self) }

    private init(inside: AnyObject, delegateObj: EngineDelegateSink) {
        self.nsObj = inside
        self.delegateObj = delegateObj
    }

    public static func wrapReadOnly(_ engineObj: AnyObject) -> ZhuyinEngineBridge {
        ZhuyinEngineBridge(inside: engineObj, delegateObj: EngineDelegateSink())
    }

    @discardableResult
    public func feedBopomofo(_ symbolStr: String) -> Bool {
        engineLayer.feedReading(symbolStr.isEmpty ? " " : symbolStr)
    }

    @discardableResult
    public func feedPunctuation(_ symbolStr: String) -> Bool { engineLayer.feedNonBopomofo(symbolStr) }

    public func resetSameInstance() { engineLayer.resetAll() }

    private func readString(_ rawObject: NSObject?) -> String {
        guard let rawObject else { return "" }
        if let s = rawObject as? NSAttributedString { return s.string }
        if let s = rawObject as? NSString { return s as String }
        return ""
    }

    public var composedText: String { readString(engineLayer.composedText) }

    public var pendingSyllable: String { readString(engineLayer.pendingSyllable) }

    public var cursorCharIndex: Int {
        let raw = engineLayer.cursorCharIndex
        return raw == UInt(NSNotFound) ? 0 : (Int(exactly: raw) ?? 0)
    }

    public var convertedChinesePart: String { readString(engineLayer.convertedChinesePart) }

    public var syllables: [ZhuyinSyllable] {
        var fullChars = Array(readString(engineLayer.fullReading))
        let inProgressReading = pendingSyllable
        if !inProgressReading.isEmpty,
           let fromIdx = Int(exactly: engineLayer.cursorReadingIndex),
           fromIdx >= 0,
           inProgressReading.count <= fullChars.count - fromIdx {
            let toIdx = fromIdx + inProgressReading.count
            if String(fullChars[fromIdx..<toIdx]) == inProgressReading {
                fullChars.removeSubrange(fromIdx..<toIdx)
            }
        }
        return segmentsAndLeftover(fullChars).segments
    }

    public var uncoveredReading: String {
        var whole = Array(readString(engineLayer.fullReading))
        let typing = pendingSyllable
        if !typing.isEmpty,
           let from = Int(exactly: engineLayer.cursorReadingIndex),
           from >= 0,
           typing.count <= whole.count - from {
            let to = from + typing.count
            if String(whole[from..<to]) == typing { whole.removeSubrange(from..<to) }
        }
        return segmentsAndLeftover(whole).leftover
    }

    private func segmentsAndLeftover(_ fullChars: [Character]) -> (segments: [ZhuyinSyllable], leftover: String) {
        let cutLengths = (engineLayer.splitReading ?? []).map { $0.intValue }
        let charCounts = (engineLayer.syllableCharCounts ?? []).map { $0.intValue }
        var outItems: [ZhuyinSyllable] = []
        var posVal = 0
        for (itemIndex, byteLength) in cutLengths.enumerated() {
            guard byteLength > 0, posVal <= fullChars.count, byteLength <= fullChars.count - posVal else { break }
            let currentSeg = String(fullChars[posVal..<(posVal + byteLength)])
            posVal += byteLength
            let charCount = itemIndex < charCounts.count ? charCounts[itemIndex] : 1
            outItems.append(ZhuyinSyllable(zhuyinText: stripFirstToneMark(currentSeg),
                            charCount: charCount,
                            isPunctuation: currentSeg.isApplePunctuation,
                            syllables: splitIntoSyllables(currentSeg)))
        }
        return (outItems, posVal < fullChars.count ? String(fullChars[posVal...]) : "")
    }

    private func splitIntoSyllables(_ raw: String) -> [String] {
        var result: [String] = [], current = ""
        for c in raw {
            current.append(c)
            if c.unicodeScalars.count == 1, let u = c.unicodeScalars.first, String.isZhuyinToneScalar(u) {
                result.append(stripFirstToneMark(current)); current = ""
            }
        }
        if !current.isEmpty { result.append(stripFirstToneMark(current)) }
        return result
    }

    public var syllableReadings: [String] { syllables.filter { !$0.isPunctuation }.map { $0.zhuyinText } }

    public var rawEngineObject: AnyObject { nsObj }

    @discardableResult
    public func setSurroundingText(left: String, right: String, contextActionCode: Int = 2) -> Bool {
        guard let mecabraEnv = (nsObj as AnyObject)
            .perform(NSSelectorFromString("mecabraEnvironment"))?.takeUnretainedValue() else { return false }
        let envObject = mecabraEnv as AnyObject
        typealias putString = @convention(c) (AnyObject, Selector, NSString) -> Void
        typealias triggerReload = @convention(c) (AnyObject, Selector, Int) -> Void
        for (nameStr, content) in [("setLeftDocumentContext:", left), ("setRightDocumentContext:", right)] {
            let selectorCmd = NSSelectorFromString(nameStr)
            guard let methodImp = appleMethod(envObject, selectorCmd) else { return false }
            unsafeBitCast(methodImp, to: putString.self)(envObject, selectorCmd, content as NSString)
        }
        let reloadSel = NSSelectorFromString("adjustEnvironmentOnAction:")
        guard let reloadImp = appleMethod(envObject, reloadSel) else { return false }
        unsafeBitCast(reloadImp, to: triggerReload.self)(envObject, reloadSel, contextActionCode)
        return true
    }

    var currentSegmentDisplay: String? {
        let chineseTextPart = readString(engineLayer.convertedChinesePart)
        guard !chineseTextPart.isEmpty else { return nil }
        let segmentCharCounts = (engineLayer.syllableCharCounts ?? []).map { $0.intValue }
        guard let segIdx = Int(exactly: engineLayer.editingSyllableIndex),
              segIdx >= 0, segIdx < segmentCharCounts.count else { return nil }
        let numChars = segmentCharCounts[segIdx]
        guard numChars > 0 else { return nil }
        let cursorPos = Int(exactly: engineLayer.cursorCharIndex) ?? 0
        let startPos = cursorPos <= 0 ? 0 : max(0, cursorPos - numChars)
        let utf16 = chineseTextPart as NSString
        guard startPos >= 0, startPos <= utf16.length, numChars <= utf16.length - startPos else { return nil }
        return utf16.substring(with: NSRange(location: startPos, length: numChars))
    }

    private func stripFirstToneMark(_ syllableStr: String) -> String {
        syllableStr.replacingOccurrences(of: "ˉ", with: "")
    }
}

private extension String {
    var isApplePunctuation: Bool {
        guard !isEmpty else { return false }
        return unicodeScalars.allSatisfy { enginePunctuationSet.contains($0) }
    }
}

private let enginePunctuationSet = CharacterSet.punctuationCharacters
    .union(.whitespacesAndNewlines)
