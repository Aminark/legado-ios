import SwiftUI

struct BookDetailView: View {
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(ChineseConverterMode.preferenceKey) private var chineseConverterType = ChineseConverterMode.off
    @StateObject private var model: BookDetailViewModel
    @State private var showsSourceSwitch = false
    @State private var showsPixivLogin = false
    @State private var showsSourceLogin = false
    @State private var showsRemoveConfirmation = false
    @State private var editingRemark: Book?
    @State private var showsTableOfContents = false
    @State private var warmedReader: ReaderViewModel?
    @State private var openedReader: ReaderViewModel?
    @State private var opening: Task<Void, Never>?
    @State private var saveErrorMessage: String?

    init(searchBook: SearchBook, source: BookSource) {
        _model = StateObject(wrappedValue: BookDetailViewModel(searchBook: searchBook, source: source))
    }

    init(book: Book, source: BookSource) {
        _model = StateObject(wrappedValue: BookDetailViewModel(book: book, source: source))
    }

    init(demoBook: Book, source: BookSource, chapters: [BookChapter]) {
        _model = StateObject(wrappedValue: BookDetailViewModel(demoBook: demoBook, source: source, chapters: chapters))
    }

    var body: some View {
        let shelfBook = library.books.first { $0.bookUrl == model.book.bookUrl }
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                hero
                Divider()
                if let shelfBook, let remark = shelfBook.displayRemark {
                    BookRemarkCard(remark: remark) { editingRemark = shelfBook }
                }
                if let intro = model.introContent {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("简介").font(.headline)
                        BookIntroView(content: intro, bookURL: model.book.bookUrl)
                    }
                    Divider()
                }
                chapterCard
                if model.cacheTotal > 0 { cacheProgressCard }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 30)
        }
        .background(ReadingTheme.canvas)
        .navigationTitle("书籍详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let shelfBook {
                        Button("书籍备注", systemImage: "note.text") { editingRemark = shelfBook }
                            .accessibilityIdentifier("bookDetail.editRemark")
                    }
                    Button("换源", systemImage: "arrow.triangle.2.circlepath") { showsSourceSwitch = true }
                        .disabled(sourceLibrary.sources.filter(\.enabled).count < 2)
                    Button("允许更新", systemImage: model.book.canUpdate ? "checkmark" : "circle") {
                        Task {
                            await library.toggleCanUpdate(for: model.book)
                            if let stored = library.books.first(where: { $0.bookUrl == model.book.bookUrl }) {
                                model.restoreUserSettings(from: stored)
                            }
                        }
                    }
                    .disabled(!library.contains(model.book))
                    Button("刷新", systemImage: "arrow.clockwise") {
                        Task { await model.load(in: library, sources: sourceLibrary.sources, forceRefresh: true) }
                    }
                    if PixivDiscoveryWebsite(source: model.source) != nil {
                        Button("登录 Pixiv", systemImage: "key.fill") { showsPixivLogin = true }
                    } else if model.source.offersLogin {
                        Button("登录", systemImage: "key.fill") { showsSourceLogin = true }
                    }
                    ReadingShareLink(item: model.book.bookUrl) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button("缓存接下来 10 章", systemImage: "arrow.down.circle") { model.cacheNextTen() }
                        .disabled(model.chapters.isEmpty || model.isCaching)
                    Button("缓存剩余章节", systemImage: "square.and.arrow.down.on.square") { model.cacheRemaining() }
                        .disabled(model.chapters.isEmpty || model.isCaching)
                    if model.isCaching {
                        Divider()
                        Button("停止缓存", systemImage: "stop.circle", role: .destructive) { model.cancelCaching() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("书籍操作")
            }
        }
        .task { await model.load(in: library, sources: sourceLibrary.sources) }
        .onAppear {
            if model.state != .idle { refreshAfterReading() }
        }
        .onChange(of: openedReader != nil) { isOpen in
            if !isOpen { refreshAfterReading() }
        }
        .task(id: model.chapters.isEmpty ? nil : model.book) {
            warmedReader = nil
            guard !model.chapters.isEmpty, !ProcessInfo.processInfo.arguments.contains("-uiDemo") else { return }
            let reader = await ReaderViewModel.cachedOpening(book: model.book, chapters: model.chapters, source: model.source,
                                                             rules: replaceRules.rules, speculative: true)
            if !Task.isCancelled, reader.hasLoadedCurrentChapter { warmedReader = reader }
        }
        .onDisappear { opening?.cancel(); warmedReader = nil }
        .readingNavigationDestination(isPresented: Binding(
            get: { openedReader != nil }, set: { if !$0 { openedReader = nil } }
        )) {
            if let openedReader { ReaderView(prepared: openedReader, onFinish: readerDidFinish) }
        }
        .readingNavigationDestination(isPresented: $showsSourceLogin) {
            SourceLoginView(source: model.source)
        }
        .sheet(item: $editingRemark) { book in BookRemarkEditor(book: book) }
        .onChange(of: shelfBook?.remark) { _ in
            if let shelfBook { model.restoreUserSettings(from: shelfBook) }
        }
        .sheet(isPresented: $showsSourceSwitch) {
            ReadingNavigationStack {
                SourceSwitchView(book: model.book, sources: sourceLibrary.sources, suggestion: model.suggestedSource) { report, source in
                    let oldURL = model.book.bookUrl
                    if library.contains(model.book) {
                        guard await library.commitSourceSwitch(oldBookURL: oldURL, report: report) else { return false }
                    }
                    model.applySourceSwitch(report, source: source)
                    return true
                }
            }
        }
        .fullScreenCover(isPresented: $showsTableOfContents, onDismiss: refreshAfterReading) {
            BookTableOfContentsView(book: model.book, chapters: model.chapters, source: model.source, readerDidFinish: readerDidFinish)
        }
        .sheet(isPresented: $showsPixivLogin) {
            if let site = PixivDiscoveryWebsite(source: model.source) {
                ReadingWebBrowser(url: site.login(), close: { showsPixivLogin = false }).ignoresSafeArea()
            }
        }
        .confirmationDialog("从书架移除《\(model.book.name)》？", isPresented: $showsRemoveConfirmation) {
            Button("移出书架", role: .destructive) {
                Task { await library.remove(bookURL: model.book.bookUrl) }
            }
            Button("取消", role: .cancel) { }
        }
        .alert("无法加入书架", isPresented: Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )) {
            Button("好") { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
    }

    private var cacheProgressCard: some View {
        ReadingCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Group {
                        if model.isCaching {
                            Label("正在缓存章节", systemImage: "arrow.down.circle.fill")
                        } else if model.cacheFailed > 0 {
                            Label(model.cacheCompleted == 0 ? "章节缓存失败" : "部分章节缓存失败", systemImage: "exclamationmark.triangle.fill")
                        } else {
                            Label("章节缓存完成", systemImage: "checkmark.circle.fill")
                        }
                    }
                        .font(.headline)
                    Spacer()
                    Text("\(model.cacheCompleted)/\(model.cacheTotal)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: Double(model.cacheCompleted), total: Double(max(model.cacheTotal, 1)))
                    .tint(ReadingTheme.accent)
                if model.cacheFailed > 0 {
                    Text("\(model.cacheFailed) 章未能缓存，可稍后重新缓存。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.isCaching {
                    Button("停止缓存", role: .destructive) { model.cancelCaching() }
                        .font(.subheadline)
                }
            }
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 18) {
                BookCoverArtwork(
                    title: model.book.name,
                    author: model.book.author,
                    remoteURL: model.book.displayCoverURL, source: model.source, bookURL: model.book.bookUrl,
                    width: 88,
                    height: 126
                )
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.book.name).font(.title2.weight(.semibold)).lineLimit(3)
                    Text(model.book.author.isEmpty ? "未知作者" : model.book.author)
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let kind = model.book.kind, !kind.isEmpty {
                        Text(kind).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(model.source.bookSourceName)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if let latest = model.book.latestChapterTitle, !latest.isEmpty {
                Text("更新至 \(ChineseScriptConverter().convert(latest, mode: chineseConverterType))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 12) { readingActions }
                } else {
                    HStack(spacing: 12) { readingActions }
                }
            }
            .controlSize(.large)
        }
        .padding(.top, 16)
    }

    @ViewBuilder
    private var readingActions: some View {
        Group {
            if ProcessInfo.processInfo.arguments.contains("-uiDemo") {
                NavigationLink {
                    ReaderView(demoBook: model.book, chapters: model.chapters, initialIndex: model.book.durChapterIndex,
                               content: DemoContent.readerText, onFinish: readerDidFinish)
                } label: { readingLabel }
            } else {
                Button(action: openReader) { readingLabel }
            }
        }
        .readingProminentButtonStyle()
        .disabled(model.chapters.isEmpty)
        Button {
            if library.contains(model.book) {
                showsRemoveConfirmation = true
            } else {
                Task { await saveCurrentBook() }
            }
        } label: {
            Label(
                library.contains(model.book) ? "已在书架" : "加入书架",
                systemImage: library.contains(model.book) ? "checkmark" : "plus"
            )
            .font(.subheadline)
            .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 28)
        }
        .readingSecondaryButtonStyle()
    }

    private var readingLabel: some View {
        Group {
            if model.book.type == 1 || model.source.bookSourceType == 1 {
                Label(model.book.hasStartedReading ? "继续听书" : "开始听书", systemImage: "headphones")
            } else {
                Text(model.book.durChapterIndex > 0 || model.book.durChapterPos > 0 ? "继续阅读" : "开始阅读")
            }
        }
        .font(.body.weight(.medium))
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    private func openReader() {
        opening?.cancel()
        opening = Task {
            let reader = await ReaderViewModel.cachedOpening(book: model.book, chapters: model.chapters, source: model.source,
                                                             rules: replaceRules.rules, reusing: warmedReader)
            guard !Task.isCancelled else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = reader.hasLoadedCurrentChapter
            withTransaction(transaction) { openedReader = reader }
        }
    }

    private func saveCurrentBook() async {
        let saved = await library.addOrUpdate(model.book, chapters: model.chapters)
        if saved, let stored = library.books.first(where: { $0.bookUrl == model.book.bookUrl }) {
            model.restoreReadingProgress(from: stored)
        } else if !saved {
            saveErrorMessage = library.errorMessage ?? "无法加入书架，请稍后重试。"
            library.clearError()
        }
    }

    private func refreshAfterReading() {
        Task { await model.load(in: library, sources: sourceLibrary.sources) }
    }

    private var readerDidFinish: @MainActor (ReaderViewModel) -> Void {
        let original = model.book
        return { [model, library] reader in
            model.readerDidFinish(reader, openedFrom: original, in: library)
        }
    }

    private var chapterCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("目录").font(.headline)
                Spacer()
                Text("\(model.chapters.count) 章").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.bottom, 12)
            if model.state == .loading || model.state == .idle {
                HStack { Spacer(); ProgressView("正在解析目录…"); Spacer() }.padding(.vertical, 28)
            } else if model.state == .findingSource {
                HStack { Spacer(); ProgressView("当前源不可用，正在自动寻找可用源…"); Spacer() }
                    .padding(.vertical, 28)
            } else if let suggestion = model.suggestedSource {
                Text("当前目录不可用，已在「\(suggestion.source.bookSourceName)」找到可读章节。")
                    .foregroundStyle(.secondary)
                Button("预览并换源") { showsSourceSwitch = true }
                    .padding(.vertical, 12)
            } else if model.state == .failed {
                ReadingUnavailableView(
                    "没有找到可用目录",
                    systemImage: "exclamationmark.arrow.triangle.2.circlepath",
                    description: Text("已自动尝试其他可搜索书源，可稍后刷新重试或手动换源。")
                )
                .padding(.vertical, 12)
            } else {
                ForEach(Array(model.chapters.lazy.filter { !$0.isVolume }.prefix(8).enumerated()), id: \.element.id) { offset, chapter in
                    if offset > 0 { Divider() }
                    NavigationLink {
                        ReaderView(
                            book: model.book,
                            chapters: model.chapters,
                            initialIndex: chapter.index,
                            source: model.source,
                            onFinish: readerDidFinish
                        )
                    } label: {
                        HStack(spacing: 12) {
                            Text(String(format: "%02d", offset + 1))
                                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 28)
                            Text(ChineseScriptConverter().convert(chapter.title, mode: chineseConverterType))
                                .font(.subheadline).foregroundStyle(.primary).lineLimit(2)
                            Spacer()
                            if chapter.isVip { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.orange) }
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.plain)
                }
                if model.chapters.count > 8 {
                    Divider()
                    Button {
                        showsTableOfContents = true
                    } label: {
                        Label("查看全部目录", systemImage: "list.bullet")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                }
            }
        }
    }
}

struct BookRemarkCard: View {
    let remark: String
    let edit: () -> Void

    var body: some View {
        Button(action: edit) {
            ReadingSoftCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "note.text").foregroundStyle(ReadingTheme.coral)
                        Text("书籍备注").font(.subheadline.weight(.semibold))
                        Spacer()
                        Image(systemName: "pencil").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("书籍备注")
                    Text(remark).font(.subheadline).lineSpacing(4)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(ReadingTheme.ink)
                .padding(18)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("编辑备注")
        .accessibilityIdentifier("bookDetail.remark")
    }
}

struct BookRemarkEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    let book: Book
    @State private var draft: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(book: Book) {
        self.book = book
        _draft = State(initialValue: book.displayRemark ?? "")
    }

    var body: some View {
        ReadingNavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Text(book.name).font(.headline).lineLimit(2)
                    Spacer()
                    Button("清空", role: .destructive) { draft = "" }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                        .disabled(draft.isEmpty)
                        .accessibilityIdentifier("bookRemark.clear")
                }
                ReadingSoftCard {
                    TextEditor(text: $draft)
                        .readingScrollContentBackgroundHidden()
                        .overlay(alignment: .topLeading) {
                            if draft.isEmpty {
                                Text("写下读书感想或下次想看的章节…")
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5).padding(.vertical, 8)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(12)
                        .accessibilityLabel("备注内容")
                        .accessibilityIdentifier("bookRemark.text")
                }
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
            .background(ReadingTheme.canvas)
            .navigationTitle("书籍备注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存", action: save)
                        .accessibilityIdentifier("bookRemark.save")
                }
            }
            .disabled(isSaving)
        }
        .readingPresentationDetents([.medium, .large])
        .interactiveDismissDisabled(isSaving)
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            if await library.updateRemark(draft, for: book) {
                dismiss()
            } else {
                errorMessage = library.errorMessage ?? "书架中的书籍已变更，请重新打开后再试。"
                library.clearError()
            }
        }
    }
}

struct BookDetailChapterList<ChapterRow: View>: View {
    private struct DirectoryInput: Equatable {
        let chapters: [BookChapter]
        let mode: ChineseConverterMode
    }

    @AppStorage(ChineseConverterMode.preferenceKey) private var chineseConverterType = ChineseConverterMode.off
    let chapters: [BookChapter]
    let search: String
    let descending: Bool
    let progress: Book?
    let chapterRow: (BookChapter, String, Int) -> ChapterRow
    @State private var loaded: (input: DirectoryInput, directory: ReaderChapterDirectory)?

    var body: some View {
        let input = DirectoryInput(chapters: chapters, mode: chineseConverterType)
        // Keep active NavigationLinks mounted while a new display mode is being prepared.
        let directory = loaded?.input.chapters == chapters ? loaded?.directory : nil
        List(directory?.rows(matching: search, descending: descending) ?? []) { row in
            if let number = row.number {
                chapterRow(chapters[row.id], row.title, number)
            } else {
                Text(row.title).font(.headline).foregroundStyle(ReadingTheme.accent)
            }
        }
        .overlay { if directory == nil { ProgressView("正在读取目录…") } }
        .task(id: input) {
            guard loaded?.input != input else { return }
            let value = await ReaderViewModel.openingDirectory(input.chapters, chineseConverterMode: input.mode)
            if !Task.isCancelled { loaded = (input, value) }
        }
        .safeAreaInset(edge: .bottom) {
            if let book = progress, let directory {
                HStack {
                    Text(book.durChapterTitle.map { ChineseScriptConverter().convert($0, mode: chineseConverterType) } ?? "尚未阅读")
                        .lineLimit(1)
                    Spacer()
                    let number = directory.readableIndices.prefix { $0 <= book.durChapterIndex }.count
                    Text("\(number)/\(directory.readableIndices.count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.bar)
            }
        }
    }
}

private struct BookTableOfContentsView: View {
    @Environment(\.dismiss) private var dismiss
    let book: Book
    let chapters: [BookChapter]
    let source: BookSource
    let readerDidFinish: @MainActor (ReaderViewModel) -> Void
    @State private var searchText = ""
    @State private var descending = false
    @State private var selectedChapter: BookChapter?

    var body: some View {
        let configuration = source.chapterConfiguration
        ReadingNavigationStack {
            BookDetailChapterList(chapters: chapters, search: searchText, descending: descending, progress: book) { chapter, title, number in
                Button { selectedChapter = chapter } label: {
                    HStack(spacing: 12) {
                        Text("\(number)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 36, alignment: .trailing)
                        Text(title).lineLimit(2)
                            .foregroundStyle(chapter.index == book.durChapterIndex ? ReadingTheme.accent : .primary)
                        if chapter.isVip { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.orange) }
                        Spacer()
                        ChapterAvailabilityIcon(bookURL: book.bookUrl, chapterURL: chapter.url, sourceID: source.id, configuration: configuration)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .readingNavigationDestination(isPresented: Binding(
                get: { selectedChapter != nil }, set: { if !$0 { selectedChapter = nil } }
            )) {
                if let chapter = selectedChapter {
                    ReaderView(book: book, chapters: chapters, initialIndex: chapter.index, source: source, onFinish: readerDidFinish)
                }
            }
            .searchable(text: $searchText, prompt: "搜索目录")
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(descending ? "正序" : "倒序", systemImage: "arrow.up.arrow.down") {
                        descending.toggle()
                    }
                }
            }
        }
    }
}
