import SwiftUI

@MainActor
final class SourceDebugViewModel: ObservableObject {
    @Published var keyword = ""
    @Published private(set) var isRunning = false
    @Published private(set) var report: BookSourceDebugReport?

    private let debugger: BookSourceDebugger
    private var task: Task<Void, Never>?

    init(debugger: BookSourceDebugger = .init()) {
        self.debugger = debugger
    }

    deinit { task?.cancel() }

    func run(source: BookSource) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        task?.cancel()
        isRunning = true
        report = nil
        task = Task { [debugger] in
            let value = await debugger.run(source: source, keyword: keyword)
            guard !Task.isCancelled else { return }
            report = value
            isRunning = false
        }
    }
}

struct SourceDebugView: View {
    let source: BookSource
    @StateObject private var model = SourceDebugViewModel()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                introCard
                runCard
                if model.isRunning { runningCard }
                if let report = model.report { reportView(report) }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
        .background(ReadingTheme.canvas)
        .onAppear { if model.keyword.isEmpty { model.keyword = source.testKeyword(fallback: "") } }
        .navigationTitle("书源调试")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var introCard: some View {
        ReadingCard {
            HStack(spacing: 13) {
                Image(systemName: "stethoscope")
                    .font(.title2).foregroundStyle(ReadingTheme.coral)
                    .frame(width: 46, height: 46)
                    .background(ReadingTheme.coral.opacity(0.11), in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.bookSourceName).font(.headline)
                    Text("依次验证搜索 → 详情 → 目录 → 第一章正文")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.top, 8)
    }

    private var runCard: some View {
        ReadingCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("样本关键词").font(.caption.bold()).foregroundStyle(.secondary)
                TextField("输入该书源能搜到的书名", text: $model.keyword)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.go)
                    .onSubmit { model.run(source: source) }
                Button { model.run(source: source) } label: {
                    Label(model.isRunning ? "正在调试…" : "运行完整链路", systemImage: "play.fill")
                        .font(.headline).frame(maxWidth: .infinity)
                }
                .readingProminentButtonStyle()
                .disabled(model.isRunning || model.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var runningCard: some View {
        ReadingCard {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 3) {
                    Text("端到端检查进行中").font(.subheadline.bold())
                    Text("请求只发送给这个书源，最多读取 5 页目录与正文。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func reportView(_ report: BookSourceDebugReport) -> some View {
        ReadingCard {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.passed ? "完整链路通过" : "发现兼容问题").font(.headline)
                    Text(report.passed ? "该样本已成功读取到正文" : "展开失败阶段查看规则诊断")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: report.passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.title2).foregroundStyle(report.passed ? .green : .orange)
            }
        }
        VStack(spacing: 10) {
            ForEach(report.steps) { step in DebugStepCard(step: step) }
        }
        if let preview = report.contentPreview {
            ReadingCard {
                VStack(alignment: .leading, spacing: 9) {
                    Label(report.sampleChapterTitle ?? "正文样本", systemImage: "text.quote")
                        .font(.headline)
                    Text(preview).font(.footnote).foregroundStyle(.secondary).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

struct SourceBatchTestView: View {
    private enum CleanupAction: String, Identifiable {
        case disable
        case delete
        var id: String { rawValue }
    }

    private struct VisibleKey: Equatable {
        let catalogRevision: Int
        let includesDisabled: Bool
        let onlyShowsFailed: Bool
        let failedCount: Int
        let isTesting: Bool
    }

    @EnvironmentObject private var library: SourceLibraryModel
    @StateObject private var model = SourceBatchTestModel()
    @AppStorage("sourceTestKeyword") private var keyword = "我的"
    @State private var includesDisabled = false
    @State private var onlyShowsFailed = false
    @State private var showsDeepCheck = false
    @State private var cleanupAction: CleanupAction?
    @State private var visibleEntries: [SourceCatalogIndex.Entry] = []

    private var visibleKey: VisibleKey {
        VisibleKey(
            catalogRevision: library.catalogRevision,
            includesDisabled: includesDisabled,
            onlyShowsFailed: onlyShowsFailed,
            failedCount: onlyShowsFailed ? model.failedCount : 0,
            isTesting: onlyShowsFailed ? model.isTesting : false
        )
    }

    private var canStart: Bool {
        let hasSources = includesDisabled ? !library.catalogIndex.entries.isEmpty : library.enabledCount > 0
        return hasSources && !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func recomputeVisibleEntries() {
        let base = includesDisabled
            ? library.catalogIndex.entries
            : library.catalogIndex.entries.filter(\.enabled)
        guard onlyShowsFailed else {
            visibleEntries = base
            return
        }
        let statuses = model.statuses
        visibleEntries = base.filter {
            if case .failed? = statuses[$0.id] { return true }
            return false
        }
    }

    var body: some View {
        List {
            Section {
                TextField("校验搜索词", text: $keyword)
                    .textInputAutocapitalization(.never)
                Toggle("包含已停用书源", isOn: $includesDisabled)
                    .disabled(model.isTesting)
                Toggle("只看失败", isOn: $onlyShowsFailed)
                Button("选择书源并深测") { showsDeepCheck = true }.disabled(model.isTesting)
            } footer: {
                Text("优先使用书源自带的测试词。未命中不会勾选清理；深测可继续检查详情、目录和正文。")
            }

            if model.totalCount > 0 || model.skippedCount > 0 {
                Section {
                    if model.totalCount > 0 {
                        ProgressView(value: Double(model.completedCount), total: Double(model.totalCount))
                    }
                    HStack {
                        Text(model.skippedCount > 0
                            ? "已完成 \(model.completedCount)/\(model.totalCount) · 跳过 \(model.skippedCount)"
                            : "已完成 \(model.completedCount)/\(model.totalCount)")
                        Spacer()
                        Text("失败 \(model.failedCount) · 已选 \(model.selectedFailedIDs.count)")
                            .foregroundStyle(model.failedCount == 0 ? Color.secondary : Color.red)
                    }
                    .font(.subheadline.monospacedDigit())
                }
            }

            Section("书源（\(visibleEntries.count)）") {
                ForEach(visibleEntries) { entry in
                    SourceBatchTestRow(
                        id: entry.id,
                        name: entry.name,
                        status: model.statuses[entry.id] ?? (entry.hasSearchURL ? .waiting : .skipped("无搜索规则")),
                        selected: model.selectedFailedIDs.contains(entry.id),
                        onToggle: { model.toggleSelection(entry.id) }
                    )
                    .equatable()
                }
            }
        }
        .sheet(isPresented: $showsDeepCheck) {
            SourceDeepCheckView(includesDisabled: includesDisabled, keyword: keyword)
        }
        .navigationTitle("书源测试")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { recomputeVisibleEntries() }
        .onChange(of: visibleKey) { _ in recomputeVisibleEntries() }
        .onDisappear { model.stop() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if model.isTesting {
                    Button("停止", systemImage: "stop.fill") { model.stop() }
                } else {
                    Button("开始", systemImage: "play.fill") {
                        let targetSources = includesDisabled ? library.sources : library.sources.filter(\.enabled)
                        model.start(sources: targetSources, keyword: keyword)
                    }
                    .disabled(!canStart)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !model.isTesting, !model.selectedFailedIDs.isEmpty {
                HStack {
                    Button("停用所选", systemImage: "pause.circle") { cleanupAction = .disable }
                    Spacer()
                    Button("删除所选", systemImage: "trash", role: .destructive) { cleanupAction = .delete }
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .alert(item: $cleanupAction) { action in
            Alert(
                title: Text(action == .delete ? "删除失败书源？" : "停用失败书源？"),
                message: Text("将处理已勾选的 \(model.selectedFailedIDs.count) 个书源。搜索不到当前关键词不一定代表书源永久失效。"),
                primaryButton: .destructive(Text(action == .delete ? "删除" : "停用")) {
                    let ids = model.selectedFailedIDs
                    Task {
                        if action == .delete { await library.remove(sourceIDs: ids) }
                        else { await library.setEnabled(false, for: ids) }
                        model.clearSelectedFailedIDs()
                    }
                },
                secondaryButton: .cancel()
            )
        }
    }
}

private struct SourceBatchTestRow: View, Equatable {
    let id: String
    let name: String
    let status: SourceBatchTestModel.Status
    let selected: Bool
    let onToggle: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.status == rhs.status && lhs.selected == rhs.selected
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if case .failed = status {
                Button(action: onToggle) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var detail: String {
        switch status {
        case .waiting: "等待测试"
        case .testing: "正在测试…"
        case .noMatch(let word): "未命中「\(word)」"
        case .passed(let count): "通过，搜索到 \(count) 条结果"
        case .failed(let message): message
        case .skipped(let reason): reason
        }
    }

    private var icon: String {
        switch status {
        case .waiting: "clock"
        case .testing: "arrow.triangle.2.circlepath"
        case .noMatch: "magnifyingglass"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .skipped: "minus.circle"
        }
    }

    private var color: Color {
        switch status {
        case .waiting, .skipped, .noMatch: .secondary
        case .testing: ReadingTheme.accent
        case .passed: .green
        case .failed: .red
        }
    }
}

private struct SourceDeepCheckView: View {
    let includesDisabled: Bool
    let keyword: String
    @EnvironmentObject private var library: SourceLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var selection = Set<String>()
    @State private var filter = ""
    @State private var reports: [String: BookSourceDebugReport] = [:]
    @State private var run: Task<Void, Never>?
    @State private var current: String?
    @State private var confirmsDelete = false

    private var sources: [BookSource] {
        includesDisabled ? library.sources : library.sources.filter(\.enabled)
    }

    private var matches: [BookSource] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sources }
        return sources.filter {
            $0.bookSourceName.localizedCaseInsensitiveContains(query)
                || $0.bookSourceGroup?.localizedCaseInsensitiveContains(query) == true
        }
    }

    private var allMatchesSelected: Bool {
        !matches.isEmpty && matches.allSatisfy { selection.contains($0.id) }
    }

    private var failedIDs: Set<String> {
        let liveIDs = Set(sources.map(\.id))
        return Set(reports.compactMap { id, report in
            !report.passed && liveIDs.contains(id) ? id : nil
        })
    }

    var body: some View {
        let visible = matches
        ReadingNavigationStack {
            List {
                if !reports.isEmpty || run != nil {
                    Section {
                        HStack {
                            Text("已测 \(reports.count) 个")
                            Spacer()
                            Text("失败 \(failedIDs.count) · 已选 \(selection.count)")
                                .foregroundStyle(failedIDs.isEmpty ? Color.secondary : Color.red)
                        }
                        .font(.subheadline.monospacedDigit())
                    }
                }
                Section("书源（\(visible.count)）") {
                    ForEach(visible) { source in
                        Button {
                            if !selection.insert(source.id).inserted { selection.remove(source.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selection.contains(source.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection.contains(source.id) ? ReadingTheme.accent : .secondary)
                                Text(source.bookSourceName)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if current == source.id {
                                    ProgressView()
                                } else if let report = reports[source.id] {
                                    Image(systemName: report.passed ? "checkmark.seal.fill" : "xmark.circle.fill")
                                        .foregroundStyle(report.passed ? .green : .red)
                                }
                            }
                        }
                        .disabled(run != nil)
                        if let report = reports[source.id] {
                            DisclosureGroup(report.passed ? "已读到样本正文" : "查看诊断") {
                                ForEach(report.steps) { step in DebugStepCard(step: step) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("书源深测")
            .searchable(text: $filter, prompt: "书源名或分组")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if run != nil { Button("停止") { stop() } }
                    else { Button("深测（\(selection.count)）") { start() }.disabled(selection.isEmpty) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button(allMatchesSelected ? "取消全选" : "全选") {
                        if allMatchesSelected {
                            selection.subtract(visible.map(\.id))
                        } else {
                            selection.formUnion(visible.map(\.id))
                        }
                    }
                    .disabled(run != nil || visible.isEmpty)
                    .accessibilityIdentifier("deepCheck.selectAll")

                    if !failedIDs.isEmpty {
                        Button("选失败（\(failedIDs.count)）") {
                            selection = failedIDs
                        }
                        .disabled(run != nil)
                        .accessibilityIdentifier("deepCheck.selectFailed")
                    }

                    Spacer()

                    Button("删除（\(selection.count)）", systemImage: "trash", role: .destructive) {
                        confirmsDelete = true
                    }
                    .disabled(run != nil || selection.isEmpty)
                    .accessibilityIdentifier("deepCheck.deleteSelected")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
            .alert("删除所选书源？", isPresented: $confirmsDelete) {
                Button("删除", role: .destructive) {
                    let ids = selection
                    Task {
                        await library.remove(sourceIDs: ids)
                        selection.subtract(ids)
                        for id in ids { reports.removeValue(forKey: id) }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将从书源库中永久删除已选中的 \(selection.count) 个书源。")
            }
            .onChange(of: library.catalogRevision) { _ in
                let liveIDs = Set(sources.map(\.id))
                selection.formIntersection(liveIDs)
                reports = reports.filter { liveIDs.contains($0.key) }
            }
        }.onDisappear { stop() }
    }

    private func start() {
        reports = [:]
        let targets = sources.filter { selection.contains($0.id) }
        run = Task {
            let debugger = BookSourceDebugger()
            for source in targets {
                guard !Task.isCancelled else { return }
                current = source.id
                let word = source.testKeyword(fallback: keyword.isEmpty ? "我的" : keyword)
                let report = await debugger.run(source: source, keyword: word)
                guard !Task.isCancelled else { return }
                reports[source.id] = report
            }
            current = nil
            run = nil
        }
    }

    private func stop() {
        run?.cancel()
        run = nil
        current = nil
    }
}

private struct DebugStepCard: View {
    let step: SourceDebugStep

    var body: some View {
        DisclosureGroup {
            if step.diagnostics.isEmpty {
                Text("该阶段没有规则诊断。")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(step.diagnostics) { diagnostic in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(diagnostic.message).font(.caption)
                            Text(diagnostic.code).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.stage.title).font(.subheadline.bold())
                    Text(step.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if step.elapsedMilliseconds > 0 {
                    Text("\(step.elapsedMilliseconds) ms")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(.primary.opacity(0.06)) }
    }

    private var color: Color {
        switch step.status {
        case .passed: .green
        case .warning: .orange
        case .failed: .red
        case .skipped: .secondary
        }
    }

    private var icon: String {
        switch step.status {
        case .passed: "checkmark"
        case .warning: "exclamationmark"
        case .failed: "xmark"
        case .skipped: "forward.end"
        }
    }
}
