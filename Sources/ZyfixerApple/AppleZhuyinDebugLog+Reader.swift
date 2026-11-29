import Cocoa
import ZyfixerCore

extension AppleZhuyinDebugLog {

    public final class Reader {
        private let startEpoch: Double
        private var processObj: Process?
        private var tailPart = Data()
        private let ioQueue = DispatchQueue(label: "蘋果注音除錯紀錄.讀取器", autoreleaseFrequency: .workItem)

        public private(set) var droppedUnparseableTimestamps = 0

        public var onEvent: ((TimedEvent) -> Void)?

        public init(startEpoch: Double) {
            self.startEpoch = startEpoch
        }

        public var onUnexpectedStop: ((_ cause: String, _ hadStarted: Bool) -> Void)?
        private var stoppedByUs = false

        @discardableResult
        public func start() -> String? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            p.arguments = ["stream", "--style", "ndjson", "--level", "debug", "--predicate",
                           "process == \"TCIM_Extension\" AND (messageType != debug OR eventMessage BEGINSWITH \"-bundleIdentifier produced\")"]
            let stdoutPipe = Pipe()
            p.standardOutput = stdoutPipe
            let stderrPipe = Pipe()
            p.standardError = stderrPipe
            let spokenText = LogStreamComplaint()
            stderrPipe.fileHandleForReading.readabilityHandler = { h in
                autoreleasepool {
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil; return }
                    spokenText.add(d)
                }
            }
            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                autoreleasepool {
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil; return }
                    self?.ioQueue.async { self?.didReceive(d) }
                }
            }
            p.terminationHandler = { [weak self] proc in
                guard let self, !self.stoppedByUs else { return }
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                spokenText.add(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                let said = spokenText.text
                let hadStarted = self.ioQueue.sync { self.hasStartedReceiving }
                self.onUnexpectedStop?("讀系統紀錄的程式（log stream）自己結束了（結束碼 \(proc.terminationStatus)"
                           + (said.isEmpty ? "）" : "，它說：\(said)）"), hadStarted)
            }
            do { try p.run() } catch { return "讀系統紀錄的程式（log stream）開不起來：\(error.localizedDescription)" }
            processObj = p
            return nil
        }

        public func stop() {
            stoppedByUs = true
            processObj?.terminate()
            processObj = nil
        }

        public let onReady = DispatchSemaphore(value: 0)
        private var hasStartedReceiving = false

        private func didReceive(_ d: Data) {
            if !hasStartedReceiving { hasStartedReceiving = true; onReady.signal() }
            tailPart.append(d)
            while let i = tailPart.firstIndex(of: 0x0A) {
                let lineText = String(decoding: tailPart[tailPart.startIndex..<i], as: UTF8.self)
                tailPart.removeSubrange(tailPart.startIndex...i)
                autoreleasepool {
                    parseLine(lineText)
                }
            }
        }

        private func parseLine(_ lineText: String) {
            guard let d = lineText.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let msgText = o["eventMessage"] as? String else { return }
            guard let handler = onEvent,
                  let eventVal = AppleZhuyinDebugLog.parseIntoEvents(msgText) else { return }
            guard let timestampStr = o["timestamp"] as? String,
                  let timestamp = AppleZhuyinDebugLog.parseTimestampSeconds(timestampStr) else {
                droppedUnparseableTimestamps += 1
                return
            }
            if timestamp < startEpoch { return }
            let pid = o["processID"] as? Int ?? 0
            guard ThisUser.ownsLogger(pid_t(truncatingIfNeeded: pid)) else { return }
            handler(TimedEvent(timestamp: timestamp, processObj: pid, isMatch: eventVal))
        }
    }

    public enum Event {
        case keyEvent(kind: Int, keyCode: UInt16, legacyModifiers: UInt32, chars: String?, charsIgnoringModifiers: String?)
        case mouseDown(kind: Int)
        case handle(consumed: Bool)
        case cursorAnswer(NSRange?)
        case contextText(textRange: NSRange, textVal: String?)
        case composition(String, previewing: Bool)
        case clientBundleID(String)
        case incrementalSearchReply(Bool)
        case commit(String, opensInsertWindow: Bool)
        case activate(wrapper: String, controller: String)
        case deactivate(wrapper: String, controller: String)
        case finish(wrapper: String, controller: String)
        case commitRequested(silent: Bool)
        case menuCommand
        case keyBindingCommand
        case setValueForTag
        case keyboardOverride(String)
        case touchBarCandidateAction
        case attributesReply(vertical: Bool, rect: NSRect?)
        case insertFinished
        case markedRangeReply
    }

    public struct TimedEvent {
        public let timestamp: Double
        public let processObj: Int
        public let isMatch: Event
        public init(timestamp: Double, processObj: Int, isMatch: Event) {
            self.timestamp = timestamp; self.processObj = processObj; self.isMatch = isMatch
        }
    }

    public static func parseIntoEvents(_ msgText: String) -> Event? {
        if msgText.hasPrefix("IMKXPCServer -handleEvent_Common: IMKEvent = ") {
            guard let clsObj = extractVal(msgText, "class: ", " "), let kindStr = extractVal(msgText, "kind: ", " "), let kind = Int(kindStr) else { return nil }
            if clsObj == "byek" {
                guard let keyCode = readIntField(msgText, "kcod") else { return nil }
                return .keyEvent(kind: kind, keyCode: UInt16(truncatingIfNeeded: keyCode), legacyModifiers: UInt32(truncatingIfNeeded: readIntField(msgText, "kmod") ?? 0),
                          chars: readTextField(msgText, "kuni"), charsIgnoringModifiers: readTextField(msgText, "kIMKUnmodifiedText"))
            }
            if clsObj == "suom" { return .mouseDown(kind: kind) }
            return nil
        }
        if msgText.hasPrefix("IMKXPCServer -handleEvent_Common: eventHandled=") {
            return .handle(consumed: msgText.hasPrefix("IMKXPCServer -handleEvent_Common: eventHandled=1"))
        }
        if msgText.hasPrefix("IPMDServerClientWrapper selectedRange (Reply block?) result 'resultRange' = ") {
            return .cursorAnswer(parseBraceRange(msgText))
        }
        if let r = msgText.range(of: "result AttributedString = "), msgText.hasPrefix("IPMDServerClientWrapper attributedSubstringFromRange: (Reply block?) for range=") {
            guard let textRange = parseRange(msgText) else { return nil }
            let suffixPart = String(msgText[r.upperBound...])
            return .contextText(textRange: textRange, textVal: suffixPart.hasPrefix("(null)") ? nil : stripAttributePrefix(suffixPart))
        }
        if msgText.hasPrefix("IMKServer activateServer_CommonWithClientWrapper:controller: ") {
            return .activate(wrapper: extractAddress(msgText, "senderWrapper =") ?? "?", controller: extractAddress(msgText, "controller = ") ?? "?")
        }
        if msgText.hasPrefix("IMKServer deactivateServer_CommonWithClientWrapper:controller: ") {
            return .deactivate(wrapper: extractAddress(msgText, "senderWrapper =") ?? "?", controller: extractAddress(msgText, "controller = ") ?? "?")
        }
        if msgText.hasPrefix("IMKServer sessionFinished_CommonWithClientWrapper:controller: ") {
            return .finish(wrapper: extractAddress(msgText, "senderWrapper =") ?? "?", controller: extractAddress(msgText, "controller = ") ?? "?")
        }
        if msgText.hasPrefix("IMKXPCServer -commitCompositionWithReply: Perform block invoked") { return .commitRequested(silent: false) }
        if msgText.hasPrefix("IMKXPCServer -doCommandBySelector:commandDictionary:reply: Perform block invoked")
            || msgText.hasPrefix("IMKXPCServer -doCommandBySelector:commandDictionary: Perform block invoked") {
            return .menuCommand
        }
        if msgText.hasPrefix("IMKXPCServer -didCommandBySelector:reply: Perform block invoked") { return .keyBindingCommand }
        if msgText.hasPrefix("IPMDServerClientWrapper attributesForCharacterIndex: (Reply block?) for index=0, result dict = ") {
            let vertical = msgText.contains("IMKTextOrientation = 0;")
            let rect = parseAttributesRect(msgText)
            return (vertical || rect != nil) ? .attributesReply(vertical: vertical, rect: rect) : nil
        }
        if msgText.hasPrefix("IPMDServerClientWrapper markedRangeValue (Reply block?) result NSValue->NSRange = ") {
            return .markedRangeReply
        }
        if msgText.hasPrefix("IMKXPCServer -setInputMethodProperty: Perform block invoked") { return .touchBarCandidateAction }
        if msgText.hasPrefix("IMKXPCServer -setValue:forTag:reply: Perform block invoked")
            || msgText.hasPrefix("IMKXPCServer -setValue:forTag: Perform block invoked") { return .setValueForTag }
        let overridePrefix = "IPMDServerClientWrapper overrideKeyboardWithKeyboardNamed: "
        if msgText.hasPrefix(overridePrefix) {
            let name = String(msgText.dropFirst(overridePrefix.count))
            if name == "(Reply block?) Invocation DONE" || name == "*ErrorHandler invoked*" { return nil }
            return .keyboardOverride(name)
        }
        if msgText == "IPMDServerClientWrapper insertText:replacementRange:validFlags: (Reply block?) Invocation DONE" {
            return .insertFinished
        }
        if msgText.hasPrefix("IMKXPCServer -commitCompositionWithDiscardMarkedTextFlag:("),
           let flag = extractVal(msgText, "DiscardMarkedTextFlag:(", ")") {
            return .commitRequested(silent: flag != "0")
        }
        let bundlePrefix = "-bundleIdentifier produced '"
        if msgText.hasPrefix(bundlePrefix), msgText.hasSuffix("'") {
            let id = String(msgText.dropFirst(bundlePrefix.count).dropLast())
            return .clientBundleID(id == "(null)" ? "" : id)
        }
        if msgText.hasPrefix("IPMDServerClientWrapper isIncrementalSearchInputContext: (Reply block?) result 'isIncrementalSearch' = ") {
            return .incrementalSearchReply(msgText.hasSuffix("= 1"))
        }
        if let parsedResult = parseTextMessage(msgText) {
            switch parsedResult.kind {
            case .composition: return .composition(parsedResult.content, previewing: hasThickUnderlineClause(msgText))
            case .commit: return .commit(parsedResult.content, opensInsertWindow: msgText.contains("insertText:replacementRange:validFlags:] ("))
            }
        }
        if msgText.hasPrefix("[IPMDServerClientWrapper setMarkedText:selectionRange:replacementRange:validFlags:] ("),
           msgText.hasSuffix(") =") { return .composition("", previewing: false) }
        return nil
    }

    static func extractVal(_ s: String, _ headIdx: String, _ tailIdx: String) -> String? {
        guard let a = s.range(of: headIdx) else { return nil }
        let afterIdx = s[a.upperBound...]
        guard let b = afterIdx.range(of: tailIdx) else { return String(afterIdx) }
        return String(afterIdx[..<b.lowerBound])
    }

    static func extractAddress(_ s: String, _ headIdx: String) -> String? {
        guard let a = s.range(of: headIdx) else { return nil }
        let afterIdx = s[a.upperBound...].drop { $0 == " " }
        let addrStr = afterIdx.prefix { $0.isHexDigit || $0 == "x" }
        return addrStr.isEmpty ? nil : String(addrStr)
    }

    static func readBytes(_ s: String, _ fieldName: String) -> [UInt8]? {
        guard let a = s.range(of: "\n    \(fieldName) = \"  paramtype: ") ?? s.range(of: "\(fieldName) = \"  paramtype: ") else { return nil }
        let afterIdx = s[a.upperBound...]
        guard let b = afterIdx.range(of: "bytes = 0x") else { return nil }
        let hexDigits = afterIdx[b.upperBound...].prefix { $0.isHexDigit }
        var byteData: [UInt8] = []
        var i = hexDigits.startIndex
        while i < hexDigits.endIndex, let j = hexDigits.index(i, offsetBy: 2, limitedBy: hexDigits.endIndex) {
            guard let v = UInt8(hexDigits[i..<j], radix: 16) else { return nil }
            byteData.append(v); i = j
        }
        return byteData
    }

    static func readIntField(_ s: String, _ fieldName: String) -> UInt64? {
        guard let b = readBytes(s, fieldName) else { return nil }
        var v: UInt64 = 0
        for (k, x) in b.prefix(8).enumerated() { v |= UInt64(x) << (8 * UInt64(k)) }
        return v
    }

    static func readTextField(_ s: String, _ fieldName: String) -> String? {
        guard let b = readBytes(s, fieldName), b.count % 2 == 0 else { return nil }
        var codeNum: [UInt16] = []
        for k in stride(from: 0, to: b.count, by: 2) { codeNum.append(UInt16(b[k]) | (UInt16(b[k + 1]) << 8)) }
        return String(utf16CodeUnits: codeNum, count: codeNum.count)
    }

    static func parseBraceRange(_ s: String) -> NSRange? {
        guard let a = s.lastIndex(of: "{"), let b = s.lastIndex(of: "}"), a < b else { return nil }
        let pairVals = s[s.index(after: a)..<b].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard pairVals.count == 2, let x = Int(pairVals[0]), let y = Int(pairVals[1]) else { return nil }
        if x >= 2147483647 || y >= 2147483647 { return nil }
        return NSRange(location: x, length: y)
    }

    public static func parseAttributesRect(_ msgText: String) -> NSRect? {
        guard let keyRange = msgText.range(of: "rectangle") else { return nil }
        let afterKey = msgText[keyRange.upperBound...]
        guard let openParen = afterKey.firstIndex(of: "("),
              let closeParen = afterKey[afterKey.index(after: openParen)...].firstIndex(of: ")") else { return nil }
        let body = afterKey[afterKey.index(after: openParen)..<closeParen]
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\""))
        let nums = body.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: trimSet)) }
        guard nums.count == 4,
              nums.allSatisfy(\.isFinite),
              nums[2] >= 0, nums[3] > 0,
              !(nums[0] == 0 && nums[1] == 0 && nums[2] == 0 && nums[3] == 0) else { return nil }
        return NSRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
    }

}

extension AppleZhuyinDebugLog {

    private enum TextMessageKind { case composition, commit }

    private static func parseTextMessage(_ msgText: String) -> (kind: TextMessageKind, content: String)? {
        let markerPrefixes = ["] (String) = ", "] (IMKSecureAttributedString) = "]
        for markerPrefix in markerPrefixes {
            guard let r = msgText.range(of: markerPrefix) else { continue }
            let prefixPart = String(msgText[..<r.lowerBound])
            let kind: TextMessageKind
            if prefixPart.hasSuffix("setMarkedText:selectionRange:replacementRange:validFlags:") { kind = .composition }
            else if prefixPart.hasSuffix("insertText:")
                        || prefixPart.hasSuffix("insertText:replacementRange:validFlags:") { kind = .commit }
            else { continue }
            guard prefixPart.contains("IPMDServerClientWrapper") else { continue }
            return (kind, stripAttributePrefix(String(msgText[r.upperBound...])))
        }
        return nil
    }

    static func parseRange(_ msgText: String) -> NSRange? {
        guard let startIdx = msgText.range(of: "for range={") else { return nil }
        let suffixPart = msgText[startIdx.upperBound...]
        guard let endMark = suffixPart.range(of: "}") else { return nil }
        let twoNumbers = suffixPart[..<endMark.lowerBound].split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard twoNumbers.count == 2, let a = Int(twoNumbers[0]), let b = Int(twoNumbers[1]) else { return nil }
        return NSRange(location: a, length: b)
    }

    static func stripAttributePrefix(_ s: String) -> String { splitAttributedDescription(s).text }

    static func hasThickUnderlineClause(_ line: String) -> Bool {
        guard let r = line.range(of: ") = ") else { return false }
        return splitAttributedDescription(String(line[r.upperBound...])).blocks.contains { $0.contains("NSUnderline = 2;") }
    }

    static func splitAttributedDescription(_ s: String) -> (text: String, blocks: [String]) {
        let c = Array(s)
        func blockStarts(at i: Int) -> Bool {
            guard c[i] == "{", i + 2 < c.count, c[i + 1] == "\n" else { return false }
            if c[i + 2] == "}" { return true }
            var j = i + 2
            for _ in 0..<4 { guard j < c.count, c[j] == " " else { return false }; j += 1 }
            let nameStart = j
            while j < c.count, c[j].isASCII, c[j].isLetter || c[j].isNumber || c[j] == "_" { j += 1 }
            return j > nameStart && j + 2 < c.count && c[j] == " " && c[j + 1] == "=" && c[j + 2] == " "
        }
        var text = ""
        var blocks: [String] = []
        var i = 0
        while i < c.count {
            if blockStarts(at: i) {
                var j = i + 1
                while j + 1 < c.count, !(c[j] == "\n" && c[j + 1] == "}") { j += 1 }
                blocks.append(String(c[(i + 1)..<min(j + 1, c.count)]))
                i = j + 2
                continue
            }
            text.append(c[i])
            i += 1
        }
        return (text, blocks)
    }

    public static func parseTimestampSeconds(_ s: String) -> Double? {
        let u = Array(s.utf8)
        func parseIntRange(_ a: Int, _ b: Int) -> Int? {
            guard b <= u.count else { return nil }
            var v = 0
            for k in a..<b { let c = Int(u[k]) - 48; guard c >= 0 && c <= 9 else { return nil }; v = v * 10 + c }
            return v
        }
        if u.count >= 31, u[4] == 45, u[7] == 45, u[10] == 32, u[13] == 58, u[16] == 58, u[19] == 46,
           let yr = parseIntRange(0, 4), let mo = parseIntRange(5, 7), let dayNum = parseIntRange(8, 10), let hr = parseIntRange(11, 13), let minVal = parseIntRange(14, 16),
           let secVal = parseIntRange(17, 19), let microseconds = parseIntRange(20, 26), u[26] == 43 || u[26] == 45, let tzHour = parseIntRange(27, 29), let tzMinute = parseIntRange(29, 31) {
            let y = mo <= 2 ? yr - 1 : yr
            let eraNum = (y >= 0 ? y : y - 399) / 400
            let yearOfEra = y - eraNum * 400
            let dayOfYear = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + dayNum - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            let daysVal = eraNum * 146097 + dayOfEra - 719468
            let tzOffset = (tzHour * 3600 + tzMinute * 60) * (u[26] == 43 ? 1 : -1)
            return Double(daysVal * 86400 + hr * 3600 + minVal * 60 + secVal - tzOffset) + Double(microseconds) / 1_000_000
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd HH:mm:ss.SSSSSSZ", "yyyy-MM-dd HH:mm:ss.SSSSSSZZZZZ", "yyyy-MM-dd HH:mm:ssZ"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d.timeIntervalSince1970 }
        }
        return nil
    }

    static func emittedText(_ command: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: command[0])
        p.arguments = Array(command.dropFirst())
        let stdoutPipe = Pipe()
        p.standardOutput = stdoutPipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: d, encoding: .utf8)
    }
}

final class LogStreamComplaint {
    private let lock = NSLock()
    private var data = Data()
    func add(_ more: Data) { lock.lock(); data.append(more); if data.count > 4096 { data = data.suffix(4096) }; lock.unlock() }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        let all = String(decoding: data, as: UTF8.self).split(separator: "\n").joined(separator: "；")
        return String(all.suffix(500))
    }
}
