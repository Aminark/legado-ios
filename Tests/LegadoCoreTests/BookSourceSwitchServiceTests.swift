import Foundation
import Testing
@testable import LegadoCore

struct BookSourceSwitchServiceTests {
    @Test(arguments: ["第十二章 归途", "第１２章 · 归途", "12、归途", "第十二章"])
    func recoversOnlyVerifiedChapterAndReportsProgress(title: String) async throws {
        var book = Book(bookUrl: "original", name: "旅途", author: "李文", origin: "original")
        book.durChapterIndex = 0
        book.durChapterTitle = title
        book.durChapterPos = 1
        let chapters = ["序章", "第12章 归途", "尾声"].enumerated().map {
            BookChapter(url: "page-\($0.offset)", title: $0.element, bookUrl: "other-book", index: $0.offset)
        }
        let content = RecordingSwitchContentLoader()
        let fixture = ChapterLookupFixture(chapters: chapters, content: content)
        var disabled = fixture.source
        disabled.bookSourceUrl = "disabled"
        disabled.enabled = false
        var comic = fixture.source
        comic.bookSourceUrl = "comic"
        comic.bookSourceType = 2
        var original = fixture.source
        original.bookSourceUrl = book.origin
        let counter = LookupCounter()
        let match = try #require(await fixture.service.findReadableChapter(
            for: book, sourceType: 0, sources: [disabled, original, comic, fixture.source, fixture.source]
        ) { checked, total in await counter.record(checked, total) })
        #expect(await counter.values == [[0, 1], [1, 1]])
        #expect(match.source.id == fixture.source.id)
        #expect(match.report.exactChapterMatch)
        #expect(match.report.book.durChapterIndex == 1)
        #expect(match.report.book.durChapterPos == 1)
        #expect(match.report.verifiedContent?.content == "验证后的正文")
        #expect(match.report.verifiedConfiguration == fixture.source.chapterConfiguration)
        #expect(await content.chapterURL == "page-1")
        #expect(await content.nextURL == "page-2")
    }

    @Test(arguments: [
        ["第12章 归途", "第12章 归途"], ["第12章 离家"], ["第11章 归途"],
        ["第12章", "第十二章"], ["第八章 春雨", "无关的番外"],
        ["第12章 归途", "第十二章 归途"], ["第二卷 第十二章 归途"], ["12.离家"]
    ])
    func automaticChapterRecoveryRejectsConflictsAndAmbiguityBeforeLoadingBody(titles: [String]) async {
        var book = Book(bookUrl: "original", name: "旅途", author: "李文", origin: "original")
        book.durChapterTitle = "第12章 归途"
        let chapters = titles.enumerated().map {
            BookChapter(url: "page-\($0.offset)", title: $0.element, bookUrl: "other-book", index: $0.offset)
        }
        let content = RecordingSwitchContentLoader()
        let fixture = ChapterLookupFixture(chapters: chapters, content: content)
        let match = await fixture.service.findReadableChapter(for: book, sourceType: 0, sources: [fixture.source]) { _, _ in }
        #expect(match == nil)
        #expect(await content.chapterURL == nil)
    }

    @Test(arguments: [true, false]) func lookupSkipsOtherShelfEntriesButAllowsSameURLSwitch(sameURL: Bool) async {
        var book = Book(bookUrl: sameURL ? "other-book" : "original", name: "旅途", author: "李文", origin: "original")
        book.durChapterTitle = "序言"
        let content = RecordingSwitchContentLoader()
        let fixture = ChapterLookupFixture(chapters: [.init(url: "intro", title: "序言", bookUrl: "other-book", index: 0)],
                                           content: content)
        let match = await fixture.service.findReadableChapter(
            for: book, sourceType: 0, sources: [fixture.source], shelfURLs: ["other-book"]
        ) { _, _ in }
        #expect((match != nil) == sameURL)
        #expect(await content.chapterURL == (sameURL ? "intro" : nil))
    }

    @Test(arguments: [("张华", "李文"), ("李文", "张华"), ("", "未知作者")])
    func recoveryRequiresEvidenceOfKnownAuthor(search: String, detail: String) async {
        var book = Book(bookUrl: "original", name: "旅途", author: "李文", origin: "original")
        book.durChapterTitle = "序言"
        let content = RecordingSwitchContentLoader()
        let fixture = ChapterLookupFixture(chapters: [.init(url: "intro", title: "序言", bookUrl: "other-book", index: 0)],
                                           content: content, searchAuthor: search, detailAuthor: detail)
        let match = await fixture.service.findReadableChapter(for: book, sourceType: 0, sources: [fixture.source]) { _, _ in }
        #expect(match == nil)
        #expect(await content.chapterURL == nil)
    }

    @Test(arguments: [true, false]) func previewFailureNamesTheFailedStep(directory: Bool) async throws {
        let book = Book(bookUrl: "original", name: "旅途", author: "李文", origin: "original")
        let error = RuleDiagnostic(severity: .error, code: "request.failed", message: "请求超时", rule: "url")
        let chapters = [BookChapter(url: "intro", title: "序言", bookUrl: "other-book", index: 0)]
        let loader = StubSwitchLoader(chapters: chapters, diagnostics: directory ? [error] : [])
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader(diagnostics: directory ? [] : [error]))
        do {
            _ = try await service.preview(current: book,
                candidate: SearchBook(bookURL: "other-book", origin: "other", originName: "测试", type: 0, name: book.name),
                source: .init(bookSourceUrl: "other", bookSourceName: "测试"))
            Issue.record("不完整的内容无法作为换源预览")
        } catch let failure as SourcePreviewError {
            #expect(failure.localizedDescription.contains(directory ? "目录" : "正文"))
            #expect(failure.localizedDescription.contains("请求超时"))
        }
    }

    @Test func loadsCandidateDirectoryWithExistingReadingConfiguration() async {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.readConfig = BookReadConfig()
        current.readConfig?.reverseToc = true
        let loader = RecordingSwitchDirectoryLoader()
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
            contentLoader: SwitchContentLoader())
        _ = await service.prepareSwitch(current: current,
            candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
            source: BookSource(bookSourceUrl: "new", bookSourceName: "新源"))
        #expect(await loader.readConfig?.reverseToc == true)
    }

    @Test func repeatedChapterTitlesResolveNearCurrentPosition() {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.totalChapterNum = 30
        current.durChapterIndex = 23
        current.durChapterTitle = "番外"
        current.durChapterPos = 88
        let chapters = (0..<31).map {
            BookChapter(url: "new/\($0)", title: [1, 24].contains($0) ? "番外" : "第\($0)章", bookUrl: "new", index: $0)
        }
        let report = BookSourceProgressMapper().migrate(current: current,
            replacement: Book(bookUrl: "new", name: "书"), chapters: chapters, now: 100)
        #expect(report.book.durChapterIndex == 24)
        #expect(report.book.durChapterPos == 88)
    }

    @Test(arguments: ["第一百零二章 旧的标题", "第１０２章 旧的标题", "102、旧的标题"])
    func recognizesEquivalentChapterNumbers(title: String) {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.totalChapterNum = 120
        current.durChapterIndex = 101
        current.durChapterTitle = title
        let chapters = (0..<122).map {
            BookChapter(url: "new/\($0)", title: $0 == 103 ? "第102章 新的标题" : "第\($0 + 1000)章", bookUrl: "new", index: $0)
        }
        let report = BookSourceProgressMapper().migrate(current: current,
            replacement: Book(bookUrl: "new", name: "书"), chapters: chapters, now: 100)
        #expect(report.book.durChapterIndex == 103)
    }

    @Test(arguments: [Int.min, -1, 0, Int.max]) func invalidImportedPositionsRemainBounded(index: Int) {
        var current = Book(bookUrl: "old", name: "书")
        current.totalChapterNum = Int.max
        current.durChapterIndex = index
        current.durChapterTitle = "第99999999999999999999999999999999999章"
        let chapters = [BookChapter(url: "new/1", title: "序", bookUrl: "new", index: 0)]
        let report = BookSourceProgressMapper().migrate(current: current,
            replacement: Book(bookUrl: "new", name: "书"), chapters: chapters, now: 100)
        #expect(report.book.durChapterIndex == 0)
        #expect(!report.exactChapterMatch)
    }

    @Test(arguments: [false, true]) func refusesPartiallyLoadedDirectoryOrBody(directoryFailed: Bool) async {
        let diagnostic = RuleDiagnostic(severity: .error, code: "request.failed", message: "分页加载失败", rule: "next")
        let loader = StubSwitchLoader(
            chapters: [BookChapter(url: "chapter", title: "第一章", bookUrl: "new", index: 0)],
            diagnostics: directoryFailed ? [diagnostic] : []
        )
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader(diagnostics: directoryFailed ? [] : [diagnostic]))
        let report = await service.prepareSwitch(current: Book(bookUrl: "old", name: "书", origin: "old"),
            candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
            source: BookSource(bookSourceUrl: "new", bookSourceName: "新源"))

        #expect(report == nil)
    }

    @Test(.timeLimit(.minutes(1))) func automaticRecoveryUsesEarlyValidSourceWithoutWaitingForSlowSources() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: SourceSearchOutcome.self)
        defer { continuation.finish() }
        let loader = CandidateAwareSwitchLoader()
        let service = BookSourceSwitchService(searcher: StreamingSwitchSearch(stream: stream),
                                              detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader())
        var source = BookSource(bookSourceUrl: "valid", bookSourceName: "好源")
        source.searchUrl = "/search"
        let candidate = SearchBook(bookURL: "valid-book", origin: "valid", originName: "好源", type: 0, name: "书")
        continuation.yield(.init(sourceID: "valid", books: [candidate], diagnostics: []))
        let result = await service.firstAvailableSource(for: Book(bookUrl: "old-book", name: "书", origin: "old"), sources: [source])
        #expect(result?.source.id == "valid")
        #expect(result?.report.chapters.first?.title == "有效目录")
    }

    @Test(.timeLimit(.minutes(1))) func streamsCandidatesBeforeAllSourcesFinishAndKeepsDistinctOrigins() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: SourceSearchOutcome.self)
        defer { continuation.finish() }
        let service = BookSourceSwitchService(searcher: StreamingSwitchSearch(stream: stream))
        let book = Book(bookUrl: "old-book", name: "书", author: "作者", origin: "old")
        let sources = ["a", "b"].map { id in
            var source = BookSource(bookSourceUrl: id, bookSourceName: id)
            source.searchUrl = "/search"
            return source
        }
        var iterator = await service.candidateUpdates(for: book, sources: sources).makeAsyncIterator()
        let first = SearchBook(bookURL: "shared-url", origin: "a", originName: "A", type: 0, name: "书", author: "作者")
        continuation.yield(.init(sourceID: "a", books: [first], diagnostics: []))
        let early = try #require(await iterator.next())
        #expect(early.map(\.book.origin) == ["a"])
        var second = first
        second.origin = "b"
        continuation.yield(.init(sourceID: "b", books: [second, second], diagnostics: []))
        let updated = try #require(await iterator.next())
        #expect(Set(updated.map(\.book.origin)) == ["a", "b"])
        #expect(Set(updated.map(\.id)).count == 2)
        continuation.finish()
        #expect(await iterator.next() == nil)
    }

    @Test func ranksExactAuthorAndExcludesCurrentSource() async {
        var current = Book(bookUrl: "old", name: "长夜里的灯", author: "林舟", origin: "old-source")
        current.originName = "旧源"
        let exact = SearchBook(bookURL: "new-a", origin: "source-a", originName: "甲源", type: 0, name: "长夜里的灯", author: "作者：林舟")
        let otherAuthor = SearchBook(bookURL: "new-b", origin: "source-b", originName: "乙源", type: 0, name: "长夜里的灯", author: "另一位")
        let wrongTitle = SearchBook(bookURL: "new-c", origin: "source-c", originName: "丙源", type: 0, name: "长夜的灯", author: "林舟")
        let report = BookSearchReport(books: [], outcomes: [
            .init(sourceID: "source-a", books: [exact], diagnostics: []),
            .init(sourceID: "source-b", books: [otherAuthor], diagnostics: []),
            .init(sourceID: "source-c", books: [wrongTitle], diagnostics: [])
        ])
        let service = BookSourceSwitchService(searcher: StubSwitchSearch(report: report))
        let sources = ["old-source", "source-a", "source-b", "source-c"].map {
            var source = BookSource(bookSourceUrl: $0, bookSourceName: $0)
            source.searchUrl = "/search"
            return source
        }

        let candidates = await service.candidates(for: current, sources: sources)

        #expect(candidates.map(\.book.bookURL) == ["new-a", "new-b"])
        #expect(candidates[0].score > candidates[1].score)
    }

    @Test(arguments: [0, 1])
    func sourceSwitchKeepsAudioAndTextPositionsSeparate(type: Int) async {
        var current = Book(bookUrl: "old", name: "旅途", origin: "old-source")
        current.type = type
        var text = BookSource(bookSourceUrl: "https://text.test", bookSourceName: "文字")
        text.searchUrl = "/search"
        var audio = BookSource(bookSourceUrl: "https://audio.test", bookSourceName: "有声")
        audio.searchUrl = "/search"
        audio.bookSourceType = 1
        let sources = [text, audio]
        let books = sources.map {
            SearchBook(bookURL: $0.id + "/book", origin: $0.id, originName: $0.bookSourceName,
                       type: $0.bookSourceType, name: current.name)
        }
        let outcomes = books.map { SourceSearchOutcome(sourceID: $0.origin, books: [$0], diagnostics: []) }
        let searcher = StubSwitchSearch(report: .init(books: books, outcomes: outcomes))
        let matches = await BookSourceSwitchService(searcher: searcher).candidates(for: current, sources: sources)
        #expect(matches.map(\.book.origin) == [sources[type].id])
    }

    @Test func audioPreviewRejectsProseAndPreservesProgressForValidStreams() async throws {
        var current = Book(bookUrl: "old", name: "旅途", origin: "old-source")
        current.type = 1
        current.durChapterTitle = "第一集"
        current.durChapterPos = 15_234
        current.readConfig = BookReadConfig()
        current.readConfig?.playSpeed = 1.5
        var audio = BookSource(bookSourceUrl: "https://audio.test", bookSourceName: "有声")
        audio.bookSourceType = 1
        let candidate = SearchBook(bookURL: audio.id + "/book", origin: audio.id, originName: audio.bookSourceName,
                                   type: 1, name: current.name)
        let loader = StubSwitchLoader(chapters: [.init(url: "/1", title: "第一集", bookUrl: candidate.bookURL, index: 0)])
        let invalid = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader, contentLoader: SwitchContentLoader())
        #expect(await invalid.prepareSwitch(current: current, candidate: candidate, source: audio) == nil)
        let valid = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
                                            contentLoader: SwitchContentLoader(body: "/one.mp3"))
        let result = try await valid.preview(current: current, candidate: candidate, source: audio)
        #expect(result.verifiedContent?.content == "/one.mp3")
        #expect(result.book.durChapterPos == current.durChapterPos)
        #expect(result.book.readConfig == current.readConfig)
    }

    @Test func preservesCharacterPositionWhenChapterTitleMatches() {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.customTag = "收藏"
        current.remark = "重读第五章"
        current.group = 8
        current.totalChapterNum = 10
        current.durChapterIndex = 4
        current.durChapterTitle = "第五章 · 重逢"
        current.durChapterPos = 388
        current.durChapterTime = 77
        var readConfig = BookReadConfig()
        readConfig.pageAnim = 3
        readConfig.useReplaceRule = false
        current.readConfig = readConfig
        let replacement = Book(bookUrl: "new", name: "书", origin: "new")
        let chapters = (0..<8).map {
            BookChapter(url: "n\($0)", title: $0 == 6 ? "第五章 重逢" : "第\($0)章", bookUrl: "new", index: $0)
        }

        let report = BookSourceProgressMapper().migrate(current: current, replacement: replacement, chapters: chapters, now: 100)

        #expect(report.exactChapterMatch)
        #expect(report.book.durChapterIndex == 6)
        #expect(report.book.durChapterPos == 388)
        #expect(report.book.durChapterTime == 77)
        #expect(report.book.customTag == "收藏")
        #expect(report.book.remark == current.remark)
        #expect(report.book.group == 8)
        #expect(report.book.readConfig == current.readConfig)
    }

    @Test func fallsBackToExistingIndexAndResetsCharacterOffset() {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.totalChapterNum = 11
        current.durChapterIndex = 5
        current.durChapterTitle = "旧目录章节"
        current.durChapterPos = 999
        let replacement = Book(bookUrl: "new", name: "书", origin: "new")
        let chapters = (0..<21).map { BookChapter(url: "n\($0)", title: "新\($0)", bookUrl: "new", index: $0) }

        let report = BookSourceProgressMapper().migrate(current: current, replacement: replacement, chapters: chapters, now: 100)

        #expect(!report.exactChapterMatch)
        #expect(report.book.durChapterIndex == 5)
        #expect(report.book.durChapterPos == 0)
    }

    @Test func refusesSwitchWhenCandidateDirectoryCannotBeLoaded() async {
        let service = BookSourceSwitchService(
            searcher: StubSwitchSearch(report: .init(books: [], outcomes: [])),
            detailLoader: StubSwitchLoader(chapters: []),
            chapterLoader: StubSwitchLoader(chapters: [])
        )
        let current = Book(bookUrl: "old", name: "书", origin: "old")
        let candidate = SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书")
        let source = BookSource(bookSourceUrl: "new", bookSourceName: "新源")

        #expect(await service.prepareSwitch(current: current, candidate: candidate, source: source) == nil)
    }

    @Test(arguments: [("其他作者", ""), ("", "其他作者")])
    func automaticSuggestionSkipsSameTitleWithConflictingAuthor(searchAuthor: String, detailAuthor: String) async throws {
        let current = Book(bookUrl: "old", name: "书", author: "林舟", origin: "old")
        let first = SearchBook(bookURL: "wrong-book", origin: "wrong", originName: "甲", type: 0, name: "书", author: searchAuthor)
        let second = SearchBook(bookURL: "right-book", origin: "right", originName: "乙", type: 0, name: "书", author: "作者：林舟 著")
        let sources = [first, second].map {
            var source = BookSource(bookSourceUrl: $0.origin, bookSourceName: $0.originName)
            source.searchUrl = "/search"
            return source
        }
        let search = StubSwitchSearch(report: .init(books: [], outcomes: [
            .init(sourceID: first.origin, books: [first], diagnostics: []),
            .init(sourceID: second.origin, books: [second], diagnostics: [])
        ]))
        let loader = StubSwitchLoader(
            chapters: [BookChapter(url: "chapter", title: "第一章", bookUrl: "new", index: 0)],
            detailAuthors: [first.origin: detailAuthor]
        )
        let service = BookSourceSwitchService(searcher: search, detailLoader: loader, chapterLoader: loader,
                                              contentLoader: SwitchContentLoader())
        let suggestion = try #require(await service.firstAvailableSource(for: current, sources: sources))
        #expect(suggestion.source.id == second.origin)
    }

    @Test func automaticallySkipsBrokenCandidateAndUsesFirstValidDirectory() async {
        let broken = SearchBook(bookURL: "broken-book", origin: "broken", originName: "A 坏源", type: 0, name: "书")
        let valid = SearchBook(bookURL: "valid-book", origin: "valid", originName: "B 好源", type: 0, name: "书")
        let search = StubSwitchSearch(report: .init(books: [], outcomes: [
            .init(sourceID: "broken", books: [broken], diagnostics: []),
            .init(sourceID: "valid", books: [valid], diagnostics: [])
        ]))
        let loader = CandidateAwareSwitchLoader()
        let service = BookSourceSwitchService(
            searcher: search,
            detailLoader: loader,
            chapterLoader: loader,
            contentLoader: SwitchContentLoader()
        )
        let current = Book(bookUrl: "old-book", name: "书", origin: "old")
        let sources = ["old", "broken", "valid"].map { id in
            var source = BookSource(bookSourceUrl: id, bookSourceName: id)
            source.searchUrl = "/search"
            return source
        }

        let available = await service.firstAvailableSource(for: current, sources: sources, now: 100)

        #expect(available?.source.bookSourceUrl == "valid")
        #expect(available?.report.chapters.map(\.title) == ["有效目录"])
    }

    @Test func refusesCandidateWithDirectoryButNoBody() async {
        let chapter = BookChapter(url: "new/1", title: "第一章", bookUrl: "new", index: 0)
        let loader = StubSwitchLoader(chapters: [chapter])
        for body in ["", " \n\t"] {
            let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader,
                                                  contentLoader: SwitchContentLoader(body: body))
            let report = await service.prepareSwitch(
                current: Book(bookUrl: "old", name: "书", origin: "old"),
                candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
                source: BookSource(bookSourceUrl: "new", bookSourceName: "新源")
            )
            #expect(report == nil)
        }
    }

    @Test func automaticRecoverySkipsSearchableSourcesWithDirectoriesButBrokenBodies() async throws {
        let candidates = ["broken-body", "valid"].map {
            SearchBook(bookURL: $0 + "-book", origin: $0, originName: $0, type: 0, name: "书")
        }
        let sources = candidates.map { candidate in
            var source = BookSource(bookSourceUrl: candidate.origin, bookSourceName: candidate.originName)
            source.searchUrl = "/search"
            return source
        }
        let loader = StubSwitchLoader(chapters: [BookChapter(url: "chapter", title: "第一章", bookUrl: "new", index: 0)])
        let service = BookSourceSwitchService(
            searcher: StubSwitchSearch(report: .init(books: [], outcomes: candidates.map {
                .init(sourceID: $0.origin, books: [$0], diagnostics: [])
            })), detailLoader: loader, chapterLoader: loader, contentLoader: SwitchContentLoader()
        )
        let available = try #require(await service.firstAvailableSource(for: Book(bookUrl: "old", name: "书", origin: "old"), sources: sources))
        #expect(available.source.id == "valid")
        #expect(available.report.verifiedContent?.content == "验证后的正文")
    }

    @Test func validatesMappedChapterWithNextReadableURLAndKeepsReadingPosition() async throws {
        var current = Book(bookUrl: "old", name: "书", origin: "old")
        current.durChapterTitle = "第二章"
        current.durChapterPos = 88
        var volume = BookChapter(url: "volume", title: "卷二", bookUrl: "new", index: 2)
        volume.isVolume = true
        let chapters = [BookChapter(url: "first", title: "第一章", bookUrl: "new", index: 0),
                        BookChapter(url: "second", title: "第二章", bookUrl: "new", index: 1), volume,
                        BookChapter(url: "third", title: "第三章", bookUrl: "new", index: 3)]
        let loader = StubSwitchLoader(chapters: chapters)
        let contentLoader = RecordingSwitchContentLoader()
        let service = BookSourceSwitchService(detailLoader: loader, chapterLoader: loader, contentLoader: contentLoader)
        let report = try #require(await service.prepareSwitch(current: current,
            candidate: SearchBook(bookURL: "new", origin: "new", originName: "新源", type: 0, name: "书"),
            source: BookSource(bookSourceUrl: "new", bookSourceName: "新源")))
        #expect(await contentLoader.chapterURL == "second")
        #expect(await contentLoader.nextURL == "third")
        #expect(report.book.durChapterPos == 88)
        #expect(report.verifiedContent?.content == "验证后的正文")
    }
}

private actor LookupCounter {
    var values: [[Int]] = []
    func record(_ value: Int, _ total: Int) { values.append([value, total]) }
}

private struct ChapterLookupFixture {
    let service: BookSourceSwitchService
    let source: BookSource

    init(chapters: [BookChapter], content: RecordingSwitchContentLoader,
         searchAuthor: String = "作者：李文", detailAuthor: String = "李文") {
        var source = BookSource(bookSourceUrl: "other", bookSourceName: "候选源")
        source.searchUrl = "/find"
        self.source = source
        let candidate = SearchBook(bookURL: "other-book", origin: source.id, originName: source.bookSourceName,
                                   type: 0, name: "旅途", author: searchAuthor)
        let search = StubSwitchSearch(report: .init(books: [candidate], outcomes: [
            .init(sourceID: source.id, books: [candidate], diagnostics: [])
        ]))
        let loader = StubSwitchLoader(chapters: chapters, detailAuthors: [source.id: detailAuthor])
        service = .init(searcher: search, detailLoader: loader, chapterLoader: loader, contentLoader: content)
    }
}

private struct SwitchContentLoader: ChapterContentLoading {
    var body = "验证后的正文"
    var diagnostics: [RuleDiagnostic] = []
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: source.id == "broken-body" ? "" : body, diagnostics: diagnostics)
    }
}

private actor RecordingSwitchDirectoryLoader: BookDetailLoading, ChapterListLoading {
    var readConfig: BookReadConfig?
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name, origin: source.id))
    }
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        readConfig = book.readConfig
        return .init(chapters: [BookChapter(url: "new/1", title: "第一章", bookUrl: book.bookUrl, index: 0)])
    }
}

private actor RecordingSwitchContentLoader: ChapterContentLoading {
    var chapterURL: String?
    var nextURL: String?
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        chapterURL = chapter.url
        nextURL = nextChapterURL
        return .init(content: "验证后的正文")
    }
}

private struct StreamingSwitchSearch: BookSourceSearching {
    let stream: AsyncStream<SourceSearchOutcome>
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport {
        .init(books: [], outcomes: [])
    }
    func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> { stream }
}

private struct StubSwitchSearch: BookSourceSearching {
    let report: BookSearchReport
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport { report }
}

private struct StubSwitchLoader: BookDetailLoading, ChapterListLoading {
    let chapters: [BookChapter]
    var diagnostics: [RuleDiagnostic] = []
    var detailAuthors: [String: String] = [:]
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name,
                         author: detailAuthors[source.id] ?? searchBook.author, origin: source.bookSourceUrl))
    }
    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        .init(chapters: chapters, diagnostics: diagnostics)
    }
}

private struct CandidateAwareSwitchLoader: BookDetailLoading, ChapterListLoading {
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        .init(book: Book(bookUrl: searchBook.bookURL, name: searchBook.name, origin: source.bookSourceUrl))
    }

    func loadChapters(book: Book, source: BookSource, maxPages: Int) async -> ChapterListReport {
        guard source.bookSourceUrl == "valid" else { return .init(chapters: []) }
        return .init(chapters: [BookChapter(url: "chapter", title: "有效目录", bookUrl: book.bookUrl, index: 0)])
    }
}
