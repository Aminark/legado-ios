import SwiftUI

/// Changing the range or format always starts a fresh review. The final step
/// uses only the reviewed data, including the user's exact removal choices.
struct ReadingCopySheet: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sources: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @State private var composer = EditionComposer()
    @State private var directory: EditionOutline?
    @State private var options = EditionOptions()
    @State private var hasScripts = false
    @State private var range = RangeChoice.all
    @State private var start = "1"
    @State private var end = ""
    @State private var preview: EditionReview?
    @State private var toRemove: Set<String> = []
    @State private var publication: EditionPublication?
    @State private var operation = Operation.open
    @State private var fraction: Double = 0
    @State private var message: String?
    @State private var saving = false

    private enum RangeChoice { case all, current, custom }
    private enum Operation: String {
        case idle = ""
        case open = "读取目录"
        case scan = "检查章节与重复段落"
        case render = "生成文件"
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Text(book.name).font(.headline)
                    if !book.author.isEmpty { Text(book.author).font(.subheadline).foregroundStyle(.secondary) }
                }
                if operation != .idle {
                    Section {
                        if operation == .open { ProgressView(operation.rawValue) }
                        else {
                            ProgressView(operation.rawValue, value: fraction)
                            Button("停止", role: .cancel) { operation = .idle }
                        }
                    }
                } else if let publication {
                    result(publication)
                } else if let preview {
                    review(preview)
                } else if let directory {
                    setup(directory)
                } else {
                    Button("重新读取目录") { operation = .open }
                }
            }
            .navigationTitle(publication == nil ? (preview == nil ? "导出书籍" : "导出预览") : "已生成文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(publication == nil ? "关闭" : "完成") { dismiss() }
                }
            }
            .task(id: operation) { await run(operation) }
            .sheet(isPresented: $saving) {
                if let publication {
                    FileExportPicker(url: publication.url) { saving = false }
                }
            }
            .alert("无法导出", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) { Button("好") { message = nil } } message: { Text(message ?? "") }
        }
    }

    private func selection(in outline: EditionOutline) -> ClosedRange<Int>? {
        switch range {
        case .all: return 1...outline.rows.count
        case .current: return 1...outline.currentNumber
        case .custom:
            guard let first = Int(start), let last = Int(end), first > 0, last >= first, last <= outline.rows.count else {
                return nil
            }
            return first...last
        }
    }

    @ViewBuilder private func setup(_ outline: EditionOutline) -> some View {
        let numbers = selection(in: outline)
        Section {
            Picker("导出格式", selection: $options.format) {
                Text("EPUB").tag(EditionOptions.Format.epub)
                Text("TXT").tag(EditionOptions.Format.txt)
            }
            .pickerStyle(.segmented)
            if options.format == .epub { Toggle("保留可用插图", isOn: $options.includePictures) }
            Toggle("应用阅读净化", isOn: $options.clean)
            if options.clean && hasScripts {
                Toggle("同时执行脚本替换", isOn: $options.allowScripts)
                Text("脚本可能在预览时联网。仅在信任这些规则时开启。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("输出")
        } footer: {
            Text("净化沿用本书的替换规则、分段和简繁设置。导出只生成副本，不修改原书。")
        }

        Section {
            Picker("选择章节", selection: $range) {
                Text("全书").tag(RangeChoice.all)
                Text("到当前章").tag(RangeChoice.current)
                Text("指定区间").tag(RangeChoice.custom)
            }
            .pickerStyle(.segmented)
            if range == .custom {
                HStack {
                    Text("从")
                    TextField("起始章", text: $start).accessibilityLabel("起始章")
                    Text("到")
                    TextField("结束章", text: $end).accessibilityLabel("结束章")
                    Text("章")
                }
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
            }
            if let numbers {
                ReadingLabeledContent("首章", value: outline.rows[numbers.lowerBound - 1].chapter.title)
                if numbers.count > 1 {
                    ReadingLabeledContent("末章", value: outline.rows[numbers.upperBound - 1].chapter.title)
                }
            } else {
                Text("请输入 1 到 \(outline.rows.count) 之间的连续区间。").foregroundStyle(.red)
            }
        } header: {
            Text("共 \(outline.rows.count) 章，卷名不计入序号")
        } footer: {
            Text(book.origin == "local" ? "按正文重新排版。如需保留原始格式，请长按本地文件并选择「导出原文件」。"
                 : "只用已缓存的内容。预览时会列出缺章和无法收录的图片数量。")
        }

        Section {
            Button("预览 \(numbers?.count ?? 0) 章") { operation = .scan }
                .disabled(numbers == nil)
                .accessibilityIdentifier("file.copy.preview")
        }
    }

    @ViewBuilder private func review(_ review: EditionReview) -> some View {
        Section {
            ReadingLabeledContent("格式", value: review.options.format.rawValue.uppercased())
            ReadingLabeledContent("有正文", value: "\(review.chapters.count - review.missing.count) / \(review.chapters.count) 章")
            if !review.missing.isEmpty {
                DisclosureGroup {
                    ForEach(review.missing, id: \.self) { Text($0).font(.footnote) }
                } label: {
                    Label("缺少 \(review.missing.count) 章，将保留标题和缺章标记", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            if review.options.wantsPictures {
                ReadingLabeledContent("收录插图", value: "\(review.pictureCount) 张")
                if review.missingPictures > 0 {
                    Text("另有 \(review.missingPictures) 张图片缺失或格式不支持，将用文字标记。")
                        .foregroundStyle(.orange)
                }
            }
            if review.warnings > 0 {
                Text("\(review.warnings) 章有净化规则执行异常，请检查预览。").foregroundStyle(.orange)
            }
            if !review.sample.isEmpty {
                DisclosureGroup("查看正文片段") {
                    Text(review.sample).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }

        if review.suggestions.isEmpty {
            Section { Text("没有发现疑似重复推广段落。").foregroundStyle(.secondary) }
        } else {
            Section {
                ForEach(review.suggestions) { item in
                    Toggle(isOn: Binding(
                        get: { toRemove.contains(item.text) },
                        set: { enabled in
                            if enabled { toRemove.insert(item.text) }
                            else { toRemove.remove(item.text) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                            Text("共 \(item.count) 章，首次出现在第 \(item.first) 章")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("疑似重复推广 · 已选 \(toRemove.count) 条")
            } footer: {
                Text("打开开关后，副本中所有完全相同的段落都会被移除。未选中的段落照常保留。")
            }
        }
        Section {
            Button(review.missing.isEmpty ? "生成文件" : "保留缺章标记并生成文件") { operation = .render }
                .accessibilityIdentifier("file.copy.publish")
            Button("返回修改选项") {
                preview = nil
                toRemove.removeAll()
            }
        }
    }

    @ViewBuilder private func result(_ file: EditionPublication) -> some View {
        Section {
            Label(file.url.lastPathComponent, systemImage: "doc.text")
            if file.removedLines > 0 {
                Text("已移除 \(file.removedLines) 处重复段落。").foregroundStyle(.secondary)
            }
            Button { saving = true } label: { Label("存储到文件", systemImage: "folder") }
            ReadingShareLink(item: file.url) { Label("分享副本", systemImage: "square.and.arrow.up") }
        } footer: {
            Text("关闭窗口后临时副本会被清理，请先保存或分享。")
        }
    }

    private func run(_ job: Operation) async {
        guard job != .idle else { return }
        fraction = 0
        let report: EditionComposer.Progress = { done, total in
            guard done == total || done.isMultiple(of: max(1, total / 100)) else { return }
            Task { @MainActor in
                if operation == job { fraction = Double(done) / Double(total) }
            }
        }
        defer { if !Task.isCancelled { operation = .idle } }
        do {
            switch job {
            case .idle: break
            case .open:
                let outline = try await composer.outline(for: book, repository: AppBookChapterRepository.live())
                try Task.checkCancellation()
                let scripts = replaceRules.rules.filter(EditionOptions.usesScript)
                hasScripts = book.readConfig?.useReplaceRule != false &&
                    !ContentSanitizer.applicableRules(scripts, for: book).isEmpty
                directory = outline
                end = String(outline.rows.count)
            case .scan:
                guard let directory, let numbers = selection(in: directory) else { throw EditionError.invalidRange }
                options.conversion = .init(rawPreference: UserDefaults.standard.integer(forKey: ChineseConverterMode.preferenceKey))
                let review = try await composer.review(directory, numbers: numbers, options: options,
                    source: sources.source(id: book.origin), rules: replaceRules.rules, progress: report)
                try Task.checkCancellation()
                preview = review
            case .render:
                guard let preview else { return }
                let file = try await composer.publish(preview, removing: toRemove, progress: report)
                try Task.checkCancellation()
                publication = file
                self.preview = nil
            }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
