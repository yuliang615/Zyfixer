import Cocoa
import ApplicationServices
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI
import ZyfixerTracker

public enum ZyfixerProductionCLI {
    public static func run() -> Never {
        validateSharedFlags()

        let projectDir = arg("--project", FileManager.default.currentDirectoryPath)
        let runDir = arg("--run-dir", (projectDir as NSString).appendingPathComponent("run"))
        let logDir = arg("--log-dir", (projectDir as NSString).appendingPathComponent("logs"))

        DebugHarness.handleFlagsIfAsked(runDir: runDir, logDir: logDir)

        if args.contains(DebugSwitchGuard.flag) { DebugSwitchGuard.run(arguments: args, runDir: runDir) }

        if args.contains("--app") { Phase2App.run(projectDir: projectDir) }

        if args.contains("--window") {
            MainWindowApp.run(runDir: runDir, logDir: logDir,
                              pane: WindowPane(rawValue: arg("--window-pane", "written")) ?? .written)
        }

        let sourceArg = arg("--zhuyin-source", arg("--注音來源", ""))
        let logMode = sourceArg == "照紀錄" || sourceArg == "log"
        let isWorker = args.contains(CollectorSupervisor.workerFlag)
        let isSupervisor = logMode && !isWorker

        var homeSwapError: String? = nil
        if logMode && isWorker {
            try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
            let engineHome = (runDir as NSString).appendingPathComponent("引擎用的家")
            try? FileManager.default.createDirectory(atPath: engineHome, withIntermediateDirectories: true)
            AppleEngineRuntime.pointHome(at: engineHome)
            homeSwapError = ZhuyinEngineBridge.isUsingEngineHome() ? nil : "家目錄換不過去（\(NSHomeDirectory())）"
        }

        if let i = args.firstIndex(of: "--teach-words"), i + 1 < args.count, !arg("--staging", "").isEmpty {
            guard let jobs = readTeachJobs(args[i + 1]) else { print("讀不出要教的詞（\(args[i + 1])）"); exit(1) }
            teachWords(jobs, staging: arg("--staging", ""), reuseHome: true, times: Int(arg("--teach-times", "")),
                       restAtLineStart: !args.contains("--teach-all-in-sentence"), headers: true, reportResults: true)
            exit(0)
        }
        if let i = args.firstIndex(of: "--split-composition-left"), i + 1 < args.count, !arg("--staging", "").isEmpty {
            guard let jobs = readTeachJobs(args[i + 1]) else { print("讀不出要切的前文（\(args[i + 1])）"); exit(1) }
            splitCompositionLeft(jobs, home: arg("--staging", ""))
            exit(0)
        }
        if args.contains("--remove-words") {
            let realRunDir = (projectDir as NSString).appendingPathComponent("run")
            if args.contains("--run-dir"),
               (runDir as NSString).resolvingSymlinksInPath != (realRunDir as NSString).resolvingSymlinksInPath,
               !args.contains("--dry-run"), !args.contains("--write-real-dictionary") {
                print("停下來：--remove-words 會改動真正的蘋果注音詞庫，用假資料夾測試請帶 --dry-run。")
                exit(2)
            }
            NSApplication.shared.setActivationPolicy(.accessory)
            let end = removeWords(runDir: runDir, dryRun: args.contains("--dry-run"))
            exit(end == .finished ? 0 : (end == .userTyping ? 3 : 1))
        }
        if args.contains("--restore-lexicon") {
            let unknown = unrecognizedArguments(takingValue: ["--run-dir", "--project", "--log-dir"],
                                                alone: ["--restore-lexicon", "--dry-run", "--write-real-dictionary"])
            if !unknown.isEmpty {
                print("這幾個東西我看不懂，所以什麼都不做（這個動作會改你真正的詞庫，不可以猜你的意思）：")
                for a in unknown { print("  \(a)") }
                exit(2)
            }
            let realRunDir = (projectDir as NSString).appendingPathComponent("run")
            if args.contains("--run-dir"),
               (runDir as NSString).resolvingSymlinksInPath != (realRunDir as NSString).resolvingSymlinksInPath,
               !args.contains("--dry-run"), !args.contains("--write-real-dictionary") {
                print("停下來：--restore-lexicon 會改動真正的蘋果注音詞庫，用假資料夾測試請帶 --dry-run。")
                exit(2)
            }
            NSApplication.shared.setActivationPolicy(.accessory)
            let end = restoreLexicon(runDir: runDir, dryRun: args.contains("--dry-run"))
            exit(end == .finished ? 0 : (end == .userTyping ? 3 : 1))
        }
        if let i = args.firstIndex(of: "--compose-each"), i + 1 < args.count, !arg("--home", "").isEmpty {
            composeEach(questionsFile: args[i + 1], home: arg("--home", ""))
            exit(0)
        }

        if args.contains("--undo-last-apply") {
            let withValue = ["--run-dir", "--project", "--log-dir"]
            let alone = ["--undo-last-apply", "--dry-run"]
            let unknown = unrecognizedArguments(takingValue: withValue, alone: alone)
            if !unknown.isEmpty {
                print("這幾個東西我看不懂，所以什麼都不做（這個動作會改你真正的詞庫，不可以猜你的意思）：")
                for a in unknown { print("  \(a)") }
                exit(2)
            }
            let realRunDir = (projectDir as NSString).appendingPathComponent("run")
            if args.contains("--run-dir"),
               (runDir as NSString).resolvingSymlinksInPath != (realRunDir as NSString).resolvingSymlinksInPath,
               !args.contains("--dry-run") {
                print("停下來：--undo-last-apply 改動的是真正的詞庫備份，請改帶 --dry-run 或 --project。")
                exit(2)
            }
            NSApplication.shared.setActivationPolicy(.accessory)
            undoLastApply(runDir: runDir, dryRun: args.contains("--dry-run"))
            exit(0)
        }

        if args.contains("--apply-words") {
            let withValue = ["--run-dir", "--project", "--log-dir", "--framed-since"]
            let alone = ["--apply-words", "--dry-run", "--skip-existing", "--write-real-dictionary"]
            let unknown = unrecognizedArguments(takingValue: withValue, alone: alone)
            if !unknown.isEmpty {
                print("這幾個東西我看不懂，所以什麼都不做（這個動作會改你真正的詞庫，不可以猜你的意思）：")
                for a in unknown { print("  \(a)") }
                exit(2)
            }
            let realRunDir = (projectDir as NSString).appendingPathComponent("run")
            let given = arg("--run-dir", "")
            if !given.isEmpty,
               (given as NSString).resolvingSymlinksInPath != (realRunDir as NSString).resolvingSymlinksInPath,
               !args.contains("--dry-run"), !args.contains("--write-real-dictionary") {
                print("停下來：你給的 --run-dir 不是真正的記錄資料夾；要測試請加 --dry-run，真的要寫請加 --write-real-dictionary。")
                exit(2)
            }
            if args.contains("--framed-since"), Double(arg("--framed-since", "")) == nil {
                print("--framed-since 後面要接一個秒數（1970 年起算）。什麼都沒做。")
                exit(2)
            }
            NSApplication.shared.setActivationPolicy(.accessory)
            let end = applyWords(runDir: runDir,
                                 dryRun: args.contains("--dry-run"),
                                 skipExisting: args.contains("--skip-existing"),
                                 framedSince: Double(arg("--framed-since", "")).map { Date(timeIntervalSince1970: $0) })
            switch end {
            case .finished: exit(0)
            case .stopped: exit(1)
            case .userTyping: exit(3)
            }
        }

        if args.contains("--turn-off-debug-switch") {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            switch DebugSwitchHolder.take() {
            case .taken: break
            case .heldBy(let pid):
                print("有一支抓字程式（行程編號 \(pid)）正在用蘋果注音的除錯紀錄，開關交給它管（它結束時會自己關），這裡不動")
                exit(0)
            case .failed(let problem):
                print("不能確定有沒有抓字程式在用除錯開關（\(problem)），為了不在它底下關掉開關，這裡不動")
                exit(1)
            }
            let stillLogs = AppleZhuyinDebugLog.runningZhuyinStillLogsAfterSwitchOff()
            guard AppleZhuyinDebugLog.isDebugSwitchEnabled() || stillLogs else {
                if AppleZhuyinDebugLog.appleZhuyinPIDs().isEmpty && !ZhuyinLayoutDetector.appleChineseInputMethodEnabled() {
                    print("蘋果注音沒有在跑，系統也沒有加入蘋果的中文輸入法，不用叫它起來")
                } else if AppleZhuyinDebugLog.appleZhuyinPIDs().isEmpty {
                    print("蘋果注音沒有在跑，把它叫起來（不需要任何輸入框有焦點）")
                    let up = askZhuyinToStartAndWait()
                    print(up ? "蘋果注音起來了" : "三秒內沒有叫起來（下一次打字時第一個鍵可能變成注音符號）")
                }
                print("蘋果注音的除錯開關是關的，蘋果注音也沒有在寫紀錄")
                exit(0)
            }
            let leftComposing = AppleZhuyinDebugLog.appsLeftComposing()
            if !AppleZhuyinDebugLog.isDebugSwitchEnabled(), !leftComposing.isEmpty {
                // The collector already turned the switch off and left the restart to --guard-debug-switch because
                // these apps hold text being composed; waiting for them again here would only make quitting slower.
                let names = Set(leftComposing.map { "「\(AppNames.display($0.bundleID))」" }).sorted().joined(separator: "、")
                print("\(names)還有沒上字的字：開關已經關了，蘋果注音等上字後由看守程式重開")
                exit(0)
            }
            if stillLogs { print("開關已經是關的，但蘋果注音是在關之前起來的、還在寫紀錄，重開它一次") }
            if let err = AppleZhuyinDebugLog.disableSwitchAndRestartZhuyin(composingWaitLimit: LogCollector.composingWaitLimit) {
                print("關不掉蘋果注音的除錯開關：\(err)"); exit(1)
            }
            if let app = AppleZhuyinDebugLog.lastRestartLeftComposing {
                print("「\(AppNames.display(app))」還有沒上字的字：開關已經關了，蘋果注音等上字後由看守程式重開")
                exit(0)
            }
            for note in AppleZhuyinDebugLog.lastRestartNotes { print(note) }
            if let appName = AppleZhuyinDebugLog.lastRestartCouldNotTell {
                print("重開蘋果注音之前，看不出「\(AppNames.display(appName))」裡有沒有正在組的字。")
            }
            let stillOn = AppleZhuyinDebugLog.isDebugSwitchEnabled()
            print(stillOn ? "蘋果注音的除錯開關還開著（不對，要查）" : "蘋果注音的除錯開關關掉了")
            exit(stillOn ? 1 : 0)
        }

        let unknown = unrecognizedArguments(
            takingValue: ["--project", "--run-dir", "--log-dir", "--注音來源", "--zhuyin-source"],
            alone: ["--watch-parent", "--造詞手勢", "--framing-gesture", "--diagnostics", CollectorSupervisor.workerFlag]
        )
        if !unknown.isEmpty {
            writeQuietly("認不得這些參數：\(unknown.joined(separator: " "))。沒有開始抓字。\n", to: STDERR_FILENO)
            exit(2)
        }

        let pidPath = (runDir as NSString).appendingPathComponent("engine.pid")
        if isSupervisor { CollectorSupervisor.run(runDir: runDir, logDir: logDir, pidPath: pidPath) }

        guard logMode else {
            writeQuietly("沒有開始抓字：請透過 Zyfixer.app 開啟，或加上 --zhuyin-source log（--注音來源 照紀錄）。\n", to: STDERR_FILENO)
            exit(2)
        }
        guard TapPermission.canInstallTaps() else {
            writeQuietly("沒有輔助使用權限，請到「系統設定 → 隱私權與安全性 → 輔助使用」開啟權限。\n")
            exit(2)
        }

        var runningCollector: LogCollector?
        func startCollector() -> Bool {
            if let reason = homeSwapError {
                writeQuietly("沒有開始抓字：\(reason)。\n")
                return false
            }
            guard DebugSwitchHolder.adoptParentHold() else {
                writeQuietly("沒有開始抓字：開這一支的程式沒有拿著除錯開關鎖。\n")
                return false
            }
            let diagnostics: TrackerDiagnostics? = args.contains("--diagnostics") ? TrackerDiagnostics() : nil
            let collector = LogCollector(runDir: runDir, logDir: logDir, diagnostics: diagnostics)
            let enableGesture = args.contains("--造詞手勢") || args.contains("--framing-gesture")
            if enableGesture, let err = collector.enableFramingGesture() {
                writeQuietly("沒有開始抓字：\(err)\n")
                return false
            }
            if let err = collector.start() {
                writeQuietly("沒有開始抓字：\(err)\n")
                return false
            }
            runningCollector = collector
            if enableGesture {
                TapPermission.observe(queue: .main) { paused in
                    if paused { collector.suspendTaps() } else { collector.resumeTaps() }
                }
                if TapPermission.paused { collector.suspendTaps() }
            }
            try? "\(getppid())".write(toFile: pidPath, atomically: true, encoding: .utf8)
            let logNote = collector.log.path.isEmpty ? "，詳細診斷紀錄已關閉" : "，紀錄寫到 \(collector.log.path)"
            writeQuietly("抓字程式已啟動（照蘋果注音的除錯紀錄跟著打\(enableGesture ? "，可以框選造詞" : "")）\(logNote)\n")
            return true
        }

        signal(SIGALRM) { _ in _exit(1) }
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler {
                alarm(25)
                if let collector = runningCollector {
                    let done = DispatchSemaphore(value: 0)
                    collector.gracefulShutdown { done.signal() }
                    if collector.shutdownStartedSem.wait(timeout: .now() + 2) == .timedOut {
                        collector.emergencyShutdownOffMain()
                    } else {
                        _ = done.wait(timeout: .now() + 20)
                    }
                }
                _exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        if args.contains("--watch-parent") {
            startWatchingParent {
                if let collector = runningCollector {
                    collector.gracefulShutdown { DispatchQueue.main.async { exit(0) } }
                } else {
                    exit(0)
                }
            }
        }

        if isWorker && !EngineWorkerLock.holdForLifetime(runDir: runDir) {
            writeQuietly("沒有開始抓字：拿不到 \(EngineWorkerLock.fileName) 這把鎖（在 \(runDir)）。\n")
            exit(3)
        }

        guard startCollector() else { exit(3) }

        let nsapp = NSApplication.shared
        nsapp.setActivationPolicy(.accessory)
        nsapp.run()
        exit(0)
    }
}

func askZhuyinToStartAndWait() -> Bool {
    let start = Date()
    let launch = AppleZhuyinDebugLog.launchUntilNewProcess(previousPIDs: [], limit: 3)
    if let problem = launch.problem { print(problem) }
    while Date().timeIntervalSince(start) < 3,
          AppleZhuyinDebugLog.appleZhuyinPIDs().isEmpty || !AppleZhuyinDebugLog.isAppleZhuyinEndpointAvailable() {
        Thread.sleep(forTimeInterval: 0.02)
    }
    let up = !AppleZhuyinDebugLog.appleZhuyinPIDs().isEmpty && AppleZhuyinDebugLog.isAppleZhuyinEndpointAvailable()
    if up { AppleZhuyinDebugLog.letFrontAppFetchTheNewConnection() }
    return up
}
