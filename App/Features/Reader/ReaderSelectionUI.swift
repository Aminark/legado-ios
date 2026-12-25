import Photos
import SwiftUI
import UIKit

extension BookmarkHighlightColor {
    var uiColor: UIColor {
        switch self {
        case .amber: UIColor(red: 0.98, green: 0.75, blue: 0.23, alpha: 1)
        case .mint: UIColor(red: 0.27, green: 0.78, blue: 0.59, alpha: 1)
        case .sky: UIColor(red: 0.32, green: 0.68, blue: 0.95, alpha: 1)
        case .rose: UIColor(red: 0.96, green: 0.51, blue: 0.60, alpha: 1)
        case .lavender: UIColor(red: 0.69, green: 0.56, blue: 0.94, alpha: 1)
        }
    }
}

extension View {
    @ViewBuilder
    func bookmarkHighlightBar(_ bookmark: Bookmark) -> some View {
        if let color = bookmark.highlightColor {
            padding(.leading, 13)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color(uiColor: color.uiColor).opacity(0.8))
                        .frame(width: 4)
                        .accessibilityLabel("\(color.name)划线")
                }
        } else {
            self
        }
    }
}

struct ReaderHighlightColors: View {
    let selected: BookmarkHighlightColor?
    let onSelect: (BookmarkHighlightColor) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(BookmarkHighlightColor.allCases) { color in
                Button { onSelect(color) } label: {
                    Circle().fill(Color(uiColor: color.uiColor))
                        .frame(width: 24, height: 24)
                        .overlay {
                            if color == selected {
                                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.black.opacity(0.8))
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(color.name)划线")
                .accessibilityAddTraits(color == selected ? .isSelected : [])
                .accessibilityIdentifier("reader.highlight.\(color.rawValue)")
            }
        }
    }
}

enum ReaderSelectionAction {
    case color(BookmarkHighlightColor), delete, copy, note, purify, speak, search, dictionary, quote
}

struct ReaderSelectionToolbar: View {
    let selection: ReaderTextSelection
    let onAction: (ReaderSelectionAction) -> Void

    var body: some View {
        GeometryReader { proxy in
            let bounds = toolbarBounds(in: proxy)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ReaderHighlightColors(selected: selection.existingBookmark?.highlightColor) { onAction(.color($0)) }
                    if selection.existingBookmark != nil {
                        Button(role: .destructive) { onAction(.delete) } label: {
                            Image(systemName: "trash").font(.system(size: 16))
                                .foregroundStyle(.red)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("删除划线")
                    }
                }
                ReadingTheme.separator.frame(height: 1).padding(.horizontal, 6)
                HStack(spacing: 0) {
                    action("复制", "doc.on.doc", .copy)
                    action("批注", "square.and.pencil", .note)
                    action("净化", "sparkles", .purify)
                    action("朗读", "speaker.wave.2", .speak)
                    action("搜本书", "magnifyingglass", .search)
                    action("查词", "book", .dictionary)
                    action("金句图", "photo", .quote)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(ReadingTheme.ink)
            .padding(.horizontal, 7)
            .frame(width: bounds.width, height: bounds.height)
            .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(ReadingTheme.coral.opacity(0.26), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.16), radius: 11, y: 5)
            .position(x: bounds.midX, y: bounds.midY)
        }
    }

    private func toolbarBounds(in proxy: GeometryProxy) -> CGRect {
        let anchor = selection.anchorRect
        let safe = proxy.safeAreaInsets
        let left = safe.leading + 8, top = safe.top + 6
        let right = proxy.size.width - safe.trailing - 8, bottom = proxy.size.height - safe.bottom - 6
        let width = max(0, min(350, right - left)), height: CGFloat = 97
        let x = max(left, min(right - width, anchor.midX - width / 2))
        // Leave space around the handle dots. A full-height selection has room between them.
        let above = anchor.minY - height - 18, below = anchor.maxY + 18
        let y = above >= top ? above : (below + height <= bottom ? below : anchor.midY - height / 2)
        return CGRect(x: x, y: max(top, min(y, bottom - height)), width: width, height: height)
    }

    private func action(_ title: String, _ icon: String, _ action: ReaderSelectionAction) -> some View {
        Button { onAction(action) } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 15))
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}

struct ReaderHighlightNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    let selection: ReaderTextSelection
    let onSave: (BookmarkHighlightColor, String) -> Void
    let onDelete: () -> Void
    @State private var color: BookmarkHighlightColor
    @State private var note: String

    init(selection: ReaderTextSelection, onSave: @escaping (BookmarkHighlightColor, String) -> Void,
         onDelete: @escaping () -> Void) {
        self.selection = selection
        self.onSave = onSave
        self.onDelete = onDelete
        _color = State(initialValue: selection.existingBookmark?.highlightColor ?? .amber)
        _note = State(initialValue: selection.existingBookmark?.content ?? "")
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("原文") {
                    Text(selection.text)
                        .font(.system(.body, design: .serif))
                        .lineSpacing(5)
                        .padding(.vertical, 6)
                        .listRowBackground(Color(uiColor: color.uiColor).opacity(0.16))
                }
                Section("划线颜色") {
                    ReaderHighlightColors(selected: color) { color = $0 }
                }
                Section("批注") {
                    TextEditor(text: $note).frame(minHeight: 124)
                        .accessibilityLabel("批注")
                        .accessibilityIdentifier("reader.highlight.note")
                }
                if selection.existingBookmark != nil {
                    Section {
                        Button("删除划线", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .readingScrollDismissesKeyboard()
            .navigationTitle("划线批注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(color, note)
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(note != (selection.existingBookmark?.content ?? ""))
    }
}

struct ReaderQuickPurifySheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case rule = "净化规则"
        case rewrite = "AI 改写选段"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    let selectedText: String
    let book: Book
    let chapter: BookChapter?
    let chapterContent: String
    let selectionRange: NSRange?
    let onSaved: () -> Void
    let onRewriteApplied: ((String) async throws -> Void)?

    @State private var mode: Mode = .rule
    @State private var pattern: String
    @State private var replacement = ""
    @State private var ruleName: String?
    @State private var global = false
    @State private var isRegex = false
    @State private var isSaving = false
    @State private var isGeneratingAI = false
    @State private var aiCandidate: AIPurifyRuleCandidate?
    @State private var rewriteStyle: AIPurifyStyle = .purifyAndFix
    @State private var rewrittenSelection = ""
    @State private var isRewritingSelection = false
    @State private var showsAISettings = false
    @State private var highRiskPendingSave = false
    @State private var activeTask: Task<Void, Never>?
    @State private var errorMessage: String?

    init(
        selectedText: String,
        book: Book,
        chapter: BookChapter? = nil,
        chapterContent: String = "",
        selectionRange: NSRange? = nil,
        onSaved: @escaping () -> Void,
        onRewriteApplied: ((String) async throws -> Void)? = nil
    ) {
        self.selectedText = selectedText
        self.book = book
        self.chapter = chapter
        self.chapterContent = chapterContent
        self.selectionRange = selectionRange
        self.onSaved = onSaved
        self.onRewriteApplied = onRewriteApplied
        _pattern = State(initialValue: selectedText)
    }

    private var canRewriteSelection: Bool {
        onRewriteApplied != nil && !chapterContent.isEmpty
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                if canRewriteSelection {
                    Section {
                        Picker("处理方式", selection: $mode) {
                            ForEach(Mode.allCases) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(isSaving || isGeneratingAI || isRewritingSelection)
                    }
                }

                if mode == .rule {
                    ruleSectionContent
                } else {
                    selectionRewriteContent
                }
            }
            .disabled(isSaving)
            .readingScrollDismissesKeyboard()
            .navigationTitle(mode == .rule ? "一键净化" : "AI 改写选段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        activeTask?.cancel()
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button {
                        showsAISettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("AI 净化设置")
                    .disabled(isSaving || isGeneratingAI || isRewritingSelection)

                    if mode == .rule {
                        Button(isSaving ? "保存中" : "保存", action: attemptSaveRule)
                            .disabled(isSaving || isGeneratingAI || pattern.isEmpty)
                    } else {
                        Button(isSaving ? "应用中" : "替换", action: applyRewrittenSelection)
                            .disabled(isSaving || isRewritingSelection || rewrittenSelection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .sheet(isPresented: $showsAISettings) {
                AISettingsView(presentedModally: true)
            }
            .confirmationDialog(
                "这条规则改动范围较大",
                isPresented: $highRiskPendingSave,
                titleVisibility: .visible
            ) {
                Button("仍然保存规则", role: .destructive) { save() }
                Button("取消", role: .cancel) {}
            } message: {
                let pct = Int(((aiCandidate?.removedCharacterRatio ?? 0) * 100).rounded())
                Text("当前规则在本章预计删除约 \(pct)% 的文字，确认不会误删正常正文后再保存。")
            }
            .alert(mode == .rule ? "净化规则未保存" : "AI 改写提示", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) { Button("好") {} } message: { Text(errorMessage ?? "") }
            .onDisappear { activeTask?.cancel() }
        }
        .interactiveDismissDisabled(isSaving)
    }

    @ViewBuilder
    private var ruleSectionContent: some View {
        Section {
            field("匹配内容", text: $pattern)
            Toggle("使用正则表达式", isOn: $isRegex)
            if isGeneratingAI {
                HStack {
                    ProgressView()
                    Text("AI 正在生成正则并校验…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("停止", role: .destructive) { activeTask?.cancel() }
                        .font(.footnote)
                }
            } else {
                Button {
                    generateAIRegex()
                } label: {
                    Label("AI 智能生成正则表达式", systemImage: "sparkles")
                }
            }
        } header: {
            Text("匹配内容")
        }

        if let candidate = aiCandidate {
            Section("AI 校验预览") {
                if !candidate.reason.isEmpty {
                    Text(candidate.reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Text("本章命中 \(candidate.matchCount) 处")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(candidate.matchCount > 0 ? .green : .secondary)
                    if candidate.isHighRisk {
                        let pct = Int((candidate.removedCharacterRatio * 100).rounded())
                        Text("高危：预计删除 \(pct)%")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
                if let error = candidate.validationError {
                    Text("正则校验失败：\(error)")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    ForEach(Array(candidate.previews.prefix(3).enumerated()), id: \.offset) { _, preview in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("原文：\(preview.before)").font(.caption).foregroundStyle(.secondary)
                            Text("改后：\(preview.after.isEmpty ? "（删除）" : preview.after)").font(.caption)
                        }
                    }
                }
            }
        }

        Section("替换为（留空即删除）") {
            field("替换为", text: $replacement)
        }
        Section {
            Picker("作用范围", selection: $global) {
                Text("仅对本书生效").tag(false)
                Text("全局生效").tag(true)
            }
            .pickerStyle(.segmented)
        } footer: {
            Text(book.readConfig?.useReplaceRule == false
                 ? "保存后会开启本书的净化功能。规则只修改正文，不影响章节标题。"
                 : "规则只修改正文，不影响章节标题。")
        }
    }

    @ViewBuilder
    private var selectionRewriteContent: some View {
        Section("原文选段") {
            Text(selectedText)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        Section("AI 改写") {
            Picker("改写风格", selection: $rewriteStyle) {
                ForEach(AIPurifyStyle.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .disabled(isRewritingSelection)

            if isRewritingSelection {
                HStack {
                    ProgressView()
                    Text("AI 正在润色选段…").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("停止", role: .destructive) { activeTask?.cancel() }
                        .font(.footnote)
                }
            } else {
                Button {
                    runSelectionRewrite()
                } label: {
                    Label(rewrittenSelection.isEmpty ? "AI 一键润色这段文字" : "重新生成润色", systemImage: "sparkles")
                }
            }
        }
        Section {
            TextEditor(text: $rewrittenSelection)
                .frame(minHeight: 110)
                .accessibilityLabel("改写结果")
        } header: {
            Text("改写结果（可直接微调）")
        } footer: {
            Text("替换后会保留本章原文备份，可在「本章净化」或「AI 净化与改写」中随时一键恢复原文。")
        }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextEditor(text: text)
            .frame(minHeight: 80)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .accessibilityLabel(title)
    }

    private func generateAIRegex() {
        let config = AIConfigurationStore.shared.configuration
        let key = AIKeychain.loadAPIKey()
        if !config.isConfigured || (config.preset.requiresAPIKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            showsAISettings = true
            return
        }
        isGeneratingAI = true
        aiCandidate = nil
        errorMessage = nil
        activeTask?.cancel()
        let currentChapter = chapter ?? BookChapter(url: book.bookUrl, title: book.durChapterTitle ?? book.name, bookUrl: book.bookUrl, index: book.durChapterIndex)
        let sourceContent = chapterContent.isEmpty ? pattern : chapterContent
        activeTask = Task {
            defer { isGeneratingAI = false }
            do {
                let candidates = try await AIPurifyService().generateReplaceRules(
                    selectedText: pattern,
                    chapterContent: sourceContent,
                    book: book,
                    chapter: currentChapter,
                    scopeGlobal: global,
                    configuration: config,
                    apiKey: key
                )
                guard !Task.isCancelled else { return }
                guard let first = candidates.first else {
                    errorMessage = "AI 未识别出可泛化的净化规则，可以直接按原文保存替换。"
                    return
                }
                pattern = first.rule.pattern
                replacement = first.rule.replacement
                isRegex = first.rule.isRegex
                ruleName = first.rule.name
                aiCandidate = first
            } catch AIClientError.cancelled, is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runSelectionRewrite() {
        let config = AIConfigurationStore.shared.configuration
        let key = AIKeychain.loadAPIKey()
        if !config.isConfigured || (config.preset.requiresAPIKey && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            showsAISettings = true
            return
        }
        isRewritingSelection = true
        rewrittenSelection = ""
        errorMessage = nil
        activeTask?.cancel()

        let (before, after) = selectionContext()
        let selectedStyle = rewriteStyle
        activeTask = Task {
            defer { isRewritingSelection = false }
            do {
                let output = try await AIPurifyService().rewriteSelection(
                    selectedText: selectedText,
                    contextBefore: before,
                    contextAfter: after,
                    bookName: book.name,
                    style: selectedStyle,
                    configuration: config,
                    apiKey: key
                ) { delta in
                    await MainActor.run {
                        rewrittenSelection += delta
                    }
                }
                guard !Task.isCancelled else { return }
                rewrittenSelection = output
            } catch AIClientError.cancelled, is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func selectionContext() -> (String, String) {
        guard !chapterContent.isEmpty else { return ("", "") }
        let ns = chapterContent as NSString
        if let range = selectionRange, range.location != NSNotFound, NSMaxRange(range) <= ns.length {
            let beforeStart = max(0, range.location - 120)
            let before = ns.substring(with: NSRange(location: beforeStart, length: range.location - beforeStart))
            let afterStart = NSMaxRange(range)
            let afterLength = min(120, ns.length - afterStart)
            let after = afterLength > 0 ? ns.substring(with: NSRange(location: afterStart, length: afterLength)) : ""
            return (before.trimmingCharacters(in: .whitespacesAndNewlines), after.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return ("", "")
    }

    private func attemptSaveRule() {
        if !chapterContent.isEmpty {
            let currentChapter = chapter ?? BookChapter(url: book.bookUrl, title: book.durChapterTitle ?? book.name, bookUrl: book.bookUrl, index: book.durChapterIndex)
            var draft = ReplaceRule.quickPurify(selectedText: pattern, book: book, global: global)
            draft.replacement = replacement
            draft.isRegex = isRegex
            let verified = AIPurifyService().verify(
                rule: draft,
                reason: aiCandidate?.reason ?? "",
                book: book,
                chapter: currentChapter,
                chapterContent: chapterContent
            )
            aiCandidate = verified
            if let error = verified.validationError {
                errorMessage = error
                return
            }
            if verified.isHighRisk {
                highRiskPendingSave = true
                return
            }
        }
        save()
    }

    private func save() {
        let identity = replaceRules.newRule()
        var rule = ReplaceRule.quickPurify(selectedText: pattern, book: book, global: global)
        rule.id = identity.id
        rule.sortOrder = identity.sortOrder
        if let ruleName, !ruleName.isEmpty {
            rule.name = ruleName
            rule.group = "AI 净化"
        }
        rule.replacement = replacement
        rule.isRegex = isRegex
        isSaving = true
        Task {
            defer { isSaving = false }
            guard await replaceRules.save(rule) else {
                errorMessage = replaceRules.notice?.detail ?? "请稍后重试。"
                replaceRules.notice = nil
                return
            }
            onSaved()
            dismiss()
        }
    }

    private func applyRewrittenSelection() {
        guard let onRewriteApplied else { return }
        let revised = rewrittenSelection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revised.isEmpty else { return }
        guard let spliced = AIPurifyService.spliceSelection(
            in: chapterContent,
            range: selectionRange ?? NSRange(location: NSNotFound, length: 0),
            selectedText: selectedText,
            replacement: revised
        ) else {
            errorMessage = "当前章节内容已变化，无法定位该选段。"
            return
        }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await onRewriteApplied(spliced)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct ReaderDictionaryView: UIViewControllerRepresentable {
    let term: String

    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    func updateUIViewController(_ controller: UIReferenceLibraryViewController, context: Context) {}
}

struct ReaderQuoteCardSheet: View {
    @Environment(\.dismiss) private var dismiss
    let selection: ReaderTextSelection
    let book: Book
    let chapterName: String
    @State private var image: UIImage?
    @State private var isSaving = false
    @State private var message: String?

    var body: some View {
        ReadingNavigationStack {
            Group {
                if let image {
                    ScrollView {
                        Image(uiImage: image)
                            .resizable().scaledToFit()
                            .frame(maxWidth: 440)
                            .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                            .padding(24)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel([selection.text, selection.existingBookmark?.content ?? "",
                                                  book.name, book.author, chapterName]
                                .filter { !$0.isEmpty }.joined(separator: "\n"))
                            .accessibilityIdentifier("reader.quoteCard.preview")
                    }
                    .safeAreaInset(edge: .bottom) {
                        HStack(spacing: 14) {
                            Button { save(image) } label: {
                                Label(isSaving ? "保存中" : "保存相册", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity, minHeight: 32)
                            }
                            .readingSecondaryButtonStyle()
                            .disabled(isSaving)
                            ReadingShareLink(item: image) {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity, minHeight: 32)
                            }
                            .readingProminentButtonStyle()
                        }
                        .frame(maxWidth: 440)
                        .padding()
                        .background(.regularMaterial)
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ReadingTheme.groupedCanvas)
            .navigationTitle("金句图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .task {
                if image == nil { image = renderCard() }
            }
            .alert("金句图", isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } }
            )) { Button("好") {} } message: { Text(message ?? "") }
        }
    }

    private func save(_ image: UIImage) {
        isSaving = true
        Task {
            defer { isSaving = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                message = "请在系统设置中允许小浣熊阅读添加照片。"
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
                message = "金句图已保存到相册。"
            } catch {
                message = "保存失败，\(error.localizedDescription)"
            }
        }
    }

    private func renderCard() -> UIImage {
        let ink = UIColor(red: 0.22, green: 0.17, blue: 0.13, alpha: 1)
        let sepia = UIColor(red: 0.44, green: 0.34, blue: 0.26, alpha: 1)
        let copper = UIColor(ReadingTheme.coral)
        let width: CGFloat = 360, inset: CGFloat = 34
        let column = width - 2 * inset
        let quote = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = (selection.existingBookmark?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = [book.author, chapterName].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        let size: CGFloat = quote.count <= 54 ? 24 : (quote.count <= 240 ? 20 : 17)
        let bodyFont = UIFont(name: "STSongti-SC-Regular", size: size) ?? UIFont.systemFont(ofSize: size)
        let body = CardText(quote, width: column, font: bodyFont, color: ink, spacing: 8)
        let annotation = CardText(note, width: column - 14, font: .systemFont(ofSize: 15), color: sepia, spacing: 5)
        let title = CardText("《\(book.name)》", width: column,
                             font: .systemFont(ofSize: 16, weight: .semibold), color: ink)
        let detail = CardText(caption, width: column, font: .systemFont(ofSize: 13), color: sepia)
        let contentHeight = body.height + (note.isEmpty ? 0 : annotation.height + 22)
        let footerHeight = title.height + detail.height + 65
        let height = max(448, 88 + contentHeight + 68 + footerHeight)
        let start = (height - footerHeight - contentHeight) / 2 + 10
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        // Keep long excerpts within the same bitmap budget as a portrait photo.
        format.scale = min(3, 9_000 / height)
        return UIGraphicsImageRenderer(bounds: canvas, format: format).image { context in
            UIColor(ReadingTheme.paper).setFill()
            context.fill(canvas)
            let cream = UIColor.white.withAlphaComponent(0.54)
            let tint = copper.withAlphaComponent(0.07)
            if let wash = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [cream.cgColor, tint.cgColor] as CFArray, locations: nil) {
                context.cgContext.drawLinearGradient(wash, start: .zero, end: CGPoint(x: width, y: height), options: [])
            }
            let marks: [NSAttributedString.Key: Any] = [
                .font: UIFont(name: "Georgia-Bold", size: 62) ?? .boldSystemFont(ofSize: 62),
                .foregroundColor: copper
            ]
            ("“" as NSString).draw(at: CGPoint(x: inset - 3, y: 22), withAttributes: marks)
            ("小浣熊阅读" as NSString).draw(at: CGPoint(x: width - inset - 65, y: 37), withAttributes: [
                .font: UIFont.systemFont(ofSize: 11, weight: .medium), .kern: 2, .foregroundColor: sepia
            ])
            body.draw(x: inset, y: start)
            if !note.isEmpty {
                let noteY = start + body.height + 22
                let bar = CGRect(x: inset, y: noteY, width: 3, height: annotation.height)
                (selection.existingBookmark?.highlightColor?.uiColor ?? copper).setFill()
                UIBezierPath(roundedRect: bar, cornerRadius: 1.5).fill()
                annotation.draw(x: inset + 14, y: noteY)
            }
            let footerY = height - footerHeight
            ("”" as NSString).draw(at: CGPoint(x: width - inset - 35, y: footerY - 49), withAttributes: marks)
            copper.withAlphaComponent(0.4).setFill()
            context.fill(CGRect(x: inset, y: footerY, width: column, height: 0.6))
            title.draw(x: inset, y: footerY + 18)
            detail.draw(x: inset + 7, y: footerY + 26 + title.height)
        }
    }

    private struct CardText {
        let text: NSAttributedString
        let width: CGFloat
        let height: CGFloat

        init(_ value: String, width: CGFloat, font: UIFont, color: UIColor, spacing: CGFloat = 3) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = spacing
            text = NSAttributedString(string: value, attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph
            ])
            self.width = width
            let limit = CGSize(width: width, height: .greatestFiniteMagnitude)
            height = ceil(text.boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
        }

        func draw(x: CGFloat, y: CGFloat) {
            text.draw(with: CGRect(x: x, y: y, width: width, height: height),
                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
    }
}
