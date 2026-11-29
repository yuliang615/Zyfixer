import Carbon
import Darwin
import Foundation
import IOKit
import IOKit.hidsystem

public enum CapsLockState {
    public static var isOn: Bool {
        withConnection { connection in
            var on = false
            return IOHIDGetModifierLockState(connection, Int32(kIOHIDCapsLockState), &on) == KERN_SUCCESS && on
        } ?? false
    }

    @discardableResult
    public static func turnOff() -> Bool {
        withConnection { connection in
            IOHIDSetModifierLockState(connection, Int32(kIOHIDCapsLockState), false) == KERN_SUCCESS
        } ?? false
    }

    private static func withConnection<T>(_ body: (io_connect_t) -> T) -> T? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(connection) }
        return body(connection)
    }
}

public enum CapsLockSwitchMode: String, Equatable {
    case romanSwitch
    case zhuyinInlineEnglish

    public var shouldHoldMouseClicksDuringRestart: Bool {
        self == .zhuyinInlineEnglish
    }

    public var displayName: String {
        switch self {
        case .romanSwitch:
            return "Caps Lock 切換 ABC（預設）"
        case .zhuyinInlineEnglish:
            return "注音內按 Caps Lock 打英文"
        }
    }
}

public enum CapsLockModeDetector {
    public static let romanSwitchStateKey = "TISRomanSwitchState"

    public static func classify(romanSwitchPrefValue: Int?, systemFallbackEnabled: Bool = true) -> CapsLockSwitchMode {
        if let raw = romanSwitchPrefValue {
            return raw == 0 ? .zhuyinInlineEnglish : .romanSwitch
        }
        return systemFallbackEnabled ? .romanSwitch : .zhuyinInlineEnglish
    }

    public static func current() -> CapsLockSwitchMode {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let raw = CFPreferencesCopyValue(
            romanSwitchStateKey as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        let prefValue = (raw as? NSNumber)?.intValue ?? (raw as? String).flatMap(Int.init)
        return classify(
            romanSwitchPrefValue: prefValue,
            systemFallbackEnabled: prefValue == nil ? systemRomanSwitchFallback() : true
        )
    }

    private static func systemRomanSwitchFallback() -> Bool {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "TISIsRomanSwitchEnabled") else { return true }
        typealias Fn = @convention(c) () -> UInt8
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn() != 0
    }
}
