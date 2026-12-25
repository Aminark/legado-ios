import SwiftUI

struct ReaderAIPurifySheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case rules = "提取净化规则"
        case rewrite = "润色改写本章"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel

    let book: Book
    let chapter: BookChapter
    let chapterContent: String
    let hasAIModifiedContent: Bool
    let onRuleSaved: () -> Void
    let onApplyRewrite: (String) async throws -> Void
    let onRestoreOriginal: () async throws -> Void

    @State private var mode: Mode = .rules
    @State private var configuration = AIConfigurationStore.shared.configuration
    @State private var apiKey = AIKeychain.loadAPIKey()
    @State private var showsSettings = false

    // Mode A: rule extraction
    @State private var scopeGlobal = false
    @State private var candidates: [AIPurifyRuleCandidate] = []
    @State private var savedCandidateIDs: Set<String> = []
    @State private var isGeneratingRules = false
    @State private var hasScannedRules = false
    @State private var highRiskConfirmation: AIPurifyRuleCandidate?

    // Mode B: chapter rewrite
    @State private var style: AIPurifyStyle = .purifyAndFix
    @State private var customInstruction = AIConfigurationStore.shared.configuration.customPurifyInstruction
    @State private var isRewriting = false
    @State private var rewriteProgress = AIRewriteProgress(completedChunks: 0, totalChunks: 0)
    @State private var rewriteResult: AIRewriteResult?
    @State private var showsOnlyChanged = true
    @State private var isApplying = false
    @State private var isRestoring = false

    @State private var activeTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var statusBanner: String?

    private var isAIConfigured: Bool {
        configuration.isConfigured && (!configuration.preset.requiresAPIKey || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var isBusy: Bool {
        isGeneratingRules || isRewriting || isApplying || isRestoring
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                if hasAIModifiedContent {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(ReadingTheme.coral)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本章当前显示 AI 改写版本")
                                    .font(.subheadline.weight(.medium))
                                Text("已保留原文备份，可随时一键恢复。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(isRestoring ? "恢复中" : "恢复原文", role: .destructive) {
                                restoreOriginal()
                            }
                            .disabled(isBusy)
                        }
                    }
                }

                if !isAIConfigured {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("尚未配置 AI 模型", systemImage: "key.fill")
                                .font(.headline)
                            Text("请先配置 OpenAI 兼容接口地址、模型名称与 API Key（本地 Ollama 模型可不填 Key）。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("前往 AI 净化设置") {
                                showsSettings = true
                            }
                            .readingProminentButtonStyle()
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section {
                    Picker("模式", selection: $mode) {
                        ForEach(Mode.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isBusy)
                }

                if let statusBanner {
                    Section {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }

                if mode == .rules {
                    ruleExtractionSections
                } else {
                    chapterRewriteSections
                }
            }
            .readingScrollDismissesKeyboard()
            .navigationTitle("AI 净化与改写")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        activeTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showsSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("AI 净化设置")
                    .disabled(isBusy)
                }
            }
            .sheet(isPresented: $showsSettings) {
                AISettingsView(presentedModally: true) {
                    reloadConfiguration()
                }
            }
            .confirmationDialog(
                "这条规则改动范围较大",
                isPresented: Binding(
                    get: { highRiskConfirmation != nil },
                    set: { if !$0 { highRiskConfirmation = nil } }
                ),
                titleVisibility: .visible,
                presenting: highRiskConfirmation
            ) { candidate in
                Button("仍然保存规则", role: .destructive) {
                    saveCandidate(candidate)
                }
                Button("取消", role: .cancel) {}
            } message: { candidate in
                let percent = Int((candidate.removedCharacterRatio * 100).rounded())
                Text("规则「\(candidate.rule.name)」在本章预计删除约 \(percent)% 的文字，建议先展开预览确认不会误删正文。")
            }
            .alert("AI 净化提示", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onDisappear {
                activeTask?.cancel()
            }
        }
        .interactiveDismissDisabled(isApplying || isRestoring)
    }

    // MARK: - Mode A UI

    @ViewBuilder
    private var ruleExtractionSections: some View {
        Section {
            Picker("规则作用范围", selection: $scopeGlobal) {
                Text("仅对本书生效").tag(false)
                Text("全局生效").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(isBusy)

            if isGeneratingRules {
                HStack {
                    ProgressView()
                    Text("正在分析本章并验证正则…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("停止", role: .destructive) {
                        activeTask?.cancel()
                    }
                }
            } else {
                Button {
                    startRuleExtraction()
                } label: {
                    Label(hasScannedRules ? "重新扫描本章" : "AI 扫描本章并生成净化规则", systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!isAIConfigured || isBusy)
            }
        } footer: {
            Text("生成的替换规则会先在本章真实运行校验，展示命中次数与修改前后对比，确认后才会保存。适用于反复出现的广告、水印与固定防盗句。")
        }

        if hasScannedRules && candidates.isEmpty && !isGeneratingRules {
            Section {
                Text("本章内容较干净，AI 没有检测到需要净化的固定广告或乱码模式。若存在谐音防盗字或机翻生硬问题，可切换到「润色改写本章」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        if !candidates.isEmpty {
            Section("候选净化规则（\(candidates.count) 条）") {
                ForEach(candidates) { candidate in
                    candidateRow(candidate)
                }
            }
        }
    }

    @ViewBuilder
    private func candidateRow(_ candidate: AIPurifyRuleCandidate) -> some View {
        let isSaved = savedCandidateIDs.contains(candidate.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.rule.name)
                        .font(.subheadline.weight(.semibold))
                    if !candidate.reason.isEmpty {
                        Text(candidate.reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if isSaved {
                    Label("已保存", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                } else {
                    Button("保存") {
                        if candidate.isHighRisk {
                            highRiskConfirmation = candidate
                        } else {
                            saveCandidate(candidate)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .disabled(!candidate.isValid || isBusy)
                }
            }

            HStack(spacing: 8) {
                badge(candidate.rule.isRegex ? "正则" : "文本", color: .blue)
                badge("命中 \(candidate.matchCount) 处", color: candidate.matchCount > 0 ? .green : .secondary)
                if candidate.isHighRisk {
                    let pct = Int((candidate.removedCharacterRatio * 100).rounded())
                    badge(pct > 0 ? "高危 · 删 \(pct)%" : "高危", color: .orange)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("匹配：\(candidate.rule.pattern)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                if !candidate.rule.replacement.isEmpty {
                    Text("替换：\(candidate.rule.replacement)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

            if let error = candidate.validationError {
                Label("校验未通过：\(error)", systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if !candidate.previews.isEmpty {
                DisclosureGroup("查看本章替换预览（\(candidate.previews.count)）") {
                    ForEach(Array(candidate.previews.prefix(4).enumerated()), id: \.offset) { _, preview in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("原文：\(preview.before)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("改后：\(preview.after.isEmpty ? "（删除）" : preview.after)")
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Mode B UI

    @ViewBuilder
    private var chapterRewriteSections: some View {
        Section {
            Picker("改写风格", selection: $style) {
                ForEach(AIPurifyStyle.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .disabled(isBusy)

            Text(style.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)

            if style == .custom {
                VStack(alignment: .leading, spacing: 4) {
                    Text("自定义指令").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $customInstruction)
                        .frame(minHeight: 72)
                        .accessibilityLabel("自定义指令")
                }
            }

            if isRewriting {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ProgressView()
                        if rewriteProgress.totalChunks > 0 {
                            Text("正在处理第 \(min(rewriteProgress.completedChunks + 1, rewriteProgress.totalChunks)) / \(rewriteProgress.totalChunks) 段…")
                                .font(.subheadline)
                        } else {
                            Text("正在连接 AI…").font(.subheadline)
                        }
                        Spacer()
                        Button("停止", role: .destructive) {
                            activeTask?.cancel()
                        }
                    }
                    if rewriteProgress.totalChunks > 0 {
                        ProgressView(
                            value: Double(rewriteProgress.completedChunks),
                            total: Double(max(1, rewriteProgress.totalChunks))
                        )
                    }
                    if !rewriteProgress.streamingPreview.isEmpty {
                        Text(rewriteProgress.streamingPreview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    startChapterRewrite()
                } label: {
                    Label(rewriteResult == nil ? "开始 AI 润色改写本章" : "重新生成本章改写", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .disabled(!isAIConfigured || isBusy)
            }
        } footer: {
            Text("AI 会按段落分块处理并自动跳过图片标签。应用后会保存原文备份，随时可以一键恢复原文（不会修改本地原文件）。")
        }

        if let result = rewriteResult {
            Section {
                ReadingLabeledContent("改动段落", value: "\(result.changedCount) 段")
                ReadingLabeledContent("已勾选采纳", value: "\(result.acceptedChangedCount) 段")
                if result.changedCount > 0 {
                    Toggle("仅显示有改动的段落", isOn: $showsOnlyChanged)
                    HStack(spacing: 12) {
                        Button("全选改动") { setAllChangesAccepted(true) }
                        Spacer()
                        Button("全部取消") { setAllChangesAccepted(false) }
                    }
                    .font(.footnote)
                }
                Button {
                    applyRewrite(result)
                } label: {
                    HStack {
                        Spacer()
                        Text(isApplying ? "正在应用…" : "应用已勾选改写到本章")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .disabled(isBusy || result.acceptedChangedCount == 0)
            } header: {
                Text("审阅与应用")
            }

            let visible = displayedParagraphs(in: result)
            if visible.isEmpty {
                Section {
                    Text("AI 认为本章无需修改，原文已保持一致。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("逐段对比（\(visible.count)）") {
                    ForEach(visible) { item in
                        paragraphDiffRow(item)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func paragraphDiffRow(_ item: AIParagraphChange) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("第 \(item.id + 1) 段")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if item.isDeletion {
                    badge("建议删除", color: .red)
                } else if item.isChanged {
                    badge("已润色", color: .orange)
                } else {
                    badge("未改动", color: .secondary)
                }
                Spacer()
                if item.isChanged {
                    Button {
                        toggleParagraphAcceptance(id: item.id)
                    } label: {
                        Image(systemName: item.isAccepted ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(item.isAccepted ? ReadingTheme.coral : .secondary)
                            .font(.system(size: 20))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.isAccepted ? "取消采纳第 \(item.id + 1) 段" : "采纳第 \(item.id + 1) 段")
                }
            }

            if item.isChanged {
                VStack(alignment: .leading, spacing: 4) {
                    Text("原文")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(item.original)
                        .strikethrough(item.isAccepted, color: .secondary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.isDeletion ? "改后（整段删除）" : "改后")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(item.isAccepted ? .green : .secondary)
                    if !item.isDeletion {
                        Text(item.revised)
                            .font(.footnote)
                            .foregroundStyle(item.isAccepted ? .primary : .secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(item.isAccepted ? 0.08 : 0.03), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text(item.original)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func displayedParagraphs(in result: AIRewriteResult) -> [AIParagraphChange] {
        let nonEmpty = result.paragraphs.filter { !$0.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.isImageLine }
        return showsOnlyChanged ? nonEmpty.filter(\.isChanged) : nonEmpty
    }

    // MARK: - Actions

    private func reloadConfiguration() {
        configuration = AIConfigurationStore.shared.configuration
        apiKey = AIKeychain.loadAPIKey()
        if customInstruction.isEmpty {
            customInstruction = configuration.customPurifyInstruction
        }
    }

    private func startRuleExtraction() {
        reloadConfiguration()
        statusBanner = nil
        errorMessage = nil
        isGeneratingRules = true
        activeTask?.cancel()
        let config = configuration
        let key = apiKey
        let global = scopeGlobal
        activeTask = Task {
            defer {
                isGeneratingRules = false
                hasScannedRules = true
            }
            do {
                let service = AIPurifyService()
                let generated = try await service.generateReplaceRules(
                    selectedText: nil,
                    chapterContent: chapterContent,
                    book: book,
                    chapter: chapter,
                    scopeGlobal: global,
                    configuration: config,
                    apiKey: key
                )
                guard !Task.isCancelled else { return }
                candidates = generated
                savedCandidateIDs = []
            } catch AIClientError.cancelled, is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func saveCandidate(_ candidate: AIPurifyRuleCandidate) {
        let identity = replaceRules.newRule()
        var rule = candidate.rule
        rule.id = identity.id
        rule.sortOrder = identity.sortOrder
        rule.scope = scopeGlobal ? nil : book.name
        Task {
            guard await replaceRules.save(rule) else {
                errorMessage = replaceRules.notice?.detail ?? "保存净化规则失败。"
                replaceRules.notice = nil
                return
            }
            savedCandidateIDs.insert(candidate.id)
            statusBanner = "已保存规则「\(rule.name)」并刷新本章"
            onRuleSaved()
        }
    }

    private func startChapterRewrite() {
        reloadConfiguration()
        statusBanner = nil
        errorMessage = nil
        rewriteResult = nil
        isRewriting = true
        rewriteProgress = AIRewriteProgress(completedChunks: 0, totalChunks: 0)
        activeTask?.cancel()
        let config = configuration
        let key = apiKey
        let selectedStyle = style
        let instruction = customInstruction
        activeTask = Task {
            defer { isRewriting = false }
            do {
                let service = AIPurifyService()
                let result = try await service.rewriteChapter(
                    content: chapterContent,
                    bookName: book.name,
                    chapterTitle: chapter.title,
                    style: selectedStyle,
                    customInstruction: instruction,
                    configuration: config,
                    apiKey: key
                ) { progress in
                    await MainActor.run {
                        rewriteProgress = progress
                    }
                }
                guard !Task.isCancelled else { return }
                rewriteResult = result
            } catch AIClientError.cancelled, is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func toggleParagraphAcceptance(id: Int) {
        guard var result = rewriteResult,
              let index = result.paragraphs.firstIndex(where: { $0.id == id }) else { return }
        result.paragraphs[index].isAccepted.toggle()
        rewriteResult = result
    }

    private func setAllChangesAccepted(_ accepted: Bool) {
        guard var result = rewriteResult else { return }
        for index in result.paragraphs.indices where result.paragraphs[index].isChanged {
            result.paragraphs[index].isAccepted = accepted
        }
        rewriteResult = result
    }

    private func applyRewrite(_ result: AIRewriteResult) {
        let assembled = result.assembledContent()
        guard !assembled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "改写后的正文为空，无法应用。"
            return
        }
        isApplying = true
        Task {
            defer { isApplying = false }
            do {
                try await onApplyRewrite(assembled)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func restoreOriginal() {
        isRestoring = true
        Task {
            defer { isRestoring = false }
            do {
                try await onRestoreOriginal()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
