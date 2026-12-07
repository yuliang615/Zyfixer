import Cocoa
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

public enum ToastPosition: String, CaseIterable, Equatable {
    case aboveCursor = "游標上方"
    case screenTop = "螢幕上方"

    public static let standard: ToastPosition = .aboveCursor
    public static let changed = Notification.Name("app.zyfixer.Zyfixer.toastPositionChanged")
    private static let key = "提示位置"

    public static func read(runDir: String) -> ToastPosition {
        let all = AppSettings.readAll(runDir: runDir)
        guard let raw = all[key] as? String,
              let value = ToastPosition(rawValue: raw) else {
            return .standard
        }
        return value
    }

    @discardableResult
    public func write(runDir: String) -> Bool {
        guard AppSettings.update(runDir: runDir, mutate: { $0[Self.key] = rawValue }) else { return false }
        DistributedNotificationCenter.default().postNotificationName(Self.changed, object: runDir, userInfo: nil,
                                                                     deliverImmediately: true)
        return true
    }
}

public enum FramingToast {
    private static var window: NSWindow?
    private static var label: NSTextField?
    private static var progressTrack: CALayer?
    private static var progressFill: CALayer?
    private static var generation = 0
    public private(set) static var position: ToastPosition = .standard
    private static var configuredRunDir: String?
    private static var positionObserver: NSObjectProtocol?
    private static var dismissObserver: NSObjectProtocol?
    private static var nativeCursorRect: NSRect?
    private static var dismissHandler: (() -> Void)?
    private static let dismissOthers = Notification.Name("app.zyfixer.Zyfixer.toastDismissOthers")
    public static let anchorFileName = "小字條位置.json"
    private static var ownsAnchor = false

    public static func configure(runDir: String) {
        if let old = positionObserver {
            DistributedNotificationCenter.default().removeObserver(old)
            positionObserver = nil
        }
        if let old = dismissObserver {
            DistributedNotificationCenter.default().removeObserver(old)
            dismissObserver = nil
        }
        configuredRunDir = runDir
        positionObserver = DistributedNotificationCenter.default().addObserver(
            forName: ToastPosition.changed, object: nil, queue: .main) { note in
            guard (note.object as? String) == runDir else { return }
            position = ToastPosition.read(runDir: runDir)
        }
        position = ToastPosition.read(runDir: runDir)
        let myPid = "\(getpid())"
        dismissObserver = DistributedNotificationCenter.default().addObserver(
            forName: dismissOthers, object: nil, queue: .main) { note in
            guard (note.object as? String) != myPid else { return }
            hideNow()
        }
    }

    public static func setNativeCursorRect(_ rect: NSRect?) {
        ownsAnchor = true
        if nativeCursorRect != nil, rect == nil { removeAnchor() }
        nativeCursorRect = rect
    }

    public static func kept(_ word: String, reading: String) -> String { "✓ 已記住「\(word)」 \(reading)" }
    public static let keptSeconds: Double = 2.0
    public static let undoDisplaySeconds: Double = 3.0

    private static var live = false

    private static func fireDismissHandler() {
        guard let handler = dismissHandler else { return }
        dismissHandler = nil
        handler()
    }

    public static func showLive(_ text: String) {
        fireDismissHandler()
        notifyOtherProcesses()
        place(text, progressSeconds: nil)
        generation += 1
        live = true
    }

    public static func hideLive() {
        guard live else { return }
        live = false
        generation += 1
        fireDismissHandler()
        clearProgress()
        window?.orderOut(nil)
    }

    public static func hideNow() {
        live = false
        generation += 1
        fireDismissHandler()
        clearProgress()
        window?.orderOut(nil)
    }

    @discardableResult
    public static func show(_ text: String, seconds: Double = 1.2, progressBar: Bool = false,
                            onDismiss: (() -> Void)? = nil) -> Int {
        live = false
        fireDismissHandler()
        notifyOtherProcesses()
        place(text, progressSeconds: progressBar ? seconds : nil)
        generation += 1
        dismissHandler = onDismiss
        let mine = generation
        guard let window else { return mine }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            guard mine == generation else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                window.animator().alphaValue = 0
            }, completionHandler: {
                if mine == generation {
                    clearProgress()
                    window.orderOut(nil)
                    fireDismissHandler()
                }
            })
        }
        return mine
    }

    public static func replaceText(_ text: String, ifStillShowing token: Int) {
        guard token == generation, !live, let window, let label, window.isVisible, window.alphaValue > 0 else { return }
        let old = window.frame
        label.stringValue = text
        label.sizeToFit()
        let padX: CGFloat = 18
        let pad: CGFloat = 9
        let size = NSSize(width: ceil(label.frame.width) + padX * 2, height: ceil(label.frame.height) + pad * 2)
        let frame = NSRect(x: round(old.midX - size.width / 2), y: old.minY, width: size.width, height: size.height)
        clearProgress()
        window.setFrame(frame, display: true)
        label.frame = NSRect(x: padX, y: pad, width: size.width - padX * 2, height: size.height - pad * 2)
    }

    private static func notifyOtherProcesses() {
        DistributedNotificationCenter.default().postNotificationName(dismissOthers, object: "\(getpid())", userInfo: nil,
                                                                     deliverImmediately: true)
    }

    public static func parseStatusCursorRect(from data: Data) -> NSRect? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let arr = obj["游標方框"] as? [NSNumber], arr.count == 4 else { return nil }
        let x = arr[0].doubleValue, y = arr[1].doubleValue, w = arr[2].doubleValue, h = arr[3].doubleValue
        guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, h > 0 else { return nil }
        return NSRect(x: x, y: y, width: w, height: h)
    }

    private static func isOnAnyScreen(_ rect: NSRect) -> Bool {
        NSScreen.screens.contains(where: { $0.frame.intersects(rect.insetBy(dx: -4, dy: -4)) })
    }

    private static func focusedApplication() -> (element: AXUIElement?, pid: pid_t)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var appRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
           let app = safeAXUIElement(appRef) {
            var pid: pid_t = 0
            if AXUIElementGetPid(app, &pid) == .success { return (app, pid) }
        }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return (nil, pid)
    }

    public static func caretRectFromAccessibility() -> NSRect? {
        guard let focused = focusedApplication() else { return nil }
        return caretRect(in: focused)
    }

    private static func caretRect(in focused: (element: AXUIElement?, pid: pid_t)) -> NSRect? {
        guard let app = focused.element, focused.pid != getpid() else { return nil }
        AXUIElementSetMessagingTimeout(app, 0.15)
        var elementRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &elementRef) == .success,
              let element = safeAXUIElement(elementRef) else { return nil }
        var rangeRef: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeValue = safeAXValue(rangeRef), AXValueGetValue(rangeValue, .cfRange, &range) else { return nil }
        var tries = [CFRange(location: range.location, length: 0)]
        if range.location > 0 { tries.append(CFRange(location: range.location - 1, length: 1)) }
        for var attempt in tries {
            guard let asked = AXValueCreate(.cfRange, &attempt) else { continue }
            var boundsRef: CFTypeRef?
            var bounds = CGRect.zero
            guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                             asked, &boundsRef) == .success,
                  let boundsValue = safeAXValue(boundsRef), AXValueGetValue(boundsValue, .cgRect, &bounds),
                  bounds.height > 0, bounds.height < 200, bounds.width < 400 else { continue }
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            let rect = NSRect(x: bounds.minX + (attempt.length == 1 ? bounds.width : 0), y: primaryHeight - bounds.maxY,
                              width: max(bounds.width, 1), height: bounds.height)
            if isOnAnyScreen(rect) { return rect }
        }
        return nil
    }

    private static func resolveCursorRect() -> NSRect? {
        let focused = focusedApplication()
        let seen = seenCursorRect(focused: focused)
        let saved = ownsAnchor ? nil : readAnchor().flatMap { isOnAnyScreen($0.rect) ? $0 : nil }
        let decided = placement(ownsAnchor: ownsAnchor, seen: seen,
                                keyboard: focused.flatMap { ProgramID.of($0.pid) }, saved: saved)
        switch decided.update {
        case .keep: break
        case .write(let anchor): saveAnchor(anchor)
        case .remove: removeAnchor()
        }
        return decided.cursor
    }

    public enum AnchorUpdate: Equatable {
        case keep
        case write(ToastAnchor)
        case remove
    }

    public static func placement(ownsAnchor: Bool, seen: NSRect?, keyboard: ProgramID?, saved: ToastAnchor?)
        -> (cursor: NSRect?, update: AnchorUpdate) {
        if ownsAnchor {
            guard let seen, let keyboard else { return (seen, .remove) }
            return (seen, .write(ToastAnchor(program: keyboard, rect: seen)))
        }
        if let seen { return (seen, .keep) }
        guard let keyboard, let saved, saved.program == keyboard else { return (nil, .keep) }
        return (saved.rect, .keep)
    }

    private static func seenCursorRect(focused: (element: AXUIElement?, pid: pid_t)?) -> NSRect? {
        if let focused, let rect = caretRect(in: focused) {
            return rect
        }
        if let rect = nativeCursorRect, isOnAnyScreen(rect) {
            return rect
        }
        if let runDir = configuredRunDir {
            let statusPath = (runDir as NSString).appendingPathComponent("status.json")
            if let data = FileManager.default.contents(atPath: statusPath),
               let rect = parseStatusCursorRect(from: data),
               isOnAnyScreen(rect) {
                return rect
            }
        }
        return nil
    }

    public struct ProgramID: Equatable {
        public let pid: pid_t
        public let startedMicroseconds: Int64
        public init(pid: pid_t, startedMicroseconds: Int64) { self.pid = pid; self.startedMicroseconds = startedMicroseconds }

        public static func of(_ pid: pid_t) -> ProgramID? {
            guard let started = AppleZhuyinDebugLog.processStartTime(pid) else { return nil }
            return ProgramID(pid: pid, startedMicroseconds: Int64((started * 1_000_000).rounded()))
        }
    }

    public struct ToastAnchor: Equatable {
        public let program: ProgramID
        public let rect: NSRect
        public init(program: ProgramID, rect: NSRect) { self.program = program; self.rect = rect }
    }

    public static func anchorData(_ anchor: ToastAnchor) -> Data? {
        let r = anchor.rect
        return try? JSONSerialization.data(withJSONObject: [
            "有鍵盤的程式": Int(anchor.program.pid),
            "那個程式開始的時刻": NSNumber(value: anchor.program.startedMicroseconds),
            "游標方框": [r.origin.x, r.origin.y, r.size.width, r.size.height],
        ])
    }

    public static func parseAnchor(from data: Data) -> ToastAnchor? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = (obj["有鍵盤的程式"] as? NSNumber)?.int32Value,
              let started = (obj["那個程式開始的時刻"] as? NSNumber)?.int64Value,
              let rect = parseStatusCursorRect(from: data) else { return nil }
        return ToastAnchor(program: ProgramID(pid: pid, startedMicroseconds: started), rect: rect)
    }

    private static var anchorPath: String? {
        configuredRunDir.map { ($0 as NSString).appendingPathComponent(anchorFileName) }
    }

    private static func readAnchor() -> ToastAnchor? {
        guard let path = anchorPath, let data = FileManager.default.contents(atPath: path) else { return nil }
        return parseAnchor(from: data)
    }

    private static func saveAnchor(_ anchor: ToastAnchor) {
        guard let path = anchorPath, let data = anchorData(anchor) else { return }
        if FileManager.default.contents(atPath: path) == data { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    private static func removeAnchor() {
        guard let path = anchorPath, FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    public static func origin(for size: NSSize, position: ToastPosition, cursorRect: NSRect?,
                       visibleFrames: [NSRect], fallbackVisible: NSRect) -> NSPoint {
        if position == .aboveCursor, let cursor = cursorRect {
            let center = NSPoint(x: cursor.midX, y: cursor.midY)
            let visible = visibleFrames.first(where: { $0.contains(center) })
                ?? visibleFrames.first(where: { $0.intersects(cursor) })
                ?? fallbackVisible
            let margin: CGFloat = 8
            let gap: CGFloat = 10
            let rawX = cursor.midX - size.width / 2
            let maxX = max(visible.minX + margin, visible.maxX - size.width - margin)
            let x = min(max(rawX, visible.minX + margin), maxX)
            let aboveY = cursor.maxY + gap
            let y: CGFloat
            if aboveY + size.height <= visible.maxY - 4 {
                y = aboveY
            } else {
                let belowY = cursor.minY - size.height - gap
                let maxY = max(visible.minY + margin, visible.maxY - size.height - 4)
                y = min(max(belowY, visible.minY + margin), maxY)
            }
            return NSPoint(x: round(x), y: round(y))
        }
        return NSPoint(x: round(fallbackVisible.midX - size.width / 2),
                       y: round(fallbackVisible.maxY - size.height - 8))
    }

    private static func place(_ text: String, progressSeconds: Double?) {
        let (window, label) = make()
        label.stringValue = text
        label.sizeToFit()
        let barHeight: CGFloat = progressSeconds != nil ? 3 : 0
        let padX: CGFloat = 18
        let padTop: CGFloat = 9
        let padBottom: CGFloat = progressSeconds != nil ? 12 : 9
        let size = NSSize(width: ceil(label.frame.width) + padX * 2,
                          height: ceil(label.frame.height) + padTop + padBottom)
        let screen = NSScreen.main ?? NSScreen.screens.first
        let fallbackVisible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cursorRect = position == .aboveCursor ? resolveCursorRect() : nil
        let frameOrigin = origin(for: size, position: position, cursorRect: cursorRect,
                                 visibleFrames: NSScreen.screens.map(\.visibleFrame),
                                 fallbackVisible: fallbackVisible)
        window.setFrame(NSRect(origin: frameOrigin, size: size), display: false)
        label.frame = NSRect(x: padX, y: padBottom, width: size.width - padX * 2,
                             height: size.height - padTop - padBottom)
        updateProgressBar(width: size.width, barHeight: barHeight, duration: progressSeconds)
        window.alphaValue = 1
        window.orderFrontRegardless()
    }

    private static func updateProgressBar(width: CGFloat, barHeight: CGFloat, duration: Double?) {
        guard let track = progressTrack, let fill = progressFill else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.removeAllAnimations()
        if let duration, duration > 0, barHeight > 0 {
            track.isHidden = false
            track.frame = CGRect(x: 0, y: 0, width: width, height: barHeight)
            fill.anchorPoint = CGPoint(x: 0, y: 0.5)
            fill.bounds = CGRect(x: 0, y: 0, width: width, height: barHeight)
            fill.position = CGPoint(x: 0, y: barHeight / 2)
            fill.transform = CATransform3DIdentity
            CATransaction.commit()

            let countdown = CABasicAnimation(keyPath: "transform.scale.x")
            countdown.fromValue = 1.0
            countdown.toValue = 0.0
            countdown.duration = duration
            countdown.timingFunction = CAMediaTimingFunction(name: .linear)
            countdown.fillMode = .forwards
            countdown.isRemovedOnCompletion = false
            fill.add(countdown, forKey: "countdown")
        } else {
            track.isHidden = true
            CATransaction.commit()
        }
    }

    private static func clearProgress() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressFill?.removeAllAnimations()
        progressTrack?.isHidden = true
        CATransaction.commit()
    }

    private static func make() -> (NSWindow, NSTextField) {
        if let window, let label { return (window, label) }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 36), styleMask: [.borderless],
                         backing: .buffered, defer: false)
        w.level = .statusBar
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        w.isOpaque = false
        w.backgroundColor = .clear
        w.appearance = NSAppearance(named: .darkAqua)
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        let background = NSVisualEffectView(frame: w.contentLayoutRect)
        background.autoresizingMask = [.width, .height]
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        w.contentView = background

        let track = CALayer()
        track.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        track.isHidden = true
        let fill = CALayer()
        fill.backgroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
        track.addSublayer(fill)
        background.layer?.addSublayer(track)
        progressTrack = track
        progressFill = fill

        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: 14, weight: .semibold)
        l.textColor = .white
        l.alignment = .center
        background.addSubview(l)
        window = w
        label = l
        return (w, l)
    }
}
