import Foundation
import Testing
@testable import LegadoCore

private struct AudioChapterTransport: HTTPTransport {
    let body: String

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

struct AudioBookTests {
    private let book = Book(bookUrl: "https://audio.test/book", name: "有声书", origin: "https://audio.test")
    private var source: BookSource {
        var source = BookSource(bookSourceUrl: book.origin, bookSourceName: "有声源")
        source.bookSourceType = 1
        return source
    }

    private var chapter: BookChapter {
        BookChapter(url: "https://audio.test/episode/1", title: "第一集", bookUrl: book.bookUrl, index: 0)
    }

    @Test func playModesUseLegadoPreferencesAndCycleInOrder() {
        let modes = AudioPlayMode.allCases
        #expect(modes.map(\.rawValue) == [0, 1, 2, 3])
        #expect(modes.map(\.title) == ["顺序播放", "单章循环", "随机播放", "列表循环"])
        #expect(modes.map { $0.next() } == [.singleLoop, .random, .listLoop, .listEndStop])
        for mode in modes {
            #expect(AudioPlayMode(rawPreference: mode.rawValue) == mode)
            #expect(mode.nextChapterIndex(current: 0, readableIndices: []) == nil)
        }
        #expect(AudioPlayMode(rawPreference: -1) == .listEndStop)
        #expect(AudioPlayMode(rawPreference: 4) == .listEndStop)
    }

    @Test func chapterAdvancementSkipsVolumesAndHonorsListBoundaries() {
        let chapters = [1, 4, 7]
        let sequential = AudioPlayMode.listEndStop
        #expect(sequential.nextChapterIndex(current: 0, readableIndices: chapters) == 1)
        #expect(sequential.nextChapterIndex(current: 1, readableIndices: chapters) == 4)
        #expect(sequential.nextChapterIndex(current: 7, readableIndices: chapters) == nil)
        #expect(sequential.nextChapterIndex(current: 7, readableIndices: [7]) == nil)
        #expect(AudioPlayMode.listLoop.nextChapterIndex(current: 4, readableIndices: chapters) == 7)
        #expect(AudioPlayMode.listLoop.nextChapterIndex(current: 7, readableIndices: chapters) == 1)
        #expect(AudioPlayMode.listLoop.nextChapterIndex(current: 7, readableIndices: [7]) == 7)
        #expect(AudioPlayMode.singleLoop.nextChapterIndex(current: 1, readableIndices: chapters) == 1)
        #expect(AudioPlayMode.singleLoop.nextChapterIndex(current: 7, readableIndices: [7]) == 7)
    }

    @Test func randomPlayExcludesCurrentChapterWhenThereAreAlternatives() {
        let random = AudioPlayMode.random
        let first = random.nextChapterIndex(current: 4, readableIndices: [1, 4, 7]) { _ in 0 }
        let last = random.nextChapterIndex(current: 4, readableIndices: [1, 4, 7]) { $0 - 1 }
        #expect(first == 1)
        #expect(last == 7)
        #expect(random.nextChapterIndex(current: 1, readableIndices: [1, 4]) == 4)
        #expect(random.nextChapterIndex(current: 4, readableIndices: [4]) == 4)
    }

    @Test func resolvesDirectStreamsAndUsesChapterBaseBeforeSource() throws {
        let resolver = AudioBookSourceResolver()
        var episode = chapter
        episode.url = "http://media.test/stream?id=3"
        let direct = resolver.resolveStreams(rawContent: "", chapter: episode, source: source)
        let request = try #require(direct.first)
        #expect(request.url.absoluteString == episode.url)
        #expect(request.headers["User-Agent"] == ApplicationSettingsStore.shared.settings.effectiveUserAgent)
        let relative = resolver.resolveStreams(rawContent: "/audio/one.m4a", chapter: episode, source: source)
        #expect(relative.first?.url.absoluteString == "https://audio.test/audio/one.m4a")
        episode.baseUrl = "https://cdn.test/series/album/index.html"
        let nested = resolver.resolveStreams(rawContent: "../two.mp3", chapter: episode, source: source)
        #expect(nested.first?.url.absoluteString == "https://cdn.test/series/two.mp3")
    }

    @Test func inlineHeadersOverrideSourcePerSegmentWithoutDamagingSignedURLs() throws {
        var audio = source
        audio.header = #"{"referer":"https://audio.test","Cookie":"session=test","User-Agent":"source UA"}"#
        let raw = #"""
        https://cdn.test/one?sig=a,b&n=1,{"headers":{"Referer":"https://audio.test/1","User-Agent":"inline UA"}}

        invalid line
        file:///tmp/one.m4a
        javascript:void(0)
        /two.mp3
        """#
        let streams = AudioBookSourceResolver().resolveStreams(rawContent: raw, chapter: chapter, source: audio)
        #expect(streams.map(\.url.absoluteString) == ["https://cdn.test/one?sig=a,b&n=1", "https://audio.test/two.mp3"])
        let first = try #require(streams.first)
        #expect(first.headers["Referer"] == "https://audio.test/1")
        #expect(first.headers["referer"] == nil)
        #expect(first.headers["User-Agent"] == "inline UA")
        #expect(first.headers["Cookie"] == "session=test")
        #expect(streams.last?.headers["User-Agent"] == "source UA")
        #expect(streams.last?.headers["referer"] == "https://audio.test")
    }

    @Test func concatenatedStreamsPreserveOrderAndSkipInvalidEntries() {
        let raw = #"["https://cdn.test/1.mp3","","ftp://cdn.test/a.mp3","/2.m4a","https://cdn.test/1.mp3"]"#
        let resolver = AudioBookSourceResolver()
        let streams = resolver.resolveStreams(rawContent: raw, chapter: chapter, source: source)
        #expect(streams.map(\.url.absoluteString) == [
            "https://cdn.test/1.mp3", "https://audio.test/2.m4a", "https://cdn.test/1.mp3"
        ])
        let invalid = resolver.resolveStreams(rawContent: "not a URL\nfile:///tmp/b.mp3\nhttps://", chapter: chapter, source: source)
        #expect(invalid.isEmpty)
    }

    @Test func playbackSelectsSourceCookiesForEachSegmentWithoutOverridingInlineOptions() async throws {
        let policy = SourceNetworkPolicy()
        var audio = BookSource(bookSourceUrl: "https://podcast.test", bookSourceName: "播客")
        audio.bookSourceType = 1
        audio.enabledCookieJar = true
        let url = try #require(URL(string: audio.id))
        await policy.setCookieHeader("episode=1", sourceID: audio.id, url: url)
        let raw = #"""
        /first.mp3
        /second.mp3,{"headers":{"cookie":"episode=2"}}
        https://cdn.test/third.mp3
        """#
        let streams = await AudioBookSourceResolver().playbackStreams(
            rawContent: raw, chapter: chapter, source: audio, policy: policy
        )
        try #require(streams.count == 3)
        #expect(streams[0].headers["Cookie"] == "episode=1")
        #expect(streams[1].headers["cookie"] == "episode=2")
        #expect(streams[1].headers["Cookie"] == nil)
        #expect(streams[2].headers["Cookie"] == nil)
    }

    @Test func extractsAudioAndSourceTagsInDocumentOrder() {
        let html = """
        <audio controls src='/a.mp3?x=1&amp;y=2'></audio>
        <audio><source src="https://cdn.test/b.m4a" type="audio/mp4"></audio>
        """
        let streams = AudioBookSourceResolver().resolveStreams(rawContent: html, chapter: chapter, source: source)
        #expect(streams.map(\.url.absoluteString) == ["https://audio.test/a.mp3?x=1&y=2", "https://cdn.test/b.m4a"])
    }

    @Test func validResumePositionTakesPrecedenceOverOpeningCredits() {
        let policy = AudioCreditsPolicy()
        func start(_ milliseconds: Int, duration: Double? = 120) -> Double {
            policy.initialPlaybackSeconds(savedMilliseconds: milliseconds, durationSeconds: duration,
                                          openCredits: 10, closeCredits: 12)
        }
        #expect(start(0) == 10)
        #expect(start(3_250) == 3.25)
        #expect(start(43_125, duration: nil) == 43.125)
        #expect(start(109_000) == 10)
        #expect(start(0, duration: 15) == 0)
    }

    @Test func timelineRemapsResumeAsSegmentsBecomeReadyAndSupportsSeekingBackwards() throws {
        var timeline = AudioChapterTimeline(count: 4)
        let nan = timeline.measure(.nan, at: 1)
        let negative = timeline.measure(-1, at: 1)
        #expect(!nan && !negative)
        timeline.measure(20, at: 3)
        timeline.measure(30, at: 0)
        #expect(timeline.duration == nil)
        #expect(timeline.knownPrefix == 30)
        let waiting = try #require(timeline.location(at: 85.125))
        #expect(waiting.index == 1 && waiting.offset == 55.125)
        timeline.measure(40, at: 1)
        let target = try #require(timeline.location(at: 85.125))
        #expect(target.index == 2 && target.offset == 15.125)
        timeline.measure(25, at: 2)
        #expect(timeline.duration == 115)
        #expect(timeline.chapterTime(segment: target.index, offset: target.offset) == 85.125)
        #expect(timeline.location(at: 30)?.index == 1)
        #expect(timeline.location(at: 30)?.offset == 0)
        #expect(timeline.location(at: 12)?.index == 0)
        #expect(timeline.location(at: 120)?.offset == 20)
        #expect(timeline.location(at: -3)?.offset == 0)
        #expect(AudioChapterTimeline().location(at: 3) == nil)
    }

    @Test func endingCreditsRequireEnoughPlayableTime() {
        let policy = AudioCreditsPolicy()
        func finish(_ current: Double, duration: Double = 120, closing: Int = 12) -> Bool {
            policy.shouldFinishEarly(currentSeconds: current, durationSeconds: duration,
                                     openCredits: 10, closeCredits: closing)
        }
        #expect(!finish(107.99))
        #expect(finish(108))
        #expect(finish(119))
        #expect(!finish(120, closing: 0))
        #expect(!finish(24, duration: 25))
        #expect(finish(14, duration: 26))
    }

    @Test func lyricTimestampsAreExpandedSortedAndSelectedByPlaybackTime() {
        let parser = LRCLyricParser()
        let lines = parser.parse("""
        [ti:书名]
        [ar:演播者]
        [01:01:01.25]尾声
        [00:03.75][00:01.125]重复句
        无时间戳
        [00:02.50]下一句
        """)
        #expect(lines.map(\.time) == [1.125, 2.5, 3.75, 3661.25])
        #expect(lines.map(\.text) == ["重复句", "下一句", "重复句", "尾声"])
        #expect(Set(lines.map(\.id)).count == 4)
        #expect(parser.activeIndex(at: 1, in: []) == nil)
        #expect(parser.activeIndex(at: 0.5, in: lines) == nil)
        #expect(parser.activeIndex(at: 1.125, in: lines) == 0)
        #expect(parser.activeIndex(at: 3.74, in: lines) == 1)
        #expect(parser.activeIndex(at: 3.75, in: lines) == 2)
        #expect(parser.activeIndex(at: 4_000, in: lines) == 3)
    }

    @Test(arguments: [nil, "", "  "] as [String?])
    func directAudioNeedsNoContentRule(content: String?) async {
        var audio = source
        var rules = ContentRule()
        rules.content = content
        audio.ruleContent = rules
        var episode = chapter
        episode.url = #"https://cdn.test/a.mp3,{"headers":{"Referer":"https://audio.test"}}"#
        episode.variable = #"{"lyric":"[00:00.00]开场"}"#
        let service = NetworkBookService(transport: AudioChapterTransport(body: ""))
        let report = await service.loadContent(book: book, chapter: episode, source: audio)
        #expect(report.title == episode.title)
        #expect(report.content == episode.url)
        #expect(report.lyric == "[00:00.00]开场")
        #expect(report.diagnostics.isEmpty)
        #expect(report.pagesVisited == 0)
    }

    @Test func directAudioDirectoryKeepsMultipleSegmentsInOneChapter() async throws {
        var audio = source
        var toc = TocRule()
        toc.chapterList = "$.chapters"
        toc.chapterName = "$.name"
        toc.chapterUrl = "$.urls"
        audio.ruleToc = toc
        let body = #"{"chapters":[{"name":"第一集","urls":["/a.mp3","/b.mp3"]}]}"#
        let service = NetworkBookService(transport: AudioChapterTransport(body: body))
        let directory = await service.loadChapters(book: book, source: audio)
        #expect(directory.diagnostics.isEmpty)
        #expect(directory.chapters.count == 1)
        let episode = try #require(directory.chapters.first)
        let report = await service.loadContent(book: book, chapter: episode, source: audio)
        let streams = AudioBookSourceResolver().resolveStreams(rawContent: report.content, chapter: episode, source: audio)
        #expect(streams.map(\.url.absoluteString) == ["https://audio.test/a.mp3", "https://audio.test/b.mp3"])
    }

    @Test func contentRulePreservesInlineOptionsLyricsAndSupplementAcrossCacheReads() async throws {
        let url = #"https://cdn.test/stream?x=1&y=2,{"headers":{"Referer":"https://audio.test/book"}}"#
        let text = "[00:01.00]第一句\n[00:02.00]第二句"
        let response = try JSONEncoder().encode(["stream": url, "sub": text])
        var audio = source
        var rules = ContentRule()
        rules.content = "$.stream"
        rules.subContent = "$.sub"
        audio.ruleContent = rules
        var episode = chapter
        episode.variable = #"{"lyric":"[00:02.00]章节歌词"}"#
        let service = NetworkBookService(transport: AudioChapterTransport(body: String(decoding: response, as: UTF8.self)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ChapterContentCoordinator(loader: service, cache: ChapterContentCache(directory: root))
        let loaded = await coordinator.load(book: book, chapter: episode, source: audio)
        #expect(!loaded.loadedFromCache)
        #expect(loaded.report.diagnostics.isEmpty)
        #expect(loaded.report.content == url)
        #expect(loaded.report.lyric == "[00:02.00]章节歌词")
        #expect(loaded.report.supplementalContent == text)

        let cached = await coordinator.load(book: book, chapter: episode, source: audio)
        #expect(cached.loadedFromCache)
        #expect(cached.report.content == url)
        #expect(cached.report.lyric == loaded.report.lyric)
        #expect(cached.report.supplementalContent == text)
    }

    @Test func audioMarkupAndLyricsProducedByRuleAreExtracted() async {
        var audio = source
        var rules = ContentRule()
        rules.content = "@js:java.put('lyric', '[00:01.00]歌词'); result"
        audio.ruleContent = rules
        let html = #"<audio><source src="https://cdn.test/1.m4a"></audio>"#
        let service = NetworkBookService(transport: AudioChapterTransport(body: html))
        let report = await service.loadContent(book: book, chapter: chapter, source: audio)
        #expect(report.diagnostics.isEmpty)
        #expect(report.content == "https://cdn.test/1.m4a")
        #expect(report.lyric == "[00:01.00]歌词")
    }

    @Test func skipsStandaloneSubtitleChaptersAndStreams() {
        let chapters: [BookChapter] = [
            .init(url: "https://audio.test/ep1.mp3", title: "第一集", bookUrl: book.bookUrl, index: 0),
            .init(url: "https://audio.test/ep1.vtt", title: "第一集字幕", bookUrl: book.bookUrl, index: 1),
            .init(url: "https://audio.test/ep2.srt?token=1", title: "第二集字幕", bookUrl: book.bookUrl, index: 2),
            .init(url: "https://audio.test/ep2.m4a", title: "第二集", bookUrl: book.bookUrl, index: 3)
        ]
        #expect(AudioPlayMode.playableChapterIndices(in: chapters) == [0, 3])
        #expect(chapters[1].isStandaloneAudioSubtitle)
        #expect(chapters[2].isStandaloneAudioSubtitle)
        #expect(!chapters[0].isStandaloneAudioSubtitle)

        let raw = "https://audio.test/ep1.vtt\nhttps://audio.test/ep1.mp3\nhttps://audio.test/ep1.lrc"
        let streams = AudioBookSourceResolver().resolveStreams(rawContent: raw, chapter: chapters[0], source: source)
        #expect(streams.map(\.url.absoluteString) == ["https://audio.test/ep1.mp3"])
    }
}
