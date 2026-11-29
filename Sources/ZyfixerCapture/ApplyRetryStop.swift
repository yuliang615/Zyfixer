import Foundation

struct ApplyRetryStop {
    private(set) var streak: (key: String, count: Int)?
    private(set) var stoppedFor: String?

    static func wordsKey(_ keys: [String]) -> String { keys.sorted().joined(separator: "\u{3}") }

    mutating func failed(reason: String, failedWords: String, waitingNow: String) -> Bool {
        let key = reason + "\u{2}" + failedWords
        let count = streak?.key == key ? (streak?.count ?? 0) + 1 : 1
        streak = (key, count)
        guard !failedWords.isEmpty, count >= 2 else { return false }
        stoppedFor = waitingNow
        return true
    }

    mutating func succeeded() {
        streak = nil
        stoppedFor = nil
    }

    mutating func pressedByHand() {
        stoppedFor = nil
    }

    mutating func waitingWords(_ now: String) {
        if let stopped = stoppedFor, stopped != now {
            stoppedFor = nil
            streak = nil
        }
    }

    func isStopped(waitingNow: String) -> Bool { stoppedFor != nil && stoppedFor == waitingNow }
}
