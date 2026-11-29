import CoreGraphics

public enum CandidatePanelExpectation {
    public static let digitKeys: Set<Int64> = [18, 19, 20, 21, 23, 22, 26, 28, 25, 83, 84, 85, 86, 87, 88, 89, 91, 92]

    public static func after(keyCode: Int64, flags: CGEventFlags, panelOpen: Bool) -> (composing: Bool?, panelOpen: Bool?) {
        let isEnter = keyCode == 36 || keyCode == 76
        let appleFlags = flags.contains(.maskShift) || flags.contains(.maskAlphaShift) || flags.contains(.maskNumericPad)
            || flags.contains(.maskHelp) || flags.contains(.maskSecondaryFn)
        if panelOpen {
            if isEnter && !appleFlags { return (nil, false) }
            if isEnter { return (false, false) }
            if (keyCode == 53 || digitKeys.contains(keyCode)) && !flags.contains(.maskShift) { return (nil, false) }
            return (nil, nil)
        }
        if keyCode == 125 && !flags.contains(.maskShift) { return (nil, true) }
        if isEnter { return (false, false) }
        return (nil, nil)
    }
}
