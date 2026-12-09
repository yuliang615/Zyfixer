import AppKit
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

struct SettingsPane: View {
    @ObservedObject var model: MainWindowModel
    @State private var permissionsExpanded = false

    private static let pairSpacing: CGFloat = 12

    var body: some View {
        let somethingMissing = !model.accessibility || model.diskAccess != .granted
        let showPermissionDetails = somethingMissing || permissionsExpanded

        VStack(spacing: 0) {
            noticeArea
            ScrollView {
                settingsSections(somethingMissing: somethingMissing, expanded: showPermissionDetails)
            }
        }
    }

    @ViewBuilder
    private var noticeArea: some View {
        let layoutWarning = model.layoutStatus.warningMessage
        if layoutWarning != nil || model.launchAtLoginNotice != nil || model.settingsNotice != nil {
            VStack(spacing: 8) {
                if let layoutWarning {
                    LayoutWarningBanner(message: layoutWarning)
                }
                if let notice = model.launchAtLoginNotice {
                    NoticeBar(tone: .warning, message: notice, onClose: { model.launchAtLoginNotice = nil })
                }
                if let notice = model.settingsNotice {
                    NoticeBar(tone: .info, message: notice, onClose: { model.settingsNotice = nil })
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, model.problem == nil ? 8 : 0)
            .padding(.bottom, 4)
        }
    }

    private func settingsSections(somethingMissing: Bool, expanded showPermissionDetails: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            permissionsSection(somethingMissing: somethingMissing, expanded: showPermissionDetails)

            Divider()

            launchSection

            Divider()

            toastPositionSection

            Divider()

            diagnosticsAndBackupsSection
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionHeader<Badge: View, Trailing: View>(
        _ title: String,
        @ViewBuilder badge: () -> Badge,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.title3.weight(.semibold))
            badge()
            Spacer(minLength: 12)
            trailing()
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 12)
    }

    private func row<Badge: View, Control: View>(
        _ title: String,
        detail: String? = nil,
        @ViewBuilder badge: () -> Badge,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    Text(title)
                        .font(.body.weight(.semibold))
                    badge()
                }
                if let detail {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
    }

    private func row<Control: View>(_ title: String, detail: String? = nil,
                                    @ViewBuilder control: () -> Control) -> some View {
        row(title, detail: detail, badge: { EmptyView() }, control: control)
    }

    private var rowDivider: some View {
        Divider().padding(.horizontal, 24)
    }

    private func actionButton(_ title: String, systemImage: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            IconTitle(title: title, systemImage: systemImage)
        }
        .buttonStyle(OutlinedButtonStyle())
        .fixedSize()
    }

    private func statusLabel(granted: Bool) -> some View {
        Group {
            if granted {
                Label("已開啟", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(GreenButtonStyle.green)
            } else {
                Label("未開啟", systemImage: "xmark.circle.fill")
                    .foregroundStyle(ZyfixerColor.danger)
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func permissionsSection(somethingMissing: Bool, expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("系統權限", badge: {
                if !somethingMissing && !expanded {
                    statusLabel(granted: true)
                }
            }, trailing: {
                if somethingMissing {
                    actionButton("重新檢查", systemImage: "arrow.clockwise") { model.refresh() }
                } else {
                    disclosureToggle(expanded: expanded)
                }
            })

            if somethingMissing {
                Text(model.fromApp
                     ? "開啟權限後，Zyfixer 會自動開始。"
                     : "開啟權限後，請重開 Zyfixer。")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 4)
            }

            if expanded {
                permissionRow(title: "輔助使用",
                              why: model.accessibilityLimitedToChosenApps ? OnboardingView.chosenAppsFix : "用於偵測框詞操作。",
                              granted: model.accessibility, pane: "Privacy_Accessibility")
                rowDivider
                folderRow(title: "注音詞庫資料夾", why: "備份與更新蘋果注音詞庫。",
                          granted: model.diskAccess == .granted) { model.pickFolder(.zhuyinData) }
                if model.diskAccess != .granted, let feedback = model.folderFeedback[.zhuyinData] {
                    folderFeedbackRow(feedback)
                }
                rowDivider
                folderRow(title: "通訊錄人名候選（選用）", why: "讓注音引擎認得通訊錄裡的人名，未開啟不影響一般記詞。",
                          granted: model.contactsReadable) { model.pickFolder(.contacts) }
                if !model.contactsReadable, let feedback = model.folderFeedback[.contacts] {
                    folderFeedbackRow(feedback)
                }
            }
        }
        .padding(.bottom, expanded ? 6 : 16)
    }

    private func disclosureToggle(expanded: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                permissionsExpanded = !expanded
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                Text(expanded ? "收合詳情" : "展開詳情")
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var launchSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(model.updatesAvailable ? "啟動與更新" : "啟動")
            row("開機自動啟動") {
                OnOffSwitch(title: "開機自動啟動", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { _ = model.setLaunchAtLogin($0) }
                ))
            }
            if model.updatesAvailable {
                rowDivider
                // Handled by the long-running program's loop: while it is not running (permissions still being given)
                // the command would be thrown away when it starts, so the switch waits until it runs.
                row("自動檢查更新") {
                    OnOffSwitch(title: "自動檢查更新", isOn: Binding(
                        get: { model.automaticUpdateChecks },
                        set: { model.setAutomaticUpdateChecks($0) }
                    ))
                    .disabled(!model.phase2Running)
                }
            }
        }
        .padding(.bottom, 4)
    }

    private var toastPositionSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("框詞提示")
            row("顯示位置") {
                SegmentedChoice(options: ToastPosition.allCases.map { (value: $0, label: $0.rawValue) },
                                selection: model.toastPosition) { next in
                    _ = model.setToastPosition(next)
                }
            }
        }
        .padding(.bottom, 4)
    }

    private var diagnosticsAndBackupsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("診斷與備份")

            row("診斷紀錄", detail: "協助排查問題，僅存於本機。") {
                OnOffSwitch(title: "診斷紀錄", isOn: Binding(
                    get: { model.diagnosticLogEnabled },
                    set: { _ = model.setDiagnosticLogEnabled($0) }
                ))
            }

            rowDivider

            row("診斷檔案", detail: logSummaryText) {
                actionButton("清除紀錄", systemImage: "trash") { model.clearDiagnosticLogs() }
                    .disabled(model.diagnosticLogCount == 0)
            }

            rowDivider

            row("詞庫備份", detail: "更新詞庫前自動備份。") {
                actionButton("打開備份資料夾", systemImage: "folder") { model.openBackupsFolder() }
            }

            rowDivider

            row("新詞清單") {
                HStack(spacing: Self.pairSpacing) {
                    actionButton("匯入", systemImage: "square.and.arrow.down") { model.importHistory() }
                    actionButton("匯出", systemImage: "square.and.arrow.up") { model.exportHistory() }
                        .disabled(model.history.isEmpty)
                }
            }
        }
        .padding(.bottom, 4)
    }

    private var logSummaryText: String {
        if model.diagnosticLogCount == 0 {
            return "沒有紀錄檔"
        }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return "\(model.diagnosticLogCount) 份（\(formatter.string(fromByteCount: model.diagnosticLogBytes))）"
    }

    /// What the last "選擇資料夾" of the row above came to; System Settings only when the system refused the right folder.
    private func folderFeedbackRow(_ feedback: MainWindowModel.FolderPickFeedback) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Text(feedback.notice)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            if feedback.refused {
                actionButton("打開系統設定", systemImage: "gearshape") { openSettings("Privacy_AllFiles") }
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
    }

    private func folderRow(title: String, why: String, granted: Bool, pick: @escaping () -> Void) -> some View {
        row(title, detail: why, badge: {
            statusLabel(granted: granted)
        }, control: {
            if !granted {
                actionButton("選擇資料夾", systemImage: "folder") { pick() }
            }
        })
    }

    private func permissionRow(title: String, why: String, granted: Bool, pane: String) -> some View {
        row(title, detail: why, badge: {
            statusLabel(granted: granted)
        }, control: {
            if !granted {
                actionButton("打開系統設定", systemImage: "gearshape") { openSettings(pane) }
            }
        })
    }
}

private struct SegmentedChoice<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    let selection: Value
    let onSelect: (Value) -> Void
    @Namespace private var pill

    private static var inset: CGFloat { 3 }
    private static var gap: CGFloat { 4 }
    private static var segmentWidth: CGFloat { 100 }

    var body: some View {
        HStack(spacing: Self.gap) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button {
                    guard !selected else { return }
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                        onSelect(option.value)
                    }
                } label: {
                    Text(option.label)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .frame(width: Self.segmentWidth)
                        .padding(.vertical, 5)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .fill(Color.accentColor)
                                    .matchedGeometryEffect(id: "selected", in: pill)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(Self.inset)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.65))
        )
    }
}
