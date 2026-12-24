import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct ReadingActivityRegressionTests {
    @Test func listeningIntervalsExcludePausesAndRetainChapterTitlesAfterReload() async throws {
        let repository = InMemoryReadingActivityRepository()
        let model = ReadingActivityModel(repository: repository, deviceID: "phone")
        var book = Book(bookUrl: "https://audio.test/book", name: "潮声", origin: "https://audio.test")
        book.type = 1
        let first = BookChapter(url: "/a", title: "海边", bookUrl: book.id, index: 1)
        let next = BookChapter(url: "/b", title: "归航", bookUrl: book.id, index: 3)
        let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3_600)
        await model.recordListening(to: book, chapter: first, from: start, to: start.addingTimeInterval(10))
        await model.recordListening(to: book, chapter: first, from: start.addingTimeInterval(70), to: start.addingTimeInterval(75))
        await model.recordListening(to: book, chapter: next, from: start.addingTimeInterval(75), to: start.addingTimeInterval(100))

        let restored = ReadingActivityModel(repository: repository, deviceID: "phone")
        await restored.load()
        let day = try #require(restored.heatmapDays().first { Calendar.current.isDate($0.date, inSameDayAs: start) })
        #expect(day.readTime == 40_000)
        let timeline = try #require(restored.timelineDays(dayKey: day.id).first)
        #expect(timeline.items.map(\.chapterIndex) == [3, 1])
        #expect(timeline.items.map(\.chapterTitle) == ["归航", "海边"])
        #expect(timeline.items.map(\.readTime) == [25_000, 15_000])
    }

    @Test func highlightsTrackSelectedTextColorAndNotesByBookAndChapter() async throws {
        let book = Book(bookUrl: "book", name: "潮声", author: "甲")
        let chapter = BookChapter(url: "part", title: "海边", bookUrl: book.id, index: 2)
        let ordinary = Bookmark(time: 1, bookName: book.name, bookAuthor: book.author)
        let repository = InMemoryReadingActivityRepository(bookmarks: [ordinary])
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let quote = "🌊海风"
        let source = #"🌊<img src="https://example.org/wave.png">海风"#
        let saved = await model.addHighlight(book: book, chapter: chapter, position: 3,
                                             length: source.utf16.count, quote: quote, color: .amber, note: "喜欢")
        var mark = try #require(saved)
        #expect(mark.bookText == quote && mark.content == "喜欢")
        #expect(mark.selectionLength == source.utf16.count && mark.chapterPosition == 3)
        #expect(mark.chapterName == chapter.title && mark.highlightColor == .amber)
        #expect(model.highlights(for: book, chapterIndex: 2) == [mark])
        #expect(model.highlights(for: book, chapterIndex: 1).isEmpty)
        let other = Book(bookUrl: "another", name: book.name, author: "乙")
        #expect(model.highlights(for: other, chapterIndex: 2).isEmpty)

        mark.highlightColor = .mint
        mark.content = "夏天重读"
        await model.updateBookmark(mark)
        let reloaded = ReadingActivityModel(repository: repository, deviceID: "test")
        await reloaded.load()
        #expect(reloaded.highlights(for: book, chapterIndex: 2) == [mark])
        await reloaded.removeBookmark(mark)
        #expect(reloaded.highlights(for: book, chapterIndex: 2).isEmpty)
        #expect(await repository.loadBookmarks() == [ordinary])
    }

    @Test func highlightSaveFailureReturnsNilAndRollsBack() async throws {
        let repository = PausedActivityRepository(pauseBookmarks: false, failSave: true)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "book", name: "潮声")
        let chapter = BookChapter(url: "part", title: "海边", bookUrl: book.id, index: 0)
        let saved = await model.addHighlight(book: book, chapter: chapter, position: 0, length: 2, quote: "海风", color: .rose)
        #expect(saved == nil)
        #expect(model.errorMessage != nil && model.bookmarks.isEmpty)
    }

    @Test func chapterCheckpointsSurviveReloadAndDriveBothDailyViews() async throws {
        let repository = InMemoryReadingActivityRepository()
        let model = ReadingActivityModel(repository: repository, deviceID: "phone")
        let book = Book(bookUrl: "https://book.test", name: "山海记")
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: Date()))
        let start = Calendar.current.startOfDay(for: yesterday).addingTimeInterval(12 * 3_600)

        model.beginReading(book, now: start)
        await model.checkpoint(book, chapterIndex: 0, chapterTitle: "启程", now: start.addingTimeInterval(30))
        await model.checkpoint(book, chapterIndex: 0, chapterTitle: "启程", now: start.addingTimeInterval(90))
        await model.endReading(book, chapterIndex: 1, chapterTitle: "渡海", now: start.addingTimeInterval(960))

        let reloaded = ReadingActivityModel(repository: repository, deviceID: "phone")
        await reloaded.load()
        let grid = reloaded.heatmapDays(weeks: 2)
        #expect(grid.count == 14)
        let day = try #require(grid.first { Calendar.current.isDate($0.date, inSameDayAs: start) })
        #expect(day.readTime == 960_000)
        #expect(day.intensity == 2)
        #expect(reloaded.statistics.activeDays == 1)
        let timeline = try #require(reloaded.timelineDays(dayKey: day.id).first)
        #expect(timeline.totalReadTime == day.readTime)
        #expect(timeline.items.map(\.chapterIndex) == [1, 0])
        #expect(timeline.items.map(\.readTime) == [870_000, 90_000])
        let result = reloaded.timelineDays(dayKey: day.id, searchKey: "启")
        #expect(result.first?.items.map(\.chapterTitle) == ["启程"])

        await reloaded.removeHistory(bookName: book.name)
        #expect(reloaded.timelineDays().isEmpty)
        #expect(reloaded.heatmapDays().allSatisfy { $0.readTime == 0 })
    }

    @Test func lateChapterCallbackCannotMoveAReadingSessionBackwards() async throws {
        let model = ReadingActivityModel.demo()
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3_600)
        model.beginReading(book, now: start)
        await model.checkpoint(book, chapterIndex: 0, now: start.addingTimeInterval(20))
        await model.checkpoint(book, chapterIndex: 0, now: start.addingTimeInterval(15))
        await model.endReading(book, chapterIndex: 0, now: start.addingTimeInterval(17))
        await model.endReading(book, chapterIndex: 1, now: start.addingTimeInterval(25))
        let record = try #require(model.readRecords.first)
        #expect(record.readTime == 25_000)
        #expect(record.chapterEvents.map(\.readTime) == [5_000, 20_000])
    }

    @Test func refreshedBookURLKeepsElapsedTimeAndIgnoresRetiredChapterCallbacks() async throws {
        let model = ReadingActivityModel.demo()
        let original = Book(bookUrl: "https://book.test/old", name: "测试书")
        let refreshed = Book(bookUrl: "https://book.test/new", name: original.name)
        let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3_600)
        model.beginReading(original, now: start)
        model.moveReadingSession(from: original.bookUrl, to: refreshed.bookUrl)
        await model.checkpoint(original, chapterIndex: 1, now: start.addingTimeInterval(5))
        await model.endReading(refreshed, chapterIndex: 1, now: start.addingTimeInterval(20))
        await model.endReading(original, chapterIndex: 1, now: start.addingTimeInterval(25))
        let record = try #require(model.readRecords.first)
        #expect(record.readTime == 20_000)
        #expect(record.chapterEvents.map(\.readTime) == [20_000])
    }

    @Test func readingBeforeInitialLoadPreservesEarlierBookmarksAndTime() async throws {
        let previous = Bookmark(time: 1, bookName: "原有书")
        let record = ReadRecord(deviceId: "test", bookName: "原有书", readTime: 20_000, lastRead: 500)
        let repository = InMemoryReadingActivityRepository(bookmarks: [previous], records: [record])
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "新书")
        let chapter = BookChapter(url: "https://book.test/1", title: "第一章", bookUrl: book.id, index: 0)
        let start = Date(timeIntervalSince1970: 1_000)
        model.beginReading(book, now: start)
        await model.addBookmark(book: book, chapter: chapter, position: 0, content: "正文")
        await model.endReading(book, now: start.addingTimeInterval(10))
        #expect(await repository.loadBookmarks().map(\.bookName).sorted() == ["原有书", "新书"])
        #expect(await repository.loadReadRecords().map(\.readTime).sorted() == [10_000, 20_000])
    }

    @Test func unreadableBookmarksCannotBeOverwrittenAndDoNotBlockTimeTracking() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("bookmarks.json")
        let unreadable = Data("[{".utf8)
        try unreadable.write(to: url)
        let repository = FileReadingActivityRepository(bookmarksURL: url, recordsURL: directory.appendingPathComponent("records.json"))
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        await model.load()
        let book = Book(bookUrl: "https://book.test", name: "新书")
        let chapter = BookChapter(url: "https://book.test/1", title: "第一章", bookUrl: book.id, index: 0)
        let start = Date(timeIntervalSince1970: 1_000)
        model.beginReading(book, now: start)
        await model.addBookmark(book: book, chapter: chapter, position: 0, content: "正文")
        await model.endReading(book, now: start.addingTimeInterval(10))
        #expect(try Data(contentsOf: url) == unreadable)
        #expect(model.bookmarks.isEmpty)
        #expect(model.errorMessage != nil)
        #expect(try await repository.loadReadRecords().first?.readTime == 10_000)
    }

    @Test func bookmarkSearchUsesCurrentNotesWithoutChangingTheSortedCollection() async {
        var first = Bookmark(time: 1, bookName: "诡秘之主")
        first.chapterName = "第一章"
        var second = Bookmark(time: 2, bookName: first.bookName)
        second.chapterIndex = 1
        second.chapterName = "第二章"
        let model = ReadingActivityModel.demo(bookmarks: [second, first])
        await model.load()

        #expect(model.filteredBookmarks(query: "诡秘一章") == [first])
        #expect(model.filteredBookmarks(query: "伏笔").isEmpty)
        second.content = "留意伏笔"
        await model.updateBookmark(second)
        #expect(model.filteredBookmarks(query: "伏笔 诡秘") == [second])
        #expect(model.filteredBookmarks(query: "") == [first, second])
        #expect(model.bookmarks == [first, second])
    }

    @Test func bookmarkSearchRestoresCollapsedBooksAndKeepsAuthorsDistinct() throws {
        let first = Bookmark(time: 1, bookName: "旅途", bookAuthor: "甲")
        let other = Bookmark(time: 2, bookName: "旅途", bookAuthor: "乙")
        let last = Bookmark(time: 3, bookName: first.bookName, bookAuthor: first.bookAuthor)
        let sections = BookmarkSection.grouped([first, other, last])
        #expect(sections.map(\.bookmarks) == [[first, last], [other]])
        let original = try #require(sections.first?.id)
        var state = BookmarkListState()
        state.collapsed.insert(original)
        state.searchText = "旅"
        #expect(state.collapsed.isEmpty)
        state.collapsed = Set(sections.map(\.id))
        #expect(state.collapsed.count == 2)
        state.searchText = "旅途"
        #expect(state.collapsed.isEmpty)
        state.collapsed = Set(sections.map(\.id))
        state.searchText = " \n"
        #expect(!state.isSearching)
        #expect(state.collapsed == [original])
        state.searchText = ""
        #expect(state.collapsed == [original])
    }

    @Test func removingPageBookmarksPersistsOnlyTheSelectedIDs() async throws {
        let bookmarks = (1...3).map { Bookmark(time: Int64($0), bookName: "测试书") }
        let repository = InMemoryReadingActivityRepository(bookmarks: bookmarks)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        await model.load()
        await model.removeBookmarks([bookmarks[0], bookmarks[2]])
        #expect(model.bookmarks == [bookmarks[1]])
        #expect(await repository.loadBookmarks() == [bookmarks[1]])
    }

    @Test func overlappingBookmarkAddsKeepBothEntriesOnDisk() async throws {
        let repository = PausedActivityRepository(pauseBookmarks: true)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let chapter = BookChapter(url: "https://book.test/1", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let first = Task { await model.addBookmark(book: book, chapter: chapter, position: 10, content: "正文") }
        try await repository.waitUntilPaused()
        var secondStarted = false
        let second = Task {
            secondStarted = true
            await model.addBookmark(book: book, chapter: chapter, position: 20, content: "正文")
        }
        while !secondStarted { await Task.yield() }
        await repository.resume()
        await first.value
        await second.value
        #expect(model.bookmarks.map(\.chapterPosition) == [10, 20])
        #expect(await repository.loadBookmarks().map(\.chapterPosition).sorted() == [10, 20])
    }

    @Test func clearingHistoryDuringCheckpointDoesNotRestoreDeletedRecords() async throws {
        let repository = PausedActivityRepository(pauseBookmarks: false)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let start = Date(timeIntervalSince1970: 1_000)
        model.beginReading(book, now: start)
        let checkpoint = Task { await model.checkpoint(book, now: start.addingTimeInterval(20)) }
        try await repository.waitUntilPaused()
        var clearStarted = false
        let clear = Task {
            clearStarted = true
            await model.clearHistory()
        }
        while !clearStarted { await Task.yield() }
        await repository.resume()
        await checkpoint.value
        await clear.value
        #expect(model.readRecords.isEmpty)
        #expect(await repository.loadReadRecords().isEmpty)
    }

    @Test func failedBookmarkSaveRestoresPreviouslySavedEntries() async throws {
        let repository = PausedActivityRepository(pauseBookmarks: true, failSave: true)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let chapter = BookChapter(url: "https://book.test/1", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let save = Task { await model.addBookmark(book: book, chapter: chapter, position: 10, content: "正文") }
        try await repository.waitUntilPaused()
        await repository.resume()
        await save.value
        #expect(model.bookmarks.isEmpty)
        #expect(model.errorMessage != nil)
        #expect(await repository.loadBookmarks().isEmpty)
    }

    @Test func nextCheckpointRetriesElapsedTimeFromAFailedSave() async throws {
        let repository = PausedActivityRepository(pauseBookmarks: false, failSave: true)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let start = Date(timeIntervalSince1970: 1_000)
        model.beginReading(book, now: start)
        let checkpoint = Task { await model.checkpoint(book, now: start.addingTimeInterval(20)) }
        try await repository.waitUntilPaused()
        await repository.resume()
        await checkpoint.value
        #expect(model.errorMessage != nil)
        #expect(model.readRecords.first?.readTime == 20_000)
        await model.checkpoint(book, now: start.addingTimeInterval(30))
        #expect(await repository.loadReadRecords().first?.readTime == 30_000)
    }

    @Test func endingAndResumingReadingSavesOnlyActiveTimeIncludingTheLastPage() async {
        let repository = InMemoryReadingActivityRepository()
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let start = Date(timeIntervalSince1970: 1_000)

        model.beginReading(book, now: start)
        await model.checkpoint(book, now: start.addingTimeInterval(10))
        await model.endReading(book, now: start.addingTimeInterval(15))
        await model.endReading(book, now: start.addingTimeInterval(20))
        #expect(await repository.loadReadRecords().first?.readTime == 15_000)

        model.beginReading(book, now: start.addingTimeInterval(60))
        await model.endReading(book, now: start.addingTimeInterval(67))
        #expect(await repository.loadReadRecords().first?.readTime == 22_000)
    }

    @Test func reloadWaitsForInFlightBookmarkSaveBeforeReadingRepository() async throws {
        let repository = PausedActivityRepository(pauseBookmarks: true)
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let chapter = BookChapter(url: "https://book.test/1", title: "第一章", bookUrl: book.bookUrl, index: 0)

        let save = Task { await model.addBookmark(book: book, chapter: chapter, position: 15, content: "新书签") }
        try await repository.waitUntilPaused()
        let reload = Task { await model.load() }
        await Task.yield()
        await repository.resume()
        await save.value
        await reload.value

        #expect(model.bookmarks.map(\.bookText) == ["新书签"])
    }

    @Test func highlightsForBookResolvesShiftedChapterIndexByTitle() async throws {
        let book = Book(bookUrl: "book", name: "潮声", author: "甲")
        let oldChapter = BookChapter(url: "c1", title: "海边", bookUrl: book.id, index: 1)
        let model = ReadingActivityModel(repository: InMemoryReadingActivityRepository(), deviceID: "test")
        let saved = try #require(await model.addHighlight(
            book: book, chapter: oldChapter, position: 2, length: 4, quote: "海风吹", color: .amber
        ))

        let shiftedChapters = [
            BookChapter(url: "c0", title: "序章", bookUrl: book.id, index: 0),
            BookChapter(url: "c-insert", title: "插章", bookUrl: book.id, index: 1),
            BookChapter(url: "c1-new", title: "海边", bookUrl: book.id, index: 2)
        ]
        let bookHighlights = model.highlights(for: book)
        let matched = bookHighlights.filter { $0.resolvedChapterIndex(in: shiftedChapters) == 2 }
        #expect(matched == [saved])
    }
}

private actor PausedActivityRepository: ReadingActivityRepository {
    private var bookmarks: [Bookmark] = []
    private var records: [ReadRecord] = []
    private let pauseBookmarks: Bool
    private var failSave: Bool
    private var hasPaused = false
    private var pending: CheckedContinuation<Void, Never>?

    init(pauseBookmarks: Bool, failSave: Bool = false) {
        self.pauseBookmarks = pauseBookmarks
        self.failSave = failSave
    }
    func loadBookmarks() -> [Bookmark] { bookmarks }
    func loadReadRecords() -> [ReadRecord] { records }
    func saveBookmarks(_ values: [Bookmark]) async throws {
        if pauseBookmarks { await pauseFirstSave() }
        if failSave { failSave = false; throw CocoaError(.fileWriteUnknown) }
        bookmarks = values
    }
    func saveReadRecords(_ values: [ReadRecord]) async throws {
        if !pauseBookmarks { await pauseFirstSave() }
        if failSave { failSave = false; throw CocoaError(.fileWriteUnknown) }
        records = values
    }
    private func pauseFirstSave() async {
        guard !hasPaused else { return }
        hasPaused = true
        await withCheckedContinuation { pending = $0 }
    }
    func waitUntilPaused() async throws {
        for _ in 0..<500 {
            if pending != nil { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw URLError(.timedOut)
    }
    func resume() { pending?.resume(); pending = nil }
}
