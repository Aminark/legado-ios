import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

struct ReaderParagraph: Identifiable, Equatable {
    let id: Int
    let text: String
}

/// Row IDs are offsets in the current source's chapter array. Volume headings
/// have rows, but do not occupy a stop on the chapter slider.
struct ReaderChapterDirectory: Sendable {
    struct Row: Identifiable, Sendable {
        let id: Int
        let title: String
        let originalTitle: String
        let number: Int?
        let chapterURL: String
    }

    let rows: [Row]
    let readableIndices: [Int]
    let chineseConverterMode: ChineseConverterMode

    init(_ chapters: [BookChapter], chineseConverterMode: ChineseConverterMode = .off) {
        self.chineseConverterMode = chineseConverterMode
        let converter = ChineseScriptConverter()
        var indices: [Int] = []
        rows = chapters.enumerated().map { index, chapter in
            if !chapter.isVolume { indices.append(index) }
            return Row(id: index, title: converter.convert(chapter.title, mode: chineseConverterMode),
                       originalTitle: chapter.title, number: chapter.isVolume ? nil : indices.count, chapterURL: chapter.url)
        }
        readableIndices = indices
    }

    private struct Query {
        let text: String
        let converted: String
        let number: Int?

        init(_ text: String, mode: ChineseConverterMode) {
            self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            converted = ChineseScriptConverter().convert(self.text, mode: mode)
            number = Int(self.text)
        }

        func matches(title: String, original: String) -> Bool {
            title.localizedCaseInsensitiveContains(text)
                || (original != title && original.localizedCaseInsensitiveContains(text))
                || (converted != text && title.localizedCaseInsensitiveContains(converted))
        }

        func matches(_ row: Row) -> Bool {
            (number != nil && row.number == number) || matches(title: row.title, original: row.originalTitle)
        }
    }

    func rows(matching search: String, descending: Bool) -> [Row] {
        let query = Query(search, mode: chineseConverterMode)
        let matches = query.text.isEmpty ? rows : rows.filter(query.matches)
        return descending ? Array(matches.reversed()) : matches
    }
}

extension ReaderChapterDirectory {
    struct Hierarchy: Sendable {
        struct Row: Identifiable, Sendable {
            let id: Int
            let title: String
            fileprivate let originalTitle: String
            let chapter: ReaderChapterDirectory.Row?
            let depth: Int
            var hasChildren: Bool { !children.isEmpty }
            fileprivate let parent: Int?
            fileprivate var children: [Int] = []
        }

        fileprivate let navigation: [EPUBNavigationEntry]
        private let chineseConverterMode: ChineseConverterMode
        private var nodes: [Row] = []
        private var roots: [Int] = []
        private var firstNodeForChapter: [Int: Int] = [:]
        private var expandedRows: [Row] = []

        init?(directory: ReaderChapterDirectory, navigation: [EPUBNavigationEntry]) {
            guard navigation.contains(where: { !$0.children.isEmpty }) else { return nil }
            self.navigation = navigation
            chineseConverterMode = directory.chineseConverterMode
            let converter = ChineseScriptConverter()
            let chapters = Dictionary(directory.rows.map { ($0.chapterURL, $0) }, uniquingKeysWith: { first, _ in first })
            func append(_ entry: EPUBNavigationEntry, parent: Int?) -> Int? {
                let chapter = entry.chapterURL.flatMap { chapters[$0] }
                let id = nodes.count
                let original = entry.title.isEmpty ? chapter?.originalTitle ?? "未命名章节" : entry.title
                nodes.append(Row(id: id, title: converter.convert(original, mode: chineseConverterMode), originalTitle: original,
                                 chapter: chapter, depth: parent.map { nodes[$0].depth + 1 } ?? 0, parent: parent))
                if let chapter, firstNodeForChapter[chapter.id] == nil { firstNodeForChapter[chapter.id] = id }
                let children = entry.children.compactMap { append($0, parent: id) }
                if chapter == nil && children.isEmpty {
                    nodes.removeLast()
                    return nil
                }
                nodes[id].children = children
                return id
            }
            roots = navigation.compactMap { append($0, parent: nil) }
            guard nodes.contains(where: \.hasChildren) else { return nil }

            // The spine can contain an introduction, an unlisted document, or text
            // before the first navigation anchor. Insert each run between its spine
            // neighbors, inside their shared group when both belong to one.
            var missing: [ReaderChapterDirectory.Row] = []
            var previous: Int?
            var insertBefore: [Int: [Int]] = [:]
            for row in directory.rows {
                guard let next = firstNodeForChapter[row.id] else { missing.append(row); continue }
                if !missing.isEmpty {
                    var anchor = next
                    let preceding = previous.map { ancestorIDs(of: $0).union([$0]) } ?? []
                    while let parent = nodes[anchor].parent, !preceding.contains(parent) { anchor = parent }
                    insertBefore[anchor, default: []] += appendMissing(missing, parent: nodes[anchor].parent)
                    missing.removeAll(keepingCapacity: true)
                }
                previous = next
            }
            if !insertBefore.isEmpty {
                func insertingMissing(in siblings: [Int]) -> [Int] {
                    siblings.flatMap { (insertBefore[$0] ?? []) + [$0] }
                }
                roots = insertingMissing(in: roots)
                for id in nodes.indices where !nodes[id].children.isEmpty {
                    nodes[id].children = insertingMissing(in: nodes[id].children)
                }
            }
            let trailing = appendMissing(missing, parent: nil)
            roots.append(contentsOf: trailing)
            expandedRows = insertBefore.isEmpty ? nodes : orderedRows(descending: false, collapsed: [], matches: nil)
        }

        private mutating func appendMissing(_ chapters: [ReaderChapterDirectory.Row], parent: Int?) -> [Int] {
            chapters.map { chapter in
                let id = nodes.count
                nodes.append(Row(id: id, title: chapter.title, originalTitle: chapter.originalTitle, chapter: chapter,
                                 depth: parent.map { nodes[$0].depth + 1 } ?? 0, parent: parent))
                firstNodeForChapter[chapter.id] = id
                return id
            }
        }

        func rows(matching search: String, descending: Bool, collapsed: Set<Int>) -> [Row] {
            let query = Query(search, mode: chineseConverterMode)
            if query.text.isEmpty {
                if !descending, collapsed.isEmpty { return expandedRows }
                return orderedRows(descending: descending, collapsed: collapsed, matches: nil)
            }
            var matches: Set<Int> = []
            for node in nodes where query.matches(title: node.title, original: node.originalTitle)
                || node.chapter.map(query.matches) == true {
                var current: Int? = node.id
                while let id = current, matches.insert(id).inserted { current = nodes[id].parent }
            }
            return orderedRows(descending: descending, collapsed: [], matches: matches)
        }

        private func orderedRows(descending: Bool, collapsed: Set<Int>, matches: Set<Int>?) -> [Row] {
            var result: [Row] = []
            func visit(_ siblings: [Int]) {
                for offset in siblings.indices {
                    let id = siblings[descending ? siblings.count - 1 - offset : offset]
                    if let matches, !matches.contains(id) { continue }
                    let node = nodes[id]
                    result.append(node)
                    if !collapsed.contains(id) { visit(node.children) }
                }
            }
            visit(roots)
            return result
        }

        func visibleID(for chapterIndex: Int, collapsed: Set<Int>) -> Int? {
            guard var visible = firstNodeForChapter[chapterIndex] else { return nil }
            var parent = nodes[visible].parent
            while let id = parent {
                if collapsed.contains(id) { visible = id }
                parent = nodes[id].parent
            }
            return visible
        }

        func ancestors(for chapterIndex: Int) -> Set<Int> {
            firstNodeForChapter[chapterIndex].map(ancestorIDs(of:)) ?? []
        }

        private func ancestorIDs(of node: Int) -> Set<Int> {
            var result: Set<Int> = []
            var parent = nodes[node].parent
            while let id = parent { result.insert(id); parent = nodes[id].parent }
            return result
        }
    }
}

/// Keep the source text with its window. Script conversion and replacement rules
/// can both lose information, so switching modes must always start here.
struct ReaderChapterInput: Sendable, Equatable {
    let title: String
    let content: String
    let diagnostics: [RuleDiagnostic]
    let editedByAI: Bool

    init(_ report: ChapterContentReport, chapter: BookChapter, editedByAI: Bool = false) {
        title = report.title ?? chapter.title
        content = report.content
        diagnostics = report.diagnostics
        self.editedByAI = editedByAI
    }
}

struct ReaderScrollChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    let content: String
    var error: String? = nil
    var hasComments = false
    var changes: [RuleChangePreview] = []
    var original: ReaderChapterInput?
}

struct ReaderChapterCommentsTarget: Identifiable {
    let book: Book
    let chapter: BookChapter
    let source: BookSource
    let official: OfficialCommentChapter?

    var id: String { "\(source.id)\u{0}\(chapter.id)\u{0}\(chapter.index)" }
}

struct ReaderChapterCommentPages {
    private(set) var comments: [ChapterComment] = []
    private(set) var nextPageURL: URL?
    private var receivedFirstPage = false
    private var seenIDs: Set<String> = []
    private var visited: Set<URL> = []

    mutating func append(_ page: ChapterCommentPage, requestedURL: URL?) {
        if let requestedURL {
            guard receivedFirstPage, nextPageURL == requestedURL, visited.insert(requestedURL).inserted else { return }
        } else {
            guard !receivedFirstPage else { return }
            receivedFirstPage = true
        }
        for comment in page.comments where seenIDs.insert(comment.id).inserted {
            comments.append(comment)
        }
        nextPageURL = page.nextPageURL.flatMap { visited.contains($0) ? nil : $0 }
    }
}

enum ReaderPositionResolver {
    static func renderedLocation(position: Int, prefixLength: Int, renderedLength: Int) -> Int {
        let lastLocation = max(renderedLength, 1) - 1
        let prefix = min(max(prefixLength, 0), lastLocation)
        return prefix + min(max(position, 0), lastLocation - prefix)
    }
}

struct ReaderProgressSyncLifecycle {
    private var wasBackgrounded = false

    mutating func shouldCheck(on phase: ScenePhase, hasConflict: Bool, isBusy: Bool) -> Bool {
        switch phase {
        case .background:
            guard !wasBackgrounded else { return false }
            wasBackgrounded = true
            return !hasConflict
        case .active:
            defer { wasBackgrounded = false }
            return wasBackgrounded && !hasConflict && !isBusy
        default:
            return false
        }
    }
}

@MainActor
final class ReaderViewModel: ObservableObject {
    private static var preferredChineseConverterMode: ChineseConverterMode {
        .init(rawPreference: UserDefaults.standard.integer(forKey: ChineseConverterMode.preferenceKey))
    }

    @Published private(set) var chineseConverterMode: ChineseConverterMode
    @Published private(set) var isLoading = false
    @Published private(set) var isWaitingForSource = false
    @Published private(set) var title: String
    @Published private(set) var content = "" {
        didSet {
            cachedParagraphs = nil
            updateImageBlocks()
        }
    }
    @Published private(set) var imageBlocks: [ChapterContentBlock] = []
    @Published private(set) var changePreviews: [RuleChangePreview] = []
    private var previousChanges: [RuleChangePreview] = []
    private var continuationChanges: [RuleChangePreview] = []
    private var currentOriginal: ReaderChapterInput? {
        didSet { hasAIModifiedContent = currentOriginal?.editedByAI == true }
    }
    private var previousOriginal: ReaderChapterInput?
    private var continuationOriginal: ReaderChapterInput?
    private(set) var hasImageContent = false
    var imageSource: BookSource { source ?? BookSource(bookSourceUrl: book.origin, bookSourceName: book.originName) }

    private func updateImageBlocks() {
        hasImageContent = false
        guard !isOfflineCopy else { imageBlocks = []; return }
        let isComicBook = source?.bookSourceType == 2 || book.type == 2
        let allowBareURLs = isComicBook || source?.ruleContent?.imageStyle?.uppercased() == "FULL"
        guard allowBareURLs || content.range(of: "<img", options: .caseInsensitive) != nil
                || content.range(of: "<mip-img", options: .caseInsensitive) != nil
                || content.contains("://") else {
            imageBlocks = []
            return
        }
        let baseURL = currentChapter.flatMap { URL(string: $0.baseUrl.isEmpty ? $0.url : $0.baseUrl) }
        imageBlocks = ChapterImageParser().blocks(in: content,
            baseURL: baseURL,
            allowBareURLs: allowBareURLs)
        let hasPictures = imageBlocks.contains { if case .image = $0.content { return true }; return false }
        let hasProse = imageBlocks.contains { if case .text = $0.content { return true }; return false }
        let imageStyle = source?.ruleContent?.imageStyle?.uppercased()
        let mixedText = !isComicBook && hasProse && hasPictures &&
            (imageStyle != "FULL" || ChapterInlineMedia(content, baseURL: baseURL).items.contains(where: \.isCard))
        hasImageContent = hasPictures && !mixedText
    }
    @Published private(set) var diagnostics: [RuleDiagnostic] = []
    @Published private(set) var currentIndex: Int
    @Published private(set) var chapterLoadGeneration = 0
    private(set) var displayedChapterGeneration = 0
    private var cachedParagraphs: [ReaderParagraph]?
    var paragraphs: [ReaderParagraph] {
        if let cachedParagraphs { return cachedParagraphs }
        let result = Self.makeParagraphs(content)
        cachedParagraphs = result
        return result
    }

    /// Keep segment indices aligned with the reader and the previous/next controls.
    /// Only the starting paragraph is shortened, using source offsets before removing inline images.
    func speechText(from position: Int) -> (text: String, segment: Int) {
        Self.speechText(content, paragraphs: paragraphs, from: position)
    }

    static func speechText(_ content: String, paragraphs: [ReaderParagraph]? = nil, from position: Int) -> (text: String, segment: Int) {
        let lines = paragraphs ?? makeParagraphs(content)
        var start = lines.lastIndex { $0.id <= position } ?? 0
        var values = lines.map(\.text)
        let body = content as NSString
        if lines.indices.contains(start), position > lines[start].id, position < body.length {
            let offset = body.rangeOfComposedCharacterSequence(at: position).location
            let remaining = NSRange(location: offset, length: body.length - offset)
            let newline = body.rangeOfCharacter(from: .newlines, options: [], range: remaining)
            let end = newline.location == NSNotFound ? body.length : newline.location
            let range = NSRange(location: offset, length: end - offset)
            let tail = ChapterInlineMedia(content).textForReading(body, range: range)
            if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                values[start] = tail
            } else if lines.indices.contains(start + 1) {
                start += 1
            } else {
                return ("", 0)
            }
        } else if position >= body.length, body.length > 0 {
            return ("", 0)
        }
        return (values.joined(separator: "\n"), start)
    }
    @Published private(set) var requestedPosition: Int
    @Published private(set) var loadedFromCache = false
    @Published private(set) var hasAIModifiedContent = false
    @Published private(set) var hasLoadedCurrentChapter = false {
        didSet {
            // A retry or a new visible scroll chapter can replace the content
            // without changing chapterLoadGeneration.
            resetChapterLookup()
            if !hasLoadedCurrentChapter {
                currentOriginal = nil
                if !changePreviews.isEmpty { changePreviews = [] }
            }
        }
    }
    @Published private(set) var previousTitle = ""
    @Published private(set) var previousContent = ""
    @Published private(set) var continuationTitle = ""
    @Published private(set) var continuationContent = ""
    @Published private(set) var isPreviousWindowReady = false
    @Published private(set) var isContinuationWindowReady = false
    @Published private(set) var scrollChapters: [ReaderScrollChapter] = []
    @Published private(set) var scrollRevision = 0
    @Published private(set) var isLoadingScrollAhead = false
    @Published private(set) var isLoadingScrollBehind = false

    @Published private(set) var book: Book
    private(set) var chapters: [BookChapter] {
        didSet {
            directory = ReaderChapterDirectory(chapters, chineseConverterMode: chineseConverterMode)
            hierarchyTask?.cancel()
            hierarchyTask = nil
            if epubHierarchy != nil { epubHierarchy = nil }
        }
    }
    private(set) lazy var directory = ReaderChapterDirectory(chapters, chineseConverterMode: chineseConverterMode)
    @Published private(set) var epubHierarchy: ReaderChapterDirectory.Hierarchy?
    private var hierarchyTask: Task<ReaderChapterDirectory.Hierarchy?, Error>?

    func prepareEPUBHierarchy() async {
        guard book.origin == "local", URL(string: book.bookUrl)?.pathExtension.lowercased() == "epub",
              epubHierarchy == nil, !Task.isCancelled else { return }
        if hierarchyTask == nil {
            hierarchyTask = Task.detached(priority: .utility) { [book, localService, directory] in
                try Task.checkCancellation()
                let entries = try localService.epubNavigation(book: book)
                try Task.checkCancellation()
                return ReaderChapterDirectory.Hierarchy(directory: directory, navigation: entries)
            }
        }
        guard let task = hierarchyTask else { return }
        do {
            guard let hierarchy = try await task.value, hierarchyTask == task, epubHierarchy == nil else { return }
            epubHierarchy = hierarchy
        } catch {
            if hierarchyTask == task { hierarchyTask = nil }
        }
    }

    var currentChapterNumber: Int {
        directory.rows.indices.contains(currentIndex) ? directory.rows[currentIndex].number ?? 0 : 0
    }
    var onlineSourceID: String? { source?.id }
    var isAudioBook: Bool {
        guard let source else { return false }
        return source.bookSourceType == 1 || (book.type == 1 && book.origin != "local" && source.id == book.origin)
    }
    var chapterConfiguration: String? { source?.chapterConfiguration }
    let chapterCache: ChapterContentCache
    private var source: BookSource?
    private let localService: LocalBookService
    private var preloadTask: Task<Void, Never>?
    private var previousPreparation: Task<Void, Never>?
    private var upcomingRequests: [String: Task<CoordinatedChapterContent, Never>] = [:]
    private let settingsStore: ApplicationSettingsStore
    private var preloadCount = 0
    private var readingRules: [ReplaceRule] = []
    private var initialContentStamp: ChapterContentStamp?
    private struct ProcessedChapter: Sendable {
        let original: ReaderChapterInput
        let mode: ChineseConverterMode
        let body: ContentProcessingReport

        init(_ original: ReaderChapterInput, book: Book, chapter: BookChapter, rules: [ReplaceRule], mode: ChineseConverterMode) {
            self.original = original
            self.mode = mode
            var chapter = chapter
            chapter.title = original.title
            body = ContentSanitizer().process(book: book, chapter: chapter, content: original.content, rules: rules,
                                              previewChanges: true, chineseConverterMode: mode)
        }
    }
    private typealias PreparedChapter = (text: ProcessedChapter, stamp: ChapterContentStamp)
    private var preparedChapters: [BookChapter: PreparedChapter] = [:]
    private var directoryUpdateTask: Task<Void, Never>?
    private var lastDirectoryCheck: Int64 = 0
    private let contentCoordinator: ChapterContentCoordinator
    private var demoChapterContent: String?
    private(set) var offlineCopy: OfflineTextCopy?
    var isOfflineCopy: Bool { offlineCopy != nil }
    private var previousLoadedIndex: Int?
    private var continuationLoadedIndex: Int?
    @Published private(set) var scrollRetries: Set<Int> = []
    private var sourceCacheNeedsInvalidation = false
    private var pendingSourceContent: ChapterContentReport?

    func bookmarks(at position: Int, in bookmarks: [Bookmark], pageRange: NSRange? = nil) -> [Bookmark] {
        bookmarks.filter { bookmark in
            guard !bookmark.isHighlight, bookmark.epubLocation == nil, bookmark.bookName == book.name, bookmark.bookAuthor == book.author,
                  bookmark.resolvedChapterIndex(in: chapters) == currentIndex else { return false }
            if bookmark.chapterPosition == max(position, 0) { return true }
            if let pageRange, pageRange.length > 0 {
                return NSLocationInRange(bookmark.chapterPosition, pageRange)
            }
            return false
        }
    }

    var visibleScrollChapters: [ReaderScrollChapter] {
        if scrollChapters.isEmpty, hasLoadedCurrentChapter { return [scrollChapterForCurrentContent()] }
        return scrollChapters
    }

    func prepareContinuousReading(rules: [ReplaceRule]) async {
        guard hasLoadedCurrentChapter, !hasImageContent else { return }
        if scrollChapters.isEmpty {
            scrollChapters = [scrollChapterForCurrentContent()]
        }
        guard let active = scrollChapters.firstIndex(where: { $0.id == currentIndex }) else { return }
        let needsAhead = scrollChapters.count - active <= 2
        let needsBehind = active < 2
        async let ahead: Void = needsAhead ? extendContinuousReading(direction: 1, rules: rules) : ()
        async let behind: Void = needsBehind ? extendContinuousReading(direction: -1, rules: rules) : ()
        _ = await (ahead, behind)
    }

    func extendContinuousReading(direction: Int, rules: [ReplaceRule]) async {
        let initialEdge = direction > 0 ? scrollChapters.last?.id : scrollChapters.first?.id
        guard let initialEdge, readableIndex(from: initialEdge, direction: direction) != nil else { return }
        if direction > 0 {
            guard !isLoadingScrollAhead else { return }
            isLoadingScrollAhead = true
        } else {
            guard !isLoadingScrollBehind else { return }
            isLoadingScrollBehind = true
        }
        let revision = scrollRevision
        defer {
            if revision == scrollRevision {
                if direction > 0 { isLoadingScrollAhead = false }
                else { isLoadingScrollBehind = false }
            }
        }
        for _ in 0..<2 {
            let edge = direction > 0 ? scrollChapters.last?.id : scrollChapters.first?.id
            guard let edge, let index = readableIndex(from: edge, direction: direction) else { return }
            let value = await loadAdjacentChapter(chapters[index], rules: rules)
            guard revision == scrollRevision, !Task.isCancelled else { return }
            // The viewport may have recycled this edge while the request was
            // in flight. Installing its result now would create a chapter gap.
            guard scrollChapters.contains(where: { $0.id == edge }) else { return }
            let chapter = ReaderScrollChapter(
                id: index, title: value.title, content: value.content, error: value.error,
                hasComments: commentsTarget(at: index) != nil, changes: value.changes, original: value.original
            )
            if !scrollChapters.contains(where: { $0.id == index }) {
                scrollChapters.append(chapter)
                scrollChapters.sort { $0.id < $1.id }
            }
        }
    }

    func retryContinuousChapter(index: Int, rules: [ReplaceRule]) async {
        guard chapters.indices.contains(index), !scrollRetries.contains(index) else { return }
        if currentIndex == index { resetChapterLookup() }
        let revision = scrollRevision
        scrollRetries.insert(index)
        defer { if revision == scrollRevision { scrollRetries.remove(index) } }
        let value = await loadAdjacentChapter(chapters[index], rules: rules, forceRefresh: true)
        guard revision == scrollRevision, !Task.isCancelled,
              let slot = scrollChapters.firstIndex(where: { $0.id == index }) else { return }
        scrollChapters[slot] = .init(id: index, title: value.title, content: value.content, error: value.error,
                                     hasComments: commentsTarget(at: index) != nil, changes: value.changes, original: value.original)
        if currentIndex == index { setContinuousChapter(scrollChapters[slot]) }
    }

    @discardableResult
    func updateContinuousPosition(chapter index: Int) -> Bool {
        guard index != currentIndex,
              let chapter = scrollChapters.first(where: { $0.id == index }) else { return false }
        // A restored offset belongs to the chapter that was opened, never its neighbors.
        requestedPosition = 0
        setContinuousChapter(chapter)
        return true
    }

    func retainContinuousChapters(_ indices: Set<Int>) {
        guard indices.contains(currentIndex) else { return }
        scrollChapters.removeAll { !indices.contains($0.id) }
    }

    private func setContinuousChapter(_ chapter: ReaderScrollChapter) {
        currentIndex = chapter.id
        currentOriginal = chapter.original
        title = chapter.title
        content = chapter.content
        changePreviews = chapter.changes
        diagnostics = []
        hasLoadedCurrentChapter = true
        if chapter.error == nil { schedulePreload() }
    }

    private func scrollChapterForCurrentContent() -> ReaderScrollChapter {
        .init(id: currentIndex, title: title, content: content,
              error: currentChapterError, hasComments: commentsTarget(at: currentIndex) != nil, changes: changePreviews,
              original: currentOriginal)
    }

    private func clearContinuousReading(keepingWindow: Bool = false) {
        scrollRevision &+= 1
        if !keepingWindow { scrollChapters = [] }
        isLoadingScrollAhead = false
        isLoadingScrollBehind = false
        scrollRetries = []
    }

    init(
        book: Book,
        chapters: [BookChapter],
        initialIndex: Int,
        source: BookSource,
        service: any ChapterContentLoading = NetworkBookService(),
        cache: ChapterContentCache = .live(),
        settingsStore: ApplicationSettingsStore = .shared,
        chineseConverterMode: ChineseConverterMode = ReaderViewModel.preferredChineseConverterMode
    ) {
        let resolvedIndex = Self.validIndex(initialIndex, chapters: chapters)
        self.book = book
        self.chapters = chapters
        self.chineseConverterMode = chineseConverterMode
        currentIndex = resolvedIndex
        self.source = source
        self.settingsStore = settingsStore
        localService = .init()
        chapterCache = cache
        contentCoordinator = .init(loader: service, cache: cache)
        requestedPosition = resolvedIndex == book.durChapterIndex ? max(book.durChapterPos, 0) : 0
        title = ChineseScriptConverter().convert(chapters.indices.contains(resolvedIndex) ? chapters[resolvedIndex].title : book.name,
                                                  mode: chineseConverterMode)
    }

    convenience init(offline copy: OfflineTextCopy, book: Book, chapters: [BookChapter],
                     cache: ChapterContentCache = .live()) {
        self.init(book: book, chapters: chapters, initialIndex: book.durChapterIndex, cache: cache)
        offlineCopy = copy
        autoSwitchNotice = "正在读离线副本，不会覆盖书架进度"
    }

    convenience init(demoBook book: Book, chapters: [BookChapter], initialIndex: Int, content: String,
                     chineseConverterMode: ChineseConverterMode = ReaderViewModel.preferredChineseConverterMode) {
        self.init(book: book, chapters: chapters, initialIndex: initialIndex, chineseConverterMode: chineseConverterMode)
        if let currentChapter { currentOriginal = ReaderChapterInput(.init(content: content), chapter: currentChapter) }
        self.content = ChineseScriptConverter().convertChapterContent(content, mode: chineseConverterMode)
        demoChapterContent = content
        hasLoadedCurrentChapter = true
    }

    init(
        book: Book,
        chapters: [BookChapter],
        initialIndex: Int,
        localService: LocalBookService = .init(),
        cache: ChapterContentCache = .live(),
        chineseConverterMode: ChineseConverterMode = ReaderViewModel.preferredChineseConverterMode
    ) {
        let resolvedIndex = Self.validIndex(initialIndex, chapters: chapters)
        self.book = book
        self.chapters = chapters
        self.chineseConverterMode = chineseConverterMode
        currentIndex = resolvedIndex
        source = nil
        settingsStore = .shared
        self.localService = localService
        chapterCache = cache
        contentCoordinator = .init(cache: cache)
        requestedPosition = resolvedIndex == book.durChapterIndex ? max(book.durChapterPos, 0) : 0
        title = ChineseScriptConverter().convert(chapters.indices.contains(resolvedIndex) ? chapters[resolvedIndex].title : book.name,
                                                  mode: chineseConverterMode)
    }

    var currentChapter: BookChapter? { chapters.indices.contains(currentIndex) ? chapters[currentIndex] : nil }

    func commentsTarget(at index: Int) -> ReaderChapterCommentsTarget? {
        guard let source, source.id == book.origin, chapters.indices.contains(index) else { return nil }
        let chapter = chapters[index]
        guard !chapter.isVolume, chapter.bookUrl == book.bookUrl else { return nil }
        let official = OfficialCommentChapter.resolve(book: book, chapter: chapter)
        guard official != nil || source.ruleReview?.supportsChapterComments == true ||
                source.ruleReview?.supportsChapterCommentsPage == true else { return nil }
        return .init(book: book, chapter: chapter, source: source, official: official)
    }

    var nextChapter: BookChapter? { nextReadableChapter(after: currentIndex) }
    var canGoPrevious: Bool { navigationIndex(direction: -1) != nil }
    var canGoNext: Bool { navigationIndex(direction: 1) != nil }
    var hasPreviousWindow: Bool { previousLoadedIndex != nil }
    var hasContinuationWindow: Bool { continuationLoadedIndex != nil }
    var canEditContent: Bool { source != nil }
    var canAIRefineContent: Bool {
        !isOfflineCopy && !isAudioBook && !hasImageContent && hasLoadedCurrentChapter && !content.isEmpty && currentChapter?.isVolume != true
    }
    var editableContent: String { chineseConverterMode == .off ? content : currentOriginal?.content ?? content }
    var usesReplaceRules: Bool { !isOfflineCopy && (book.readConfig?.useReplaceRule ?? true) }
    var usesParagraphResegmentation: Bool { book.readConfig?.reSegment ?? false }
    var currentChapterError: String? {
        guard hasLoadedCurrentChapter, !isLoading,
              currentChapter?.isVolume != true else { return nil }
        return scrollChapters.first(where: { $0.id == currentIndex })?.error
            ?? diagnostics.first(where: { $0.severity == .error })?.message
            ?? (source != nil && content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "当前书源没有返回正文。" : nil)
    }

    /// Error placeholders and partial downloads cannot provide a reliable reading offset.
    var chapterForProgress: BookChapter? {
        guard !isOfflineCopy, hasLoadedCurrentChapter, !isLoading, currentChapterError == nil else { return nil }
        return currentChapter
    }

    enum ChapterLookup {
        case idle
        case checking(completed: Int, total: Int)
        indirect case suggested(AvailableBookSource)
        case notFound, timedOut, cancelled
    }

    @Published private(set) var chapterLookup: ChapterLookup = .idle
    @Published var autoSwitchNotice: String?
    private var lookupRevision = 0
    private var lookupTask: Task<Void, Never>?

    var failedChapterRequest: Int? {
        guard !isOfflineCopy, book.origin != "local" else { return nil }
        let sourceType = source?.bookSourceType ?? book.type
        if let source, source.id != book.origin { return nil }
        guard sourceType == 0 || sourceType == 2,
              let chapter = currentChapter, !chapter.isVolume, !chapter.title.isEmpty,
              !scrollRetries.contains(currentIndex), currentChapterError != nil else { return nil }
        return lookupRevision
    }

    func cancelChapterLookup() {
        guard case .checking = chapterLookup else { return }
        resetChapterLookup()
        chapterLookup = .cancelled
    }

    func resetChapterLookup() {
        lookupRevision &+= 1
        lookupTask?.cancel()
        lookupTask = nil
        if case .idle = chapterLookup { return }
        chapterLookup = .idle
    }

    @discardableResult
    func startChapterLookup(
        request: Int, sources: [BookSource], shelfURLs: Set<String> = [], service: BookSourceSwitchService = .init(),
        timeoutNanoseconds: UInt64 = 25_000_000_000
    ) -> Task<Void, Never>? {
        guard request == failedChapterRequest, case .idle = chapterLookup else { return nil }
        let sourceType = source?.bookSourceType ?? book.type
        let target = bookForSourceSwitch(position: requestedPosition)
        chapterLookup = .checking(completed: 0, total: 0)
        let task = Task { [weak self] in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                guard !Task.isCancelled, let self, self.failedChapterRequest == request,
                      case .checking = self.chapterLookup else { return }
                self.resetChapterLookup()
                self.chapterLookup = .timedOut
            }
            defer { timeout.cancel() }
            let result = await service.findReadableChapter(
                for: target, sourceType: sourceType, sources: sources, shelfURLs: shelfURLs
            ) {
                [weak self] checked, total in
                await self?.updateChapterLookup(request: request, checked: checked, total: total)
            }
            guard !Task.isCancelled, let self, self.failedChapterRequest == request else { return }
            self.lookupTask = nil
            self.chapterLookup = result.map(ChapterLookup.suggested) ?? .notFound
        }
        lookupTask = task
        return task
    }

    private func updateChapterLookup(request: Int, checked: Int, total: Int) {
        guard !Task.isCancelled, request == failedChapterRequest else { return }
        chapterLookup = .checking(completed: checked, total: total)
    }

    func bookForSourceSwitch(position: Int) -> Book {
        var current = book
        current.durChapterIndex = currentIndex
        current.durChapterTitle = currentChapter?.title
        current.durChapterPos = max(position, 0)
        current.totalChapterNum = chapters.count
        return current
    }

    func applySourceSwitch(_ report: BookSourceSwitchReport, source: BookSource) {
        stopBackgroundReading()
        preparedChapters.removeAll()
        lastDirectoryCheck = 0
        book = report.book
        chapters = report.chapters
        self.source = source
        offlineCopy = nil
        demoChapterContent = nil
        sourceCacheNeedsInvalidation = true
        select(index: Self.validIndex(report.book.durChapterIndex, chapters: chapters), position: report.book.durChapterPos)
        pendingSourceContent = report.verifiedContent
    }

    static func cachedOpening(book: Book, chapters: [BookChapter], source: BookSource?, rules: [ReplaceRule],
                              reusing prepared: ReaderViewModel? = nil, speculative: Bool = false) async -> ReaderViewModel {
        if let source, let prepared, prepared.chineseConverterMode == preferredChineseConverterMode,
           prepared.canResumePrepared(book: book, chapters: chapters, source: source, rules: rules) {
            return prepared
        }
        let index = min(max(book.durChapterIndex, 0), max(chapters.count - 1, 0))
        let reader: ReaderViewModel
        if let source {
            reader = ReaderViewModel(book: book, chapters: chapters, initialIndex: index, source: source)
            await reader.prepareCachedOpening(rules: rules, speculative: speculative)
        } else {
            reader = ReaderViewModel(book: book, chapters: chapters, initialIndex: index)
        }
        // The footer needs chapter numbers on its first frame, even with the contents list closed.
        if !Task.isCancelled, !speculative || reader.hasLoadedCurrentChapter {
            reader.directory = await openingDirectory(chapters, chineseConverterMode: reader.chineseConverterMode)
        }
        return reader
    }

    nonisolated static func openingDirectory(_ chapters: [BookChapter],
                                             chineseConverterMode: ChineseConverterMode) async -> ReaderChapterDirectory {
        ReaderChapterDirectory(chapters, chineseConverterMode: chineseConverterMode)
    }

    func canResumePrepared(book: Book, chapters: [BookChapter], source: BookSource, rules: [ReplaceRule]) -> Bool {
        guard let stamp = initialContentStamp, chapterCache.isCurrent(stamp),
              self.book == book, self.source == source, currentIndex == book.durChapterIndex,
              readingRules == (usesReplaceRules ? rules : []), self.chapters == chapters else { return false }
        return hasLoadedCurrentChapter
    }

    /// A speculative opening reads local data only. Dynamic replacements run when the user opens the book.
    func prepareCachedOpening(rules: [ReplaceRule], speculative: Bool = false) async {
        guard !isAudioBook, let chapter = currentChapter, let source else { return }
        let generation = chapterLoadGeneration
        updateReadingRules(rules)
        guard !speculative || canReuseProcessedContent else { return }
        guard let cached = await contentCoordinator.cachedContent(book: book, chapter: chapter, source: source),
              generation == chapterLoadGeneration, !Task.isCancelled else { return }
        let rulesAtOpen = readingRules
        let processed = await Self.process(cached.report, book: book, chapter: chapter, rules: rulesAtOpen,
                                           mode: chineseConverterMode, editedByAI: cached.isEditedByAI)
        guard !Task.isCancelled, generation == chapterLoadGeneration, rulesAtOpen == readingRules,
              let stamp = cached.stamp, chapterCache.isCurrent(stamp) else { return }
        display(processed, cached: true)
        initialContentStamp = stamp
        rememberPrepared(processed, chapter: chapter, stamp: stamp)
    }

    func replaceReadingRules(_ rules: [ReplaceRule], at position: Int, enableForBook: Bool = false) {
        let enabling = enableForBook && !usesReplaceRules
        guard enabling || (usesReplaceRules && readingRules != rules) else { return }
        if enabling {
            var config = book.readConfig ?? BookReadConfig()
            config.useReplaceRule = true
            book.readConfig = config
        }
        updateReadingRules(rules)
        // Keep potentially expensive regex and script evaluation on the normal async load path.
        if readingRules.contains(where: { $0.isEnabled && $0.isRegex }) {
            invalidateProcessedContent(position: position)
        } else {
            reprocessCurrentChapter(position: position)
        }
    }

    func updateChineseConverterMode(_ mode: ChineseConverterMode, position: Int) {
        guard mode != chineseConverterMode else { return }
        chineseConverterMode = mode
        directory = ReaderChapterDirectory(chapters, chineseConverterMode: mode)
        hierarchyTask?.cancel()
        hierarchyTask = nil
        if let navigation = epubHierarchy?.navigation {
            epubHierarchy = .init(directory: directory, navigation: navigation)
        }
        reprocessCurrentChapter(position: position)
    }

    private func reprocessCurrentChapter(position: Int) {
        let original = currentOriginal
        let cached = loadedFromCache
        invalidateProcessedContent(position: position)
        if let original, let chapter = currentChapter {
            display(ProcessedChapter(original, book: book, chapter: chapter, rules: readingRules, mode: chineseConverterMode), cached: cached)
        } else {
            title = directory.rows.indices.contains(currentIndex) ? directory.rows[currentIndex].title
                : ChineseScriptConverter().convert(book.name, mode: chineseConverterMode)
        }
    }

    private func updateReadingRules(_ rules: [ReplaceRule]) {
        let effective = usesReplaceRules ? rules : []
        guard effective != readingRules else { return }
        readingRules = effective
        preparedChapters.removeAll()
        preloadTask?.cancel()
    }

    private func display(_ processed: ProcessedChapter, cached: Bool) {
        displayedChapterGeneration = chapterLoadGeneration
        currentOriginal = processed.original
        loadedFromCache = cached
        changePreviews = processed.body.changes
        title = processed.body.title
        content = processed.body.content
        diagnostics = processed.original.diagnostics + processed.body.diagnostics
        hasLoadedCurrentChapter = true
    }

    /// Audio positions are milliseconds. Keep the raw request options and lyrics
    /// out of text conversion, replacement rules and character offset clamping.
    func loadAudioChapter(forceRefresh: Bool = false, clearCache: Bool = false) async throws -> ChapterContentReport {
        guard isAudioBook, var source, let chapter = currentChapter, !chapter.isVolume else {
            return .init(diagnostics: [.init(severity: .error, code: "audio.chapter",
                                              message: "目录中没有可播放的章节。", rule: book.bookUrl)])
        }
        source.bookSourceType = 1
        let generation = chapterLoadGeneration
        let requestedBook = book
        if sourceCacheNeedsInvalidation {
            await contentCoordinator.invalidate(bookURL: requestedBook.bookUrl)
            guard generation == chapterLoadGeneration, !Task.isCancelled else { throw CancellationError() }
            sourceCacheNeedsInvalidation = false
        }
        if clearCache {
            try await chapterCache.remove(bookURL: requestedBook.bookUrl, chapterURL: chapter.url)
            guard generation == chapterLoadGeneration, !Task.isCancelled else { throw CancellationError() }
        }
        let verified = pendingSourceContent
        pendingSourceContent = nil
        let report: ChapterContentReport
        if let verified, !forceRefresh, !clearCache {
            await contentCoordinator.saveContent(verified, book: requestedBook, chapter: chapter, source: source)
            report = verified
        } else {
            report = await contentCoordinator.load(book: requestedBook, chapter: chapter, source: source,
                                                   nextChapterURL: nextChapter?.url, forceRefresh: forceRefresh || clearCache).report
        }
        guard generation == chapterLoadGeneration, !Task.isCancelled else { throw CancellationError() }
        return report
    }

    func load(rules: [ReplaceRule], forceRefresh: Bool = false, prefetchNextChapter: Bool = true) async {
        guard !isAudioBook, let chapter = currentChapter, !isLoading else { return }
        let requestedIndex = currentIndex
        let requestedGeneration = chapterLoadGeneration
        if let stamp = initialContentStamp {
            initialContentStamp = nil
            if !chapterCache.isCurrent(stamp) || readingRules != (usesReplaceRules ? rules : []) {
                hasLoadedCurrentChapter = false
                content = ""
            }
        }
        updateReadingRules(rules)
        if forceRefresh {
            preparedChapters.removeAll()
            cancelPreload()
            pendingSourceContent = nil
            clearContinuousReading()
            content = ""
            diagnostics = []
            hasLoadedCurrentChapter = false
        }
        preloadCount = source != nil && prefetchNextChapter ? settingsStore.settings.prefetchChapters : 0
        if !content.isEmpty {
            if hasLoadedCurrentChapter, currentChapterError == nil { schedulePreload() }
            return
        }
        isLoading = true
        defer {
            if requestedGeneration == chapterLoadGeneration {
                isLoading = false
                isWaitingForSource = false
            }
        }
        let report: ChapterContentReport
        let fromCache: Bool
        var stamp: ChapterContentStamp?
        var editedByAI = false
        if sourceCacheNeedsInvalidation {
            await contentCoordinator.invalidate(bookURL: book.bookUrl)
            guard requestedGeneration == chapterLoadGeneration, !Task.isCancelled else { return }
            sourceCacheNeedsInvalidation = false
        }
        if let demoChapterContent {
            fromCache = true
            report = .init(title: chapter.title, content: demoChapterContent)
        } else if let offlineCopy {
            report = await chapterCache.offlineText(offlineCopy, chapter: chapter)
            fromCache = !report.content.isEmpty
        } else if let verified = pendingSourceContent, let source, !forceRefresh {
            pendingSourceContent = nil
            fromCache = false
            report = verified
            stamp = await contentCoordinator.saveContent(verified, book: book, chapter: chapter, source: source)
        } else if let source {
            let nextURL = nextReadableChapter(after: requestedIndex)?.url
            let result: CoordinatedChapterContent
            let pending = forceRefresh ? nil : upcomingRequests[chapter.url]
            if !forceRefresh, let cached = await contentCoordinator.cachedContent(book: book, chapter: chapter, source: source) {
                result = cached
            } else {
                guard requestedGeneration == chapterLoadGeneration, !Task.isCancelled else { return }
                isWaitingForSource = true
                if let pending {
                    cancelPreload(keeping: [chapter.url])
                    result = await pending.value
                } else {
                    // Give the newly selected chapter the source's request slot.
                    cancelPreload(keeping: [])
                    result = await contentCoordinator.load(book: book, chapter: chapter, source: source,
                                                           nextChapterURL: nextURL, forceRefresh: forceRefresh)
                }
            }
            fromCache = result.loadedFromCache
            stamp = result.stamp
            report = result.report
            editedByAI = result.isEditedByAI
        } else {
            if !forceRefresh, let override = await contentCoordinator.cachedEditedOverride(book: book, chapter: chapter) {
                fromCache = true
                report = override.report
                editedByAI = override.isEditedByAI
            } else {
                fromCache = false
                do {
                    report = try await Task.detached { [localService, book, chapter] in
                        try localService.loadContent(book: book, chapter: chapter)
                    }.value
                } catch {
                    report = .init(diagnostics: [
                        .init(severity: .error, code: "local.read", message: error.localizedDescription, rule: book.bookUrl)
                    ])
                }
            }
        }
        guard requestedGeneration == chapterLoadGeneration, !Task.isCancelled else { return }
        let processed = await Self.process(report, book: book, chapter: chapter, rules: readingRules,
                                           mode: chineseConverterMode, editedByAI: editedByAI)
        guard requestedGeneration == chapterLoadGeneration, !Task.isCancelled else { return }
        display(processed, cached: fromCache)
        if let stamp, report.diagnostics.isEmpty { rememberPrepared(processed, chapter: chapter, stamp: stamp) }
        if !content.isEmpty, !diagnostics.contains(where: { $0.severity == .error }) {
            schedulePreload()
        }
    }

    private nonisolated static func process(_ report: ChapterContentReport, book: Book, chapter: BookChapter,
                                            rules: [ReplaceRule], mode: ChineseConverterMode,
                                            editedByAI: Bool = false) async -> ProcessedChapter {
        ProcessedChapter(.init(report, chapter: chapter, editedByAI: editedByAI), book: book, chapter: chapter, rules: rules, mode: mode)
    }

    func prepareAdjacentWindows() {
        let previousIndex = navigationIndex(direction: -1)
        if previousLoadedIndex != previousIndex {
            previousLoadedIndex = previousIndex
            previousOriginal = nil
            previousTitle = previousIndex.map { directory.rows[$0].title } ?? ""
            previousContent = ""
            isPreviousWindowReady = false
        }
        let nextIndex = navigationIndex(direction: 1)
        if continuationLoadedIndex != nextIndex {
            continuationLoadedIndex = nextIndex
            continuationOriginal = nil
            continuationTitle = nextIndex.map { directory.rows[$0].title } ?? ""
            continuationContent = ""
            isContinuationWindowReady = false
        }
    }

    func loadAdjacentChapters(rules: [ReplaceRule]) async {
        prepareAdjacentWindows()
        let requestedIndex = currentIndex
        let requestedGeneration = chapterLoadGeneration
        let previousIndex = previousLoadedIndex
        let nextIndex = continuationLoadedIndex
        let needsPrevious = previousIndex != nil && !isPreviousWindowReady
        let needsNext = nextIndex != nil && !isContinuationWindowReady

        async let previousValue: AdjacentChapter? = needsPrevious
            ? loadAdjacentChapter(chapters[previousIndex!], rules: rules)
            : nil
        async let nextValue: AdjacentChapter? = needsNext
            ? loadAdjacentChapter(chapters[nextIndex!], rules: rules)
            : nil
        let resolvedNext = await nextValue
        guard requestedGeneration == chapterLoadGeneration, requestedIndex == currentIndex, !Task.isCancelled else { return }
        if continuationLoadedIndex == nextIndex, needsNext {
            continuationOriginal = resolvedNext?.original
            continuationTitle = resolvedNext?.title ?? nextIndex.map { directory.rows[$0].title } ?? ""
            continuationContent = resolvedNext?.content ?? ""
            continuationChanges = resolvedNext?.changes ?? []
            isContinuationWindowReady = true
        }
        let resolvedPrevious = await previousValue
        guard requestedGeneration == chapterLoadGeneration, requestedIndex == currentIndex, !Task.isCancelled else { return }
        if previousLoadedIndex == previousIndex, needsPrevious {
            previousOriginal = resolvedPrevious?.original
            previousTitle = resolvedPrevious?.title ?? previousIndex.map { directory.rows[$0].title } ?? ""
            previousContent = resolvedPrevious?.content ?? ""
            previousChanges = resolvedPrevious?.changes ?? []
            isPreviousWindowReady = true
        }
    }

    private typealias AdjacentChapter = (title: String, content: String, error: String?,
                                         changes: [RuleChangePreview], original: ReaderChapterInput?)

    private func loadAdjacentChapter(
        _ chapter: BookChapter,
        rules: [ReplaceRule],
        forceRefresh: Bool = false
    ) async -> AdjacentChapter {
        if !forceRefresh, rules == readingRules, let prepared = preparedContent(for: chapter)?.text {
            return (prepared.body.title, prepared.body.content, nil, prepared.body.changes, prepared.original)
        }
        let report: ChapterContentReport
        var stamp: ChapterContentStamp?
        var editedByAI = false
        if let demoChapterContent {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-uiScrollRegression") {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            #endif
            report = .init(title: chapter.title, content: demoChapterContent)
        } else if let offlineCopy {
            report = await chapterCache.offlineText(offlineCopy, chapter: chapter)
        } else if let source {
            let job = ChapterCacheJob(chapter: chapter, nextChapterURL: nextReadableChapter(after: chapter.index)?.url)
            let result = await upcomingContent(for: job, source: source, priority: .userInitiated, forceRefresh: forceRefresh)
            report = result.report
            stamp = result.stamp
            editedByAI = result.isEditedByAI
        } else if !forceRefresh, let override = await contentCoordinator.cachedEditedOverride(book: book, chapter: chapter) {
            report = override.report
            editedByAI = override.isEditedByAI
        } else {
            do {
                report = try await Task.detached { [localService, book, chapter] in
                    try localService.loadContent(book: book, chapter: chapter)
                }.value
            } catch {
                return (ChineseScriptConverter().convert(chapter.title, mode: chineseConverterMode), "", error.localizedDescription, [], nil)
            }
        }
        let processed = await Self.process(report, book: book, chapter: chapter, rules: usesReplaceRules ? rules : [],
                                           mode: chineseConverterMode, editedByAI: editedByAI)
        let body = processed.body
        let error = (report.diagnostics + body.diagnostics).first(where: { $0.severity == .error })?.message
            ?? (body.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && source != nil && !chapter.isVolume
                ? "当前书源没有返回正文。" : nil)
        if let stamp, error == nil, report.diagnostics.isEmpty, rules == readingRules {
            rememberPrepared(processed, chapter: chapter, stamp: stamp)
        }
        return (body.title, body.content, error, body.changes, processed.original)
    }

    enum ChapterEditError: LocalizedError {
        case chapterChanged
        var errorDescription: String? { "当前章节已变更，请重新打开要编辑的章节。" }
    }

    func saveEditedContent(_ value: String, for chapter: BookChapter) async throws {
        guard let current = currentChapter, current.id == chapter.id, source != nil, !isLoading else {
            throw ChapterEditError.chapterChanged
        }
        let generation = chapterLoadGeneration
        preparedChapters.removeValue(forKey: chapter)
        let originalTitle = currentOriginal?.title ?? chapter.title
        try await contentCoordinator.saveEditedContent(book: book, chapter: chapter, title: originalTitle, content: value)
        guard generation == chapterLoadGeneration, currentChapter?.id == chapter.id else { return }
        resetChapterLookup()
        let input = ReaderChapterInput(.init(title: originalTitle, content: value), chapter: chapter)
        if chineseConverterMode == .off {
            currentOriginal = input
            content = value
            loadedFromCache = true
            diagnostics = []
            changePreviews = []
        } else {
            display(ProcessedChapter(input, book: book, chapter: chapter, rules: readingRules, mode: chineseConverterMode),
                    cached: true)
        }
        if let slot = scrollChapters.firstIndex(where: { $0.id == currentIndex }) {
            scrollChapters[slot] = .init(id: currentIndex, title: title, content: content,
                                         hasComments: commentsTarget(at: currentIndex) != nil,
                                         changes: changePreviews, original: currentOriginal)
        }
    }

    func saveAIRewrittenContent(_ value: String, for chapter: BookChapter) async throws {
        guard let current = currentChapter, current.id == chapter.id, !isAudioBook, !hasImageContent, !isLoading else {
            throw ChapterEditError.chapterChanged
        }
        let generation = chapterLoadGeneration
        preparedChapters.removeValue(forKey: chapter)
        let originalTitle = currentOriginal?.title ?? chapter.title
        let originalSnapshot = currentOriginal?.content ?? editableContent
        try await contentCoordinator.saveEditedContent(
            book: book,
            chapter: chapter,
            title: originalTitle,
            content: value,
            preservingOriginal: originalSnapshot,
            editedByAI: true
        )
        guard generation == chapterLoadGeneration, currentChapter?.id == chapter.id else { return }
        resetChapterLookup()
        let input = ReaderChapterInput(.init(title: originalTitle, content: value), chapter: chapter, editedByAI: true)
        display(ProcessedChapter(input, book: book, chapter: chapter, rules: [], mode: chineseConverterMode), cached: true)
        if let slot = scrollChapters.firstIndex(where: { $0.id == currentIndex }) {
            scrollChapters[slot] = .init(id: currentIndex, title: title, content: content,
                                         hasComments: commentsTarget(at: currentIndex) != nil,
                                         changes: changePreviews, original: currentOriginal)
        }
    }

    func restoreOriginalChapterContent(for chapter: BookChapter, rules: [ReplaceRule]) async throws {
        guard let current = currentChapter, current.id == chapter.id, !isLoading else {
            throw ChapterEditError.chapterChanged
        }
        let generation = chapterLoadGeneration
        preparedChapters.removeValue(forKey: chapter)
        let restored = try await contentCoordinator.restoreOriginalContent(book: book, chapter: chapter)
        guard generation == chapterLoadGeneration, currentChapter?.id == chapter.id else { return }
        resetChapterLookup()
        if let restored {
            let report = ChapterContentReport(title: restored.title, content: restored.content,
                                              supplementalContent: restored.supplementalContent, lyric: restored.lyric)
            let processed = await Self.process(report, book: book, chapter: chapter, rules: usesReplaceRules ? rules : [],
                                               mode: chineseConverterMode, editedByAI: false)
            guard generation == chapterLoadGeneration, currentChapter?.id == chapter.id else { return }
            display(processed, cached: true)
            if let slot = scrollChapters.firstIndex(where: { $0.id == currentIndex }) {
                scrollChapters[slot] = .init(id: currentIndex, title: title, content: content,
                                             hasComments: commentsTarget(at: currentIndex) != nil,
                                             changes: changePreviews, original: currentOriginal)
            }
        } else {
            await load(rules: rules, forceRefresh: true)
        }
    }

    func nextSpeechContent(rules: [ReplaceRule]) async -> String? {
        guard let chapter = nextReadableChapter(after: currentIndex) else { return nil }
        let generation = chapterLoadGeneration
        let value = await loadAdjacentChapter(chapter, rules: rules)
        guard generation == chapterLoadGeneration, !Task.isCancelled, !value.content.isEmpty else { return nil }
        return value.content
    }

    @discardableResult
    func setRule(_ id: Int64, disabled: Bool, position: Int) -> Book {
        var config = book.readConfig ?? BookReadConfig()
        var excluded = config.disabledReplaceRuleIDs ?? []
        if disabled { excluded.insert(id) } else { excluded.remove(id) }
        config.disabledReplaceRuleIDs = excluded.isEmpty ? nil : excluded
        book.readConfig = config
        invalidateProcessedContent(position: position)
        return book
    }

    @discardableResult
    func toggleReplaceRules(position: Int? = nil) -> Book {
        var config = book.readConfig ?? BookReadConfig()
        config.useReplaceRule = !usesReplaceRules
        book.readConfig = config
        invalidateProcessedContent(position: position)
        return book
    }

    @discardableResult
    func toggleParagraphResegmentation(position: Int? = nil) -> Book {
        var config = book.readConfig ?? BookReadConfig()
        config.reSegment = !usesParagraphResegmentation
        book.readConfig = config
        invalidateProcessedContent(position: position)
        return book
    }

    private func invalidateProcessedContent(position: Int?) {
        cancelPreload(keeping: [])
        preparedChapters.removeAll()
        initialContentStamp = nil
        isWaitingForSource = false
        content = ""
        diagnostics = []
        loadedFromCache = false
        hasLoadedCurrentChapter = false
        clearAdjacentChapters()
        if let position { requestedPosition = max(position, 0) }
        isLoading = false
        chapterLoadGeneration &+= 1
    }

    @discardableResult
    func useGlobalPageAnimation() -> Book {
        var config = book.readConfig ?? BookReadConfig()
        config.pageAnim = -1
        book.readConfig = config
        return book
    }

    @discardableResult
    func setTTSEngine(_ value: String?) -> Book {
        var config = book.readConfig ?? BookReadConfig()
        config.ttsEngine = value
        book.readConfig = config
        return book
    }

    func goPrevious(position: Int = 0) { if let value = navigationIndex(direction: -1) { select(index: value, position: position) } }
    func goNext(position: Int = 0) { if let value = navigationIndex(direction: 1) { select(index: value, position: position) } }

    func promoteContinuation(position: Int) {
        guard let value = navigationIndex(direction: 1), hasContinuationWindow else {
            return
        }
        let oldIndex = currentIndex
        let oldTitle = title
        let oldContent = content
        let promotedContentResolved = isContinuationWindowReady
        currentIndex = value
        title = continuationTitle.isEmpty ? directory.rows[value].title : continuationTitle
        previousOriginal = currentOriginal
        currentOriginal = continuationOriginal
        continuationOriginal = nil
        previousChanges = changePreviews
        changePreviews = promotedContentResolved ? continuationChanges : []
        content = continuationContent
        diagnostics = []
        requestedPosition = max(position, 0)
        loadedFromCache = promotedContentResolved
        hasLoadedCurrentChapter = promotedContentResolved
        previousLoadedIndex = oldIndex
        previousTitle = oldTitle
        previousContent = oldContent
        isPreviousWindowReady = true
        continuationLoadedIndex = nil
        continuationTitle = ""
        continuationContent = ""
        isContinuationWindowReady = false
        isLoading = false
        chapterLoadGeneration &+= 1
        if promotedContentResolved { displayedChapterGeneration = chapterLoadGeneration }
    }

    func promotePrevious(position: Int) {
        guard let value = navigationIndex(direction: -1), hasPreviousWindow else { return }
        let oldIndex = currentIndex
        let oldTitle = title
        let oldContent = content
        let promotedContentResolved = isPreviousWindowReady
        currentIndex = value
        title = previousTitle.isEmpty ? directory.rows[value].title : previousTitle
        continuationOriginal = currentOriginal
        currentOriginal = previousOriginal
        previousOriginal = nil
        continuationChanges = changePreviews
        changePreviews = promotedContentResolved ? previousChanges : []
        content = previousContent
        diagnostics = []
        requestedPosition = max(position, 0)
        loadedFromCache = promotedContentResolved
        hasLoadedCurrentChapter = promotedContentResolved
        continuationLoadedIndex = oldIndex
        continuationTitle = oldTitle
        continuationContent = oldContent
        isContinuationWindowReady = true
        previousLoadedIndex = nil
        previousTitle = ""
        previousContent = ""
        isPreviousWindowReady = false
        isLoading = false
        chapterLoadGeneration &+= 1
        if promotedContentResolved { displayedChapterGeneration = chapterLoadGeneration }
    }

    func select(index: Int, position: Int = 0) {
        guard chapters.indices.contains(index), !chapters[index].isVolume else { return }
        var reusable = Set([chapters[index].url])
        if !upcomingRequests.isEmpty, let number = directory.rows[index].number {
            let upcoming = directory.readableIndices.dropFirst(number).prefix(preloadCount)
            reusable.formUnion(upcoming.map { chapters[$0].url })
        }
        cancelPreload(keeping: reusable)
        let target = chapters[index]
        let prepared = preparedContent(for: target)
        currentIndex = index
        pendingSourceContent = nil
        requestedPosition = max(position, 0)
        let keepWindow = prepared.map { prepared in
            scrollChapters.contains {
                $0.id == index && $0.error == nil && $0.content == prepared.text.body.content && $0.title == prepared.text.body.title
            }
        } ?? false
        clearAdjacentChapters(keepingWindow: keepWindow)
        isLoading = false
        isWaitingForSource = false
        chapterLoadGeneration &+= 1
        initialContentStamp = prepared?.stamp
        if let prepared {
            requestedPosition = min(requestedPosition, max(0, prepared.text.body.content.utf16.count - 1))
            display(prepared.text, cached: true)
        } else {
            currentOriginal = nil
            title = directory.rows[index].title
            content = ""
            diagnostics = []
            loadedFromCache = false
            hasLoadedCurrentChapter = false
        }
    }

    private func clearAdjacentChapters(keepingWindow: Bool = false) {
        clearContinuousReading(keepingWindow: keepingWindow)
        previousLoadedIndex = nil
        previousOriginal = nil
        previousChanges = []
        previousTitle = ""
        previousContent = ""
        isPreviousWindowReady = false
        continuationLoadedIndex = nil
        continuationOriginal = nil
        continuationChanges = []
        continuationTitle = ""
        continuationContent = ""
        isContinuationWindowReady = false
    }

    func paragraphID(at position: Int) -> Int? {
        paragraphs.last(where: { $0.id <= position })?.id ?? paragraphs.first?.id
    }

    /// Peeking across a boundary can be cancelled. Reuse prepared online text
    /// or read a local chapter without starting a source request or running dynamic rules.
    func pageTurnPreview(at index: Int) async -> ReaderScrollChapter? {
        guard chapters.indices.contains(index), canReuseProcessedContent else { return nil }
        let chapter = chapters[index]
        if let prepared = preparedContent(for: chapter)?.text {
            return .init(id: index, title: prepared.body.title, content: prepared.body.content)
        }
        guard source == nil else { return nil }
        let generation = chapterLoadGeneration
        let preview = await loadAdjacentChapter(chapter, rules: readingRules)
        guard generation == chapterLoadGeneration, !Task.isCancelled, preview.error == nil, !preview.content.isEmpty else { return nil }
        return .init(id: index, title: preview.title, content: preview.content)
    }

    func navigationIndex(direction: Int) -> Int? {
        readableIndex(from: currentIndex, direction: direction)
    }

    private func readableIndex(from index: Int, direction: Int) -> Int? {
        var value = index + direction
        while chapters.indices.contains(value) {
            if !chapters[value].isVolume { return value }
            value += direction
        }
        return nil
    }

    private func nextReadableChapter(after index: Int) -> BookChapter? {
        var value = index + 1
        while chapters.indices.contains(value) {
            if !chapters[value].isVolume { return chapters[value] }
            value += 1
        }
        return nil
    }

    @discardableResult
    func checkForNewChapters(using library: BookLibraryModel,
                             position: @escaping @MainActor () -> Int) -> Task<Void, Never>? {
        if let directoryUpdateTask { return directoryUpdateTask }
        guard let source, book.canUpdate, hasLoadedCurrentChapter, !content.isEmpty, currentChapterError == nil,
              directory.readableIndices.count - currentChapterNumber <= 5 else { return nil }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let lastCheck = max(book.lastCheckTime, lastDirectoryCheck)
        guard lastCheck > now || now - lastCheck >= 300_000 else { return nil }
        lastDirectoryCheck = now
        let original = book
        let wasShelved = library.contains(original)
        let task = Task(priority: .utility) { [weak self] in
            defer { if !Task.isCancelled { self?.directoryUpdateTask = nil } }
            let report = await library.updateCoordinator.refresh(book: original, source: source, persistDirectory: false)
            guard !Task.isCancelled, let self, report.refreshed, report.book.origin == source.id,
                  let last = chapters.last(where: { !$0.isVolume }),
                  let lastInUpdate = Self.match(last, in: report.chapters),
                  report.chapters.dropFirst(lastInUpdate + 1).contains(where: { !$0.isVolume }),
                  let currentChapter, Self.match(currentChapter, in: report.chapters) != nil else { return }
            if wasShelved || library.contains(original) {
                guard await library.commitPreparedUpdate(requestedBook: original, report: report, cacheUsing: source) else { return }
            } else if original.bookUrl != report.book.bookUrl {
                // Some sources rotate the book URL in their update script.
                // Keep already-downloaded chapters when reading an unshelved search result.
                await contentCoordinator.copyContents(from: original, chapters: chapters, to: report.book, chapters: report.chapters)
            }
            guard !Task.isCancelled, let visible = self.currentChapter,
                  let index = Self.match(visible, in: report.chapters) else { return }
            let offset = position()
            let appended = original.bookUrl == report.book.bookUrl && chapters.count <= report.chapters.count
                && zip(chapters, report.chapters).allSatisfy { $0.url == $1.url && $0.isVolume == $1.isVolume }
            var updated = BookUpdateMerger().applyingPreparation(original: original, current: book, prepared: report.book)
            updated.totalChapterNum = report.chapters.count
            updated.latestChapterTitle = report.book.latestChapterTitle
            updated.latestChapterTime = report.book.latestChapterTime
            updated.lastCheckTime = report.book.lastCheckTime
            updated.durChapterIndex = index
            updated.durChapterTitle = report.chapters[index].title
            updated.durChapterPos = offset
            chapters = report.chapters
            book = updated
            if appended {
                schedulePreload()
            } else {
                cancelPreload()
                select(index: index, position: offset)
            }
        }
        directoryUpdateTask = task
        return task
    }

    private static func match(_ chapter: BookChapter, in updated: [BookChapter]) -> Int? {
        if let index = updated.firstIndex(where: { $0.url == chapter.url && $0.isVolume == chapter.isVolume }) { return index }
        return updated.indices.filter { updated[$0].title == chapter.title && updated[$0].isVolume == chapter.isVolume }
            .min { abs($0 - chapter.index) < abs($1 - chapter.index) }
    }

    func stopBackgroundReading() {
        resetChapterLookup()
        if let directoryUpdateTask {
            directoryUpdateTask.cancel()
            self.directoryUpdateTask = nil
            lastDirectoryCheck = 0
        }
        cancelPreload()
    }

    private func schedulePreload() {
        preloadTask?.cancel()
        previousPreparation?.cancel()
        if let source, canReuseProcessedContent, let previous = navigationIndex(direction: -1).map({ chapters[$0] }),
           preparedContent(for: previous) == nil {
            previousPreparation = Task(priority: .utility) { [weak self, book, contentCoordinator, readingRules, chineseConverterMode] in
                guard !Task.isCancelled, let result = await contentCoordinator.cachedContent(book: book, chapter: previous, source: source),
                      let stamp = result.stamp, !Task.isCancelled else { return }
                let processed = await Self.process(result.report, book: book, chapter: previous, rules: readingRules,
                                                   mode: chineseConverterMode)
                guard let self, self.readingRules == readingRules else { return }
                self.rememberPrepared(processed, chapter: previous, stamp: stamp)
            }
        }
        let start = currentIndex + 1
        guard let source, preloadCount > 0, start < chapters.count else { return }
        preloadTask = Task.detached(priority: .utility) { [weak self, book, chapters, preloadCount, readingRules, chineseConverterMode] in
            guard !Task.isCancelled else { return }
            let jobs = ChapterCachePlanner.plan(chapters: chapters, startIndex: start, limit: preloadCount)
            for job in jobs {
                guard !Task.isCancelled, let self else { return }
                if await self.preparedContent(for: job.chapter) != nil { continue }
                let result = await self.upcomingContent(for: job, source: source, priority: .utility)
                guard !Task.isCancelled else { return }
                // Script replacements can depend on the time or other mutable book state.
                guard let stamp = result.stamp, !result.report.content.isEmpty, result.report.diagnostics.isEmpty,
                      !readingRules.contains(where: { $0.isEnabled && $0.replacement.hasPrefix("@js:") }) else { continue }
                let processed = await Self.process(result.report, book: book, chapter: job.chapter, rules: readingRules,
                                                   mode: chineseConverterMode)
                await self.rememberPrepared(processed, chapter: job.chapter, stamp: stamp)
            }
        }
    }

    private func preparedContent(for chapter: BookChapter) -> PreparedChapter? {
        guard let prepared = preparedChapters[chapter], chapterCache.isCurrent(prepared.stamp) else { return nil }
        return prepared
    }

    private var canReuseProcessedContent: Bool {
        !readingRules.contains { $0.isEnabled && $0.replacement.hasPrefix("@js:") }
    }

    private func rememberPrepared(_ processed: ProcessedChapter, chapter: BookChapter, stamp: ChapterContentStamp) {
        guard !Task.isCancelled, processed.mode == chineseConverterMode, canReuseProcessedContent, chapterCache.isCurrent(stamp),
              !processed.body.content.isEmpty, processed.body.diagnostics.isEmpty else { return }
        preparedChapters[chapter] = (processed, stamp)
        while preparedChapters.count > max(preloadCount, 1) + 2
                || preparedChapters.values.reduce(0, {
                    $0 + $1.text.body.content.utf8.count + $1.text.original.content.utf8.count
                }) > 4 * 1024 * 1024 {
            let oldest = preparedChapters.keys.min { $0.index < $1.index }
            let previousIndex = navigationIndex(direction: -1) ?? currentIndex
            if let oldest, oldest.index < previousIndex {
                preparedChapters.removeValue(forKey: oldest)
            } else if let farthest = preparedChapters.keys.max(by: { abs($0.index - currentIndex) < abs($1.index - currentIndex) }) {
                preparedChapters.removeValue(forKey: farthest)
            } else { break }
        }
    }

    // Scrolling can ask for the same chapter while the disk prefetch is still fetching it.
    private func upcomingContent(for job: ChapterCacheJob, source: BookSource,
                                 priority: TaskPriority, forceRefresh: Bool = false) async -> CoordinatedChapterContent {
        guard !Task.isCancelled else { return .init(report: .init(), loadedFromCache: false) }
        let url = job.chapter.url
        if forceRefresh { upcomingRequests.removeValue(forKey: url)?.cancel() }
        if let pending = upcomingRequests[url] { return await pending.value }
        let request = Task.detached(priority: priority) { [book, contentCoordinator] in
            await contentCoordinator.load(book: book, chapter: job.chapter, source: source,
                                          nextChapterURL: job.nextChapterURL, forceRefresh: forceRefresh)
        }
        upcomingRequests[url] = request
        let content = await request.value
        if upcomingRequests[url] == request { upcomingRequests.removeValue(forKey: url) }
        return content
    }

    func cancelPreload() {
        preloadCount = 0
        cancelPreload(keeping: [])
    }

    private func cancelPreload(keeping urls: Set<String>) {
        previousPreparation?.cancel()
        previousPreparation = nil
        preloadTask?.cancel()
        preloadTask = nil
        for (url, request) in upcomingRequests where !urls.contains(url) {
            request.cancel()
            upcomingRequests.removeValue(forKey: url)
        }
    }

    private static func makeParagraphs(_ content: String) -> [ReaderParagraph] {
        let media = ChapterInlineMedia(content)
        let body = content as NSString
        var position = 0
        var output: [ReaderParagraph] = []
        for line in content.components(separatedBy: .newlines) {
            let text = media.items.isEmpty ? line : media.textForReading(body, range: NSRange(location: position, length: line.utf16.count))
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output.append(.init(id: position, text: text))
            }
            position += line.utf16.count + 1
        }
        return output
    }

    private static func validIndex(_ requested: Int, chapters: [BookChapter]) -> Int {
        if chapters.indices.contains(requested), !chapters[requested].isVolume { return requested }
        return chapters.firstIndex(where: { !$0.isVolume }) ?? 0
    }
}
