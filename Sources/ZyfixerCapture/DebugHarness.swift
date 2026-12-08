import Cocoa
import Carbon
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary
import ZyfixerUI
import ZyfixerTracker

public enum DebugHarness {
    public static func handleFlagsIfAsked(runDir: String, logDir: String) {
        if args.contains("--brand-icon-png") {
            writeBrandIconPNG(
                to: arg("--brand-icon-png", "icon.png"),
                side: Double(arg("--brand-icon-side", "1024")) ?? 1024
            )
        }
        if args.contains("--framing-demo-schedule") {
            let demoVertical: Bool? = ["直排": true, "橫排": false][arg("--demo-選字視窗", "")]
            print(framingDemoSchedule(vertical: demoVertical))
            exit(0)
        }
        if args.contains("--framing-demo-png") {
            let demoVertical: Bool? = ["直排": true, "橫排": false][arg("--demo-選字視窗", "")]
            renderFramingDemoPNG(
                to: arg("--framing-demo-png", "demo.png"),
                time: Double(arg("--demo-time", "0")) ?? 0,
                width: Double(arg("--demo-width", "640")) ?? 640,
                vertical: demoVertical
            )
        }
        if args.contains("--window-png") {
            let overrides = WindowPreviewOverrides(
                dark: args.contains("--dark"),
                pane: WindowPane(rawValue: arg("--window-pane", "written")) ?? .written,
                missingPermissions: Set(arg("--假裝缺權限", "").split(separator: ",").map(String.init)),
                onboardingStep: Int(arg("--引導步驟", "")),
                practiced: args.contains("--引導練習完成")
            )
            renderWindowPNG(runDir: runDir, to: arg("--window-png", "window.png"), preview: overrides)
        }
        if args.contains("--list-pending") {
            let since = Double(arg("--framed-since", "")).map { Date(timeIntervalSince1970: $0) }
            let before = Double(arg("--framed-before", "")).map { Date(timeIntervalSince1970: $0) }
            listPendingWords(
                runDir: runDir,
                since: since,
                before: before,
                countOnly: args.contains("--count"),
                records: args.contains("--records")
            )
            exit(0)
        }
        if args.contains("--collector-pid") {
            if let pid = DebugSwitchHolder.holder() { print(pid) }
            exit(0)
        }
        if args.contains("--keyboard-idle") || args.contains("--鍵盤停了幾秒") {
            print(keyboardIdleSeconds())
            exit(0)
        }
        if args.contains("--is-composing") || args.contains("--有沒有人正在組字") {
            NSApplication.shared.setActivationPolicy(.accessory)
            print(composingAnswer())
            exit(0)
        }
        if args.contains("--print-keyboard-layout") {
            if let id = AppleZhuyinDebugLog.keyboardLayoutInThisProcess() { print(id) }
            exit(0)
        }
        if args.contains("--print-input-source") {
            if let id = AppleZhuyinDebugLog.inputSourceInThisProcess() { print(id) }
            exit(0)
        }
        if args.contains("--wake-zhuyin") || args.contains("--叫醒注音") {
            let pids = AppleZhuyinDebugLog.appleZhuyinPIDs()
            if !pids.isEmpty, AppleZhuyinDebugLog.isAppleZhuyinEndpointAvailable() {
                print("蘋果注音本來就在跑（編號 \(pids.map(String.init).joined(separator: "、"))），不用叫")
                exit(0)
            }
            let deadline = Date().addingTimeInterval(5)
            let launch = AppleZhuyinDebugLog.launchUntilNewProcess(previousPIDs: [], limit: 5)
            if launch.newPIDs.isEmpty, let problem = launch.problem {
                print("叫不起來：\(problem)")
                exit(1)
            }
            while Date() < deadline {
                if !AppleZhuyinDebugLog.appleZhuyinPIDs().isEmpty,
                   AppleZhuyinDebugLog.isAppleZhuyinEndpointAvailable() {
                    AppleZhuyinDebugLog.letFrontAppFetchTheNewConnection()
                    print("叫起來了（編號 \(AppleZhuyinDebugLog.appleZhuyinPIDs().map(String.init).joined(separator: "、"))）")
                    exit(0)
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            print("送出了啟動要求，但五秒內沒有看到蘋果注音上線")
            exit(1)
        }
    }

    public static func renderWindowPNG(runDir: String, to path: String, preview: WindowPreviewOverrides) -> Never {
        MainWindowApp.renderPNG(runDir: runDir, to: path, preview: preview)
    }

    public static func writeBrandIconPNG(to path: String, side: Double = 1024) -> Never {
        MainWindowApp.writeIconPNG(to: path, side: side)
    }

    public static func renderFramingDemoPNG(to path: String, time: Double, width: Double = 640, vertical: Bool? = nil) -> Never {
        FramingDemoView.renderPNG(to: path, time: time, width: width, vertical: vertical)
    }

    public static func framingDemoSchedule(vertical: Bool? = nil) -> String {
        FramingDemoView.schedule(vertical: vertical)
    }
}
