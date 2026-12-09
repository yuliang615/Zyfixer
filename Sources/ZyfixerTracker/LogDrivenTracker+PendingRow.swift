import Foundation
import ZyfixerApple

/// The end of the user's last trusted commit (the syllables after its last punctuation, trailing punctuation left out) and
/// the Apple Zhuyin process that took it. Apple keeps the lexicon row of that stretch in memory until its next analysis.
public struct PendingLiveCommit: Equatable {
    public let pid: Int
    public let expectedTail: String
}

extension LogDrivenTracker {
    /// Measured 2026-12-08 on copies: Apple keeps one row for the stretch after the last punctuation of a commit (what came
    /// before a comma is in the lexicon already), leaves trailing punctuation out, and a Backspace or a field switch does
    /// not drop it. Measured the same day on Apple Zhuyin itself (27.3): the next composition puts the row in the lexicon
    /// only once it holds a Chinese character (a finished syllable Apple analysed); Zhuyin symbols or a comma typed and
    /// deleted leave it waiting (`convertedCompositionShown`). Only a Chinese character counts: keeping a row Apple has
    /// put in already costs nothing (the writer's last check and gates catch it), dropping one Apple still holds loses it.
    static func hasConvertedComposition(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    static func liveCommit(after segment: CapturedSegment, pid: Int?) -> PendingLiveCommit? {
        guard segment.untrustedReason == nil, let pid else { return nil }
        var cells = segment.syllableList[...]
        while let last = cells.last, last.isPunctuation { cells.removeLast() }
        var tail = ""
        while let last = cells.last, last.isRealSyllable, !last.textVal.isEmpty {
            tail = last.textVal + tail
            cells.removeLast()
        }
        return tail.isEmpty ? nil : PendingLiveCommit(pid: pid, expectedTail: tail)
    }

    /// The last key (the second Enter of a framed word, a Backspace after a commit) stays collecting until the next event
    /// starts. When Apple has handled it and left no composition, feed it, so the mirror commits what Apple committed. Only
    /// to `.fed`: lines of that key still to come go into the group as before.
    public func feedReadyEmptyGroupIfNeeded() {
        guard let group = currentGroup, group.stage == .collecting,
              group.nestedCommitRequests.isEmpty, group.nestedCommands == 0 else { return }
        let ready: Bool
        switch group.Event.isMatch {
        case .keyEvent, .mouseDown: ready = group.linesBeforeHandled != nil
        case .commitRequested: ready = true
        default: ready = false
        }
        guard ready, appleComposition(afterHandling: group).isEmpty else { return }
        feedGroup()
    }

    /// What `pendingLiveCommit` will be once the current group is flushed, worked out without flushing it: the lines of the
    /// group still to apply, then its segments as `flushCurrentGroup` records them. Nil while the current group is not fed
    /// yet. A composition of bare Zhuyin symbols does not clear it: Apple has not analysed anything, and the writer itself
    /// waits for the composition to end before it restarts Apple Zhuyin.
    public func currentPendingLiveCommit() -> PendingLiveCommit? {
        guard let group = currentGroup else { return pendingLiveCommit }
        if group.stage == .collecting, waitsForNoHandledLine(group.Event.isMatch) {
            // A field being activated (clicking into another field right after the second Enter) and the like: no
            // "handled" line comes for it, so it stays collecting until the next event. Feeding it early would leave the
            // lines still to come for it (the app's bundle id, cursor and context answers) out of the group, so it is
            // read as it stands: the previous group is flushed already and set `pendingLiveCommit`; only a commit or a
            // converted composition in this event's lines so far changes that.
            for line in group.lines {
                switch line {
                case .commit: return nil
                case .composition(let t, _) where Self.hasConvertedComposition(t) && group.field?.notZhuyinLayout == nil: return nil
                default: break
                }
            }
            return pendingLiveCommit
        }
        guard group.stage == .fed else { return nil }
        let field = group.field
        if let field, field.startedBeforeCapture || field.mayHaveStartedBeforeCapture { return nil }
        let boundary = min(group.linesBeforeHandled ?? group.lines.count, group.lines.count)
        var result = pendingLiveCommit
        var settled = group
        for line in group.lines[boundary...] {
            switch line {
            case .composition(let t, _) where Self.hasConvertedComposition(t) && field?.notZhuyinLayout == nil: result = nil
            case .commit(let t, _): settled.appleCommit.append(t)
            default: break
            }
        }
        for resolved in resolvedSegments(of: settled, field: field) {
            result = Self.liveCommit(after: checked(resolved.segment), pid: appleZhuyinPID)
        }
        return result
    }

    /// Events Apple logs no "handled" line for and that do not ask Apple to commit: their group is fed only when the next
    /// event starts. A commit request is left out: what it commits shows only once it is fed (feedReadyEmptyGroupIfNeeded).
    func waitsForNoHandledLine(_ e: AppleZhuyinDebugLog.Event) -> Bool {
        switch e {
        case .keyEvent, .mouseDown, .commitRequested: return false
        default: return true
        }
    }
}
