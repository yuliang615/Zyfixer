import Foundation

struct ConnectionGate: Equatable {
    enum Signal: Equatable { case connectionRequest(pid_t?), activateServer, deactivateServer, overridingKeyboard, selectedRange }

    enum Outcome: Equatable {
        case none
        case open(why: String)
        case heal
    }

    static let stallAfterActivate: TimeInterval = 0.5
    static let focusWithoutConnection: TimeInterval = 2.5

    private struct Round: Equatable {
        var pid: pid_t?
        var id: Int
        var activate = false
        var overriding = false
        /// Deactivate Server came after Activate Server. It carries no pid and a previous program's can arrive late,
        /// so the round is kept: a later Activate or Overriding still belongs to it.
        var deactivated = false
    }

    private(set) var hasObservedLogSignals = false
    private(set) var restarting = false
    private(set) var restartSeen = false
    private(set) var awaitingAfterRestart = false
    private var round: Round?
    private(set) var healing = false
    private(set) var healedOnce = false
    private(set) var connectedPIDs: Set<pid_t> = []
    private(set) var skippedPIDs: Set<pid_t> = []
    private(set) var pendingConnectionPIDs: Set<pid_t> = []
    private(set) var focusWait: (pid: pid_t, token: Int)?
    private(set) var lastFocused: pid_t?
    private(set) var preconnectedPIDs: Set<pid_t> = []
    private(set) var focusGeneration = 0
    private var focusGenerationAtRestart = 0
    private(set) var connectedDuringRestart = false
    private var counter = 0
    private var restartEndedToken = 0
    private(set) var deadlineEpoch = 0

    static func == (a: ConnectionGate, b: ConnectionGate) -> Bool {
        a.isClosed == b.isClosed && a.round == b.round && a.connectedPIDs == b.connectedPIDs && a.skippedPIDs == b.skippedPIDs
            && a.focusWait?.pid == b.focusWait?.pid && a.restarting == b.restarting && a.healing == b.healing
            && a.pendingConnectionPIDs == b.pendingConnectionPIDs
    }

    var isClosed: Bool {
        hasObservedLogSignals && (restarting || awaitingAfterRestart || round != nil || healing || focusWait != nil)
    }

    var stalledRoundToken: Int? { round.flatMap { $0.activate && !$0.overriding ? $0.id : nil } }
    var focusWaitToken: Int? { focusWait?.token }
    var isWaitingForARound: Bool { round != nil }
    var wakeToken: Int? { focusWait?.token ?? pushToken }
    var pushToken: Int? {
        guard isClosed else { return nil }
        if let r = round { return !r.activate && !r.deactivated && !r.overriding ? r.id : nil }
        if awaitingAfterRestart && !restarting && focusWait == nil && restartEndedToken != 0 { return restartEndedToken }
        return nil
    }

    mutating func restartBegan() {
        focusGenerationAtRestart = focusGeneration
        connectedDuringRestart = false
        restarting = true
        restartSeen = true
        awaitingAfterRestart = true
        connectedPIDs = []
        skippedPIDs = []
        pendingConnectionPIDs = []
        preconnectedPIDs = []
        focusWait = nil
    }

    mutating func restartEnded() -> Outcome {
        guard restarting else { return .none }
        restarting = false
        counter += 1
        restartEndedToken = counter
        if isClosed || !hasObservedLogSignals { return .none }
        if connectedDuringRestart && !focusMovedSinceRestart {
            return .open(why: "蘋果注音重開完，重開中有程式接好了、焦點沒換過")
        }
        if waitsForTheFocusedProgram() { return .none }
        return .open(why: "蘋果注音重開完，前景程式也接好了")
    }

    private var focusMovedSinceRestart: Bool { focusGeneration != focusGenerationAtRestart }

    private mutating func waitsForTheFocusedProgram() -> Bool {
        guard hasObservedLogSignals, restartSeen, let pid = lastFocused,
              !connectedPIDs.contains(pid), !skippedPIDs.contains(pid) else { return false }
        if focusWait?.pid != pid {
            counter += 1
            focusWait = (pid, counter)
        }
        return true
    }

    mutating func zhuyinProcessChanged() {
        connectedPIDs = []
        skippedPIDs = []
        pendingConnectionPIDs = []
        preconnectedPIDs = []
        restartSeen = true
    }

    mutating func focus(_ pid: pid_t) -> Outcome {
        if lastFocused != pid { focusGeneration += 1 }
        lastFocused = pid
        var dropped = false
        if let r = round, r.deactivated, r.pid != pid {
            if let old = r.pid { pendingConnectionPIDs.remove(old) }
            round = nil
            dropped = true
        }
        // The wait was for the program that had the focus; once the focus is elsewhere it is not that program's keys being
        // held, so the wait ends here (it starts again if the focus comes back and that program still has not connected).
        var leftWait = false
        if let w = focusWait, w.pid != pid {
            focusWait = nil
            leftWait = true
        }
        guard hasObservedLogSignals, restartSeen, !restarting, round == nil,
              !connectedPIDs.contains(pid), !skippedPIDs.contains(pid) else {
            if isClosed { return .none }
            if dropped { return .open(why: "焦點換走，先前停用了蘋果注音的那一輪不再等") }
            if leftWait { return .open(why: "焦點換到已經接好的程式，不再等先前那個程式") }
            return .none
        }
        if focusWait?.pid == pid { return .none }
        counter += 1
        focusWait = (pid, counter)
        return .none
    }

    mutating func saw(_ signal: Signal) -> Outcome {
        switch signal {
        case .connectionRequest(let pid):
            if !isClosed, let pid, let focused = lastFocused, pid != focused {
                if !connectedPIDs.contains(pid) { preconnectedPIDs.insert(pid) }
                return .none
            }
            if let old = round, old.deactivated, old.pid != pid, let oldPID = old.pid {
                pendingConnectionPIDs.remove(oldPID)
            }
            if let pid { pendingConnectionPIDs.insert(pid) }
            counter += 1
            deadlineEpoch += 1
            round = Round(pid: pid, id: counter)
            focusWait = nil
            return .none
        case .activateServer:
            guard var r = round else { return .none }
            r.activate = true
            if r.deactivated {
                // Activated again: watch this activation for a half connection under a fresh token.
                r.deactivated = false
                counter += 1
                r.id = counter
            }
            round = r
            return .none
        case .deactivateServer:
            // Zhuyin was switched off before the connection finished (e.g. Caps Lock to ABC in a program that had not
            // connected yet): not a half connection, so stop waiting for Overriding — but keep the round, because this
            // line has no pid and may be another program's arriving late.
            guard var r = round, r.activate, !r.overriding else { return .none }
            r.activate = false
            r.deactivated = true
            round = r
            return .none
        case .overridingKeyboard:
            if restarting { connectedDuringRestart = true }
            let first = !hasObservedLogSignals
            hasObservedLogSignals = true
            guard var r = round else {
                if awaitingAfterRestart && !first { return through("重開之後有程式接好了（Overriding keyboard）") }
                if first { awaitingAfterRestart = false }
                if let w = focusWait, preconnectedPIDs.contains(w.pid) {
                    connectedPIDs.insert(w.pid); preconnectedPIDs.remove(w.pid)
                    if let f = lastFocused { connectedPIDs.insert(f); preconnectedPIDs.remove(f) }
                    focusWait = nil
                    return isClosed ? .none : .open(why: "焦點所在的程式接好了（Overriding keyboard，它之前在背景連過）")
                }
                if !isClosed, pendingConnectionPIDs.isEmpty, !preconnectedPIDs.isEmpty {
                    connectedPIDs.formUnion(preconnectedPIDs); preconnectedPIDs = []
                }
                return .none
            }
            r.overriding = true
            round = r
            return through(r.activate ? "切到前面的程式接好了（Activate Server、Overriding keyboard）" : "原地重新連上（Overriding keyboard）")
        case .selectedRange:
            guard let r = round, r.activate, !r.overriding else { return .none }
            return halfConnection()
        }
    }

    /// A heal was called off before Apple Zhuyin was restarted (the current input source is not Zhuyin, or the collector
    /// reports text still composing): nothing is restarted, so stop waiting.
    mutating func cancelHeal(why: String = "目前不是注音輸入法，不重開蘋果注音") -> Outcome {
        guard healing else { return .none }
        healing = false
        healedOnce = false
        return isClosed ? .none : .open(why: why)
    }

    mutating func activateStalled(_ token: Int) -> Outcome {
        guard let r = round, r.id == token, r.activate, !r.overriding else { return .none }
        return halfConnection()
    }

    mutating func focusWaitExpired(_ token: Int) -> Outcome {
        guard let w = focusWait, w.token == token else { return .none }
        skippedPIDs.insert(w.pid)
        focusWait = nil
        return isClosed ? .none : .open(why: "焦點換到的程式沒有重新連線（\(Int(Self.focusWithoutConnection * 1000)) 毫秒內）")
    }

    mutating func deadlinePassed() -> Outcome {
        guard isClosed, !restarting else { return .none }
        awaitingAfterRestart = false
        if let r = round, r.deactivated, let old = r.pid { pendingConnectionPIDs.remove(old) }
        round = nil
        healing = false
        focusWait = nil
        return .open(why: "等不到程式接好的紀錄，保底放行")
    }

    private mutating func halfConnection() -> Outcome {
        round = nil
        pendingConnectionPIDs = []
        healing = true
        restartEndedToken = 0
        if healedOnce { return .none }
        healedOnce = true
        return .heal
    }

    private mutating func through(_ why: String) -> Outcome {
        let firstAfterRestart = awaitingAfterRestart && !restarting
        let named = round?.pid != nil || !pendingConnectionPIDs.isEmpty
        if let pid = round?.pid { connectedPIDs.insert(pid) }
        connectedPIDs.formUnion(pendingConnectionPIDs)
        pendingConnectionPIDs = []
        if !named, let pid = lastFocused { connectedPIDs.insert(pid) }
        round = nil
        awaitingAfterRestart = false
        healing = false
        healedOnce = false
        if restarting || isClosed { return .none }
        if firstAfterRestart && restartSeen && !focusMovedSinceRestart { return .open(why: why) }
        if waitsForTheFocusedProgram() { return .none }
        return .open(why: why)
    }

    static func signal(in message: String) -> Signal? {
        if let r = message.range(of: "got IMKClient connection request from pid_t") {
            return .connectionRequest(pid_t(message[r.upperBound...].drop { !$0.isNumber }.prefix { $0.isNumber }))
        }
        if message == "Activate Server" || message.hasSuffix(" Activate Server") { return .activateServer }
        if message == "Deactivate Server" || message.hasSuffix(" Deactivate Server") { return .deactivateServer }
        if message.contains("Overriding keyboard") { return .overridingKeyboard }
        if message.contains("Get selected range") { return .selectedRange }
        return nil
    }
}
