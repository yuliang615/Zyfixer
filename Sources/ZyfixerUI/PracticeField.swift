import Cocoa
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

enum PracticeFieldEvent: Equatable {
    case capsLockChanged(Bool)
    case shiftChanged(Bool)
    case enter(candidatePanelOpen: Bool)
    case enterWithModifier(String)
    case arrowWithoutShift(String)
    case wrongModifierWithArrow(String)
    case shiftWithArrow(String)
    case space(candidatePanelOpen: Bool)
    case printableKey
    case tabPressed
    case escapePressed
    case backspacePressed
    case pasteAttempted
    case prematureCommit(String, capsLock: Bool)
}

struct PracticeFramingAnchor: Equatable {
    private(set) var anchor: Int? = nil

    mutating func keyDown(isFramingKey: Bool, composing: Bool, candidatePanelOpen: Bool, cursor: Int) {
        if isFramingKey && composing && !candidatePanelOpen {
            if anchor == nil { anchor = cursor }
        } else {
            anchor = nil
        }
    }

    mutating func reset() { anchor = nil }

    func framedRange(markedLength: Int, cursor: Int) -> NSRange? {
        guard let anchor, markedLength > 0 else { return nil }
        let low = max(0, min(anchor, cursor))
        let high = min(markedLength, max(anchor, cursor))
        guard high > low else { return nil }
        return NSRange(location: low, length: high - low)
    }
}

struct PracticePanelView: Equatable {
    private(set) var reported = false
    private var expected: Bool? = nil
    private var expectedSince: Double = 0

    var isOpen: Bool { expected ?? reported }

    mutating func statusArrived(panelOpen: Bool, logReadUpTo: Double) {
        reported = panelOpen
        if expected != nil, logReadUpTo >= expectedSince { expected = nil }
    }

    mutating func keyHandedOn(keyCode: Int64, flags: CGEventFlags, at time: Double, panelOpenBefore: Bool) {
        guard let next = CandidatePanelExpectation.after(keyCode: keyCode, flags: flags, panelOpen: panelOpenBefore).panelOpen
        else { return }
        expected = next
        expectedSince = time
    }

    mutating func compositionEnded() { expected = nil }
}

struct PracticeField: NSViewRepresentable {
    var placeholder: String
    var enabled = true
    var candidatePanelOpen = false
    var logReadUpTo: Double = 0
    var clearTrigger: Int = 0
    var focusTrigger: Int = 0
    var onCompositionChange: (_ marked: String, _ cursor: Int, _ framed: String) -> Void
    var onFieldEvent: (PracticeFieldEvent) -> Bool
    var onFocus: (Bool) -> Void

    func makeNSView(context: Context) -> PracticeFieldView {
        let view = PracticeFieldView()
        view.wantsAutoFocus = true
        view.text.placeholder = placeholder
        view.text.isEditable = enabled
        view.text.isSelectable = enabled
        view.text.statusArrived(panelOpen: candidatePanelOpen, logReadUpTo: logReadUpTo)
        view.alphaValue = enabled ? 1 : 0.5
        view.text.onFocus = onFocus
        view.text.onCompositionChange = onCompositionChange
        view.text.onFieldEvent = onFieldEvent
        view.lastClearTrigger = clearTrigger
        view.lastFocusTrigger = focusTrigger
        return view
    }

    func updateNSView(_ view: PracticeFieldView, context: Context) {
        view.wantsAutoFocus = true
        if view.text.placeholder != placeholder {
            view.text.placeholder = placeholder
        }
        view.text.onFocus = onFocus
        view.text.onCompositionChange = onCompositionChange
        view.text.onFieldEvent = onFieldEvent
        view.text.statusArrived(panelOpen: candidatePanelOpen, logReadUpTo: logReadUpTo)
        let becameEnabled = !view.text.isEditable && enabled
        if view.text.isEditable != enabled {
            view.text.isEditable = enabled
        }
        if view.text.isSelectable != enabled {
            view.text.isSelectable = enabled
        }
        let targetAlpha: CGFloat = enabled ? 1 : 0.5
        if abs(view.alphaValue - targetAlpha) > 0.001 {
            view.alphaValue = targetAlpha
        }
        if view.lastClearTrigger != clearTrigger {
            view.lastClearTrigger = clearTrigger
            view.text.resetCompositionAndText()
            if enabled {
                view.focusTextIfInWindow()
            }
        }
        if view.lastFocusTrigger != focusTrigger {
            view.lastFocusTrigger = focusTrigger
            if enabled {
                view.focusTextIfInWindow(activateApp: true, rebindInputContext: true)
            }
        }
        if enabled, (!view.focusedOnce || becameEnabled), view.window != nil {
            view.focusedOnce = true
            view.focusTextIfInWindow(rebindInputContext: becameEnabled)
        }
    }
}

final class PracticeFieldView: NSView {
    let text = PracticeTextView()
    var wantsAutoFocus = false
    var focusedOnce = false
    var lastClearTrigger = 0
    var lastFocusTrigger = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        _ = text.layoutManager
        text.font = .systemFont(ofSize: 18)
        text.isRichText = false
        text.drawsBackground = false
        text.isVerticallyResizable = false
        text.isHorizontallyResizable = false
        text.textContainer?.maximumNumberOfLines = 1
        text.textContainer?.lineBreakMode = .byTruncatingHead
        text.textContainerInset = .zero
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.focusChanged = { [weak self] _ in self?.needsDisplay = true; self?.updateBorder() }
        addSubview(text)
        updateBorder()
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBorder()
        if wantsAutoFocus, text.isEditable, !focusedOnce, window != nil {
            focusedOnce = true
            focusTextIfInWindow()
        }
    }

    func focusTextIfInWindow(activateApp: Bool = false, rebindInputContext: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, self.text.isEditable else { return }
            if activateApp {
                if #available(macOS 14.0, *) {
                    NSApp.activate()
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                }
                window.makeKeyAndOrderFront(nil)
            }
            if rebindInputContext, !self.text.hasMarkedText(), window.firstResponder === self.text {
                window.makeFirstResponder(nil)
            }
            if window.firstResponder !== self.text {
                window.makeFirstResponder(self.text)
            }
            if !self.text.hasMarkedText() {
                self.text.inputContext?.activate()
            }
            self.text.refreshFocusState()
            self.updateBorder()
        }
    }

    override func layout() {
        super.layout()
        text.frame = bounds.insetBy(dx: 10, dy: 7)
        text.textContainer?.containerSize = NSSize(width: text.frame.width, height: text.frame.height)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 38) }

    private func updateBorder() {
        let focused = window?.isKeyWindow == true && window?.firstResponder === text
        layer?.borderWidth = focused ? 2 : 1
        layer?.borderColor = (focused ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        updateBorder()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(text)
        text.refreshFocusState()
        updateBorder()
    }
}

final class PracticeTextView: NSTextView {
    var placeholder = "" { didSet { needsDisplay = true } }
    private(set) var candidatePanelOpen = false
    var onFocus: ((Bool) -> Void)?
    var focusChanged: ((Bool) -> Void)?
    var onCompositionChange: ((_ marked: String, _ cursor: Int, _ framed: String) -> Void)?
    var onFieldEvent: ((PracticeFieldEvent) -> Bool)?

    private var framing = PracticeFramingAnchor()
    private var panel = PracticePanelView()
    private var handedOn = false
    private var reportedFramed = ""
    private var mouseMonitor: Any?

    private var lastCapsLock: Bool? = nil
    private var lastShiftHeld: Bool? = nil

    private func syncModifiers(_ flags: NSEvent.ModifierFlags) {
        let capsOn = flags.contains(.capsLock)
        if lastCapsLock != capsOn {
            lastCapsLock = capsOn
            _ = onFieldEvent?(.capsLockChanged(capsOn))
        }
        let shiftOn = flags.contains(.shift)
        if lastShiftHeld != shiftOn {
            lastShiftHeld = shiftOn
            _ = onFieldEvent?(.shiftChanged(shiftOn))
        }
    }

    private static func otherModifierName(_ flags: NSEvent.ModifierFlags) -> String? {
        if flags.contains(.command) { return "Command" }
        if flags.contains(.option) { return "Option" }
        if flags.contains(.control) { return "Control" }
        return nil
    }

    func statusArrived(panelOpen: Bool, logReadUpTo: Double) {
        candidatePanelOpen = panelOpen
        panel.statusArrived(panelOpen: panelOpen, logReadUpTo: logReadUpTo)
    }

    /// The composition this view asked the input method to drop (resetCompositionAndText). Apple's Zhuyin answers a
    /// discard by committing it, later and through insertText; that text is not the user's.
    private var discardedMarked: String?
    private var discarding = false

    func resetCompositionAndText() {
        framing.reset()
        panel.compositionEnded()
        discardedMarked = currentMarked.isEmpty ? nil : currentMarked
        discarding = true
        inputContext?.discardMarkedText()
        unmarkText()
        discarding = false
        string = ""
        currentMarked = ""
        cursorInMarked = 0
        paintFramed()
        needsDisplay = true
    }

    override func flagsChanged(with event: NSEvent) {
        syncModifiers(event.modifierFlags)
        super.flagsChanged(with: event)
    }

    override func paste(_ sender: Any?) {
        if onFieldEvent?(.pasteAttempted) == true {
            NSSound.beep()
            return
        }
        super.paste(sender)
    }

    override func keyDown(with event: NSEvent) {
        let time = Date().timeIntervalSince1970
        let flags = event.modifierFlags
        let composing = !currentMarked.isEmpty
        let panelOpen = panel.isOpen
        let isFramingKey = flags.contains(.shift) && Self.otherModifierName(flags) == nil
            && (event.keyCode == 123 || event.keyCode == 124)
        framing.keyDown(isFramingKey: isFramingKey, composing: composing, candidatePanelOpen: panelOpen, cursor: cursorInMarked)
        handedOn = false
        handleKeyDown(event)
        if currentMarked.isEmpty {
            panel.compositionEnded()
        } else if composing, handedOn, let cgFlags = event.cgEvent?.flags {
            panel.keyHandedOn(keyCode: Int64(event.keyCode), flags: cgFlags, at: time, panelOpenBefore: panelOpen)
        }
        if framedText != reportedFramed {
            paintFramed()
            reportComposition()
        }
    }

    private func passOn(_ event: NSEvent) {
        handedOn = true
        super.keyDown(with: event)
    }

    private func handleKeyDown(_ event: NSEvent) {
        let keyCode = event.keyCode
        let flags = event.modifierFlags
        syncModifiers(flags)
        let shiftDown = flags.contains(.shift)
        let otherModName = Self.otherModifierName(flags)
        let isEnter = keyCode == 36 || keyCode == 76

        if isEnter {
            if let mod = otherModName {
                if onFieldEvent?(.enterWithModifier(mod)) == true {
                    NSSound.beep()
                    return
                }
                passOn(event)
                return
            }
            if candidatePanelOpen {
                _ = onFieldEvent?(.enter(candidatePanelOpen: true))
                passOn(event)
                return
            }
            if onFieldEvent?(.enter(candidatePanelOpen: false)) == true {
                NSSound.beep()
                return
            }
            passOn(event)
            return
        }

        let arrowSymbol: String? = {
            switch keyCode {
            case 123: return "←"
            case 124: return "→"
            case 125: return "↓"
            case 126: return "↑"
            default: return nil
            }
        }()
        if let arrow = arrowSymbol {
            if let mod = otherModName {
                _ = onFieldEvent?(.wrongModifierWithArrow(mod))
                passOn(event)
                return
            }
            if shiftDown {
                _ = onFieldEvent?(.shiftWithArrow(arrow))
                passOn(event)
                return
            }
            _ = onFieldEvent?(.arrowWithoutShift(arrow))
            passOn(event)
            return
        }

        if keyCode == 48, otherModName == nil {
            if !candidatePanelOpen, onFieldEvent?(.tabPressed) == true {
                NSSound.beep()
                return
            }
            passOn(event)
            return
        }

        if keyCode == 53, otherModName == nil {
            _ = onFieldEvent?(.escapePressed)
            passOn(event)
            return
        }

        if (keyCode == 51 || keyCode == 117), otherModName == nil {
            _ = onFieldEvent?(.backspacePressed)
            passOn(event)
            return
        }

        if keyCode == 49, otherModName == nil, !shiftDown {
            _ = onFieldEvent?(.space(candidatePanelOpen: candidatePanelOpen))
            passOn(event)
            return
        }

        if otherModName != nil {
            passOn(event)
            return
        }

        if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            _ = onFieldEvent?(.printableKey)
        }
        passOn(event)
    }

    private var hasKeyboard = false
    private var keyWatch: [NSObjectProtocol] = []

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
        refreshFocusState()
    }

    func refreshFocusState() {
        keyboardMayHaveChanged()
    }

    private func keyboardMayHaveChanged() {
        let now = window?.isKeyWindow == true && window?.firstResponder === self
        guard now != hasKeyboard else { return }
        hasKeyboard = now
        if now {
            syncModifiers(NSEvent.modifierFlags)
        } else {
            dropFraming()
            if lastShiftHeld != false {
                lastShiftHeld = false
                _ = onFieldEvent?(.shiftChanged(false))
            }
        }
        onFocus?(now)
        focusChanged?(now)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyWatch.forEach(NotificationCenter.default.removeObserver)
        keyWatch = []
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        if let window {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                keyWatch.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.keyboardMayHaveChanged()
                })
            }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                self?.dropFraming()
                return event
            }
        }
        keyboardMayHaveChanged()
    }

    deinit {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { DispatchQueue.main.async { [weak self] in self?.keyboardMayHaveChanged() } }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { DispatchQueue.main.async { [weak self] in self?.keyboardMayHaveChanged() } }
        return ok
    }

    private func dropFraming() {
        framing.reset()
        if framedText != reportedFramed {
            paintFramed()
            reportComposition()
        }
    }

    override func insertNewline(_ sender: Any?) {}
    override func insertTab(_ sender: Any?) {}

    override func didChangeText() {
        super.didChangeText()
        paintFramed()
        needsDisplay = true
    }

    private var cursorInMarked = 0
    private var currentMarked = ""

    private var framedText: String {
        let marked = currentMarked as NSString
        guard let range = framing.framedRange(markedLength: marked.length, cursor: cursorInMarked) else { return "" }
        return marked.substring(with: range)
    }

    private func reportComposition() {
        let plain = currentMarked
        let nsPlain = plain as NSString
        let charCursor: Int
        if let idx = String.Index(utf16Offset: max(0, min(cursorInMarked, nsPlain.length)), in: plain).samePosition(in: plain) {
            charCursor = plain.distance(from: plain.startIndex, to: idx)
        } else {
            charCursor = min(max(0, cursorInMarked), plain.count)
        }
        let framed = framedText
        reportedFramed = framed
        DispatchQueue.main.async { [weak self] in
            self?.onCompositionChange?(plain, charCursor, framed)
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        let plain = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let nsPlain = plain as NSString
        let rawLoc = selectedRange.location == NSNotFound ? nsPlain.length : selectedRange.location
        cursorInMarked = plain.isEmpty ? 0 : min(max(0, rawLoc), nsPlain.length)
        currentMarked = plain
        if plain.isEmpty { framing.reset() } else { discardedMarked = nil }
        paintFramed()
        reportComposition()
    }

    /// The input method committing the composition this view discarded: it arrives before anything typed after the reset.
    private func isDiscardedCompositionComingBack(_ committed: String) -> Bool {
        defer { discardedMarked = nil }
        return discarding || Self.isCommitOfDiscarded(committed, discarded: discardedMarked)
    }

    /// Whether `committed` is (the start of) the discarded composition: Zhuyin symbols not yet a syllable may be left out.
    static func isCommitOfDiscarded(_ committed: String, discarded: String?) -> Bool {
        guard let discarded, !committed.isEmpty else { return false }
        return discarded.hasPrefix(committed)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let committed = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if isDiscardedCompositionComingBack(committed) {
            framing.reset()
            currentMarked = ""
            cursorInMarked = 0
            reportedFramed = ""
            paintFramed()
            return
        }
        super.insertText(string, replacementRange: replacementRange)
        let capsLock = CapsLockState.isOn
        framing.reset()
        currentMarked = ""
        cursorInMarked = 0
        reportedFramed = ""
        paintFramed()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onCompositionChange?("", 0, "")
            if !committed.isEmpty {
                _ = self.onFieldEvent?(.prematureCommit(committed, capsLock: capsLock))
            }
        }
    }

    override func unmarkText() {
        super.unmarkText()
        framing.reset()
        currentMarked = ""
        cursorInMarked = 0
        reportedFramed = ""
        paintFramed()
        DispatchQueue.main.async { [weak self] in
            self?.onCompositionChange?("", 0, "")
        }
    }

    private func paintFramed() {
        guard let layoutManager else { return }
        let length = (string as NSString).length
        if length > 0 {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        }
        let marked = markedRange()
        guard marked.location != NSNotFound,
              marked.location >= 0,
              marked.length > 0,
              marked.location <= length,
              marked.length <= length - marked.location,
              let framed = framing.framedRange(markedLength: marked.length, cursor: cursorInMarked) else { return }
        let range = NSRange(location: marked.location + framed.location, length: framed.length)
        guard range.location <= length, range.length <= length - range.location else { return }
        layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor, forCharacterRange: range)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        (placeholder as NSString).draw(at: NSPoint(x: 9, y: 1), withAttributes: [
            .font: font ?? .systemFont(ofSize: 18), .foregroundColor: NSColor.placeholderTextColor,
        ])
    }
}
