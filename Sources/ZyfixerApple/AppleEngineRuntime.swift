import Foundation
import ObjectiveC
import ZyfixerFakes
import ZyfixerCore

public enum AppleEngineRuntime {
    public static let homeVariable = "CFFIXED_USER_HOME"
    public static let modelInContainer = "Library/Containers/com.apple.inputmethod.TCIM/Data/Library/LanguageModeling/zh_Hant-dynamic.lm"

    public static func pointHome(at path: String) { setenv(homeVariable, path, 1) }

    public static func useHome(_ path: String) -> Bool {
        pointHome(at: path)
        return (NSHomeDirectory() as NSString).resolvingSymlinksInPath == (path as NSString).resolvingSymlinksInPath
    }

    static let coreChineseEnginePath = "/System/Library/PrivateFrameworks/CoreChineseEngine.framework/CoreChineseEngine"

    public static func loadCoreChineseEngine() -> Bool { dlopen(coreChineseEnginePath, RTLD_LAZY) != nil }

    public static let mecabra = dlopen("/usr/lib/libmecabra.dylib", RTLD_NOW)
    public static let languageModeling = dlopen("/System/Library/PrivateFrameworks/LanguageModeling.framework/LanguageModeling", RTLD_NOW)

    public static func mecabraSymbol(_ name: String) -> UnsafeMutableRawPointer? { mecabra.flatMap { dlsym($0, name) } }
    public static func languageModelingSymbol(_ name: String) -> UnsafeMutableRawPointer? { languageModeling.flatMap { dlsym($0, name) } }
    public static func symbol(_ name: String, in handle: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? { dlsym(handle, name) }
    static func loadedSymbol(_ name: String) -> UnsafeMutableRawPointer? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) }
}

public enum AppleSharedData {
    public static var onMessage: ((String) -> Void)? {
        didSet { flushBuffered() }
    }
    private static var bufferedMessages: [String] = []
    private static let stateLock = NSLock()

    private static func record(_ messageLine: String) {
        stateLock.lock(); bufferedMessages.append(messageLine); stateLock.unlock()
        DispatchQueue.main.async { flushBuffered() }
    }
    private static func flushBuffered() {
        guard let handler = onMessage else { return }
        stateLock.lock(); let toDeliver = bufferedMessages; bufferedMessages.removeAll(); stateLock.unlock()
        toDeliver.forEach(handler)
    }

    static func prepare() { _ = runOnceToken }

    private static let runOnceToken: Void = {
        AddressBookFile.install(report: { record($0) })
        if let reason = ZFFillRapidUpdateAssets({ record($0) }) { record(reason) }
        if let reason = ZFFillTextReplacements({ record($0) }) { record(reason) }
    }()
}

public func reachLanguageModel(_ mecabra: UnsafeMutableRawPointer) -> (model: UnsafeMutableRawPointer, wrapper: String)? {
    func load(_ base: UnsafeRawPointer?, _ offset: Int) -> UnsafeRawPointer? {
        guard let base, Int(bitPattern: base) % 8 == 0 else { return nil }
        return base.load(fromByteOffset: offset, as: UnsafeRawPointer?.self)
    }
    let outer = load(UnsafeRawPointer(mecabra), 0)
    let learning = load(outer, 0x10)
    guard let resources = load(learning, 0x8) else { return nil }
    let selectsAlternative = resources.load(fromByteOffset: 5, as: UInt8.self) == 1
    let alternative = load(resources, 0x28), primary = load(resources, 0x20)
    guard let wrapper = (selectsAlternative && alternative != nil) ? alternative : primary,
          let model = load(wrapper, 0x8) else { return nil }
    return (UnsafeMutableRawPointer(mutating: model), selectsAlternative && alternative != nil ? "+0x28" : "+0x20")
}

private enum AppleLM {
    typealias TokenID = @convention(c) (UnsafeMutableRawPointer?, CFString, UnsafeRawPointer?) -> UInt32
    typealias UsageCount = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt32>?, Int) -> Float
    typealias Surface = @convention(c) (UnsafeMutableRawPointer?) -> Unmanaged<CFString>?
    typealias Count = @convention(c) (UnsafeMutableRawPointer?) -> Int
    typealias Length = @convention(c) (UnsafeMutableRawPointer?, Int) -> Int
    static let tokenID = AppleEngineRuntime.languageModelingSymbol("LMLanguageModelGetTokenIDForString").map { unsafeBitCast($0, to: TokenID.self) }
    static let usageCount = AppleEngineRuntime.languageModelingSymbol("LMLanguageModelGetUsageCount").map { unsafeBitCast($0, to: UsageCount.self) }
    static let surface = AppleEngineRuntime.mecabraSymbol("MecabraCandidateGetSurface").map { unsafeBitCast($0, to: Surface.self) }
    static let wordCount = AppleEngineRuntime.mecabraSymbol("MecabraCandidateGetWordCount").map { unsafeBitCast($0, to: Count.self) }
    static let wordLength = AppleEngineRuntime.mecabraSymbol("MecabraCandidateGetWordLengthAtIndex").map { unsafeBitCast($0, to: Length.self) }
}

public func ownUsageCount(of word: String, mecabra: UnsafeMutableRawPointer) -> Float? {
    guard let tokenID = AppleLM.tokenID, let usageCount = AppleLM.usageCount,
          let lm = reachLanguageModel(mecabra)?.model else { return nil }
    let token = tokenID(lm, word as CFString, nil)
    if token == 0 { return 0 }
    let gram = [token]
    return gram.withUnsafeBufferPointer { usageCount(lm, $0.baseAddress, 1) }
}

public func languageModelToken(of word: String, mecabra: UnsafeMutableRawPointer) -> UInt32 {
    guard let tokenID = AppleLM.tokenID, let lm = reachLanguageModel(mecabra)?.model else { return 0 }
    return tokenID(lm, word as CFString, nil)
}

public func usageCount(ofTokens gram: [UInt32], mecabra: UnsafeMutableRawPointer) -> Float {
    guard !gram.isEmpty, !gram.contains(0), let usageCount = AppleLM.usageCount,
          let lm = reachLanguageModel(mecabra)?.model else { return 0 }
    return gram.withUnsafeBufferPointer { usageCount(lm, $0.baseAddress, gram.count) }
}

private enum AppleLMLearning {
    typealias Range = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Bool
    typealias Increment = @convention(c) (UnsafeMutableRawPointer?, Int32, UInt32, UnsafePointer<UInt32>?, Int) -> Void
    typealias BundlePath = @convention(c) (UnsafeMutableRawPointer?) -> Unmanaged<CFString>?
    static let range = AppleEngineRuntime.languageModelingSymbol("LMLanguageModelGetDynamicTokenIDRange").map { unsafeBitCast($0, to: Range.self) }
    static let increment = AppleEngineRuntime.languageModelingSymbol("LMLanguageModelIncrementUsageCount").map { unsafeBitCast($0, to: Increment.self) }
    static let bundlePath = AppleEngineRuntime.languageModelingSymbol("LMLanguageModelCopyDynamicModelBundlePath").map { unsafeBitCast($0, to: BundlePath.self) }
}

public func isLearnedOnlyWord(_ word: String, mecabra: UnsafeMutableRawPointer) -> Bool? {
    guard let tokenID = AppleLM.tokenID, let range = AppleLMLearning.range, let lm = reachLanguageModel(mecabra)?.model else { return nil }
    let token = tokenID(lm, word as CFString, nil)
    guard token != 0 else { return nil }
    var low: UInt32 = 0, high: UInt32 = 0
    guard range(lm, &low, &high), low > 0, high >= low else { return nil }
    return token >= low && token <= high
}

public func raiseOwnUsageCount(of word: String, to target: Float, mecabra: UnsafeMutableRawPointer, insideHome home: String)
    -> (before: Float, after: Float, steps: Int)? {
    guard let tokenID = AppleLM.tokenID, let usageCount = AppleLM.usageCount, let increment = AppleLMLearning.increment,
          let bundlePath = AppleLMLearning.bundlePath, let lm = reachLanguageModel(mecabra)?.model else { return nil }
    let resolvedHome = (home as NSString).resolvingSymlinksInPath
    guard let path = bundlePath(lm)?.takeRetainedValue() as String?,
          (path as NSString).resolvingSymlinksInPath.hasPrefix(resolvedHome + "/") else { return nil }
    let token = tokenID(lm, word as CFString, nil)
    guard token != 0 else { return nil }
    func count() -> Float { [token].withUnsafeBufferPointer { usageCount(lm, $0.baseAddress, 1) } }
    let before = count()
    var now = before, steps = 0
    while now < target, steps < 20 {
        increment(lm, 0, token, nil, 0)
        steps += 1
        let next = count()
        if next <= now { break }
        now = next
    }
    return (before, now, steps)
}

public func lastWordOfCandidate(_ candidate: AnyObject) -> String? {
    guard let surfaceOf = AppleLM.surface, let wordCount = AppleLM.wordCount, let wordLength = AppleLM.wordLength else { return nil }
    let reference = Unmanaged.passUnretained(candidate).toOpaque()
    guard let surface = surfaceOf(reference)?.takeUnretainedValue() as String? else { return nil }
    let words = wordCount(reference)
    guard words > 0 else { return surface }
    let length = wordLength(reference, words - 1)
    let utf16 = Array(surface.utf16)
    guard length > 0, length <= utf16.count else { return surface }
    return String(decoding: utf16.suffix(length), as: UTF16.self)
}

/// The words of a Mecabra candidate in order, cut where Apple's word lengths say; nil when Apple gives no usable cut.
public func candidateWords(_ reference: UnsafeMutableRawPointer) -> [String]? {
    guard let surfaceOf = AppleLM.surface, let wordCount = AppleLM.wordCount, let wordLength = AppleLM.wordLength,
          let surface = surfaceOf(reference)?.takeUnretainedValue() as String? else { return nil }
    let count = wordCount(reference)
    guard count > 0 else { return nil }
    let utf16 = Array(surface.utf16)
    var words: [String] = [], at = 0
    for index in 0..<count {
        let length = wordLength(reference, index)
        guard length > 0, at + length <= utf16.count else { return nil }
        words.append(String(decoding: utf16[at..<(at + length)], as: UTF16.self))
        at += length
    }
    return at == utf16.count ? words : nil
}

public func candidateWordCount(_ reference: UnsafeMutableRawPointer) -> Int {
    AppleLM.wordCount?(reference) ?? 0
}

public func appleMethod(_ object: AnyObject, _ selector: Selector) -> IMP? {
    guard let cls: AnyClass = object_getClass(object), class_respondsToSelector(cls, selector) else { return nil }
    return class_getMethodImplementation(cls, selector)
}

/// Calls a no-argument method of Apple's that is not public, or gives nil when this macOS does not have it (instead of
/// stopping the program with "unrecognized selector").
public func callApple(_ object: AnyObject?, _ name: String) -> AnyObject? {
    guard let object = object as? NSObject else { return nil }
    let selector = NSSelectorFromString(name)
    guard object.responds(to: selector) else { return nil }
    return object.perform(selector)?.takeUnretainedValue() as AnyObject?
}

/// `value(forKey:)` for a key of an object of Apple's, or nil when this macOS has no such key (where KVC would throw).
public func appleValue(_ object: AnyObject?, forKey key: String) -> Any? {
    guard let object = object as? NSObject, !key.isEmpty else { return nil }
    let capitalized = key.prefix(1).uppercased() + key.dropFirst()
    let cls: AnyClass = type(of: object)
    let reachable = ["", "get", "is"].contains { object.responds(to: NSSelectorFromString($0.isEmpty ? key : $0 + capitalized)) }
        || ["_" + key, key, "_is" + capitalized, "is" + capitalized].contains { (name: String) in
            name.withCString { class_getInstanceVariable(cls, $0) != nil }
        }
    return reachable ? object.value(forKey: key) : nil
}
