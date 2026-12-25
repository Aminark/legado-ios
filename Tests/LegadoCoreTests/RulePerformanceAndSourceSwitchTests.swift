import Foundation
import Testing
@testable import LegadoCore

@Suite("Rule Engine Caching and Source Switch Resilience")
struct RulePerformanceAndSourceSwitchTests {
    @Test("BoundedLRUCache evicts least recently used entry")
    func lruCacheEvictionOrder() {
        let cache = BoundedLRUCache<String, Int>(capacity: 2)
        cache.insert(1, forKey: "a")
        cache.insert(2, forKey: "b")
        // Touch "a" so "b" becomes least recently used.
        #expect(cache.value(forKey: "a") == 1)
        cache.insert(3, forKey: "c")
        #expect(cache.value(forKey: "b") == nil)
        #expect(cache.value(forKey: "a") == 1)
        #expect(cache.value(forKey: "c") == 3)
        #expect(cache.count == 2)
    }

    @Test("ThreadLocalDOMCache reuses parsed HTML across field rules without mutating cached tree")
    func domCacheReusesAndPreservesImmutability() throws {
        let cache = ThreadLocalDOMCache.current
        cache.reset()
        let html = """
        <html><body>
          <div class="card">
            <h2 class="title">雪中行</h2>
            <span class="author">青衫</span>
            <div class="body"><p>正文内容</p><script>alert(1)</script><style>.x{}</style></div>
          </div>
        </body></html>
        """
        let evaluator = HTMLRuleEvaluator()
        let title = try evaluator.extractCSS(".title@text", html: html, baseURL: "https://example.com")
        let author = try evaluator.extractCSS(".author@text", html: html, baseURL: "https://example.com")
        let cleanedHTML = try evaluator.extractCSS(".body@html", html: html, baseURL: "https://example.com")
        let fullHTML = try evaluator.extractCSS(".body@all", html: html, baseURL: "https://example.com")

        #expect(title == ["雪中行"])
        #expect(author == ["青衫"])
        #expect(cleanedHTML.first?.contains("<script>") == false)
        #expect(cleanedHTML.first?.contains("<style>") == false)
        // Cached DOM must remain unmutated so @all still sees original markup.
        #expect(fullHTML.first?.contains("<script>") == true)
        #expect(cache.soupMisses == 1)
        #expect(cache.soupHits >= 3)

        let xpathTitle = try evaluator.extractXPath("//h2[@class='title']/text()", html: html)
        let xpathAuthor = try evaluator.extractXPath("//span[@class='author']/text()", html: html)
        #expect(xpathTitle == ["雪中行"])
        #expect(xpathAuthor == ["青衫"])
        #expect(cache.kannaMisses == 1)
        #expect(cache.kannaHits >= 1)
    }

    @Test("RuleExpressionParser and JSONPathEvaluator cache repeated rule evaluations")
    func parserAndJSONPathCaching() throws {
        let parser = RuleExpressionParser()
        let planA = try parser.parse(".item a@href||.alt a@href##\\s+##")
        let planB = try parser.parse(".item a@href||.alt a@href##\\s+##")
        #expect(planA == planB)
        #expect(planA.combination == .fallback)

        let root = try JSONValue.decode(data: Data(#"{"data":{"books":[{"name":"第一本"},{"name":"第二本"}]}}"#.utf8))
        let evaluator = JSONPathEvaluator()
        let first = try evaluator.evaluate(path: "$.data.books[*].name", in: root)
        let second = try evaluator.evaluate(path: "$.data.books[*].name", in: root)
        #expect(first == [.string("第一本"), .string("第二本")])
        #expect(second == first)
    }

    private struct StubSearcher: BookSourceSearching {
        let outcomesBySource: [String: SourceSearchOutcome]

        func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport {
            let outcomes = sources.compactMap { outcomesBySource[$0.id] }
            return BookSearchReport(books: outcomes.flatMap(\.books), outcomes: outcomes)
        }

        func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> {
            let list = sources.compactMap { outcomesBySource[$0.id] }
            return AsyncStream { continuation in
                for item in list { continuation.yield(item) }
                continuation.finish()
            }
        }
    }

    private struct StubDetailLoader: BookDetailLoading {
        func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
            var book = Book(
                bookUrl: searchBook.bookURL,
                name: searchBook.name,
                author: searchBook.author,
                origin: source.id
            )
            book.originName = source.bookSourceName
            book.tocUrl = searchBook.bookURL + "/toc"
            return BookDetailReport(book: book, diagnostics: [])
        }
    }

    private struct StubChapterLoader: ChapterListLoading {
        let chaptersByBookURL: [String: [BookChapter]]

        func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
            ChapterListReport(chapters: chaptersByBookURL[book.bookUrl] ?? [], diagnostics: [])
        }
    }

    private struct StubContentLoader: ChapterContentLoading {
        let contentByChapterURL: [String: String]

        func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
            ChapterContentReport(title: chapter.title, content: contentByChapterURL[chapter.url] ?? "", diagnostics: [])
        }
    }

    @Test("scanCandidates streams progress, latency metadata, and group filtering")
    func scanCandidatesProgressAndFiltering() async {
        var currentBook = Book(
            bookUrl: "https://old.example/b1",
            name: "山海记",
            author: "林木",
            origin: "https://old.example"
        )
        currentBook.originName = "旧源"
        var fast = BookSource(bookSourceUrl: "https://fast.example", bookSourceName: "快源")
        fast.bookSourceGroup = "精选"
        fast.searchUrl = "/s?q={{key}}"
        var slow = BookSource(bookSourceUrl: "https://slow.example", bookSourceName: "慢源")
        slow.bookSourceGroup = "备用"
        slow.searchUrl = "/s?q={{key}}"

        var fastHit = SearchBook(
            bookURL: "https://fast.example/book/1",
            origin: fast.id,
            originName: fast.bookSourceName,
            type: 0,
            name: "山海记",
            author: "林木"
        )
        fastHit.latestChapterTitle = "第200章"
        var slowHit = SearchBook(
            bookURL: "https://slow.example/book/1",
            origin: slow.id,
            originName: slow.bookSourceName,
            type: 0,
            name: "山海记",
            author: "他人"
        )
        slowHit.latestChapterTitle = "第180章"
        let service = BookSourceSwitchService(
            searcher: StubSearcher(outcomesBySource: [
                fast.id: SourceSearchOutcome(sourceID: fast.id, books: [fastHit], diagnostics: [], elapsedMilliseconds: 140),
                slow.id: SourceSearchOutcome(sourceID: slow.id, books: [slowHit], diagnostics: [], elapsedMilliseconds: 1650)
            ])
        )

        var snapshots: [SourceSwitchScanSnapshot] = []
        for await snap in await service.scanCandidates(for: currentBook, sources: [fast, slow]) {
            snapshots.append(snap)
        }
        let final = snapshots.last
        #expect(final?.isFinished == true)
        #expect(final?.completedSources == 2)
        #expect(final?.totalSources == 2)
        #expect(final?.candidates.count == 2)
        #expect(final?.candidates.first?.book.origin == fast.id)
        #expect(final?.candidates.first?.authorMatched == true)
        #expect(final?.candidates.first?.responseMilliseconds == 140)

        var groupFinal: SourceSwitchScanSnapshot?
        for await snap in await service.scanCandidates(for: currentBook, sources: [fast, slow], group: "精选") {
            groupFinal = snap
        }
        #expect(groupFinal?.totalSources == 1)
        #expect(groupFinal?.candidates.map(\.book.origin) == [fast.id])
    }

    @Test("recoverUnavailableSource aligns chapter and skips occupied shelf URLs")
    func recoverUnavailableSourceWorksWhenOriginalSourceMissing() async {
        var currentBook = Book(
            bookUrl: "https://deleted.example/book/9",
            name: "长夜行",
            author: "沈青",
            origin: "https://deleted.example"
        )
        currentBook.originName = "已删书源"
        currentBook.durChapterIndex = 1
        currentBook.durChapterTitle = "第二章 渡口"

        var occupiedSource = BookSource(bookSourceUrl: "https://dup.example", bookSourceName: "重复源")
        occupiedSource.searchUrl = "/s?q={{key}}"
        var healthySource = BookSource(bookSourceUrl: "https://ok.example", bookSourceName: "健康源")
        healthySource.searchUrl = "/s?q={{key}}"

        let dupHit = SearchBook(bookURL: "https://dup.example/book/9", origin: occupiedSource.id, originName: occupiedSource.bookSourceName, type: 0, name: "长夜行", author: "沈青")
        let okHit = SearchBook(bookURL: "https://ok.example/book/9", origin: healthySource.id, originName: healthySource.bookSourceName, type: 0, name: "长夜行", author: "沈青")

        let chapters = [
            BookChapter(url: "https://ok.example/c1", title: "第一章 启程", bookUrl: okHit.bookURL, index: 0),
            BookChapter(url: "https://ok.example/c2", title: "第二章 渡口", bookUrl: okHit.bookURL, index: 1)
        ]

        let service = BookSourceSwitchService(
            searcher: StubSearcher(outcomesBySource: [
                occupiedSource.id: SourceSearchOutcome(sourceID: occupiedSource.id, books: [dupHit], diagnostics: [], elapsedMilliseconds: 90),
                healthySource.id: SourceSearchOutcome(sourceID: healthySource.id, books: [okHit], diagnostics: [], elapsedMilliseconds: 120)
            ]),
            detailLoader: StubDetailLoader(),
            chapterLoader: StubChapterLoader(chaptersByBookURL: [okHit.bookURL: chapters]),
            contentLoader: StubContentLoader(contentByChapterURL: ["https://ok.example/c2": "夜雾漫过渡口，灯火微明。"])
        )

        let recovered = await service.recoverUnavailableSource(
            for: currentBook,
            sources: [occupiedSource, healthySource],
            shelfURLs: [currentBook.bookUrl, dupHit.bookURL]
        )
        #expect(recovered != nil)
        #expect(recovered?.source.id == healthySource.id)
        #expect(recovered?.report.exactChapterMatch == true)
        #expect(recovered?.report.book.durChapterIndex == 1)
        #expect(recovered?.report.book.durChapterTitle == "第二章 渡口")
    }
}
