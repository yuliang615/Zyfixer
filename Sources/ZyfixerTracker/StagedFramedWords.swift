import Foundation

/// Words framed with the first Enter, waiting for the second. A word is kept only when Enter makes Apple commit text
/// that holds it into the same field. Every other way the composition ends lets it go: Esc (which on some macOS versions
/// commits the composition as it is), deleting it, a click or a switch that commits it quietly, the field going away.
struct StagedFramedWords {
    struct Word {
        weak var field: LogDrivenTracker.FieldState?
        var record: [String: Any]
        let text: String
        let reading: String
        let line: String
        /// Everything Apple committed into the field since the word was framed (a long composition can be committed in
        /// parts before the Enter that ends it).
        var committed = ""
    }

    private(set) var words: [Word] = []
    var isEmpty: Bool { words.isEmpty }

    func hasWord(in field: LogDrivenTracker.FieldState) -> Bool { words.contains { $0.field === field } }

    /// `extendsPrevious`: the framing was widened after an earlier first Enter in the same field, so the word replaces
    /// the one staged there.
    mutating func stage(_ word: Word, extendsPrevious: Bool) {
        if extendsPrevious, let field = word.field, let i = words.lastIndex(where: { $0.field === field }) {
            var word = word
            word.committed = words[i].committed
            words[i] = word
            return
        }
        words.append(word)
    }

    /// Apple committed `text` into `field`; the words returned are the ones to keep (and are no longer staged).
    mutating func committed(_ text: String, in field: LogDrivenTracker.FieldState, byEnter: Bool) -> [Word] {
        var kept: [Word] = []
        words = words.compactMap { staged in
            guard staged.field === field else { return staged }
            var staged = staged
            staged.committed += text
            guard byEnter, staged.committed.contains(staged.text) else { return staged }
            kept.append(staged)
            return nil
        }
        return kept
    }

    /// The composition in `field` ended without Enter committing these words (or Esc was pressed there).
    mutating func release(in field: LogDrivenTracker.FieldState) -> [Word] {
        take { $0.field === field }
    }

    /// Words whose field is gone, or no longer composes without Enter having committed them.
    mutating func settle() -> [Word] {
        take { staged in
            guard let field = staged.field else { return true }
            return field.appleComposition.isEmpty
        }
    }

    mutating func dropAll() -> [Word] { take { _ in true } }

    private mutating func take(_ leaving: (Word) -> Bool) -> [Word] {
        let gone = words.filter(leaving)
        words.removeAll(where: leaving)
        return gone
    }
}
