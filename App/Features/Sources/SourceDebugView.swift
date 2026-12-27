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

struct SourceBatchTestView: View {
    @EnvironmentObject private var library: SourceLibraryModel
    @State private var includesDisabled = false
    @State private var destination: InspectionDestination?

    var body: some View {
        InspectionPanel(job: library.inspections.quick, includesDisabled: $includesDisabled, destination: $destination)
            .accessibilityHidden(destination != nil)
            .sheet(item: $destination) { page in
                ReadingNavigationStack {
                    InspectionPanel(job: page == .deep ? library.inspections.deep : library.inspections.comparison,
                                    includesDisabled: $includesDisabled, destination: $destination)
                }
            }
    }
}

private enum InspectionDestination: String, Identifiable {
    case deep, comparison
    var id: String { rawValue }
}

private struct InspectionLink: View {
    @ObservedObject var job: SourceInspection
    let label: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack {
                Text(label)
                Spacer()
                if job.running || job.journal.phase == .stopped {
                    if job.running { ProgressView() }
                    else { Text("已停止").foregroundStyle(.secondary) }
                    Text("\(job.journal.results.count)/\(job.journal.order.count)").monospacedDigit()
                } else if job.journal.phase == .complete {
                    Text("查看结果").foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel(Text(label))
    }
}

private struct InspectionPanel: View {
    @EnvironmentObject private var library: SourceLibraryModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var job: SourceInspection
    @Binding var includesDisabled: Bool
    @Binding var destination: InspectionDestination?
    @AppStorage("sourceTestKeyword") private var keyword = "我的"
    @State private var reference = ChapterReference()
    @State private var filter = ""
    @State private var group: InspectionGroup?
    @State private var selection = Set<String>()
    @State private var action: BatchAction?
    @State private var chooseChapter = false
    @State private var onlyRun = false

    private enum BatchAction: String, Identifiable {
        case disable = "停用", enable = "启用", delete = "删除", clear = "清空检测记录"
        var id: String { rawValue }
    }

    private var title: String {
        switch job.mode {
        case .quick: "书源测试"
        case .deep: "书源深测"
        case .comparison: "同章比对"
        }
    }

    private var validInput: Bool {
        if job.mode == .comparison { return reference.isValid }
        return !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var entries: [SourceCatalogIndex.Entry] {
        let catalog = library.catalogIndex.query(group: nil, searchText: filter, sort: .manual, descending: false)
        let tested = onlyRun ? Set(job.journal.order) : nil
        return catalog.filter { (includesDisabled || $0.enabled) && (tested?.contains($0.id) ?? true) }
    }

    private struct Filters: Equatable {
        var catalog: Int
        var disabled: Bool
        var group: InspectionGroup?
        var onlyRun: Bool
        var text: String
    }

    private var filters: Filters {
        Filters(catalog: library.catalogRevision, disabled: includesDisabled, group: group, onlyRun: onlyRun, text: filter)
    }

    var body: some View {
        controls
            .alert(item: $action) { value in confirmation(value) }
            .sheet(isPresented: $chooseChapter) {
                CachedReferencePicker { chosen in reference = chosen }
            }
            .onAppear(perform: loadInput)
            .onChange(of: filters) { _ in
                selection.removeAll()
                action = nil
            }
            .onChange(of: job.journal.phase) { phase in
                if phase == .expired { onlyRun = false; selection.removeAll(); group = nil }
            }
            .onChange(of: job.journal.reference) { saved in
                if let saved, reference == ChapterReference() { reference = saved }
                if saved == nil && job.journal.phase == .expired { reference = ChapterReference() }
            }
    }

    private func loadInput() {
        job.expireIfNeeded()
        if let saved = job.journal.reference, reference == ChapterReference() { reference = saved }
        if job.journal.phase == .running || job.journal.phase == .stopped { onlyRun = true }
    }

    private var controls: some View {
        let all: [SourceCatalogIndex.Entry] = entries
        let visible: [SourceCatalogIndex.Entry] = filtered(all)
        let ids: Set<String> = Set(visible.map(\.id))
        return sourceList(all, visible: visible)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if job.mode != .quick { Button("关闭") { dismiss() } }
                }
                ToolbarItem(placement: .primaryAction) { runButton(ids) }
            }
            .safeAreaInset(edge: .bottom) {
                // A safe-area inset can remain in the accessibility tree
                // behind a sheet. Remove its actions until the sheet closes.
                if !job.running && (job.mode != .quick || destination == nil) {
                    selectionBar(ids)
                }
            }
    }

    private func filtered(_ entries: [SourceCatalogIndex.Entry]) -> [SourceCatalogIndex.Entry] {
        guard let group else { return entries }
        return entries.filter { job.group(for: $0.id) == group }
    }

    @ViewBuilder
    private func runButton(_ ids: Set<String>) -> some View {
        if job.running {
            Button("停止") { job.stop() }
        } else {
            Button(startText) { run(selection.isEmpty ? ids : selection, retest: false) }
                .disabled(!validInput || (selection.isEmpty && ids.isEmpty))
        }
    }

    private func sourceList(_ all: [SourceCatalogIndex.Entry], visible: [SourceCatalogIndex.Entry]) -> some View {
        List {
            if job.mode == .comparison { comparisonInput }
            else { searchInput }
            if job.journal.phase != .empty { progressSection }
            options(all)
            Section("书源（\(visible.count)）") {
                ForEach(visible) { entry in sourceRow(entry) }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filter, prompt: "筛选书源名、地址或分组")
    }

    private func options(_ all: [SourceCatalogIndex.Entry]) -> some View {
        Section {
            if !job.journal.order.isEmpty {
                Toggle("仅本次检测的书源", isOn: $onlyRun)
            }
            Toggle("包含已停用书源", isOn: $includesDisabled)
            groupPicker(all)
            if !job.running, !selection.isEmpty {
                Button("重测所选（\(selection.count)）") { run(selection, retest: true) }
                    .disabled(!validInput)
            }
        }
    }

    private var startText: String {
        let label: String
        switch job.mode {
        case .quick: label = "开始"
        case .deep: label = "深测"
        case .comparison: label = "比对"
        }
        return selection.isEmpty ? label : "\(label)（\(selection.count)）"
    }

    private var searchInput: some View {
        Section {
            TextField("校验搜索词", text: $keyword)
                .textInputAutocapitalization(.never)
                .disabled(job.running)
            if job.mode == .quick {
                InspectionLink(job: library.inspections.deep, label: "选择书源并深测") { destination = .deep }
                InspectionLink(job: library.inspections.comparison, label: "按同一章正文比对书源") { destination = .comparison }
            }
        } footer: {
            Text(job.mode == .quick
                 ? "优先使用书源自带的测试词。未勾选书源时，开始检测当前筛选结果。"
                 : "依次检查搜索、详情、目录和正文。未勾选书源时检测当前筛选结果。")
        }
    }

    private var comparisonInput: some View {
        Section {
            Button("从书架缓存中选择章节") { chooseChapter = true }
            TextField("书名", text: $reference.title)
            TextField("作者（可选）", text: $reference.author)
            TextField("完整章节标题", text: $reference.chapter)
            Text("基准正文").font(.subheadline.bold())
            TextEditor(text: $reference.text)
                .frame(minHeight: 96, maxHeight: 180)
                .accessibilityLabel("基准正文")
            if !reference.isValid {
                Text("请填写书名、章节标题和至少 32 个文字或数字，正文不超过 256 KB。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("对照样本")
        } footer: {
            Text("用书名搜索，按标题在前 10 页目录中找章，在本机比较连续五字的重合程度。基准正文仅保存在本机。版本不同也会产生差异，同文不代表整站重复。")
        }
        .disabled(job.running)
    }

    private var progressSection: some View {
        let record = job.journal
        return Section {
            if record.phase == .expired {
                if record.hasPending {
                    Text("旧结果已过期，剩余书源不会自动联网检测。")
                    Text(record.reference.map { "比对基准 · \($0.title) · \($0.chapter)" } ?? "检测用词 · \(record.keyword)")
                        .font(.caption)
                    Button("继续上次未测的 \(record.order.count - record.results.count) 个书源") {
                        job.resume()
                        onlyRun = true
                    }
                    .disabled(job.isPreparing)
                } else {
                    Text("上次检测已过期，请重新开始。")
                }
            } else {
                if !record.order.isEmpty {
                    ProgressView(value: Double(record.results.count), total: Double(record.order.count))
                    Text("已完成 \(record.results.count)/\(record.order.count) · \(phaseTitle)")
                        .font(.subheadline.monospacedDigit())
                    if let saved = record.reference {
                        Text("比对基准 · \(saved.title) · \(saved.chapter)").font(.caption)
                    } else {
                        Text("检测用词 · \(record.keyword)").font(.caption)
                    }
                }
                if record.phase == .stopped {
                    Button("继续未完成的检测") { job.resume() }.disabled(job.isPreparing)
                }
            }
            if job.saveFailed {
                Text("保存进度失败，重新打开后可能要重测。").foregroundStyle(.red)
            }
            if !job.running {
                Button("清空检测记录", role: .destructive) { action = .clear }
            }
        } footer: {
            Text("离开页面后继续。24 小时内重启会自动续测。手动停止或超过 24 小时后需点继续。")
        }
    }

    private var phaseTitle: String {
        switch job.journal.phase {
        case .running: "进行中"
        case .stopped: "已停止"
        case .complete: "已结束"
        case .expired: "已过期"
        case .empty: "未开始"
        }
    }

    private func groupPicker(_ all: [SourceCatalogIndex.Entry]) -> some View {
        let counts = all.reduce(into: [InspectionGroup: Int]()) { table, entry in
            table[job.group(for: entry.id), default: 0] += 1
        }
        return Picker("检测结果", selection: $group) {
            Text("全部（\(all.count)）").tag(InspectionGroup?.none)
            ForEach(InspectionGroup.allCases, id: \.self) { value in
                if job.mode == .comparison || (value != .review && value != .duplicate) {
                    Text("\(value.rawValue)（\(counts[value, default: 0])）").tag(Optional(value))
                }
            }
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private func sourceRow(_ entry: SourceCatalogIndex.Entry) -> some View {
        let result = job.journal.results[entry.id]
        let state = job.group(for: entry.id)
        let report = job.reports[entry.id]
        let checking = job.active.contains(entry.id)
        Button {
            if !selection.insert(entry.id).inserted { selection.remove(entry.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(entry.id) ? ReadingTheme.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.name).font(.subheadline.bold()).foregroundStyle(.primary)
                    Text(checking ? "正在检测…" : "\(state.rawValue) · \(result?.summary ?? entry.subtitle)")
                        .font(.caption).foregroundStyle(state == .failed ? Color.red : .secondary).lineLimit(3)
                }
                Spacer()
                if checking { ProgressView() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(job.running)
        if let report {
            DisclosureGroup("查看各阶段诊断") {
                ForEach(report.steps) { step in DebugStepCard(step: step) }
            }
        }
        if let detail = result?.comparison {
            DisclosureGroup("核对样本") {
                if let name = detail.matchedTitle { Text(name).font(.caption.bold()) }
                if let score = detail.coverage { Text("基准正文覆盖率 \(score)%") }
                if state == .duplicate {
                    let others = job.otherIDs(for: entry.id).compactMap { library.source(id: $0)?.bookSourceName }
                    Text("同文来源 · \(others.joined(separator: "、"))").foregroundStyle(.orange)
                }
                if let baseline = job.journal.reference {
                    Text("基准开头").font(.caption.bold())
                    Text(String(baseline.text.prefix(240))).font(.footnote)
                }
                if !detail.sample.isEmpty {
                    Text("候选开头").font(.caption.bold())
                    Text(detail.sample).font(.footnote)
                }
                Text(detail.message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var actionID: String {
        switch job.mode {
        case .quick: "sourceCheck"
        case .deep: "deepCheck"
        case .comparison: "chapterComparison"
        }
    }

    private func selectionBar(_ ids: Set<String>) -> some View {
        let selectedAll = !ids.isEmpty && ids.isSubset(of: selection)
        return HStack {
            Button(selectedAll ? "取消全选" : "全选") { selection = selectedAll ? [] : ids }
                .disabled(ids.isEmpty)
                .accessibilityIdentifier(actionID + ".selectAll")
            Spacer()
            Menu {
                Button("重测所选") { run(selection, retest: true) }.disabled(!validInput)
                Button("启用所选") { action = .enable }
                Button("停用所选") { action = .disable }
                Button("取消选择") { selection.removeAll() }
            } label: {
                Text("批量操作（\(selection.count)）")
            }
            .disabled(selection.isEmpty)
            if job.mode != .comparison {
                Spacer()
                Button("删除（\(selection.count)）", role: .destructive) { action = .delete }
                    .disabled(selection.isEmpty)
                    .accessibilityIdentifier(actionID + ".deleteSelected")
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private func run(_ ids: Set<String>, retest: Bool) {
        let sources = library.sources.filter { ids.contains($0.id) }
        guard !sources.isEmpty else { return }
        job.start(sources, keyword: job.mode == .comparison ? "" : keyword,
                  reference: job.mode == .comparison ? reference : nil, retest: retest)
        selection.removeAll()
        filter = ""
        group = nil
        onlyRun = true
    }

    private func confirmation(_ action: BatchAction) -> Alert {
        let ids = selection
        let revision = library.catalogRevision
        let title = action == .clear ? "清空检测记录？" : "\(action.rawValue)所选书源？"
        let message = action == .clear ? "将清空这项检测的进度和样本。" :
            "已选择 \(ids.count) 个书源。检测结论只针对本次样本，请核对后再操作。"
        return Alert(title: Text(title), message: Text(message), primaryButton: .destructive(Text(action.rawValue)) {
            guard !job.running else { return }
            if action == .clear {
                job.clear()
                group = nil
                onlyRun = false
                reference = .init()
                selection.removeAll()
                return
            }
            Task {
                guard revision == library.catalogRevision, !ids.isEmpty else { return }
                if action == .delete { await library.remove(sourceIDs: ids) }
                else { await library.setEnabled(action == .enable, for: ids) }
                selection.removeAll()
            }
        }, secondaryButton: .cancel())
    }
}

/// Read only already-cached chapters. Choosing a sample must not mark a chapter as read.
private struct CachedReferencePicker: View {
    @EnvironmentObject private var sources: SourceLibraryModel
    @EnvironmentObject private var library: BookLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var book: Book?
    @State private var chapters: [BookChapter] = []
    @State private var loading = false
    @State private var error: String?
    @State private var query = ""
    let use: (ChapterReference) -> Void

    var body: some View {
        ReadingNavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.secondary) }
                if let book {
                    if loading { ProgressView("查找已缓存章节…") }
                    ForEach(chapters.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }) { chapter in
                        Button(chapter.title) {
                            Task {
                                guard let copy = OfflineTextCopy(book: book, source: sources.source(id: book.origin)),
                                      let item = await ChapterContentCache.live().offlineEntry(copy, chapter: chapter) else {
                                    error = "本章缓存已失效，请另选章节。"
                                    return
                                }
                                guard self.book?.id == book.id else { return }
                                use(.init(title: book.name, author: book.author, chapter: chapter.title, text: item.content))
                                dismiss()
                            }
                        }
                    }
                } else {
                    let available = library.books.filter { $0.origin != "local" && $0.type == 0 &&
                        (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.author.localizedCaseInsensitiveContains(query)) }
                    if available.isEmpty { Text("未找到网络文字书，请先缓存一本书的正文。").foregroundStyle(.secondary) }
                    ForEach(available) { value in
                        Button {
                            query = ""
                            book = value
                        } label: {
                            VStack(alignment: .leading) {
                                Text(value.name)
                                Text("\(value.author) · \(value.originName)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: book == nil ? "书名或作者" : "章节标题")
            .navigationTitle(book?.name ?? "选择缓存书籍")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(book == nil ? "取消" : "返回") {
                        if book == nil { dismiss() } else { book = nil; query = "" }
                    }
                }
            }
            .task(id: book?.id) {
                chapters = []
                error = nil
                guard let book else { return }
                loading = true
                defer { if self.book?.id == book.id { loading = false } }
                do {
                    let catalog = try await AppBookChapterRepository.live().load(bookURL: book.bookUrl)
                    guard let copy = OfflineTextCopy(book: book, source: sources.source(id: book.origin)) else {
                        error = "书源与这本书不匹配。"
                        return
                    }
                    var available = [BookChapter]()
                    for chapter in catalog where !chapter.isVolume {
                        try Task.checkCancellation()
                        if await ChapterContentCache.live().offlineEntry(copy, chapter: chapter) != nil {
                            available.append(chapter)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    chapters = available
                    if available.isEmpty { error = "本书暂无已缓存的正文。" }
                } catch {
                    if !Task.isCancelled { self.error = "读取目录或缓存失败。" }
                }
            }
        }
    }
}
