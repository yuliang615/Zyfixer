import Cocoa
import ZyfixerCore
import ZyfixerApple
import ZyfixerTracker

/// Turns Apple Zhuyin's debug switch off after a collector ends without doing it itself: force-quit, a crash, or a quit
/// that left a field composing (restarting Apple Zhuyin then would have cut that text). One is started next to each
/// collector in a session of its own, so it outlives the app being force-quit; it does nothing while the collector
/// runs and ends as soon as there is nothing left to do.
enum DebugSwitchGuard {
    static let flag = DebugSwitchHolder.guardFlag

    static func spawn(watching pid: pid_t, executable: URL, runDir: String) {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        let log = (runDir as NSString).appendingPathComponent("debug-switch-guard.log")
        posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&files, STDOUT_FILENO, log, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&files, STDOUT_FILENO, STDERR_FILENO)
        let arguments = [executable.path, flag, "\(pid)", "--run-dir", runDir]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let code = posix_spawn(&child, executable.path, &files, &attributes, &argv, environ)
        if code != 0 {
            writeQuietly("⚠ 開不了看守除錯開關的程式（錯誤碼 \(code)）；Zyfixer 被強制結束時，開關要等下次開 Zyfixer 才會關。\n",
                         to: STDERR_FILENO)
        }
    }

    static func run(arguments: [String], runDir: String) -> Never {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count, let pid = pid_t(arguments[i + 1]), pid > 0 else {
            say("沒有給要看守的行程編號"); exit(2)
        }
        // Waits on the main thread itself: AppKit and reading the focused field need it (dispatchMain would let it exit).
        waitUntilEnded(pid)
        afterCollectorEnded(runDir: runDir)
    }

    private static func waitUntilEnded(_ pid: pid_t) {
        let kq = kqueue()
        guard kq >= 0 else {
            say("開不了 kqueue（errno \(errno)），改成每秒看一次抓字程式還在不在。")
            while kill(pid, 0) == 0 || errno != ESRCH { sleep(1) }
            return
        }
        defer { close(kq) }
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        var got = kevent()
        // One event comes back either way: the exit, or an error because the collector is already gone.
        while kevent(kq, &change, 1, &got, 1, nil) < 0 && errno == EINTR {}
    }

    private static func afterCollectorEnded(runDir: String) -> Never {
        // The collector's worker may still be on its way out (turning the switch off is its own last step).
        waitUntilWorkerGone(runDir: runDir)
        // Log out, restart or shut down: the quit request already turned the switch setting off and Apple Zhuyin ends
        // with the session. Checked before AppKit: starting it now gets this process aborted (measured 12/07).
        if AppleZhuyinDebugLog.sessionEnding(since: AppleZhuyinDebugLog.processStartTime(getpid()) ?? .infinity) {
            say("登入階段要結束了（登出、重新開機或關機）：蘋果注音會跟著結束，不用重開它。")
            exit(0)
        }
        var connectedToWindowServer = false
        while true {
            if DebugSwitchHolder.holder() != nil {
                // A new collector that turned the switch on looks after it from here.
                if AppleZhuyinDebugLog.isDebugSwitchEnabled() { exit(0) }
                Thread.sleep(forTimeInterval: 0.5)
                continue
            }
            guard AppleZhuyinDebugLog.isDebugSwitchEnabled() || AppleZhuyinDebugLog.runningZhuyinStillLogsAfterSwitchOff() else {
                exit(0)
            }
            say("抓字程式結束了，蘋果注音的除錯紀錄還開著：先把開關關掉，等沒有人在組字再重開蘋果注音。")
            AppleZhuyinDebugLog.turnSwitchSettingOffNow()
            // Reading the focused field needs a window server connection: before it, the first read fails at once with
            // kAXErrorCannotComplete (measured 12/07), and a guard that cannot tell restarts and cuts what is composed.
            // Made only here, when there is work to do: it also adds this process to the app's running applications,
            // and a usual quit or update ends the guard before this point, so the list does not change once more while
            // the app quits (Sparkle reads it then to find whom to ask to quit; see AppUpdater).
            if !connectedToWindowServer {
                NSApplication.shared.setActivationPolicy(.accessory)
                connectedToWindowServer = true
            }
            if !AppleZhuyinDebugLog.waitUntilNobodyComposes(alsoWaitFor: AppleZhuyinDebugLog.appsLeftComposing()) {
                say("看不出輸入框裡有沒有正在組的字，照樣重開。")
            }
            switch DebugSwitchHolder.take() {
            case .taken: break
            case .heldBy: continue
            case .failed(let problem): say("拿不到除錯開關的鎖（\(problem)），不動。"); exit(1)
            }
            guard AppleZhuyinDebugLog.isDebugSwitchEnabled() || AppleZhuyinDebugLog.runningZhuyinStillLogsAfterSwitchOff() else {
                exit(0)
            }
            if let problem = AppleZhuyinDebugLog.disableSwitchAndRestartZhuyin(skipComposingWait: true) {
                say("關不掉除錯開關：\(problem)"); exit(1)
            }
            AppleZhuyinDebugLog.clearAppsLeftComposing()
            say(AppleZhuyinDebugLog.isDebugSwitchEnabled() ? "除錯開關還開著。" : "除錯開關關了，蘋果注音重開好了。")
            exit(0)
        }
    }

    /// Blocks until no collector worker holds its lock (it holds it for its whole life).
    private static func waitUntilWorkerGone(runDir: String) {
        let fd = open((runDir as NSString).appendingPathComponent(EngineWorkerLock.fileName), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 && errno == EINTR {}
        flock(fd, LOCK_UN)
    }

    private static func say(_ line: String) {
        writeQuietly("\(clockStamp())　\(line)\n", to: STDOUT_FILENO)
    }
}
