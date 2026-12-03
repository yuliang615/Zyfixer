import AppKit
import SwiftUI
import ZyfixerCore
import ZyfixerApple
import ZyfixerDictionary

struct HistoryPane: View {
    @ObservedObject var model: MainWindowModel
    var onOpenHowTo: () -> Void = {}
    @State private var searchText = ""

    private var filteredRows: [HistoryRow] {
        let all = model.history
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return all }
        return all.filter {
            WordHistoryCodec.matches(query: searchText, word: $0.word, original: $0.original, reading: $0.reading, left: shownFramedLeft($0.left))
        }
    }

    var body: some View {
        let rows = filteredRows
        let showPendingBar = !model.rows.isEmpty || model.stage != .idle
        let showTopBars = model.missingPermissions > 0 || showPendingBar
        let showRemovalBar = !model.removedHistoryIDs.isEmpty
        VStack(spacing: 0) {
            if showTopBars {
                VStack(spacing: 8) {
                    if model.missingPermissions > 0 {
                        PermissionBanner(model: model)
                    }
                    if showPendingBar {
                        pendingBar
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, model.problem == nil ? 8 : 0)
            }
            header(count: model.history.count)
                .padding(.horizontal, 24)
                .padding(.top, showTopBars ? 8 : 0)
                .padding(.bottom, 10)

            searchField
                .padding(.horizontal, 24)
                .padding(.bottom, 10)

            if showRemovalBar || model.historyNotice != nil {
                VStack(spacing: 8) {
                    if showRemovalBar {
                        removalBar
                    }
                    if let notice = model.historyNotice {
                        NoticeBar(tone: .info, message: notice, onClose: { model.historyNotice = nil })
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
            }

            Divider()
            if model.history.isEmpty {
                PaneEmptyStateView(message: "還沒有加入過任何詞") {
                    Button(action: onOpenHowTo) {
                        HStack(spacing: 4) {
                            Text("使用教學")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(AccentButtonStyle())
                    .fixedSize()
                }
            } else if rows.isEmpty {
                PaneEmptyStateView(message: "找不到符合「\(searchText)」的詞")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                            if idx > 0 {
                                Divider().padding(.leading, 24)
                            }
                            let marked = model.removedHistoryIDs.contains(row.id)
                            WordListRow(
                                original: row.original,
                                word: row.word,
                                reading: row.reading,
                                left: row.left,
                                isMarkedForRemoval: marked
                            ) {
                                Button { model.toggleHistoryRemoval(row) } label: {
                                    EqualWidthLabel(text: marked ? "取消" : "移除", reserving: ["移除", "取消"])
                                }
                                .buttonStyle(CompactButtonStyle())
                                .fixedSize()
                                .disabled(model.savingHistoryRemoval)
                            }
                        }
                        Divider()
                    }
                    .padding(.bottom, 16)
                }
                .frame(minHeight: 0, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func header(count: Int) -> some View {
        HStack(alignment: .headerMiddle, spacing: 18) {
            PaneBigCountNumber(count: count, countsDown: true)
            Text("個已加入的新詞")
                .font(.title2.weight(.semibold))
                .alignmentGuide(.headerMiddle) { $0[VerticalAlignment.center] }
            Spacer(minLength: 0)
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("搜尋詞彙、注音或前文", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
    }

    private var removalBar: some View {
        let count = model.removedHistoryIDs.count
        let saving = model.savingHistoryRemoval
        return NoticeBar(tone: .danger, symbol: "trash.fill", busy: saving,
                         message: saving ? "正在移除 \(count) 個詞⋯" : "將移除 \(count) 個詞") {
            if !saving {
                Button("全部取消") { model.discardPendingHistoryRemovals() }
                    .buttonStyle(SecondaryButtonStyle())
                    .fixedSize()
                Button("確認移除") { model.saveHistoryChanges() }
                    .buttonStyle(DestructiveButtonStyle())
                    .disabled(!model.canSaveHistory)
                    .fixedSize()
            }
        }
    }

    private var pendingBar: some View {
        let busy = model.stage != .idle
        let count = model.rows.count
        return NoticeBar(
            tone: .info,
            symbol: "sparkles",
            busy: busy,
            message: busy
                ? (count > 0 ? "正在加入 \(count) 個新詞⋯" : "正在加入新詞⋯")
                : "\(count) 個待加入的新詞",
            detail: model.stalledApplyNote,
            detailColor: ZyfixerColor.warning
        ) {
            if !busy && model.phase2Running {
                Button("現在加入") { model.applyNow() }
                    .buttonStyle(GreenButtonStyle())
                    .fixedSize()
            }
        }
    }
}
