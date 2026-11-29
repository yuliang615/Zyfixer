import Foundation

public enum ThisUser {
    public static let uid = getuid()

    public static func owns(_ pid: pid_t) -> Bool {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbsi_uid == uid
    }

    public static func ownsLogger(_ pid: pid_t) -> Bool {
        lock.lock()
        if let known = seen[pid] { lock.unlock(); return known }
        lock.unlock()
        let answer = owns(pid)
        lock.lock(); seen[pid] = answer; lock.unlock()
        return answer
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [pid_t: Bool] = [:]

    public static func notifyName(_ name: String) -> String { "user.uid.\(uid).\(name)" }
}
