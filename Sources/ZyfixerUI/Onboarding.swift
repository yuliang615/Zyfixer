import Cocoa
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

struct OnboardingView: View {
    @ObservedObject var model: MainWindowModel
    @State private var step: Int
    @StateObject private var practice: PracticeProgress
    @State private var openedDiskSettings = false
    @State private var showsOverrideHelp = false
    static let titles = ["開啟權限", "練習一次"]
    private static var last: Int { titles.count - 1 }
    /// macOS 27.3 asks with a three-button "override system protections" dialog when Accessibility is turned on;
    /// earlier versions only need the switch and a password, so they get no extra help.
    static var asksToOverrideProtections: Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion > 27 || (v.majorVersion == 27 && v.minorVersion >= 3)
    }

    init(model: MainWindowModel) {
        self.model = model
        let ready = model.missingPermissions == 0 && model.phase2Running
        _step = State(initialValue: model.preview?.onboardingStep.map { min(max($0 - 1, 0), Self.last) } ?? (ready ? 1 : 0))
        _practice = StateObject(wrappedValue: PracticeProgress(practiced: model.preview?.practiced ?? false))
    }

    private var ready: Bool { model.missingPermissions == 0 && model.phase2Running }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.top, 28).padding(.bottom, 12).padding(.horizontal, 24)
            Divider()
            Group {
                if step == 1 {
                    // No skip, back or next here: the practice ends with its own two buttons.
                    HowToPane(model: model, practice: practice, embeddedInOnboarding: true,
                              onFinish: { model.finishOnboarding() })
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                } else {
                    GeometryReader { area in
                        ScrollView {
                            permissions
                                .frame(maxWidth: 660, alignment: .leading)
                                .padding(.horizontal, 24).padding(.vertical, 16)
                                .frame(maxWidth: .infinity, minHeight: area.size.height, alignment: .center)
                        }
                    }
                }
            }
            if step == 0 {
                Divider()
                footer.padding(.horizontal, 24).padding(.vertical, 14)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(minWidth: 700, minHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Zyfixer")
        .onChange(of: ready) { now in
            guard model.preview?.onboardingStep == nil else { return }
            if now, step == 0 {
                step = 1
            } else if !now, step == 1 {
                // A permission went away mid-practice: back to the permissions, which come forward again by themselves.
                model.practiceFocused(false)
                step = 0
            }
        }
        .onDisappear { model.practiceFocused(false) }
    }

    private var header: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                BrandTile(size: 30)
                Text("歡迎使用 Zyfixer").font(.title3.weight(.semibold))
            }
            Spacer(minLength: 20)
            HStack(spacing: 10) {
                ForEach(Array(Self.titles.enumerated()), id: \.offset) { i, title in
                    if i > 0 {
                        Rectangle().fill(i <= step ? Color.accentColor : Color(nsColor: .separatorColor))
                            .frame(width: 44, height: 2)
                    }
                    HStack(spacing: 7) {
                        ZStack {
                            Circle().fill(i < step ? GreenButtonStyle.green : (i == step ? Color.accentColor : Color(nsColor: .quaternaryLabelColor)))
                                .frame(width: 24, height: 24)
                            if i < step {
                                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                            } else {
                                Text("\(i + 1)").font(.callout.weight(.bold)).monospacedDigit()
                                    .foregroundStyle(i == step ? Color.white : Color.secondary)
                            }
                        }
                        Text(title).font(.body.weight(i == step ? .semibold : .regular))
                            .foregroundStyle(i == step ? Color.primary : Color.secondary)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Spacer()
            if model.missingPermissions > 0 {
                Text("請先開啟上方權限").font(.callout).foregroundStyle(.secondary)
            }
            Button("下一步") { step = 1 }
                .buttonStyle(GreenButtonStyle())
                .fixedSize()
                .disabled(!ready)
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("開啟系統權限").font(.title3.weight(.semibold))
                Text("開啟以下權限後會自動進入下一步。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 16)

            if let layoutWarning = model.layoutStatus.warningMessage {
                LayoutWarningBanner(message: layoutWarning)
                    .padding(.bottom, 14)
            }

            if let problem = model.problem {
                ProblemNoticeBanner(message: problem) { model.clearProblem() }
                    .padding(.bottom, 14)
            }

            Divider()

            permissionRow(
                number: 1,
                title: "輔助使用",
                why: "用於偵測框詞操作。",
                how: "打開系統設定並開啟 Zyfixer，清單裡沒有就按「＋」加入。",
                granted: model.accessibility
            ) {
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                openSettings("Privacy_Accessibility")
            }
            .padding(.vertical, 14)

            if model.accessibilityLimitedToChosenApps {
                Text(Self.chosenAppsFix)
                    .font(.callout).foregroundStyle(ZyfixerColor.danger).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 36)
                    .padding(.bottom, 12)
            } else if !model.accessibility && Self.asksToOverrideProtections {
                Button { showsOverrideHelp.toggle() } label: {
                    Label("跳出確認視窗怎麼選？", systemImage: "info.circle")
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(Color.accentColor)
                .popover(isPresented: $showsOverrideHelp, arrowEdge: .bottom) { overrideHelp }
                .padding(.leading, 36)
                .padding(.bottom, 12)
            }

            Divider()

            permissionRow(
                number: 2,
                title: "注音詞庫資料夾",
                why: "備份與更新蘋果注音詞庫。",
                how: "按「選擇資料夾」後直接點「允許」即可，系統會先停在正確的 Data 資料夾。",
                granted: model.diskAccess == .granted,
                button: "選擇資料夾"
            ) {
                model.pickFolder(.zhuyinData)
            }
            .padding(.vertical, 14)

            if model.diskAccess != .granted, let feedback = model.folderFeedback[.zhuyinData] {
                HStack(alignment: .center, spacing: 10) {
                    Text(feedback.notice)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    // Only when the right folder was chosen and the system still refused it.
                    if feedback.refused {
                        Button("打開系統設定") {
                            openedDiskSettings = true
                            openSettings("Privacy_AllFiles")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .fixedSize()
                        if openedDiskSettings {
                            Button("重新啟動 Zyfixer") { model.relaunchApp() }
                                .buttonStyle(SecondaryButtonStyle())
                                .fixedSize()
                        }
                    }
                }
                .padding(.leading, 36)
                .padding(.bottom, 12)
            }

            Divider()

            if model.missingPermissions == 0 && !model.phase2Running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在啟動 Zyfixer⋯").foregroundStyle(.secondary)
                }
                .padding(.top, 14)
            }
        }
    }

    static let chosenAppsFix = "目前只授權了部分 App，Zyfixer 偵測不到按鍵。請在清單點選 Zyfixer 按「−」移除，"
        + "再按「＋」重新加入，這次改按左邊的灰色按鈕。"

    private var overrideHelp: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("跳出三個按鈕的確認視窗時").font(.body.weight(.semibold))
            ForEach(Array([
                "按左邊的灰色按鈕，不要按右邊藍色的。",
                "接著把每一項右邊的紅色按鈕都按一次，再按最下面的按鈕，輸入密碼。",
                "已經按到藍色的話：在清單點選 Zyfixer 按「−」移除，再按「＋」重新加入。",
            ].enumerated()), id: \.offset) { i, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1)").font(.callout.weight(.bold)).monospacedDigit().foregroundStyle(Color.accentColor)
                    Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    static var appBundle: URL? {
        guard let path = ProcessInfo.processInfo.environment["ZYFIXER_APP_BUNDLE"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    @ViewBuilder
    private func permissionRow(number: Int, title: String, why: String, how: String, granted: Bool,
                               button: String = "打開系統設定", open: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text("\(number)").font(.title3.weight(.bold)).monospacedDigit()
                .foregroundStyle(granted ? GreenButtonStyle.green : Color.accentColor).frame(width: 24, alignment: .center)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold))
                Text(why).foregroundStyle(.secondary)
                if !granted {
                    Text(how).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if granted {
                Label("已開啟", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(GreenButtonStyle.green)
            } else {
                Button(button, action: open)
                    .buttonStyle(SecondaryButtonStyle())
                    .fixedSize()
            }
        }
    }
}

final class PracticeProgress: ObservableObject {
    @Published var lesson: PracticeLesson
    @Published var practiced: (word: String, reading: String)?
    @Published var showsSummary: Bool
    @Published var doneIsStale = false
    @Published var summaryWaitsForField = false

    init(practiced: Bool = false, lesson: PracticeLesson = .default) {
        self.lesson = lesson
        showsSummary = practiced
        self.practiced = practiced ? (lesson.target, lesson.readingDisplay) : nil
    }
}
