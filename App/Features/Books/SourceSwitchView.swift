import SwiftUI

@MainActor
final class SourceSwitchViewModel: ObservableObject {
    enum State: Equatable { case idle, searching, ready, empty }
    enum SortMode: String, CaseIterable, Identifiable {
        case recommended
        case fastest

        var id: Self { self }
        var title: String {
            switch self {
            case .recommended: "智能排序"
            case .fastest: "响应最快"
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var candidates: [BookSourceCandidate] = []
    @Published private(set) var completedSources = 0
    @Published private(set) var totalSources = 0
    @Published private(set) var switchingID: String?
    @Published private(set) var errorMessage: String?
    @Published var filterText = ""
    @Published var selectedGroup: String?
    @Published var strictAuthorOnly = false
    @Published var sortMode: SortMode = .recommended

    private let book: Book
    var bookName: String { book.name }
    var bookAuthor: String { book.author }
    var bookOrigin: String { book.origin }
    var bookOriginName: String { book.originName }
    var bookURL: String { book.bookUrl }
    var currentChapter: String? { book.durChapterTitle }
    var hasKnownAuthor: Bool {
        let trimmed = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !["未知", "未知作者", "不详", "佚名"].contains(trimmed)
    }

    private let service: BookSourceSwitchService
    private var selectionGeneration = 0
    private var scanGeneration = 0
    private var scanTask: Task<Void, Never>?

    init(book: Book, service: BookSourceSwitchService = .init(), candidates: [BookSourceCandidate] = []) {
        self.book = book
        self.service = service
        self.candidates = candidates
        state = candidates.isEmpty ? .idle : .ready
    }

    deinit {
        scanTask?.cancel()
    }

    func availableGroups(in sources: [BookSource]) -> [String] {
        let audio = book.type == 1 || sources.contains { $0.id == book.origin && $0.bookSourceType == 1 }
        var set = Set<String>()
        for source in sources where source.enabled && source.id != book.origin && (source.bookSourceType == 1) == audio {
            for group in source.groups { set.insert(group) }
        }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func filteredCandidates(sourcesByID: [String: BookSource]) -> [BookSourceCandidate] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = candidates.filter { candidate in
            if strictAuthorOnly, hasKnownAuthor, !candidate.authorMatched {
                return false
            }
            if !query.isEmpty {
                let matchesName = candidate.book.originName.localizedCaseInsensitiveContains(query)
                let matchesLatest = candidate.book.latestChapterTitle?.localizedCaseInsensitiveContains(query) == true
                let matchesAuthor = candidate.book.author.localizedCaseInsensitiveContains(query)
                let matchesGroup = sourcesByID[candidate.book.origin]?.groups.contains(where: { $0.localizedCaseInsensitiveContains(query) }) == true
                if !(matchesName || matchesLatest || matchesAuthor || matchesGroup) {
                    return false
                }
            }
            return true
        }
        switch sortMode {
        case .recommended:
            return filtered
        case .fastest:
            return filtered.sorted { lhs, rhs in
                let leftMs = lhs.responseMilliseconds ?? Int.max
                let rightMs = rhs.responseMilliseconds ?? Int.max
                if leftMs != rightMs { return leftMs < rightMs }
                return lhs.score > rhs.score
            }
        }
    }

    func load(sources: [BookSource]) async {
        guard state == .idle else { return }
        await runScan(sources: sources)
    }

    func restartScan(sources: [BookSource]) {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            await self?.runScan(sources: sources)
        }
    }

    func stopScan() {
        scanGeneration &+= 1
        scanTask?.cancel()
        scanTask = nil
        if state == .searching {
            state = candidates.isEmpty ? .empty : .ready
        }
    }

    private func runScan(sources: [BookSource]) async {
        scanGeneration &+= 1
        let generation = scanGeneration
        state = .searching
        completedSources = 0
        totalSources = 0
        candidates = []
        let groupScope = selectedGroup
        for await snapshot in await service.scanCandidates(for: book, sources: sources, group: groupScope, strictAuthor: false) {
            guard !Task.isCancelled, generation == scanGeneration else {
                if generation == scanGeneration {
                    state = candidates.isEmpty ? .idle : .ready
                }
                return
            }
            candidates = snapshot.candidates
            completedSources = snapshot.completedSources
            totalSources = snapshot.totalSources
            if snapshot.isFinished {
                state = candidates.isEmpty ? .empty : .ready
            }
        }
        guard !Task.isCancelled, generation == scanGeneration else { return }
        if state == .searching {
            state = candidates.isEmpty ? .empty : .ready
        }
    }

    func removeCandidates(forSourceID sourceID: String) {
        candidates.removeAll { $0.book.origin == sourceID }
        if state == .ready, candidates.isEmpty {
            state = .empty
        }
    }

    func select(_ candidate: BookSourceCandidate, sources: [BookSource]) async -> (BookSourceSwitchReport, BookSource)? {
        guard switchingID == nil,
              let source = sources.first(where: { $0.bookSourceUrl == candidate.book.origin }) else { return nil }
        switchingID = candidate.id
        let generation = selectionGeneration
        errorMessage = nil
        defer { switchingID = nil }
        do {
            let report = try await service.preview(current: book, candidate: candidate.book, source: source)
            guard generation == selectionGeneration, !Task.isCancelled else { return nil }
            return (report, source)
        } catch {
            guard generation == selectionGeneration, !Task.isCancelled else { return nil }
            errorMessage = "\(error.localizedDescription)\n已保留当前书源和阅读位置。"
            return nil
        }
    }

    func reportObsoletePreview() { errorMessage = "书源设置已变化，请重新选择并预览。" }
    func clearError() { errorMessage = nil }
    func reportSaveFailure(_ conflict: String? = nil) {
        errorMessage = conflict ?? "换源未能保存到书架，请重试。已保留当前书源和阅读位置。"
    }
    func cancelSelection() { selectionGeneration &+= 1 }
}

struct SourceSwitchView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @StateObject private var model: SourceSwitchViewModel
    @State private var preview: AvailableBookSource?
    @State private var wantsCandidates: Bool
    @State private var selectionTask: Task<Void, Never>?
    @State private var editingSource: BookSource?
    @State private var pendingDeleteSource: BookSource?
    @State private var actionNotice: String?
    @State private var isSaving = false
    let sources: [BookSource]
    let onSwitched: @MainActor (BookSourceSwitchReport, BookSource) async -> Bool

    init(
        book: Book,
        sources: [BookSource],
        demoCandidates: [BookSourceCandidate] = [],
        suggestion: AvailableBookSource? = nil,
        onSwitched: @escaping @MainActor (BookSourceSwitchReport, BookSource) async -> Bool
    ) {
        self.sources = sources
        self.onSwitched = onSwitched
        _preview = State(initialValue: suggestion)
        _wantsCandidates = State(initialValue: suggestion == nil)
        _model = StateObject(wrappedValue: SourceSwitchViewModel(book: book, candidates: demoCandidates))
    }

    private var activeSources: [BookSource] {
        sourceLibrary.sources.isEmpty ? sources : sourceLibrary.sources
    }

    private var activeSourceByID: [String: BookSource] {
        if !sourceLibrary.sources.isEmpty {
            return sourceLibrary.catalogIndex.sourcesByID
        }
        return Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var currentSourceRecord: BookSource? {
        activeSourceByID[model.bookOrigin]
    }

    var body: some View {
        Group {
            if let preview {
                chapterPreview(preview)
            } else {
                candidateBrowser
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ReadingTheme.canvas)
        .navigationTitle("为《\(model.bookName)》换源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if let preview {
                    Button("确认换源") { confirm(preview) }
                        .disabled(isSaving)
                        .accessibilityIdentifier("sourceSwitch.confirm")
                }
            }
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(isSaving) }
        }
        .interactiveDismissDisabled(isSaving)
        .task(id: wantsCandidates) {
            if wantsCandidates { await model.load(sources: activeSources) }
        }
        .onDisappear {
            selectionTask?.cancel()
            model.cancelSelection()
            model.stopScan()
        }
        .sheet(item: $editingSource) { source in
            SourceEditorView(source: source)
                .environmentObject(sourceLibrary)
        }
        .alert("删除书源？", isPresented: Binding(
            get: { pendingDeleteSource != nil },
            set: { if !$0 { pendingDeleteSource = nil } }
        ), presenting: pendingDeleteSource) { target in
            Button("删除", role: .destructive) {
                let targetID = target.id
                pendingDeleteSource = nil
                model.removeCandidates(forSourceID: targetID)
                Task { await sourceLibrary.remove(sourceIDs: [targetID]) }
                actionNotice = "已删除书源「\(target.bookSourceName)」"
            }
            Button("取消", role: .cancel) { pendingDeleteSource = nil }
        } message: { target in
            Text("将从书源库移除「\(target.bookSourceName)」，此操作不可撤销。")
        }
        .alert("换源失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.clearError() } }
        )) {
            Button("好") { model.clearError() }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .overlay(alignment: .bottom) {
            if let notice = actionNotice {
                Text(notice)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(ReadingTheme.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(ReadingTheme.surface, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .padding(.bottom, 18)
                    .allowsHitTesting(false)
                    .task(id: notice) {
                        do { try await Task.sleep(nanoseconds: 1_800_000_000) } catch { return }
                        if actionNotice == notice { actionNotice = nil }
                    }
            }
        }
    }

    private var candidateBrowser: some View {
        let lookup = activeSourceByID
        let displayed = model.filteredCandidates(sourcesByID: lookup)
        let groups = model.availableGroups(in: activeSources)

        return VStack(spacing: 0) {
            currentSourceBanner
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)

            filterControlStrip(groups: groups)

            Divider().opacity(0.4)

            if displayed.isEmpty && (model.state == .searching || model.state == .idle) {
                VStack(spacing: 14) {
                    Spacer(minLength: 30)
                    ProgressView()
                    Text(model.totalSources > 0
                         ? "正在探测书源（\(model.completedSources) / \(model.totalSources)）…"
                         : "正在从其他书源查找同名作品…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else if displayed.isEmpty {
                emptyCandidateView
            } else {
                List {
                    Section {
                        ForEach(displayed) { candidate in
                            candidateRow(candidate, source: lookup[candidate.book.origin])
                        }
                    } header: {
                        HStack {
                            Text("找到 \(displayed.count) 个可用候选")
                            Spacer()
                            if model.state == .searching {
                                Text("持续探测中…")
                                    .foregroundStyle(ReadingTheme.accent)
                            }
                        }
                        .font(.caption)
                    }
                }
                .listStyle(.insetGrouped)
                .readingScrollContentBackgroundHidden()
                .background(ReadingTheme.canvas)
            }
        }
    }

    private var currentSourceBanner: some View {
        let current = currentSourceRecord
        let unavailableLabel: String? = if current == nil {
            "原源已删除"
        } else if current?.enabled == false {
            "原源已停用"
        } else {
            nil
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: unavailableLabel == nil ? "book.closed.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(unavailableLabel == nil ? ReadingTheme.accent : ReadingTheme.coral)
                    .frame(width: 32, height: 32)
                    .background(
                        (unavailableLabel == nil ? ReadingTheme.accentSoft : ReadingTheme.coral.opacity(0.14)),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("当前来源")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let badge = unavailableLabel {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ReadingTheme.coral)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(ReadingTheme.coral.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(current?.bookSourceName ?? (model.bookOriginName.isEmpty ? "未知书源" : model.bookOriginName))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if model.state == .searching {
                    Button("停止") { model.stopScan() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ReadingTheme.coral)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ReadingTheme.coral.opacity(0.10), in: Capsule())
                } else {
                    Button {
                        model.restartScan(sources: activeSources)
                    } label: {
                        Label("重扫", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(ReadingTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ReadingTheme.accentSoft.opacity(0.7), in: Capsule())
                }
            }

            if let chapter = model.currentChapter, !chapter.isEmpty {
                Text("当前进度：\(chapter)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if model.totalSources > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(
                        value: Double(min(model.completedSources, model.totalSources)),
                        total: Double(max(model.totalSources, 1))
                    )
                    .tint(ReadingTheme.accent)
                    HStack {
                        Text(model.state == .searching
                             ? "探测进度 \(model.completedSources) / \(model.totalSources)"
                             : "已完成 \(model.completedSources) / \(model.totalSources) 个书源探测")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer()
                        Text("\(model.candidates.count) 个命中")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ReadingTheme.accent)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ReadingTheme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(ReadingTheme.ink.opacity(0.06), lineWidth: 0.75)
                )
        )
    }

    private func filterControlStrip(groups: [String]) -> some View {
        VStack(spacing: 6) {
            ReadingPillSearchField(placeholder: "筛选书源名、分组或最新章", text: $model.filterText)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        model.sortMode = model.sortMode == .recommended ? .fastest : .recommended
                    } label: {
                        Label(model.sortMode.title, systemImage: model.sortMode == .fastest ? "bolt.fill" : "sparkles")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .foregroundStyle(model.sortMode == .fastest ? ReadingTheme.onAccent : ReadingTheme.ink)
                            .background(
                                model.sortMode == .fastest ? ReadingTheme.accentFill : ReadingTheme.surface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(ReadingTheme.ink.opacity(0.08), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)

                    if model.hasKnownAuthor {
                        Button {
                            model.strictAuthorOnly.toggle()
                        } label: {
                            Label("同作者", systemImage: model.strictAuthorOnly ? "checkmark.circle.fill" : "person")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .foregroundStyle(model.strictAuthorOnly ? ReadingTheme.onAccent : ReadingTheme.ink)
                                .background(
                                    model.strictAuthorOnly ? ReadingTheme.accentFill : ReadingTheme.surface,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(ReadingTheme.ink.opacity(0.08), lineWidth: 0.75)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    if !groups.isEmpty {
                        Menu {
                            Button {
                                if model.selectedGroup != nil {
                                    model.selectedGroup = nil
                                    model.restartScan(sources: activeSources)
                                }
                            } label: {
                                Label("全部书源", systemImage: model.selectedGroup == nil ? "checkmark" : "square.grid.2x2")
                            }
                            Divider()
                            ForEach(groups, id: \.self) { group in
                                Button {
                                    if model.selectedGroup != group {
                                        model.selectedGroup = group
                                        model.restartScan(sources: activeSources)
                                    }
                                } label: {
                                    Label(group, systemImage: model.selectedGroup == group ? "checkmark" : "folder")
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "folder")
                                Text(model.selectedGroup ?? "全部分组")
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.caption2)
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .foregroundStyle(model.selectedGroup != nil ? ReadingTheme.onAccent : ReadingTheme.ink)
                            .background(
                                model.selectedGroup != nil ? ReadingTheme.accentFill : ReadingTheme.surface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(ReadingTheme.ink.opacity(0.08), lineWidth: 0.75)
                            )
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
    }

    private var emptyCandidateView: some View {
        VStack(spacing: 14) {
            ReadingUnavailableView(
                model.candidates.isEmpty ? "没有可用换源" : "当前筛选条件下无匹配结果",
                systemImage: "arrow.triangle.2.circlepath",
                description: Text(model.candidates.isEmpty
                    ? "仅显示书名一致的候选，并优先匹配作者。请确认其他书源已启用且支持搜索。"
                    : "可清空筛选关键词或放宽作者/分组限制。")
            )
            if model.selectedGroup != nil {
                Button {
                    model.selectedGroup = nil
                    model.restartScan(sources: activeSources)
                } label: {
                    Label("扩展到全部书源查找", systemImage: "magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .foregroundStyle(ReadingTheme.onAccent)
                        .background(ReadingTheme.accentFill, in: Capsule())
                }
                .buttonStyle(.plain)
            } else if !model.filterText.isEmpty || model.strictAuthorOnly {
                Button("清除筛选条件") {
                    model.filterText = ""
                    model.strictAuthorOnly = false
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ReadingTheme.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func confirm(_ choice: AvailableBookSource) {
        guard !isSaving else { return }
        let targetURL = choice.report.book.bookUrl
        if let conflict = library.sourceSwitchConflict(oldBookURL: model.bookURL, targetURL: targetURL) {
            model.reportSaveFailure(conflict)
            return
        }
        guard let current = activeSources.first(where: { $0.id == choice.source.id && $0.enabled }),
              current.chapterConfiguration == choice.report.verifiedConfiguration else {
            preview = nil
            wantsCandidates = true
            model.reportObsoletePreview()
            return
        }
        isSaving = true
        Task {
            defer { isSaving = false }
            if await onSwitched(choice.report, current) { dismiss() }
            else { model.reportSaveFailure(library.sourceSwitchConflict(oldBookURL: model.bookURL, targetURL: targetURL)) }
        }
    }

    private func chapterPreview(_ choice: AvailableBookSource) -> some View {
        let audio = choice.source.bookSourceType == 1
        let content = choice.report.verifiedContent
        return List {
            Section("章节定位") {
                if let current = model.currentChapter, !current.isEmpty {
                    ReadingLabeledContent("当前章节", value: current)
                }
                ReadingLabeledContent("候选书源", value: choice.source.bookSourceName)
                Text(choice.report.book.durChapterTitle ?? "未命名章节").font(.headline)
                Text(choice.report.exactChapterMatch ? "按章节标题或章号匹配，请核对章节。" : "按原目录位置估算，请核对章节。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(audio ? "音频预览" : "正文预览") {
                // Stream URLs can contain inline cookies and other request headers.
                let excerpt = audio ? (content?.lyric ?? content?.supplementalContent ?? "已解析本章音频地址") : content?.content
                Text(String((excerpt ?? "").prefix(700)))
                    .accessibilityIdentifier("sourceSwitch.excerpt")
            }
            Section {
                Button("查看其他候选") { preview = nil; wantsCandidates = true }
            }
            .disabled(isSaving)
        }
        .listStyle(.insetGrouped)
    }

    private func candidateRow(_ candidate: BookSourceCandidate, source: BookSource?) -> some View {
        Button {
            selectionTask = Task {
                if let (report, resolved) = await model.select(candidate, sources: activeSources), !Task.isCancelled {
                    preview = AvailableBookSource(report: report, source: resolved)
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "network")
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(ReadingTheme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(candidate.book.originName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if candidate.authorMatched {
                            Text("同作者")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ReadingTheme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(ReadingTheme.accentSoft.opacity(0.8), in: Capsule())
                        }
                    }
                    HStack(spacing: 6) {
                        Text(candidate.book.author.isEmpty ? "作者未知" : candidate.book.author)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let group = source?.groups.first, !group.isEmpty {
                            Text("· \(group)")
                                .font(.caption2)
                                .foregroundStyle(.secondary.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                    if model.switchingID == candidate.id {
                        Text("正在验证目录和正文…")
                            .font(.caption)
                            .foregroundStyle(ReadingTheme.accent)
                    } else if let latest = candidate.book.latestChapterTitle, !latest.isEmpty {
                        Text(latest)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 6) {
                    if let ms = candidate.responseMilliseconds {
                        latencyBadge(milliseconds: ms)
                    }
                    if model.switchingID == candidate.id {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.right.circle.fill")
                            .foregroundStyle(ReadingTheme.coral)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .disabled(model.switchingID != nil || isSaving)
        .accessibilityIdentifier("sourceSwitch.candidate.\(candidate.id)")
        .contextMenu {
            if let source {
                Button {
                    Task {
                        await sourceLibrary.pinToTop(sourceID: source.id)
                        actionNotice = "已将「\(source.bookSourceName)」置顶"
                    }
                } label: {
                    Label("置顶此书源", systemImage: "arrow.up.to.line")
                }
                Button {
                    editingSource = source
                } label: {
                    Label("编辑此书源", systemImage: "slider.horizontal.3")
                }
                Button {
                    model.removeCandidates(forSourceID: source.id)
                    Task {
                        await sourceLibrary.setEnabled(false, for: source.id)
                        actionNotice = "已停用「\(source.bookSourceName)」"
                    }
                } label: {
                    Label("停用此书源", systemImage: "pause.circle")
                }
                Divider()
                Button(role: .destructive) {
                    pendingDeleteSource = source
                } label: {
                    Label("删除此书源", systemImage: "trash")
                }
            }
        }
    }

    private func latencyBadge(milliseconds: Int) -> some View {
        let label = milliseconds >= 1_000
            ? String(format: "%.1fs", Double(milliseconds) / 1_000)
            : "\(milliseconds)ms"
        let tint: Color = if milliseconds < 800 {
            ReadingTheme.accent
        } else if milliseconds < 2_500 {
            .orange
        } else {
            .secondary
        }
        return Text(label)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}
