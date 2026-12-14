import AppKit
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

struct MainWindowView: View {
    @ObservedObject var model: MainWindowModel
    @State private var selection: WindowPane
    @StateObject private var howToPractice: PracticeProgress

    init(model: MainWindowModel, start: WindowPane = .written) {
        self.model = model
        _selection = State(initialValue: start)
        _howToPractice = StateObject(wrappedValue: PracticeProgress(practiced: model.preview?.practiced ?? false))
    }

    private func navigate(to target: WindowPane) {
        guard target != selection else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            selection = target
        }
    }

    var body: some View {
        Group {
            if model.showsOnboarding {
                OnboardingView(model: model)
            } else {
                VStack(spacing: 0) {
                    topBar
                    if let problem = model.problem {
                        ProblemNoticeBanner(message: problem) { model.clearProblem() }
                            .padding(.horizontal, 24)
                            .padding(.bottom, 8)
                    }
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 22)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: 700, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .onChange(of: model.requestedPane) { pane in
            if let pane {
                navigate(to: pane)
                model.requestedPane = nil
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            if selection != .written {
                TopBarBackButton {
                    navigate(to: .written)
                }
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.7))
                    .frame(width: 1, height: 14)
            }

            HStack(spacing: 4) {
                TopBarIconButton(
                    symbol: "gearshape",
                    tooltip: "設定",
                    active: selection == .settings,
                    showsDot: model.missingPermissions > 0 || model.layoutStatus.warningMessage != nil
                ) {
                    navigate(to: selection == .settings ? .written : .settings)
                }

                TopBarIconButton(
                    symbol: "info.circle",
                    tooltip: "關於",
                    active: selection == .about,
                    showsDot: model.availableUpdate != nil,
                    dotColor: .accentColor
                ) {
                    navigate(to: selection == .about ? .written : .about)
                }
            }

            if selection != .written {
                Text(selection.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }

            Spacer(minLength: 12)

            if selection != .howTo && !showsCenteredHowTo {
                howToToolbarButton
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .written: HistoryPane(model: model, onOpenHowTo: { navigate(to: .howTo) })
        case .howTo:
            HowToPane(
                model: model,
                practice: howToPractice,
                onReturnHome: { navigate(to: .written) },
                onOpenSettings: { navigate(to: .settings) }
            )
        case .settings: SettingsPane(model: model)
        case .about: AboutPane(model: model)
        }
    }

    // With no added words the How-To entry moves from the top bar to the middle of the empty list.
    private var showsCenteredHowTo: Bool {
        selection == .written && model.history.isEmpty
    }

    private var howToToolbarButton: some View {
        TopBarTextAction(title: "使用教學") {
            navigate(to: .howTo)
        }
    }
}

private struct TopBarBackButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                Text("返回")
                    .font(.system(size: 13.5, weight: .medium))
            }
            .foregroundStyle(hovered ? Color.primary : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovered ? 0.06 : 0)))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .fixedSize()
    }
}

struct TopBarTextAction: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(Color.accentColor.opacity(hovered ? 0.72 : 1.0))
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .fixedSize()
    }
}

private struct TopBarIconButton: View {
    let symbol: String
    let tooltip: String
    let active: Bool
    let showsDot: Bool
    /// Orange: something needs fixing (settings). Blue: a new version (關於).
    var dotColor: Color = .orange
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.accentColor : (hovered ? Color.primary : Color.secondary))
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(hovered && !active ? Color.primary.opacity(0.06) : Color.clear)
                    )
                if showsDot {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6.5, height: 6.5)
                        .offset(x: -2, y: 2)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }
}

struct AboutPane: View {
    @ObservedObject var model: MainWindowModel

    private var appVersion: String {
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { return v }
        var url = (Bundle.main.executableURL ?? Bundle.main.bundleURL).resolvingSymlinksInPath()
        while url.path != "/" {
            if url.pathExtension == "app",
               let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
               let v = info["CFBundleShortVersionString"] as? String {
                return v
            }
            url.deleteLastPathComponent()
        }
        return "1.0.0"
    }

    /// 聯絡我們 opens a small panel with the address first: a Mac with no mail account set up still opens Mail, which
    /// shows only its account setup and never the address.
    @State private var showsContactPanel = false
    @State private var addressCopied = false
    @State private var mailOpenFailed = false
    /// The bar at the top of the page after 複製信箱 in the right-click menu.
    @State private var showsCopiedNotice = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 32)
            VStack(spacing: 0) {
                BrandTile(size: 84)
                    .shadow(color: Color.black.opacity(0.10), radius: 10, y: 4)
                Text("Zyfixer")
                    .font(.system(size: 26, weight: .bold))
                    .padding(.top, 16)
                Text("版本 \(appVersion)")
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                Text("幫 macOS 內建注音記住你常打的詞")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .padding(.top, 14)
                if model.updatesAvailable {
                    // The long-running program checks (menu bar "檢查更新⋯" does the same); it reads commands only
                    // while it runs, so the button waits for that.
                    Button(model.availableUpdate.map { "更新到 \($0)" } ?? "檢查更新") { model.checkForUpdates() }
                        .buttonStyle(SecondaryButtonStyle())
                        .fixedSize()
                        .disabled(!model.phase2Running)
                        .padding(.top, 22)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.bottom, 24)
            Spacer(minLength: 32)
            HStack(spacing: 14) {
                // Both open outside Zyfixer (the browser, the mail program); Zyfixer itself connects only to check
                // for updates.
                AboutLinkButton(title: "GitHub", trailingSymbol: "arrow.up.right", help: Self.githubURL.absoluteString) {
                    NSWorkspace.shared.open(Self.githubURL)
                }
                AboutLinkButton(title: "聯絡我們", leadingSymbol: "envelope", help: Self.contactAddress) {
                    addressCopied = false
                    mailOpenFailed = false
                    showsContactPanel.toggle()
                }
                .contextMenu {
                    Button("複製信箱") {
                        copyAddress()
                        showsCopiedNotice = true
                    }
                }
                .popover(isPresented: $showsContactPanel, arrowEdge: .top) { contactPanel }
            }
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Over the page, not in it, so the centred icon and name do not jump when the bar comes and goes.
        .overlay(alignment: .top) {
            if showsCopiedNotice {
                NoticeBar(tone: .info, message: "已複製 \(Self.contactAddress)", onClose: { showsCopiedNotice = false })
                    .padding(.horizontal, 24)
                    .padding(.top, model.problem == nil ? 8 : 0)
            }
        }
    }

    /// The address, 複製信箱 and 打開郵件程式; one line more only when the mail program did not open.
    private var contactPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Self.contactAddress)
                .font(.system(size: 14, weight: .medium))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Button { copyAddress() } label: {
                    EqualWidthLabel(text: addressCopied ? "已複製" : "複製信箱", reserving: ["複製信箱", "已複製"])
                }
                .buttonStyle(SecondaryButtonStyle())
                Button("打開郵件程式", action: openMail)
                    .buttonStyle(SecondaryButtonStyle())
            }
            .fixedSize()
            if mailOpenFailed {
                Text("無法開啟郵件程式，請直接複製信箱。")
                    .font(.callout)
                    .foregroundStyle(ZyfixerColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
    }

    private func openMail() {
        let url = Self.contactMailURL(appVersion: appVersion,
                                      macOSVersion: Self.macOSVersion(ProcessInfo.processInfo.operatingSystemVersion))
        if let url, NSWorkspace.shared.open(url) {
            showsContactPanel = false
            return
        }
        // The clipboard is left alone here: the person may be holding the text they meant to paste into the mail.
        mailOpenFailed = true
    }

    private func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.contactAddress, forType: .string)
        addressCopied = true
    }

    private static let githubURL = URL(string: "https://github.com/yuliang615/Zyfixer")!
    static let contactAddress = "mail@yuliang615.com"

    /// A draft in the mail program, addressed and titled, with only the two version numbers filled in at the bottom:
    /// nothing the person typed and nothing from the word lists goes into it.
    static func contactMailURL(appVersion: String, macOSVersion: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = contactAddress
        parts.queryItems = [
            URLQueryItem(name: "subject", value: "Zyfixer 意見回饋"),
            URLQueryItem(name: "body", value: "\r\n\r\n---\r\nZyfixer：\(appVersion)\r\nmacOS：\(macOSVersion)"),
        ]
        // URLComponents leaves "+" as it is, and some mail programs read it as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }

    static func macOSVersion(_ v: OperatingSystemVersion) -> String {
        v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)"
                            : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

/// Plain grey link (an icon before or an arrow after the title); same hover feel as the top bar's back button.
private struct AboutLinkButton: View {
    let title: String
    var leadingSymbol: String? = nil
    var trailingSymbol: String? = nil
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: leadingSymbol == nil ? 3 : 5) {
                if let leadingSymbol {
                    Image(systemName: leadingSymbol)
                        .font(.system(size: 12, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                if let trailingSymbol {
                    Image(systemName: trailingSymbol)
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .foregroundStyle(hovered ? Color.primary : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hovered ? 0.06 : 0)))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .fixedSize()
        .help(help)
        .accessibilityLabel(title)
    }
}

enum ZyfixerColor {
    static let warning = Color(red: 0.88, green: 0.45, blue: 0.08)
    static let danger = Color(red: 0.92, green: 0.25, blue: 0.23)
}

enum NoticeTone {
    case info, warning, danger

    var color: Color {
        switch self {
        case .info: return .accentColor
        case .warning: return ZyfixerColor.warning
        case .danger: return ZyfixerColor.danger
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .danger: return "exclamationmark.triangle.fill"
        }
    }
}

struct NoticeBar<Actions: View>: View {
    let tone: NoticeTone
    var symbol: String? = nil
    var busy = false
    let message: String
    var detail: String? = nil
    var detailColor: Color = .secondary
    var onClose: (() -> Void)? = nil
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Group {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol ?? tone.symbol)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(tone.color)
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                if let detail {
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(detailColor)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions
            if let onClose {
                Button("關閉", action: onClose)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tone.color.opacity(0.10)))
    }
}

extension NoticeBar where Actions == EmptyView {
    init(tone: NoticeTone, symbol: String? = nil, busy: Bool = false, message: String, detail: String? = nil,
         detailColor: Color = .secondary, onClose: (() -> Void)? = nil) {
        self.init(tone: tone, symbol: symbol, busy: busy, message: message, detail: detail,
                  detailColor: detailColor, onClose: onClose) { EmptyView() }
    }
}

struct PermissionBanner: View {
    @ObservedObject var model: MainWindowModel
    var body: some View {
        // Accessibility is turned on in System Settings; the Zhuyin data folder is chosen in a folder panel, as on the
        // settings page, and System Settings ("完全取用磁碟") only when the system refused the right folder.
        let folderFeedback = model.accessibility ? model.folderFeedback[.zhuyinData] : nil
        NoticeBar(
            tone: .warning,
            symbol: "lock.shield.fill",
            message: "需要開啟系統權限",
            detail: folderFeedback?.notice ?? (model.fromApp
                ? "開啟「\(model.missingPermissionNames.joined(separator: "」和「"))」後，Zyfixer 會自動開始。"
                : "開啟「\(model.missingPermissionNames.joined(separator: "」和「"))」後，請重開 Zyfixer。")
        ) {
            if !model.accessibility {
                Button("打開系統設定") { openSettings("Privacy_Accessibility") }
                    .buttonStyle(SecondaryButtonStyle())
                    .fixedSize()
            } else if folderFeedback?.refused == true {
                Button("打開系統設定") { openSettings("Privacy_AllFiles") }
                    .buttonStyle(SecondaryButtonStyle())
                    .fixedSize()
            } else {
                Button("選擇資料夾") { model.pickFolder(.zhuyinData) }
                    .buttonStyle(SecondaryButtonStyle())
                    .fixedSize()
            }
        }
    }
}

struct ProblemNoticeBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        NoticeBar(tone: .danger, message: message, onClose: onDismiss)
    }
}

struct LayoutWarningBanner: View {
    let message: String

    var body: some View {
        NoticeBar(tone: .warning, symbol: "exclamationmark.triangle.fill", message: message)
    }
}

func openSettings(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        NSWorkspace.shared.open(url)
    }
}

private struct FilledButtonBody: View {
    @Environment(\.isEnabled) private var enabled
    let configuration: ButtonStyleConfiguration
    let color: Color
    let font: Font
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        configuration.label
            .font(font)
            .foregroundStyle(enabled ? Color.white : Color(nsColor: .disabledControlTextColor))
            .padding(.horizontal, horizontalPadding).padding(.vertical, verticalPadding)
            .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(enabled ? color.opacity(configuration.isPressed ? 0.8 : 1) : Color(nsColor: .quaternaryLabelColor)))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct GreenButtonStyle: ButtonStyle {
    static let green = Color(red: 0.20, green: 0.78, blue: 0.35)

    func makeBody(configuration: Configuration) -> some View {
        FilledButtonBody(configuration: configuration, color: Self.green, font: .body.weight(.semibold),
                         horizontalPadding: 16, verticalPadding: 8, cornerRadius: 8)
    }
}

struct DestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FilledButtonBody(configuration: configuration, color: ZyfixerColor.danger, font: .body.weight(.semibold),
                         horizontalPadding: 16, verticalPadding: 8, cornerRadius: 8)
    }
}

struct CompactButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(enabled ? Color.primary : Color(nsColor: .disabledControlTextColor))
            .padding(.horizontal, 10).padding(.vertical, 5.5)
            .background(RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(Color.primary.opacity(configuration.isPressed ? 0.16 : 0.07)))
            .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
    }
}

struct EqualWidthLabel: View {
    let text: String
    let reserving: [String]

    var body: some View {
        ZStack {
            ForEach(reserving, id: \.self) { Text($0).hidden().accessibilityHidden(true) }
            Text(text)
        }
    }
}

struct AccentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FilledButtonBody(configuration: configuration, color: Color.accentColor, font: .body.weight(.semibold),
                         horizontalPadding: 16, verticalPadding: 8, cornerRadius: 8)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(enabled ? Color.primary : Color(nsColor: .disabledControlTextColor))
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(enabled
                      ? Color.primary.opacity(configuration.isPressed ? 0.16 : 0.09)
                      : Color(nsColor: .quaternaryLabelColor)))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct OutlinedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        OutlinedButtonBody(configuration: configuration)
    }
}

private struct OutlinedButtonBody: View {
    @Environment(\.isEnabled) private var enabled
    let configuration: ButtonStyleConfiguration

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(enabled ? Color.primary : Color(nsColor: .disabledControlTextColor))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.08 : 0)))
            .overlay(shape.strokeBorder(Color.primary.opacity(enabled ? 0.15 : 0.08), lineWidth: 1))
            .contentShape(shape)
    }
}

struct IconTitle: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
            Text(title)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

struct OnOffSwitch: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? Color.accentColor : Color.primary.opacity(0.16))
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .padding(2)
            }
            .frame(width: 44, height: 26)
            .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isOn)
            .opacity(enabled ? 1 : 0.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(title, isOn: $isOn).toggleStyle(.switch)
        }
    }
}

struct PaneBigCountNumber: View {
    let count: Int
    var countsDown: Bool = false

    var body: some View {
        let label = Text("\(count)")
            .font(.system(size: 64, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(count == 0 ? Color.secondary : Color.accentColor)
            .lineLimit(1)
            .fixedSize()
        if #available(macOS 14.0, *) {
            label
                .contentTransition(.numericText(countsDown: countsDown))
                .animation(.spring(response: 0.3, dampingFraction: 0.74), value: count)
        } else {
            label
        }
    }
}

struct PaneEmptyStateView<Action: View>: View {
    let message: String
    @ViewBuilder var action: Action

    var body: some View {
        Spacer()
        VStack(spacing: 14) {
            Text(message)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
            action
        }
        Spacer()
    }
}

extension PaneEmptyStateView where Action == EmptyView {
    init(message: String) {
        self.init(message: message) { EmptyView() }
    }
}

struct WordListRow<Trailing: View>: View {
    let original: String
    let word: String
    let reading: String
    let left: String
    var isMarkedForRemoval: Bool = false
    @ViewBuilder var trailing: Trailing
    @State private var hovered = false

    var body: some View {
        let shownLeft = shownFramedLeft(left)
        let fullTooltip = original.isEmpty ? "\(word)（\(reading)）" : "\(original) → \(word)（\(reading)）"
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                Group {
                    if !original.isEmpty {
                        Text(original)
                            .font(.system(size: 13.5))
                            .strikethrough(true, color: .secondary.opacity(0.7))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(width: 60, alignment: .leading)

                Group {
                    if !original.isEmpty {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 22, alignment: .center)

                Text(word)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 72, alignment: .leading)

                ZhuyinFormattedText(string: reading, size: 13.5, weight: .regular, color: .secondary)
                    .padding(.leading, 8)
                    .frame(width: 184, alignment: .leading)
                    .clipped()
            }
            .frame(width: 346, alignment: .leading)
            .help(fullTooltip)
            .opacity(isMarkedForRemoval ? 0.38 : 1)

            Group {
                if shownLeft.isEmpty {
                    Text("句首")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 0) {
                        Text(shownLeft)
                            .foregroundStyle(.secondary)
                            .truncationMode(.head)
                        Text("「\(word)」")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color(red: 0.16, green: 0.72, blue: 0.33))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.system(size: 14))
                    .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(isMarkedForRemoval ? 0.38 : 1)

            trailing
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 11)
        .background(isMarkedForRemoval ? ZyfixerColor.danger.opacity(0.06) : Color.primary.opacity(hovered ? 0.028 : 0))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

extension VerticalAlignment {
    private enum HeaderMiddle: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let headerMiddle = VerticalAlignment(HeaderMiddle.self)
}

struct BrandTile: View {
    let size: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.62, blue: 1.0), Color(red: 0.10, green: 0.43, blue: 0.95)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: size, height: size)
            .overlay(Text("注").font(.system(size: size * 0.58, weight: .bold)).foregroundColor(.white))
    }
}

struct ZhuyinFormattedText: View {
    let string: String
    var size: CGFloat = 13.5
    var weight: Font.Weight = .regular
    var color: Color = .primary

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                if seg.isTone {
                    let nsFont = toneMarkFont(size: size, weight: weight)
                    let drop = inkDrop(seg.text, font: nsFont)
                    Text(verbatim: seg.text)
                        .font(Font(nsFont as CTFont))
                        .foregroundStyle(color)
                        .offset(y: drop * 0.55)
                } else {
                    Text(verbatim: seg.text)
                        .font(.system(size: size, weight: weight))
                        .foregroundStyle(color)
                }
            }
        }
        .fixedSize()
    }

    private var segments: [(text: String, isTone: Bool)] {
        var out: [(String, Bool)] = []
        var buf = ""
        var bufTone = false
        for ch in string {
            let tone = isToneMark(ch)
            if buf.isEmpty {
                bufTone = tone
                buf.append(ch)
            } else if tone == bufTone {
                buf.append(ch)
            } else {
                out.append((buf, bufTone))
                buf = String(ch)
                bufTone = tone
            }
        }
        if !buf.isEmpty { out.append((buf, bufTone)) }
        return out
    }
}
