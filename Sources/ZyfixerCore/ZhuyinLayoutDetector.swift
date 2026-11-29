import Carbon
import Foundation

public enum ZhuyinLayoutStatus: Equatable {
    case standard
    case etenActive
    case etenOnly
    case noBuiltInZhuyin

    public var warningMessage: String? {
        switch self {
        case .standard:
            return nil
        case .etenActive:
            return "目前為倚天注音，無法記詞。Zyfixer 僅支援標準注音，請切換輸入法。"
        case .etenOnly:
            return "僅啟用倚天注音，無法記詞。請到系統設定加入標準注音。"
        case .noBuiltInZhuyin:
            return "尚未加入 macOS 內建「繁體注音」，請到系統設定 → 鍵盤 → 輸入方式加入。"
        }
    }
}

public enum ZhuyinLayoutDetector {
    public static let standardZhuyinID = "com.apple.inputmethod.TCIM.Zhuyin"
    public static let etenZhuyinID = "com.apple.inputmethod.TCIM.ZhuyinEten"

    public static func classify(enabledIDs: [String], currentID: String?) -> ZhuyinLayoutStatus {
        let enabled = Set(enabledIDs)
        let hasStandard = enabled.contains(standardZhuyinID)
        let hasEten = enabled.contains(etenZhuyinID)

        if currentID == etenZhuyinID {
            return hasStandard ? .etenActive : .etenOnly
        }
        if hasStandard {
            return .standard
        }
        if hasEten {
            return .etenOnly
        }
        return .noBuiltInZhuyin
    }

    public static func currentStatus() -> ZhuyinLayoutStatus {
        let filter = [kTISPropertyInputSourceIsEnabled as String: true] as CFDictionary
        let enabledSources = (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]) ?? []
        let enabledIDs = enabledSources.compactMap(sourceID(of:))
        let currentID = TISCopyCurrentKeyboardInputSource().map { $0.takeRetainedValue() }.flatMap(sourceID(of:))
        return classify(enabledIDs: enabledIDs, currentID: currentID)
    }

    public static func appleChineseInputMethodEnabled() -> Bool {
        let filter = [kTISPropertyInputSourceIsEnabled as String: true] as CFDictionary
        let enabledSources = (TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]) ?? []
        return enabledSources.compactMap(sourceID(of:)).contains { $0.hasPrefix("com.apple.inputmethod.TCIM.") }
    }

    private static func sourceID(of source: TISInputSource) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        let ref = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        guard CFGetTypeID(ref) == CFStringGetTypeID() else { return nil }
        return ref as? String
    }
}
