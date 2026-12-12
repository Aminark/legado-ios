import SwiftUI

@MainActor
final class SourceSwitchViewModel: ObservableObject {
    enum State: Equatable { case idle, searching, ready, empty }

    @Published private(set) var state: State = .idle
    @Published private(set) var candidates: [BookSourceCandidate] = []
    @Published private(set) var switchingID: String?
    @Published private(set) var errorMessage: String?

    private let book: Book
    var bookName: String { book.name }
    var bookURL: String { book.bookUrl }
    var currentChapter: String? { book.durChapterTitle }
    private let service: BookSourceSwitchService
    private var selectionGeneration = 0

    init(book: Book, service: BookSourceSwitchService = .init(), candidates: [BookSourceCandidate] = []) {
        self.book = book
        self.service = service
        self.candidates = candidates
        state = candidates.isEmpty ? .idle : .ready
    }

    func load(sources: [BookSource]) async {
        guard state == .idle else { return }
        state = .searching
        for await update in await service.candidateUpdates(for: book, sources: sources) {
            guard !Task.isCancelled else { state = candidates.isEmpty ? .idle : .ready; return }
            candidates = update
        }
        guard !Task.isCancelled else { state = candidates.isEmpty ? .idle : .ready; return }
        state = candidates.isEmpty ? .empty : .ready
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
    @StateObject private var model: SourceSwitchViewModel
    @State private var preview: AvailableBookSource?
    @State private var wantsCandidates: Bool
    @State private var selectionTask: Task<Void, Never>?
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

    var body: some View {
        Group {
            if let preview {
                chapterPreview(preview)
            } else if model.candidates.isEmpty && (model.state == .searching || model.state == .idle) {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("正在从其他书源查找同名作品…").foregroundStyle(.secondary)
                }
            } else if model.state == .empty {
                ReadingUnavailableView(
                    "没有可用换源",
                    systemImage: "arrow.triangle.2.circlepath",
                    description: Text("仅显示书名一致的候选，并优先匹配作者。请确认其他书源已启用且支持搜索。")
                )
            } else {
                List {
                    if model.state == .searching {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("仍在查找其他书源，可直接选择已找到的结果")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(model.candidates) { candidate in candidateRow(candidate) }
                }
                .listStyle(.insetGrouped)
                .readingScrollContentBackgroundHidden()
                .background(ReadingTheme.canvas)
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
        .task(id: wantsCandidates) { if wantsCandidates { await model.load(sources: sources) } }
        .onDisappear { selectionTask?.cancel(); model.cancelSelection() }
        .alert("换源失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.clearError() } }
        )) {
            Button("好") { model.clearError() }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private func confirm(_ choice: AvailableBookSource) {
        guard !isSaving else { return }
        let targetURL = choice.report.book.bookUrl
        if let conflict = library.sourceSwitchConflict(oldBookURL: model.bookURL, targetURL: targetURL) {
            model.reportSaveFailure(conflict)
            return
        }
        guard let current = sources.first(where: { $0.id == choice.source.id && $0.enabled }),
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

    private func candidateRow(_ candidate: BookSourceCandidate) -> some View {
        Button {
            selectionTask = Task {
                if let (report, source) = await model.select(candidate, sources: sources), !Task.isCancelled {
                    preview = AvailableBookSource(report: report, source: source)
                }
            }
        } label: {
            HStack(spacing: 13) {
                Image(systemName: "network")
                    .foregroundStyle(ReadingTheme.accent)
                    .frame(width: 42, height: 42)
                    .background(ReadingTheme.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 5) {
                    Text(candidate.book.originName).font(.headline).foregroundStyle(.primary)
                    Text(candidate.book.author.isEmpty ? "作者信息缺失" : candidate.book.author)
                        .font(.subheadline).foregroundStyle(.secondary)
                    if model.switchingID == candidate.id {
                        Text("正在验证目录和正文…").font(.caption).foregroundStyle(.secondary)
                    } else if let latest = candidate.book.latestChapterTitle, !latest.isEmpty {
                        Text(latest).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if model.switchingID == candidate.id {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.right.circle.fill").foregroundStyle(ReadingTheme.coral)
                }
            }
            .padding(.vertical, 5)
        }
        .disabled(model.switchingID != nil || isSaving)
        .accessibilityIdentifier("sourceSwitch.candidate.\(candidate.id)")
    }
}
