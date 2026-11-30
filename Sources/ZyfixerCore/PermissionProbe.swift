import Cocoa
import ApplicationServices

public enum PermissionProbe {
    private static let path = "/tmp/zyfixer-probe.log"
    private static let lock = NSLock()
    private static var taps: [(name: String, port: CFMachPort)] = []
    private static var role = "?"
    private static var lastState = ""
    private static var lastBeat = Date.distantPast
    private static var timer: DispatchSourceTimer?
    private static var observer: NSObjectProtocol?
    private static var tornDown = false
    private static var rebuilt: CFMachPort?
    private static var rebuiltSeen = 0

    public static func start(role r: String) {
        lock.lock()
        role = r
        let already = timer != nil
        lock.unlock()
        guard !already else { return }
        write("start args=\(CommandLine.arguments.dropFirst().joined(separator: " "))")
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "permission probe"))
        t.schedule(deadline: .now(), repeating: 0.5)
        t.setEventHandler { sample() }
        t.resume()
        lock.lock(); timer = t; lock.unlock()
        let center = DistributedNotificationCenter.default()
        observer = center.addObserver(forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: nil) { n in
            write("notification com.apple.accessibility.api object=\(String(describing: n.object)) info=\(String(describing: n.userInfo))")
        }
    }

    public static func register(tap: CFMachPort, name: String) {
        lock.lock(); taps.append((name, tap)); lock.unlock()
        write("tap registered \(name)")
    }

    public static func note(_ s: String) { write(s) }

    private static func sample() {
        let ax = AXIsProcessTrusted()
        let post = CGPreflightPostEventAccess()
        let listen = CGPreflightListenEventAccess()
        var made = "-"
        if let probe = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                         eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
                                         callback: { _, _, e, _ in Unmanaged.passUnretained(e) }, userInfo: nil) {
            made = "ok"
            CFMachPortInvalidate(probe)
        } else {
            made = "nil"
        }
        lock.lock()
        let tapState = taps.map { "\($0.name)=\(CGEvent.tapIsEnabled(tap: $0.port) ? 1 : 0)" }.joined(separator: ",")
        let state = "ax=\(ax ? 1 : 0) post=\(post ? 1 : 0) listen=\(listen ? 1 : 0) newTap=\(made) taps[\(tapState)]"
        let changed = state != lastState
        let beat = Date().timeIntervalSince(lastBeat) > 10
        if changed || beat { lastState = state; lastBeat = Date() }
        lock.unlock()
        if changed { write("state \(state)") } else if beat { write("same \(state)") }
        if made == "nil" { tearDown() }
        if made == "ok" { rebuildIfTornDown() }
    }

    private static func tearDown() {
        lock.lock()
        guard !tornDown, !taps.isEmpty else { lock.unlock(); return }
        tornDown = true
        let all = taps
        lock.unlock()
        for t in all {
            CGEvent.tapEnable(tap: t.port, enable: false)
            CFMachPortInvalidate(t.port)
        }
        write("teardown \(all.map(\.name).joined(separator: ","))")
    }

    private static func rebuildIfTornDown() {
        lock.lock()
        guard tornDown, rebuilt == nil else { lock.unlock(); return }
        lock.unlock()
        let mask = [CGEventType.keyDown, .keyUp, .leftMouseDown].reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask,
                                           callback: { _, type, e, _ in
                                               PermissionProbe.rebuiltSaw(type)
                                               return Unmanaged.passUnretained(e)
                                           }, userInfo: nil) else {
            write("rebuild failed")
            return
        }
        lock.lock(); rebuilt = port; lock.unlock()
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        thread.start()
        write("rebuilt pass-through tap")
    }

    static func rebuiltSaw(_ type: CGEventType) {
        lock.lock(); rebuiltSeen += 1; let n = rebuiltSeen; lock.unlock()
        if n <= 40 { write("rebuilt tap saw type=\(type.rawValue) #\(n)") }
    }

    private static func write(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        lock.lock(); let r = role; lock.unlock()
        let line = "\(f.string(from: Date())) \(r)[\(getpid())] \(s)\n"
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        _ = line.withCString { Darwin.write(fd, $0, strlen($0)) }
        close(fd)
    }
}
