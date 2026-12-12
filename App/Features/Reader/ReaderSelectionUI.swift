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
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    let book: Book
    let onSaved: () -> Void
    @State private var pattern: String
    @State private var replacement = ""
    @State private var global = false
    @State private var isRegex = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(selectedText: String, book: Book, onSaved: @escaping () -> Void) {
        self.book = book
        self.onSaved = onSaved
        _pattern = State(initialValue: selectedText)
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("匹配内容") {
                    field("匹配内容", text: $pattern)
                    Toggle("使用正则表达式", isOn: $isRegex)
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
            .disabled(isSaving)
            .readingScrollDismissesKeyboard()
            .navigationTitle("一键净化")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(isSaving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中" : "保存", action: save).disabled(isSaving || pattern.isEmpty)
                }
            }
            .alert("净化规则未保存", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) { Button("好") {} } message: { Text(errorMessage ?? "") }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextEditor(text: text)
            .frame(minHeight: 80)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .accessibilityLabel(title)
    }

    private func save() {
        let identity = replaceRules.newRule()
        var rule = ReplaceRule.quickPurify(selectedText: pattern, book: book, global: global)
        rule.id = identity.id
        rule.sortOrder = identity.sortOrder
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
