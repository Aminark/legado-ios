import Foundation
import Testing
@testable import LegadoCore

struct ChapterContentCacheTests {
    @Test func directoryAvailabilityTracksDiskAndDoesNotCountAsReading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let changes = await cache.availability(bookURL: "book", chapterURL: "chapter", sourceID: "source")
        var values = changes.makeAsyncIterator()
        #expect(await values.next() == false)
        var entry = CachedChapterContent(bookURL: "book", chapterURL: "chapter", content: "正文", sourceID: "other")
        try await cache.save(entry)
        #expect(await values.next() == false)
        entry.sourceID = nil
        try await cache.save(entry)
        #expect(await values.next() == true)
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let date = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let reopened = ChapterContentCache(directory: directory)
        let restored = await reopened.availability(bookURL: "book", chapterURL: "chapter", sourceID: "source")
        var afterRestart = restored.makeAsyncIterator()
        #expect(await afterRestart.next() == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.modificationDate] as? Date == date)
        try await cache.remove(bookURL: "book", chapterURL: "chapter")
        #expect(await values.next() == false)
        entry.sourceID = "source"
        try await cache.save(entry)
        #expect(await values.next() == true)
        try await cache.removeAll()
        #expect(await values.next() == false)
    }

    @Test(arguments: [false, true]) func durableCacheMigratesExistingDownloadsAndSurvivesReopening(partial: Bool) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let old = base.appendingPathComponent("Caches/Chapters")
        let support = base.appendingPathComponent("Application Support/ChapterContent")
        let legacy = ChapterContentCache(directory: old)
        try await legacy.save(.init(bookURL: "book", chapterURL: "one", content: "旧版已下载"))
        try await legacy.save(.init(bookURL: "book", chapterURL: "two", content: "第二章", savedAt: 1))
        if partial {
            try await ChapterContentCache(directory: support).save(.init(bookURL: "book", chapterURL: "two", content: "已编辑", savedAt: 2))
        }
        let migrated = ChapterContentCache(liveDirectory: support, legacyDirectory: old)
        #expect(try await migrated.statistics().entries == 2)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        let reopened = ChapterContentCache(liveDirectory: support, legacyDirectory: old)
        #expect(try await reopened.load(bookURL: "book", chapterURL: "one")?.content == "旧版已下载")
        #expect(try await reopened.load(bookURL: "book", chapterURL: "two")?.content == (partial ? "已编辑" : "第二章"))
        try await reopened.removeAll()
        #expect(try await ChapterContentCache(liveDirectory: support, legacyDirectory: old).statistics().entries == 0)
    }

    @Test func rekeyCopiesOnlySafeMatchesAndPreservesOriginalEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let old = Book(bookUrl: "old", name: "书", origin: "source")
        let new = Book(bookUrl: "new", name: "书", origin: "source")
        let titles = ["第一章", "唯一标题", "番外", "番外", "无效来源"]
        let originals = titles.enumerated().map { BookChapter(url: "old/\($0.offset)", title: $0.element, bookUrl: old.bookUrl, index: $0.offset) }
        for chapter in originals {
            try await cache.save(.init(bookURL: old.bookUrl, chapterURL: chapter.url, content: "正文\(chapter.index)",
                                       sourceID: chapter.index == 4 ? "wrong-source" : old.origin))
        }
        let updated = titles.enumerated().map { BookChapter(url: $0.offset == 0 ? "old/0" : "new/\($0.offset)", title: $0.element, bookUrl: new.bookUrl, index: $0.offset) }
        #expect(try await cache.copyContents(from: old, chapters: originals, to: new, chapters: updated) == 2)
        #expect(try await cache.load(bookURL: new.bookUrl, chapterURL: "old/0")?.content == "正文0")
        #expect(try await cache.load(bookURL: new.bookUrl, chapterURL: "new/1")?.content == "正文1")
        for index in 2...4 { #expect(try await cache.load(bookURL: new.bookUrl, chapterURL: "new/\(index)") == nil) }
        for chapter in originals { #expect(try await cache.load(bookURL: old.bookUrl, chapterURL: chapter.url) != nil) }
    }

    @Test(arguments: [0, 1, 2])
    func legacyTextSupplementIsReadableWithoutChangingMediaMetadata(sourceType: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "chapter", title: "章", bookUrl: book.bookUrl, index: 0)
        var source = BookSource(bookSourceUrl: "source", bookSourceName: "源")
        source.bookSourceType = sourceType
        try await cache.save(.init(bookURL: book.bookUrl, chapterURL: chapter.url,
                                   content: "旧正文", supplementalContent: "旧副文", sourceID: source.id))
        let loader = StubChapterLoader(content: "网络正文")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)

        let loaded = await coordinator.load(book: book, chapter: chapter, source: source)

        #expect(loaded.loadedFromCache)
        #expect(loaded.report.content == (sourceType == 0 ? "旧正文\n旧副文" : "旧正文"))
        #expect(loaded.report.supplementalContent == (sourceType == 0 ? nil : "旧副文"))
        #expect(await loader.calls() == 0)
        #expect(try await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url)?.content == "旧正文")
    }

    @Test func failedPageDoesNotTurnPartialContentIntoSuccessfulCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let coordinator = ChapterContentCoordinator(loader: PartialChapterLoader(), cache: cache)
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "chapter", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let source = BookSource(bookSourceUrl: "source", bookSourceName: "源")

        let first = await coordinator.load(book: book, chapter: chapter, source: source)
        let second = await coordinator.load(book: book, chapter: chapter, source: source)

        #expect(first.report.content == "仅第一页")
        #expect(!second.loadedFromCache)
        #expect(second.report.diagnostics.contains { $0.severity == .error })
        #expect(try await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url) == nil)
    }

    @Test func failedForceRefreshRetainsPreviouslyCompleteCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "chapter", title: "第一章", bookUrl: book.bookUrl, index: 0)
        try await cache.save(.init(bookURL: book.bookUrl, chapterURL: chapter.url, content: "完整正文", sourceID: book.origin))
        let coordinator = ChapterContentCoordinator(loader: PartialChapterLoader(), cache: cache)

        let refreshed = await coordinator.load(book: book, chapter: chapter,
                                               source: .init(bookSourceUrl: "source", bookSourceName: "源"), forceRefresh: true)

        #expect(!refreshed.loadedFromCache)
        #expect(refreshed.report.diagnostics.contains { $0.severity == .error })
        #expect(try await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url)?.content == "完整正文")
    }

    @Test func savesLoadsAndSeparatesBooks() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        let first = CachedChapterContent(bookURL: "book-a", chapterURL: "same", title: "一", content: "正文 A")
        let second = CachedChapterContent(bookURL: "book-b", chapterURL: "same", title: "二", content: "正文 B")

        try await cache.save(first)
        try await cache.save(second)

        #expect(try await cache.load(bookURL: "book-a", chapterURL: "same") == first)
        #expect(try await cache.load(bookURL: "book-b", chapterURL: "same") == second)
        let statistics = try await cache.statistics()
        #expect(statistics.entries == 2)
    }

    @Test func removesOnlyRequestedBookAndRejectsEmptyEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        try await cache.save(.init(bookURL: "a", chapterURL: "1", content: "A"))
        try await cache.save(.init(bookURL: "b", chapterURL: "1", content: "B"))

        try await cache.remove(bookURL: "a")

        #expect(try await cache.load(bookURL: "a", chapterURL: "1") == nil)
        #expect(try await cache.load(bookURL: "b", chapterURL: "1")?.content == "B")
        await #expect(throws: ChapterContentCacheError.invalidEntry) {
            try await cache.save(.init(bookURL: "a", chapterURL: "2", content: ""))
        }
    }

    @Test func chapterCacheTracksExtractionAndLoginButKeepsReaderEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ChapterContentCache(directory: root)
        let loader = StubChapterLoader(content: "站点正文")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)
        var source = BookSource(bookSourceUrl: UUID().uuidString, bookSourceName: "源")
        let book = Book(bookUrl: "book", name: "书", origin: source.id)
        let chapter = BookChapter(url: "c", title: "章", bookUrl: book.bookUrl, index: 0)
        let runtime = BookSourceRuntimeStore.shared
        defer { runtime.put(sourceID: source.id, key: "loginInfo", value: "") }
        _ = await coordinator.load(book: book, chapter: chapter, source: source)
        source.bookSourceName = "改名"
        #expect(await coordinator.load(book: book, chapter: chapter, source: source).loadedFromCache)
        var rules = ContentRule()
        rules.content = ".chapter@text"
        source.ruleContent = rules
        #expect(!(await coordinator.load(book: book, chapter: chapter, source: source)).loadedFromCache)
        let cached = await coordinator.cachedContent(book: book, chapter: chapter, source: source)
        let old = try #require(cached?.stamp)
        runtime.put(sourceID: source.id, key: "loginInfo", value: "新配置")
        #expect(!cache.isCurrent(old))
        #expect(await coordinator.cachedContent(book: book, chapter: chapter, source: source) == nil)
        _ = await coordinator.load(book: book, chapter: chapter, source: source)
        try await coordinator.saveEditedContent(book: book, chapter: chapter, title: nil, content: "读者校正")
        source.ruleContent = nil
        let reopened = ChapterContentCoordinator(loader: loader, cache: .init(directory: root))
        #expect(await reopened.load(book: book, chapter: chapter, source: source).report.content == "读者校正")
        #expect(await loader.calls() == 3)
        let refreshed = await reopened.load(book: book, chapter: chapter, source: source, forceRefresh: true)
        #expect(refreshed.report.content == "站点正文")
        #expect(!refreshed.loadedFromCache)
    }

    @Test func changedWebLoginCookiesInvalidateDownloadedChaptersAfterReopening() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try #require(URL(string: "https://\(UUID().uuidString.lowercased()).test"))
        let source = BookSource(bookSourceUrl: url.absoluteString, bookSourceName: "登录源")
        defer { PersistentRuntimeCache.shared.remove("webLoginGeneration_\(source.id)") }
        let book = Book(bookUrl: "book", name: "书", origin: source.id)
        let chapter = BookChapter(url: "c", title: "章", bookUrl: book.bookUrl, index: 0)
        let loader = StubChapterLoader(content: "正文")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: .init(directory: directory))
        _ = await coordinator.load(book: book, chapter: chapter, source: source)
        let signature = source.chapterConfiguration
        let policy = SourceNetworkPolicy()

        await policy.setCookieHeader("session=signed-in", sourceID: source.id, url: url)
        let authenticatedSignature = source.chapterConfiguration
        #expect(authenticatedSignature != signature)
        let generation = try #require(BookSourceRuntimeStore.shared.webLoginGeneration(for: source.id))
        #expect(BookSourceRuntimeStore().webLoginGeneration(for: source.id) == generation)
        let reopened = ChapterContentCoordinator(loader: loader, cache: .init(directory: directory))
        #expect(await reopened.cachedContent(book: book, chapter: chapter, source: source) == nil)
        #expect(!(await reopened.load(book: book, chapter: chapter, source: source)).loadedFromCache)
        await policy.setCookieHeader("session=signed-in", sourceID: source.id, url: url)
        #expect(source.chapterConfiguration == authenticatedSignature)
        #expect(await reopened.load(book: book, chapter: chapter, source: source).loadedFromCache)
        #expect(await loader.calls() == 2)
    }

    @Test func coordinatorUsesDiskCacheBeforeNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = StubChapterLoader(content: "网络正文")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: .init(directory: directory))
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "chapter", title: "章", bookUrl: book.bookUrl, index: 0)
        let source = BookSource(bookSourceUrl: "https://source.test", bookSourceName: "源")

        let first = await coordinator.load(book: book, chapter: chapter, source: source)
        let second = await coordinator.load(book: book, chapter: chapter, source: source)

        #expect(!first.loadedFromCache)
        #expect(second.loadedFromCache)
        #expect(second.report.content == "网络正文")
        #expect(await loader.calls() == 1)
    }

    @Test func removesOneChapterAndForceRefreshesIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ChapterContentCache(directory: directory)
        try await cache.save(.init(bookURL: "book", chapterURL: "one", content: "旧正文"))
        try await cache.save(.init(bookURL: "book", chapterURL: "two", content: "保留正文"))
        try await cache.remove(bookURL: "book", chapterURL: "one")
        #expect(try await cache.load(bookURL: "book", chapterURL: "one") == nil)
        #expect(try await cache.load(bookURL: "book", chapterURL: "two")?.content == "保留正文")

        let loader = StubChapterLoader(content: "刷新正文")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "two", title: "章", bookUrl: book.bookUrl, index: 0)
        let source = BookSource(bookSourceUrl: "https://source.test", bookSourceName: "源")
        let refreshed = await coordinator.load(book: book, chapter: chapter, source: source, forceRefresh: true)

        #expect(!refreshed.loadedFromCache)
        #expect(refreshed.report.content == "刷新正文")
        #expect(await loader.calls() == 1)
    }

    @Test func coordinatorPrefetchesOnce() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = StubChapterLoader(content: "下一章")
        let coordinator = ChapterContentCoordinator(loader: loader, cache: .init(directory: directory))
        let book = Book(bookUrl: "book", name: "书", origin: "source")
        let chapter = BookChapter(url: "next", title: "下一章", bookUrl: book.bookUrl, index: 1)
        let source = BookSource(bookSourceUrl: "https://source.test", bookSourceName: "源")

        #expect(await coordinator.prefetch(book: book, chapter: chapter, source: source))
        #expect(!(await coordinator.prefetch(book: book, chapter: chapter, source: source)))
        #expect(await loader.calls() == 1)
    }

    @Test func cachePlannerSelectsRangeAndSkipsVolumeRows() {
        var chapters = (0..<5).map { BookChapter(url: "c\($0)", title: "第 \($0) 章", bookUrl: "book", index: $0) }
        chapters[2].isVolume = true

        let jobs = ChapterCachePlanner.plan(chapters: chapters, startIndex: 1, limit: 2)

        #expect(jobs.map(\.chapter.index) == [1, 3])
        #expect(jobs.map(\.nextChapterURL) == ["c3", "c4"])
    }

    @Test func cachePlannerClampsStartAndRejectsEmptyLimit() {
        let chapters = (0..<2).map { BookChapter(url: "c\($0)", title: "章", bookUrl: "book", index: $0) }

        #expect(ChapterCachePlanner.plan(chapters: chapters, startIndex: 99).map(\.chapter.index) == [1])
        #expect(ChapterCachePlanner.plan(chapters: chapters, startIndex: 0, limit: 0).isEmpty)
    }
}

private actor StubChapterLoader: ChapterContentLoading {
    private let content: String
    private var callCount = 0

    init(content: String) { self.content = content }

    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        callCount += 1
        return .init(title: chapter.title, content: content)
    }

    func calls() -> Int { callCount }
}

private struct PartialChapterLoader: ChapterContentLoading {
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: "仅第一页", diagnostics: [.init(severity: .error, code: "content.request", message: "第二页加载失败", rule: chapter.url)])
    }
}
