import Combine
import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct BookDetailRegressionTests {
    @Test func detailReparsesRichIntroWhenRestoringAndClearingUserSettings() {
        let source = BookSource(bookSourceUrl: "https://intro.test", bookSourceName: "源")
        var search = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: "源", type: 0, name: "书")
        search.intro = "<md>**原简介**</md>"
        let model = BookDetailViewModel(searchBook: search, source: source, chapterRepository: InMemoryBookChapterRepository())
        #expect(model.introContent == .markdown("**原简介**"))
        var stored = model.book
        stored.customIntro = "<usehtml><i>自定义</i></usehtml>"
        model.restoreUserSettings(from: stored)
        #expect(model.introContent == .html("<i>自定义</i>"))
        stored.customIntro = nil
        model.restoreUserSettings(from: stored)
        #expect(model.introContent == .markdown("**原简介**"))
        stored.intro = "<useweb><p>更新</p></useweb>"
        model.restoreLibraryBook(from: stored)
        #expect(model.introContent == .web(html: "<p>更新</p>"))
        stored.intro = "<p>普通</p>"
        model.restoreLibraryBook(from: stored)
        #expect(model.introContent == .plain("普通"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func detailCacheCountsOnlyReadableHitsAndSuccessfulWrites(blockWrites: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        var source = BookSource(bookSourceUrl: "https://cache-detail.test", bookSourceName: "测试源")
        var content = ContentRule()
        content.content = "@CSS:h1@text"
        source.ruleContent = content
        let search = SearchBook(bookURL: source.id + "/novel", origin: source.id, originName: "测试源", type: 0, name: "书")
        let model = BookDetailViewModel(searchBook: search, source: source,
                                        service: NetworkBookService(transport: DetailTransport()),
                                        chapterRepository: InMemoryBookChapterRepository(), chapterCache: cache)
        let chapters = ["cached", "book", "missing"].enumerated().map { index, path in
            BookChapter(url: source.id + "/" + path, title: path, bookUrl: search.bookURL, index: index)
        }
        let report = BookSourceSwitchReport(book: model.book, chapters: chapters, exactChapterMatch: true)
        model.applySourceSwitch(report, source: source)
        if blockWrites {
            try Data().write(to: directory)
        } else {
            try await cache.save(.init(bookURL: search.bookURL, chapterURL: chapters[0].url, content: "已下载", sourceID: source.id))
        }

        model.cacheRemaining()
        for await active in model.$isCaching.values where !active { break }

        #expect(model.cacheTotal == 3)
        #expect(model.cacheCompleted == (blockWrites ? 0 : 2))
        #expect(model.cacheFailed == (blockWrites ? 3 : 1))
        if !blockWrites {
            #expect(try await cache.load(bookURL: search.bookURL, chapterURL: chapters[1].url) != nil)
            #expect(try await cache.load(bookURL: search.bookURL, chapterURL: chapters[2].url) == nil)
        }
        model.applySourceSwitch(report, source: source)
        #expect(model.cacheTotal == 0 && model.cacheCompleted == 0 && model.cacheFailed == 0)
    }

    @Test func cancellingPartialCacheDoesNotLeaveACompletionCard() {
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapters = (0..<5).map { BookChapter(url: "\($0)", title: "章", bookUrl: book.bookUrl, index: $0) }
        let model = BookDetailViewModel(demoBook: book, source: .init(bookSourceUrl: "source", bookSourceName: "源"), chapters: chapters)
        #expect(model.isCaching && model.cacheCompleted > 0 && model.cacheCompleted < model.cacheTotal)
        model.cancelCaching()
        #expect(!model.isCaching)
        #expect(model.cacheTotal == 0 && model.cacheCompleted == 0 && model.cacheFailed == 0)
    }

    @Test func shelvedSearchResultUsesStoredDirectoryUntilExplicitRefresh() async throws {
        var source = BookSource(bookSourceUrl: "https://detail-regression.test", bookSourceName: "源")
        var info = BookInfoRule()
        info.tocUrl = "@CSS:a.toc@href"
        source.ruleBookInfo = info
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        let search = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: "源", type: 0, name: "书")
        let book = Book(bookUrl: search.bookURL, name: search.name, origin: source.id)
        let chapters = [BookChapter(url: source.id + "/1", title: "第一章", bookUrl: book.bookUrl, index: 0)]
        let directory = InMemoryBookChapterRepository()
        await directory.save(chapters, bookURL: book.bookUrl)
        let transport = CountingDetailTransport()
        let model = BookDetailViewModel(searchBook: search, source: source, service: .init(transport: transport),
                                        chapterRepository: directory)
        model.restoreLibraryBook(from: book)
        await model.load()
        #expect(model.chapters == chapters)
        #expect(await transport.requestedPaths.isEmpty)
        await model.refresh()
        #expect(model.chapters.count == 2)
        #expect(await transport.requestedPaths.contains("/toc"))
    }

    @Test(arguments: [false, true]) func changedBookAddressIsPublishedOnlyAfterSuccessfulShelfCommit(succeeds: Bool) async {
        var source = BookSource(bookSourceUrl: "https://detail-regression.test", bookSourceName: "源")
        var info = BookInfoRule(); info.tocUrl = "@CSS:a.toc@href"; source.ruleBookInfo = info
        var toc = TocRule(); toc.chapterList = "@CSS:li"; toc.chapterName = "@CSS:a@text"; toc.chapterUrl = "@CSS:a@href"
        toc.preUpdateJs = "java.refreshTocUrl(); book.bookUrl = source.bookSourceUrl + '/rotated'; book.tocUrl = source.bookSourceUrl + '/toc'"
        source.ruleToc = toc
        let search = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: "源", type: 0, name: "书")
        let transport = CountingDetailTransport()
        let model = BookDetailViewModel(searchBook: search, source: source, service: .init(transport: transport),
                                         chapterRepository: InMemoryBookChapterRepository())
        var commits = 0
        await model.load(persistDirectory: false, runPreUpdateScript: true, commitPreparedUpdate: { report in
            commits += 1
            #expect(model.book.bookUrl == search.bookURL)
            #expect(report.book.bookUrl == source.id + "/rotated")
            return succeeds
        })
        #expect(commits == 1)
        #expect(model.book.bookUrl == source.id + (succeeds ? "/rotated" : "/book"))
        #expect(model.state == (succeeds ? .ready : .failed))
        #expect(model.diagnostics.contains { $0.code == "toc.persistence" } == !succeeds)
        #expect(await transport.requestedPaths == ["/book", "/toc"])
        if succeeds {
            // Subsequent refreshes must not reload the stale original search URL.
            await model.refresh(persistDirectory: false)
            #expect(await transport.requestedPaths == ["/book", "/toc", "/rotated", "/toc"])
        }
    }

    @Test(.timeLimit(.minutes(1))) func addingPreviewDuringRefreshCommitsPreparedAddressToShelf() async {
        var source = BookSource(bookSourceUrl: "https://detail-added.test", bookSourceName: "源")
        var info = BookInfoRule()
        info.tocUrl = "@CSS:a.toc@href"
        source.ruleBookInfo = info
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        toc.preUpdateJs = "book.bookUrl = source.bookSourceUrl + '/rotated'"
        source.ruleToc = toc
        let search = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: "源", type: 0, name: "书")
        let transport = SuspendedDetailTransport()
        let directory = InMemoryBookChapterRepository()
        let model = BookDetailViewModel(searchBook: search, source: source, service: .init(transport: transport),
                                        chapterRepository: directory)
        let library = BookLibraryModel(repository: InMemoryBookRepository(), chapterRepository: directory)
        await library.load()
        let refresh = Task { await model.load(in: library, sources: [source], forceRefresh: true) }
        await transport.waitUntilRequested()
        await library.addOrUpdate(model.book)
        await transport.finish()
        await refresh.value
        #expect(model.state == .ready)
        #expect(model.book.bookUrl == source.id + "/rotated")
        #expect(library.books.map(\.bookUrl) == [model.book.bookUrl])
        #expect(await directory.load(bookURL: model.book.bookUrl) == model.chapters)
    }

    @Test(.timeLimit(.minutes(1))) func lateOldDetailCannotOverwriteManualSourceSwitch() async throws {
        var source = BookSource(bookSourceUrl: "https://old-detail.test", bookSourceName: "旧源")
        var info = BookInfoRule()
        info.name = "@CSS:h1@text"
        source.ruleBookInfo = info
        let transport = SuspendedDetailTransport()
        let search = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: "旧源", type: 0, name: "书")
        let model = BookDetailViewModel(searchBook: search, source: source,
            service: NetworkBookService(transport: transport), chapterRepository: InMemoryBookChapterRepository())
        let load = Task { await model.load() }
        await transport.waitUntilRequested()
        let replacementSource = BookSource(bookSourceUrl: "https://new-detail.test", bookSourceName: "新源")
        let replacement = Book(bookUrl: replacementSource.id + "/book", name: "新书名", origin: replacementSource.id)
        let chapters = [BookChapter(url: "new/1", title: "新章", bookUrl: replacement.bookUrl, index: 0)]
        model.applySourceSwitch(.init(book: replacement, chapters: chapters, exactChapterMatch: true), source: replacementSource)
        await transport.finish()
        await load.value
        #expect(model.book == replacement)
        #expect(model.source == replacementSource)
        #expect(model.chapters == chapters)
        #expect(model.state == .ready)
    }
    @Test func unshelvedSearchDetailLoadsWithoutCreatingDatabaseBook() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("detail.sqlite3"))
        var source = BookSource(bookSourceUrl: "https://detail-regression.test", bookSourceName: "测试源")
        var info = BookInfoRule()
        info.name = "@CSS:h1@text"
        info.tocUrl = "@CSS:a.toc@href"
        source.ruleBookInfo = info
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        let search = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: source.bookSourceName,
            type: 0, name: "书")
        let model = BookDetailViewModel(searchBook: search, source: source,
            service: NetworkBookService(transport: DetailTransport()),
            chapterRepository: SQLiteBookChapterRepository(database: database))
        await model.load(persistDirectory: false)
        #expect(model.state == .ready)
        #expect(model.chapters.count == 2)
        #expect(!model.diagnostics.contains { $0.code == "toc.persistence" })
        #expect(try await database.loadBooks().isEmpty)
        #expect(try await database.loadChapters(bookURL: search.bookURL).isEmpty)
    }
    @Test func restoringNewerReadingProgressKeepsNearestRepeatedTitle() {
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let source = BookSource(bookSourceUrl: "source", bookSourceName: "源")
        let chapters = (0..<8).map { BookChapter(url: "\($0)", title: [1, 6].contains($0) ? "番外" : "第\($0)章", bookUrl: book.bookUrl, index: $0) }
        let model = BookDetailViewModel(demoBook: book, source: source, chapters: chapters)
        var stored = book
        stored.durChapterIndex = 6
        stored.durChapterTitle = "番外"
        stored.durChapterTime = 1
        stored.durChapterPos = 123
        model.restoreReadingProgress(from: stored)
        #expect(model.book.durChapterIndex == 6)
        #expect(model.book.durChapterPos == 123)
    }
    @Test func lookingForAReplacementLeavesOriginalSelectedUntilConfirmation() async throws {
        let oldSource = BookSource(bookSourceUrl: "https://old-detail.test", bookSourceName: "旧源")
        var newSource = BookSource(bookSourceUrl: "https://new-detail.test", bookSourceName: "新源")
        newSource.searchUrl = "/search"
        let search = SearchBook(bookURL: oldSource.id + "/book", origin: oldSource.id,
            originName: "旧源", type: 0, name: "书")
        let loader = AutomaticSwitchLoader()
        let switcher = BookSourceSwitchService(searcher: loader, detailLoader: loader,
            chapterLoader: loader, contentLoader: loader)
        let model = BookDetailViewModel(searchBook: search, source: oldSource,
            service: NetworkBookService(transport: DetailTransport()),
            chapterRepository: InMemoryBookChapterRepository(), sourceSwitchService: switcher)
        await model.load(sources: [newSource])
        let suggestion = try #require(model.suggestedSource)
        #expect(model.source.id == oldSource.id)
        #expect(model.book.bookUrl == search.bookURL)
        #expect(suggestion.report.verifiedContent?.content.isEmpty == false)
        model.applySourceSwitch(suggestion.report, source: suggestion.source)
        #expect(model.source.id == newSource.id)
        #expect(model.state == .ready)
        #expect(model.suggestedSource == nil)
    }
    @Test func restoringShelfSourceWithSameURLKeepsSourceAndMetadataConsistent() async {
        let oldSource = BookSource(bookSourceUrl: "https://old-detail.test", bookSourceName: "旧源")
        var newSource = BookSource(bookSourceUrl: "https://new-detail.test", bookSourceName: "新源")
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        newSource.ruleToc = toc
        let search = SearchBook(bookURL: "https://shared.test/book", origin: oldSource.id, originName: oldSource.bookSourceName,
                                type: 0, name: "书")
        let model = BookDetailViewModel(searchBook: search, source: oldSource,
                                        service: NetworkBookService(transport: DetailTransport()),
                                        chapterRepository: InMemoryBookChapterRepository())
        var stored = Book(bookUrl: search.bookURL, name: "书架标题", origin: newSource.id)
        stored.originName = oldSource.bookSourceName
        stored.tocUrl = newSource.id + "/toc"
        stored.durChapterIndex = 1
        stored.durChapterPos = 120
        model.restoreLibraryBook(from: stored, sources: [oldSource, newSource])
        await model.load()
        #expect(model.state == .ready)
        #expect(model.source.id == newSource.id)
        #expect(model.book.origin == newSource.id)
        #expect(model.book.originName == newSource.bookSourceName)
        #expect(model.book.name == stored.name)
        #expect(model.book.durChapterIndex == 1)
        #expect(model.book.durChapterPos == 120)
        #expect(model.chapters.count == 2)
    }

    @Test func refreshAfterSourceSwitchUsesNewBookURLInsteadOfOriginalSearchResult() async {
        var oldSource = BookSource(bookSourceUrl: "https://old-detail.test", bookSourceName: "旧源")
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        oldSource.ruleToc = toc
        var newSource = oldSource
        newSource.bookSourceUrl = "https://new-detail.test"
        let originalSearch = SearchBook(bookURL: oldSource.id + "/book", origin: oldSource.id, originName: "旧源", type: 0, name: "书")
        let model = BookDetailViewModel(searchBook: originalSearch, source: oldSource,
                                        service: NetworkBookService(transport: DetailTransport()),
                                        chapterRepository: InMemoryBookChapterRepository())
        var replacement = Book(bookUrl: newSource.id + "/book", name: "书", origin: newSource.id)
        replacement.tocUrl = newSource.id + "/toc"
        let chapters = [BookChapter(url: newSource.id + "/1", title: "第一章", bookUrl: replacement.bookUrl, index: 0)]
        model.applySourceSwitch(.init(book: replacement, chapters: chapters, exactChapterMatch: true), source: newSource)
        await model.refresh()
        #expect(model.state == .ready)
        #expect(model.book.bookUrl == replacement.bookUrl)
        #expect(model.book.origin == newSource.id)
        #expect(model.chapters.allSatisfy { $0.bookUrl == replacement.bookUrl })
    }

    @Test(arguments: [true, false])
    func returningFromReaderRefreshesProgressSettingsAndSwitchedDirectory(initiallyShelved: Bool) async {
        let old = Book(bookUrl: "old-book", name: "书", author: "作者", origin: "old-source")
        let oldSource = BookSource(bookSourceUrl: old.origin, bookSourceName: "旧源")
        let newSource = BookSource(bookSourceUrl: "new-source", bookSourceName: "新源")
        let chapters = [BookChapter(url: "old-chapter", title: "旧章节", bookUrl: old.bookUrl, index: 0)]
        let directory = InMemoryBookChapterRepository(values: [old.bookUrl: chapters])
        var otherEdition = old
        otherEdition.bookUrl = "different-edition"
        let shelf = initiallyShelved ? [otherEdition, old] : [otherEdition]
        let library = BookLibraryModel(repository: InMemoryBookRepository(books: shelf), chapterRepository: directory)
        let search = SearchBook(bookURL: old.bookUrl, origin: old.origin, originName: "旧源", type: 0, name: old.name)
        let model = BookDetailViewModel(searchBook: search, source: oldSource, chapterRepository: directory)
        let sources = [oldSource, newSource]
        await library.load()
        if !initiallyShelved {
            model.applySourceSwitch(.init(book: old, chapters: chapters, exactChapterMatch: true), source: oldSource)
        }
        await model.load(in: library, sources: sources)
        #expect(model.book.bookUrl == old.bookUrl)
        if !initiallyShelved {
            #expect(!library.contains(model.book))
            #expect(await library.addOrUpdate(model.book, chapters: chapters))
        }
        await library.updateProgress(for: old, chapter: chapters[0], position: 42)
        let reader = ReaderViewModel(book: old, chapters: chapters, initialIndex: 0, source: oldSource)
        model.readerDidFinish(reader, openedFrom: old, in: library)
        #expect(model.book.durChapterPos == 42)
        await library.toggleCanUpdate(for: old)
        await model.load(in: library, sources: sources)
        #expect(model.book.durChapterPos == 42)
        #expect(model.book.canUpdate == false)

        var replacement = model.book
        replacement.bookUrl = "new-book"
        replacement.name = "新源书名"
        replacement.origin = newSource.id
        replacement.originName = newSource.bookSourceName
        replacement.durChapterTitle = "新章节"
        let newChapters = [BookChapter(url: "new-chapter", title: "新章节", bookUrl: replacement.bookUrl, index: 0)]
        #expect(await library.commitSourceSwitch(oldBookURL: old.bookUrl,
            report: .init(book: replacement, chapters: newChapters, exactChapterMatch: true)))
        await model.load(in: library, sources: sources)
        #expect(model.book == replacement)
        #expect(library.contains(model.book))
        #expect(model.source == newSource)
        #expect(model.state == .ready)
        #expect(model.chapters == newChapters)
    }

    @Test func unshelvedPreviewReturnsToItsFinalReaderSourceAndPosition() async throws {
        let defaultsName = "PreviewReading.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let shelf = InMemoryBookRepository()
        let library = BookLibraryModel(repository: shelf, progressDefaults: defaults)
        let old = Book(bookUrl: "preview", name: "书", origin: "preview-source")
        let source = BookSource(bookSourceUrl: old.origin, bookSourceName: "源")
        let oldChapters = [BookChapter(url: "old", title: "原章节", bookUrl: old.bookUrl, index: 0)]
        let detail = BookDetailViewModel(demoBook: old, source: source, chapters: oldChapters)
        let reader = ReaderViewModel(book: old, chapters: oldChapters, initialIndex: 0, source: source)
        await library.updateProgress(for: old, chapter: oldChapters[0], position: 12)
        detail.readerDidFinish(reader, openedFrom: old, in: library)
        #expect(detail.book.durChapterPos == 12)

        let replacement = Book(bookUrl: "other-preview", name: "新书名", origin: "new-source")
        let newSource = BookSource(bookSourceUrl: replacement.origin, bookSourceName: "新源")
        let chapters = (0..<2).map { BookChapter(url: "new\($0)", title: "章节\($0)", bookUrl: replacement.bookUrl, index: $0) }
        reader.applySourceSwitch(.init(book: replacement, chapters: chapters, exactChapterMatch: true), source: newSource)
        await detail.load(in: library, sources: [source, newSource])
        await library.updateProgress(for: replacement, chapter: chapters[1], position: 28)
        detail.readerDidFinish(reader, openedFrom: old, in: library)
        #expect(detail.book.bookUrl == replacement.bookUrl && detail.source == newSource)
        #expect(detail.chapters == chapters && detail.book.durChapterIndex == 1 && detail.book.durChapterPos == 28)
        #expect(library.books.isEmpty)
        #expect(await shelf.load().isEmpty)
    }

    @Test func refreshingSearchDetailPreservesShelfSettingsAndProgress() async {
        var source = BookSource(bookSourceUrl: "https://detail-regression.test", bookSourceName: "测试源")
        var info = BookInfoRule()
        info.canReName = "1"
        info.name = "@CSS:h1@text"
        info.intro = "@CSS:p@text"
        info.tocUrl = "@CSS:a.toc@href"
        source.ruleBookInfo = info
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        let search = SearchBook(
            bookURL: source.bookSourceUrl + "/book", origin: source.bookSourceUrl,
            originName: source.bookSourceName, type: 0, name: "搜索结果"
        )
        var stored = Book(bookUrl: search.bookURL, name: "旧标题", origin: source.bookSourceUrl)
        stored.group = 8
        stored.order = 7
        stored.canUpdate = false
        stored.customTag = "自定义标签"
        stored.customCoverUrl = "https://custom.test/cover"
        stored.customIntro = "自定义简介"
        stored.remark = "读到这里再回看序章"
        var config = BookReadConfig()
        config.pageAnim = 3
        config.ttsEngine = "custom-tts"
        stored.readConfig = config
        stored.syncTime = 900
        stored.durChapterIndex = 1
        stored.durChapterTitle = "第二章"
        stored.durChapterPos = 123
        stored.durChapterTime = 500
        stored.totalChapterNum = 2
        stored.lastCheckCount = 1
        let model = BookDetailViewModel(
            searchBook: search, source: source,
            service: NetworkBookService(transport: DetailTransport()),
            chapterRepository: InMemoryBookChapterRepository()
        )
        model.restoreLibraryBook(from: stored)

        await model.load()

        #expect(model.state == .ready)
        #expect(model.book.name == "最新标题")
        #expect(model.book.intro == "最新简介")
        #expect(model.book.group == stored.group)
        #expect(model.book.order == stored.order)
        #expect(model.book.canUpdate == false)
        #expect(model.book.customTag == stored.customTag)
        #expect(model.book.customCoverUrl == stored.customCoverUrl)
        #expect(model.book.customIntro == stored.customIntro)
        #expect(model.book.remark == stored.remark)
        #expect(model.book.readConfig == stored.readConfig)
        #expect(model.book.syncTime == 900)
        #expect(model.book.durChapterIndex == 1)
        #expect(model.book.durChapterPos == 123)
        #expect(model.book.durChapterTime == 500)
        #expect(model.book.lastCheckCount == 1)
        #expect(model.book.totalChapterNum == 2)

        stored.group = 16
        stored.remark = nil
        stored.canUpdate = true
        stored.durChapterPos = 321
        stored.durChapterTime = 600
        model.restoreUserSettings(from: stored)
        model.restoreReadingProgress(from: stored)
        #expect(model.book.group == 16)
        #expect(model.book.remark == nil)
        #expect(model.book.canUpdate)
        #expect(model.book.durChapterPos == 321)
        #expect(model.book.totalChapterNum == 2)
    }
}

private struct DetailTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        let html = url.path == "/book"
            ? "<h1>最新标题</h1><p>最新简介</p><a class='toc' href='/toc'>目录</a>"
            : "<ul><li><a href='/1'>第一章</a></li><li><a href='/2'>第二章</a></li></ul>"
        return .init(data: Data(html.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

private actor SuspendedDetailTransport: HTTPTransport {
    private var suspended: CheckedContinuation<Void, Never>?
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var released = false

    func data(for request: URLRequest) async throws -> HTTPResponse {
        if !released {
            await withCheckedContinuation { continuation in
                suspended = continuation
                requestWaiter?.resume()
                requestWaiter = nil
            }
        }
        return try await DetailTransport().data(for: request)
    }
    func waitUntilRequested() async {
        if suspended != nil { return }
        await withCheckedContinuation { requestWaiter = $0 }
    }
    func finish() {
        released = true
        suspended?.resume()
        suspended = nil
    }
}

private struct AutomaticSwitchLoader: BookSourceSearching, BookDetailLoading, ChapterListLoading, ChapterContentLoading {
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport {
        let source = sources[0]
        let book = SearchBook(bookURL: source.id + "/book", origin: source.id, originName: source.bookSourceName,
            type: 0, name: keyword)
        return .init(books: [book], outcomes: [.init(sourceID: source.id, books: [book], diagnostics: [])])
    }
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name, origin: source.id))
    }
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        .init(chapters: [BookChapter(url: source.id + "/1", title: "第一章", bookUrl: book.bookUrl, index: 0)])
    }
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: "已验证的新源正文")
    }
}

private actor CountingDetailTransport: HTTPTransport {
    private(set) var requestedPaths: [String] = []
    func data(for request: URLRequest) async throws -> HTTPResponse {
        requestedPaths.append(request.url?.path ?? "")
        return try await DetailTransport().data(for: request)
    }
}
