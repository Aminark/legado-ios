import Combine
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class BookDetailViewModel: ObservableObject {
    enum State: Equatable { case idle, loading, findingSource, ready, failed }
    @Published private(set) var suggestedSource: AvailableBookSource?
    typealias PreparedUpdateCommit = @MainActor (BookUpdateReport) async -> Bool

    @Published private(set) var state: State = .idle
    @Published private(set) var book: Book {
        didSet {
            if book.displayIntro != oldValue.displayIntro {
                introContent = Self.parseIntro(book.displayIntro)
            }
        }
    }
    @Published private(set) var introContent: BookIntroContent?
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var diagnostics: [RuleDiagnostic] = []
    @Published private(set) var isCaching = false
    @Published private(set) var cacheCompleted = 0
    @Published private(set) var cacheFailed = 0
    @Published private(set) var cacheTotal = 0

    @Published private(set) var source: BookSource
    private var searchBook: SearchBook?
    private let service: NetworkBookService
    private let updateCoordinator: BookUpdateCoordinator
    private let contentCoordinator: ChapterContentCoordinator
    private let sourceSwitchService: BookSourceSwitchService
    private var cacheTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var restoredShelfBook = false
    private weak var observedLibrary: BookLibraryModel?
    private var shelfURLSubscription: AnyCancellable?
    private var switchedShelfURL: String?
    private(set) var usedStoredDirectory = false

    init(
        searchBook: SearchBook,
        source: BookSource,
        service: NetworkBookService = .init(),
        chapterRepository: any BookChapterRepository = AppBookChapterRepository.live(),
        chapterCache: ChapterContentCache = .live(),
        sourceSwitchService: BookSourceSwitchService? = nil
    ) {
        self.searchBook = searchBook
        self.source = source
        self.service = service
        let chapters = chapterRepository
        updateCoordinator = BookUpdateCoordinator(repository: chapters, loader: service)
        contentCoordinator = ChapterContentCoordinator(loader: service, cache: chapterCache)
        self.sourceSwitchService = sourceSwitchService ?? BookSourceSwitchService(
            detailLoader: service,
            chapterLoader: service,
            contentLoader: service
        )
        var book = Book(
            bookUrl: searchBook.bookURL,
            name: searchBook.name,
            author: searchBook.author,
            origin: source.bookSourceUrl
        )
        book.originName = source.bookSourceName
        book.coverUrl = searchBook.coverURL
        book.intro = searchBook.intro
        book.kind = searchBook.kind
        self.book = book
        introContent = Self.parseIntro(book.displayIntro)
    }

    init(book: Book, source: BookSource, service: NetworkBookService = .init()) {
        searchBook = nil
        self.book = book
        introContent = Self.parseIntro(book.displayIntro)
        self.source = source
        self.service = service
        let chapters = AppBookChapterRepository.live()
        updateCoordinator = BookUpdateCoordinator(repository: chapters, loader: service)
        contentCoordinator = ChapterContentCoordinator(loader: service)
        sourceSwitchService = BookSourceSwitchService(
            detailLoader: service,
            chapterLoader: service,
            contentLoader: service
        )
    }

    init(demoBook: Book, source: BookSource, chapters: [BookChapter]) {
        searchBook = nil
        book = demoBook
        introContent = Self.parseIntro(demoBook.displayIntro)
        self.source = source
        service = .init()
        updateCoordinator = .init()
        contentCoordinator = .init()
        sourceSwitchService = .init()
        self.chapters = chapters
        state = .ready
        isCaching = true
        cacheCompleted = 2
        cacheTotal = chapters.filter { !$0.isVolume }.count
    }

    private static func parseIntro(_ intro: String?) -> BookIntroContent? {
        guard let intro else { return nil }
        let content = BookIntroContent.parse(intro)
        switch content {
        case .plain(""), .html(""), .web(html: ""), .markdown(""): return nil
        default: return content
        }
    }

    func load(in library: BookLibraryModel, sources: [BookSource], forceRefresh: Bool = false) async {
        observeShelf(library)
        if !forceRefresh { restoreSourceAfterReading(from: library.books, sources: sources) }
        if state == .idle, let stored = library.books.first(where: { $0.bookUrl == book.bookUrl }) {
            restoreLibraryBook(from: stored, sources: sources)
        }

        let requestedBook = book
        let loadsDirectory = forceRefresh || state == .idle
        if loadsDirectory {
            let commit: PreparedUpdateCommit = { report in
                guard library.contains(requestedBook) else { return true }
                return await library.commitPreparedUpdate(requestedBook: requestedBook, report: report)
            }
            if forceRefresh {
                await refresh(sources: sources, persistDirectory: false, commitPreparedUpdate: commit)
            } else {
                await load(sources: sources, persistDirectory: false, runPreUpdateScript: library.contains(requestedBook),
                           commitPreparedUpdate: commit)
            }
        }

        guard !Task.isCancelled else { return }
        guard let stored = library.books.first(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) else {
            restoreReadingProgress(library.pendingReadingProgress(for: book))
            return
        }
        restoreUserSettings(from: stored)
        restoreReadingProgress(from: stored)
        if loadsDirectory, state == .ready, !usedStoredDirectory,
           requestedBook.bookUrl == book.bookUrl, requestedBook.origin == book.origin {
            let report = BookSourceSwitchReport(book: book, chapters: chapters, exactChapterMatch: true)
            if !(await library.commitSourceSwitch(oldBookURL: book.bookUrl, report: report)) {
                reportDirectorySaveFailure(library.errorMessage)
            }
        }
    }

    private func observeShelf(_ library: BookLibraryModel) {
        guard observedLibrary !== library else { return }
        observedLibrary = library
        switchedShelfURL = nil
        shelfURLSubscription = library.bookURLChanges.sink { [weak self] change in
            guard let self, (switchedShelfURL ?? book.bookUrl) == change.from else { return }
            switchedShelfURL = change.to == book.bookUrl ? nil : change.to
        }
    }

    func readerDidFinish(_ reader: ReaderViewModel, openedFrom original: Book, in library: BookLibraryModel) {
        let sameEdition = reader.book.bookUrl == book.bookUrl && reader.book.origin == book.origin
        guard sameEdition || (original.bookUrl == book.bookUrl && original.origin == book.origin) else { return }
        if !sameEdition {
            applySourceSwitch(.init(book: reader.book, chapters: reader.chapters, exactChapterMatch: true),
                              source: reader.imageSource)
        }
        if let stored = library.books.first(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) {
            restoreUserSettings(from: stored)
            restoreReadingProgress(from: stored)
        } else {
            restoreReadingProgress(library.pendingReadingProgress(for: book))
        }
    }

    func load(sources: [BookSource] = [], persistDirectory: Bool = true, runPreUpdateScript: Bool? = nil, forceRefresh: Bool = false,
              commitPreparedUpdate: PreparedUpdateCommit? = nil) async {
        guard state == .idle else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        state = .loading
        suggestedSource = nil
        usedStoredDirectory = false
        if searchBook == nil || restoredShelfBook {
            let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
            guard acceptsLoad(generation) else { return }
            if !stored.isEmpty {
                chapters = stored
                state = .ready
                if !forceRefresh, BookshelfReadViewModel.matchesReadingProgress(book, chapters: stored) {
                    usedStoredDirectory = true
                    return
                }
            }
        }
        if let searchBook {
            let detail = await service.loadDetail(searchBook: searchBook, source: source)
            guard acceptsLoad(generation) else { return }
            let details = detail.book
            book.name = details.name
            book.author = details.author
            book.originName = details.originName
            if !details.tocUrl.isEmpty { book.tocUrl = details.tocUrl }
            book.type = details.type
            book.kind = details.kind ?? book.kind
            book.coverUrl = details.coverUrl ?? book.coverUrl
            book.intro = details.intro ?? book.intro
            book.charset = details.charset ?? book.charset
            book.wordCount = details.wordCount ?? book.wordCount
            book.latestChapterTitle = details.latestChapterTitle ?? book.latestChapterTitle
            book.originOrder = details.originOrder
            book.variable = details.variable ?? book.variable
            diagnostics += detail.diagnostics
        }
        let oldBookURL = book.bookUrl
        let toc = await updateCoordinator.refresh(book: book, source: source, persistDirectory: persistDirectory,
                                                  runPreUpdateScript: runPreUpdateScript ?? (searchBook == nil), isFromBookInfo: searchBook != nil)
        guard acceptsLoad(generation) else { return }
        if toc.refreshed, toc.book.bookUrl != oldBookURL, let commitPreparedUpdate,
           !(await commitPreparedUpdate(toc)) {
            diagnostics += toc.diagnostics
            diagnostics.append(.init(severity: .error, code: "toc.persistence",
                message: "更新后的书籍地址保存失败，已保留原书籍和阅读位置。", rule: oldBookURL))
            state = chapters.isEmpty ? .failed : .ready
            return
        }
        guard acceptsLoad(generation) else { return }
        if !toc.chapters.isEmpty { chapters = toc.chapters }
        diagnostics += toc.diagnostics
        book = toc.book
        if book.bookUrl != oldBookURL { searchBook = nil }
        if !chapters.isEmpty {
            state = .ready
            return
        }

        state = .findingSource
        let suggestion = await sourceSwitchService.firstAvailableSource(for: book, sources: sources)
        guard acceptsLoad(generation) else { return }
        suggestedSource = suggestion
        state = .failed
    }

    private func acceptsLoad(_ generation: Int) -> Bool {
        guard generation == loadGeneration else { return false }
        guard !Task.isCancelled else { state = .idle; return false }
        return true
    }

    func cacheNextTen() { startCaching(limit: 10) }

    func cacheRemaining() { startCaching(limit: nil) }

    func cancelCaching() {
        cacheTask?.cancel()
        cacheTask = nil
        isCaching = false
        cacheCompleted = 0
        cacheFailed = 0
        cacheTotal = 0
    }

    func applySourceSwitch(_ report: BookSourceSwitchReport, source: BookSource) {
        loadGeneration &+= 1
        switchedShelfURL = nil
        suggestedSource = nil
        cancelCaching()
        searchBook = nil
        book = report.book
        chapters = report.chapters
        diagnostics = report.diagnostics
        self.source = source
        state = .ready
    }

    func reportDirectorySaveFailure(_ message: String?) {
        diagnostics.append(.init(severity: .error, code: "toc.persistence",
            message: message ?? "目录保存失败，已保留原有缓存。", rule: book.bookUrl))
    }

    func restoreLibraryBook(from stored: Book, sources: [BookSource] = []) {
        guard state == .idle, stored.bookUrl == book.bookUrl else { return }
        if stored.origin != source.id,
           let resolved = sources.first(where: { $0.id == stored.origin }) {
            source = resolved
            searchBook = nil
        }
        restoredShelfBook = stored.origin == source.id
        book = stored
        book.origin = source.id
        book.originName = source.bookSourceName
    }

    func restoreSourceAfterReading(from books: [Book], sources: [BookSource]) {
        guard state == .ready,
              let stored = books.first(where: { $0.bookUrl == (switchedShelfURL ?? book.bookUrl) }),
              stored.bookUrl != book.bookUrl || stored.origin != book.origin,
              let source = sources.first(where: { $0.id == stored.origin }) else { return }
        cancelCaching()
        switchedShelfURL = nil
        book = stored
        self.source = source
        searchBook = nil
        chapters = []
        diagnostics = []
        state = .idle
    }

    func restoreUserSettings(from stored: Book) {
        guard stored.bookUrl == book.bookUrl else { return }
        book.group = stored.group
        book.order = stored.order
        book.customTag = stored.customTag
        book.customCoverUrl = stored.customCoverUrl
        book.customIntro = stored.customIntro
        book.remark = stored.remark
        book.canUpdate = stored.canUpdate
        book.readConfig = stored.readConfig
        book.syncTime = stored.syncTime
    }

    func restoreReadingProgress(from stored: Book) {
        guard stored.bookUrl == book.bookUrl else { return }
        restoreReadingProgress(BookProgress(book: stored))
    }

    private func restoreReadingProgress(_ progress: BookProgress?) {
        guard let stored = progress, stored.durChapterTime > book.durChapterTime else { return }
        let chapterIndex = stored.durChapterTitle.flatMap { title in
            let position = min(max(stored.durChapterIndex, 0), max(chapters.count - 1, 0))
            return chapters.indices.filter { !chapters[$0].isVolume && chapters[$0].title == title }
                .min { abs($0 - position) < abs($1 - position) }
        } ?? stored.durChapterIndex
        guard chapters.indices.contains(chapterIndex), !chapters[chapterIndex].isVolume else { return }
        book.durChapterIndex = chapterIndex
        book.durChapterTitle = chapters[chapterIndex].title
        book.durChapterPos = stored.durChapterPos
        book.durChapterTime = stored.durChapterTime
    }

    func refresh(sources: [BookSource] = [], persistDirectory: Bool = true,
                 commitPreparedUpdate: PreparedUpdateCommit? = nil) async {
        cancelCaching()
        chapters = []
        diagnostics = []
        state = .idle
        await load(sources: sources, persistDirectory: persistDirectory, runPreUpdateScript: true, forceRefresh: true,
                   commitPreparedUpdate: commitPreparedUpdate)
    }

    private func startCaching(limit: Int?) {
        cancelCaching()
        let start = min(max(book.durChapterIndex, 0), max(chapters.count - 1, 0))
        let jobs = ChapterCachePlanner.plan(chapters: chapters, startIndex: start, limit: limit)
        guard !jobs.isEmpty else { return }

        isCaching = true
        cacheTotal = jobs.count
        let coordinator = contentCoordinator
        let currentBook = book
        let currentSource = source
        cacheTask = Task { [weak self] in
            await withTaskGroup(of: Bool.self) { group in
                var next = 0
                func enqueue() {
                    guard next < jobs.count else { return }
                    let job = jobs[next]
                    next += 1
                    group.addTask {
                        guard !Task.isCancelled else { return false }
                        let result = await coordinator.load(
                            book: currentBook,
                            chapter: job.chapter,
                            source: currentSource,
                            nextChapterURL: job.nextChapterURL
                        )
                        // Both cache hits and successful writes have a stamp.
                        // Downloaded text alone may be partial or fail to save.
                        return result.stamp != nil
                    }
                }
                for _ in 0..<min(3, jobs.count) { enqueue() }
                while let cached = await group.next() {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        break
                    }
                    if cached { self?.cacheCompleted += 1 }
                    else { self?.cacheFailed += 1 }
                    enqueue()
                }
            }
            guard !Task.isCancelled else { return }
            self?.isCaching = false
            self?.cacheTask = nil
        }
    }
}
