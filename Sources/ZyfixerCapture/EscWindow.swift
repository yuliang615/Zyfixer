import Foundation

struct EscWindow: Equatable {
    static let lateBy: UInt64 = 50_000_000
    static let limit: UInt64 = 800_000_000

    private(set) var typedAt: UInt64 = 0
    private(set) var sentAt: UInt64 = 0
    private(set) var isOpen = false

    mutating func escWentOut(typed: UInt64, now: UInt64) {
        guard now > typed, now - typed > Self.lateBy else { return }
        typedAt = typed
        sentAt = now
        isOpen = true
    }

    mutating func holdUntil(typed: UInt64, now: UInt64) -> UInt64? {
        guard isOpen else { return nil }
        if now >= sentAt + Self.limit { isOpen = false; return nil }
        let pause = typed > typedAt ? min(typed - typedAt, Self.limit) : 0
        let goAt = sentAt + pause
        return now < goAt ? goAt : nil
    }

    mutating func shut() { isOpen = false }
}
