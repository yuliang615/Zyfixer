import Foundation

public final class RunOnce {
    private let lock = NSLock()
    private var started = false
    private let running = DispatchGroup()

    public init() {}

    public func run(_ body: () -> Void) {
        lock.lock()
        if started {
            lock.unlock()
            running.wait()
            return
        }
        started = true
        running.enter()
        lock.unlock()
        body()
        running.leave()
    }
}
