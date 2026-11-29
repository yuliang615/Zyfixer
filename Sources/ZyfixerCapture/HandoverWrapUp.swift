import Foundation

struct HandoverWrapUp: Equatable {
    enum Step: Equatable { case letGo, wait }

    private(set) var waiting = false

    mutating func handoverEnded(wrapUpPending: Bool) -> Step {
        waiting = wrapUpPending
        return wrapUpPending ? .wait : .letGo
    }

    mutating func wrapUpChanged(pending: Bool, handoverActive: Bool) -> Step {
        guard waiting, !pending else { return .wait }
        waiting = false
        return handoverActive ? .wait : .letGo
    }

    mutating func stopWaiting() { waiting = false }

    func holdsNewKeys(handoverActive: Bool, restarting: Bool) -> Bool {
        (handoverActive || waiting) && !restarting
    }
}
