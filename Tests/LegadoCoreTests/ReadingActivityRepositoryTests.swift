import Foundation
import Testing
@testable import LegadoCore

struct ReadingActivityRepositoryTests {
    @Test func epubBookmarkLocationRoundTripsThroughSQLite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try LegadoDatabase(url: root.appendingPathComponent("library.sqlite3"))
        let repository = SQLiteReadingActivityRepository(database: database)
        var bookmark = Bookmark(time: 42, bookName: "EPUB", bookAuthor: "作者")
        bookmark.epubLocation = #"{"href":"Text/第二章.xhtml","type":"application/xhtml+xml","locations":{"progression":0.6}}"#
        bookmark.bookText = "原排版书签"
        try await repository.saveBookmarks([bookmark])
        #expect(try await repository.loadBookmarks() == [bookmark])
        let legacy = try JSONDecoder().decode(Bookmark.self, from: Data(#"{"time":1,"bookName":"旧书"}"#.utf8))
        #expect(legacy.epubLocation == nil)
    }
    @Test func decodesAndEncodesBookmarkPosition() throws {
        let data = Data(#"{"time":7,"bookName":"书","bookAuthor":"作者","chapterIndex":2,"chapterPos":88,"chapterName":"第二章","bookText":"片段","content":"备注"}"#.utf8)
        let bookmark = try JSONDecoder().decode(Bookmark.self, from: data)
        let encoded = try JSONEncoder().encode(bookmark)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        #expect(bookmark.chapterPosition == 88)
        #expect(object["chapterPos"] as? Int == 88)
        #expect(object["chapterPosition"] == nil)
    }

    @Test func accumulatesPerDeviceAndSummarizesAcrossDevices() {
        let service = ReadingActivityService()
        let now: Int64 = 2_000
        var records = [ReadRecord(deviceId: "a", bookName: "书", readTime: 1_000, lastRead: 1_000)]
        records = service.addingReadTime(500, deviceID: "a", bookName: "书", now: now, to: records)
        records = service.addingReadTime(700, deviceID: "b", bookName: "书", now: now + 1, to: records)

        let summary = service.summaries(records)
        #expect(records.count == 2)
        #expect(summary == [.init(bookName: "书", readTime: 2_200, lastRead: 2_001)])
    }

    @Test func splitsReadTimeAcrossLocalMidnightAndMergesExistingDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let now = Int64(midnight.timeIntervalSince1970 * 1_000) + 1_234
        let existing = ReadRecord(deviceId: "a", bookName: "书", readTime: 900,
                                  dailyReadTimes: ["2025-12-31": 800, "2026-01-01": 100])
        let service = ReadingActivityService()
        let records = service.addingReadTime(2_000, deviceID: "a", bookName: "书", now: now,
                                             to: [existing], calendar: calendar)

        let record = try #require(records.first)
        #expect(record.readTime == 2_900)
        #expect(record.lastRead == now)
        #expect(record.dailyReadTimes == ["2025-12-31": 1_566, "2026-01-01": 1_334])
        let stats = service.statistics(records, now: midnight.addingTimeInterval(2), calendar: calendar)
        #expect(stats.todayReadTime == 1_334)
        #expect(stats.currentStreak == 2)
    }

    @Test func endingExactlyAtMidnightDoesNotCountTheNextDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 20)))
        let service = ReadingActivityService()
        let records = service.addingReadTime(60_000, deviceID: "a", bookName: "书",
                                             now: Int64(midnight.timeIntervalSince1970 * 1_000), to: [], calendar: calendar)

        #expect(records.first?.dailyReadTimes == ["2026-08-19": 60_000])
        #expect(service.statistics(records, now: midnight, calendar: calendar).todayReadTime == 0)
    }

    @Test func countsActualElapsedMillisecondsAcrossDaylightSavingTransition() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let end = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, minute: 1)))
        let records = ReadingActivityService().addingReadTime(
            82_920_000, deviceID: "a", bookName: "书", now: Int64(end.timeIntervalSince1970 * 1_000),
            to: [], calendar: calendar
        )
        #expect(records.first?.dailyReadTimes == ["2026-03-07": 60_000, "2026-03-08": 82_800_000, "2026-03-09": 60_000])
    }

    @Test func ignoresUnrepresentableSessionLengths() {
        let records = ReadingActivityService().addingReadTime(.max, deviceID: "a", bookName: "书", now: 0, to: [])
        #expect(records.isEmpty)
    }

    @Test func decodesLegacyReadRecordWithoutDailyStatistics() throws {
        let data = Data(#"{"deviceId":"ios","bookName":"旧书","readTime":120000,"lastRead":7}"#.utf8)
        let record = try JSONDecoder().decode(ReadRecord.self, from: data)

        #expect(record.dailyReadTimes.isEmpty)
        #expect(record.chapterEvents.isEmpty)
        #expect(record.readTime == 120_000)
    }

    @Test func chapterCheckpointsSplitAtLocalMidnightAndRoundTripThroughSQLite() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let boundary = Int64(midnight.timeIntervalSince1970 * 1_000)
        let service = ReadingActivityService()
        var records = service.addingReadTime(
            90_000, deviceID: "a", bookName: "书", now: boundary + 30_000, to: [], calendar: calendar,
            chapterIndex: 2, chapterTitle: "第三章"
        )
        let firstID = try #require(records.first?.chapterEvents.first?.id)
        records = service.addingReadTime(
            45_000, deviceID: "a", bookName: "书", now: boundary + 75_000, to: records, calendar: calendar,
            chapterIndex: 2, chapterTitle: " 第三章 "
        )
        let record = try #require(records.first)
        #expect(record.chapterEvents.first?.id == firstID)
        #expect(record.chapterEvents == [
            .init(dayKey: "2026-01-01", chapterIndex: 2, chapterTitle: "第三章", readTime: 75_000, lastRead: boundary + 75_000),
            .init(dayKey: "2025-12-31", chapterIndex: 2, chapterTitle: "第三章", readTime: 60_000, lastRead: boundary - 1)
        ])
        #expect(record.dailyReadTimes == ["2025-12-31": 60_000, "2026-01-01": 75_000])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try LegadoDatabase(url: root.appendingPathComponent("library.sqlite3"))
        let repository = SQLiteReadingActivityRepository(database: database)
        try await repository.saveReadRecords(records)
        #expect(try await repository.loadReadRecords() == records)
    }

    @Test func keepsOnlyTheNewest300ChaptersWithoutLosingDailyTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let service = ReadingActivityService()
        var records = [ReadRecord]()
        for index in 0...300 {
            records = service.addingReadTime(
                1_000, deviceID: "a", bookName: "书", now: Int64(index + 1) * 1_000, to: records,
                calendar: calendar, chapterIndex: index
            )
        }
        let record = try #require(records.first)
        #expect(record.chapterEvents.map(\.chapterIndex) == Array((1...300).reversed()))
        #expect(record.dailyReadTimes == ["1970-01-01": 301_000])
        let day = try #require(service.timelineDays(records, calendar: calendar).first)
        #expect(day.totalReadTime == 301_000)
        #expect(day.items.first { $0.chapterIndex == nil }?.readTime == 1_000)
    }

    @Test func heatmapRespectsFirstWeekdayAndLocalDatesAcrossDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        calendar.firstWeekday = 2
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 12)))
        let records = [
            ReadRecord(deviceId: "a", bookName: "书", dailyReadTimes: [
                "2026-03-06": 1, "2026-03-07": 900_000, "2026-03-08": 1_800_000,
                "2026-03-09": 3_000_000, "2026-03-10": 0, "2026-03-11": 899_999, "2026-03-12": 60_000
            ]),
            ReadRecord(deviceId: "b", bookName: "书", dailyReadTimes: ["2026-03-09": 600_000])
        ]
        let service = ReadingActivityService()
        let days = service.heatmapDays(records, weeks: 2, now: now, calendar: calendar)
        try #require(days.count == 14)
        #expect(days.first?.id == "2026-03-02")
        #expect(days[7].id == "2026-03-09")
        #expect(days[7].readTime == 3_600_000)
        #expect(days.last?.id == "2026-03-15")
        #expect(days.map(\.intensity) == [0, 0, 0, 0, 1, 2, 3, 4, 0, 1, 0, 0, 0, 0])
        #expect(days.filter(\.isFuture).map(\.id) == ["2026-03-12", "2026-03-13", "2026-03-14", "2026-03-15"])
        #expect(days.suffix(4).allSatisfy { $0.readTime == 0 })
        #expect(service.heatmapDays(records, weeks: 0, now: now, calendar: calendar).isEmpty)

        let statistics = service.statistics(records, now: now, calendar: calendar)
        #expect(statistics.currentStreak == 1)
        #expect(statistics.longestStreak == 4)
        #expect(statistics.activeDays == 5)
    }

    @Test func timelineCombinesDevicesAndFiltersChaptersAndLegacyBookRows() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let data = Data("""
        {"deviceId":"a","bookName":"Alpha","readTime":4000,"lastRead":86401000,
         "dailyReadTimes":{"1970-01-01":3000,"1970-01-02":1000}}
        """.utf8)
        let legacy = try JSONDecoder().decode(ReadRecord.self, from: data)
        #expect(legacy.chapterEvents.isEmpty)
        let service = ReadingActivityService()
        #expect(service.timelineDays([legacy], calendar: calendar).first?.items.first?.lastRead == 86_401_000)
        var records = service.addingReadTime(
            2_000, deviceID: "a", bookName: "Alpha", now: 86_403_000, to: [legacy], calendar: calendar,
            chapterIndex: 0, chapterTitle: "First Light"
        )
        records = service.addingReadTime(
            3_000, deviceID: "b", bookName: "Alpha", now: 86_406_000, to: records, calendar: calendar,
            chapterIndex: 0, chapterTitle: "First Light"
        )
        records = service.addingReadTime(
            4_000, deviceID: "a", bookName: "Beta", now: 86_410_000, to: records, calendar: calendar,
            chapterTitle: "序章"
        )
        let days = service.timelineDays(records, calendar: calendar)
        #expect(days.map(\.id) == ["1970-01-02", "1970-01-01"])
        #expect(days.map(\.totalReadTime) == [10_000, 3_000])
        let latest = try #require(days.first)
        try #require(latest.items.map(\.bookName) == ["Beta", "Alpha", "Alpha"])
        #expect(latest.items.map(\.chapterIndex) == [nil, 0, nil])
        #expect(latest.items.map(\.chapterTitle) == ["序章", "First Light", nil])
        #expect(latest.items.map(\.readTime) == [4_000, 5_000, 1_000])
        #expect(latest.items[1].lastRead == 86_406_000)
        #expect(latest.items[2].lastRead == 0)
        let previous = try #require(days.last)
        #expect(previous.items.count == 1)
        #expect(previous.items.first?.chapterTitle == nil)
        #expect(previous.items.first?.lastRead == 0)

        #expect(service.timelineDays(records, dayKey: "1970-01-01", calendar: calendar) == [previous])
        #expect(service.timelineDays(records, searchKey: "alp", calendar: calendar).map(\.totalReadTime) == [6_000, 3_000])
        let matches = service.timelineDays(records, dayKey: "1970-01-02", searchKey: "light", calendar: calendar)
        #expect(matches.count == 1)
        #expect(matches.first?.items == [latest.items[1]])
        #expect(matches.first?.totalReadTime == 5_000)
        #expect(service.timelineDays(records, dayKey: "1970-01-01", searchKey: "light", calendar: calendar).isEmpty)
    }

    @Test func calculatesTodayStreakTotalsAndUniqueBooks() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 20, hour: 12)))
        let service = ReadingActivityService()
        let records = [
            ReadRecord(
                deviceId: "a",
                bookName: "第一本",
                readTime: 9_000_000,
                lastRead: Int64(now.timeIntervalSince1970 * 1_000),
                dailyReadTimes: ["2026-08-18": 600_000, "2026-08-19": 1_200_000, "2026-08-20": 1_800_000]
            ),
            ReadRecord(
                deviceId: "b",
                bookName: "第一本",
                readTime: 3_000_000,
                dailyReadTimes: ["2026-08-20": 300_000]
            ),
            ReadRecord(
                deviceId: "a",
                bookName: "第二本",
                readTime: 4_000_000,
                dailyReadTimes: ["2026-08-17": 60_000]
            )
        ]

        let statistics = service.statistics(records, now: now, calendar: calendar)

        #expect(statistics.todayReadTime == 2_100_000)
        #expect(statistics.currentStreak == 4)
        #expect(statistics.totalReadTime == 16_000_000)
        #expect(statistics.bookCount == 2)
        #expect(statistics.recentDays.count == 7)
    }

    @Test func keepsCurrentStreakUntilTheDayAfterLastReading() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 8, day: 20, hour: 8)))
        let records = [ReadRecord(
            deviceId: "a",
            bookName: "书",
            readTime: 120_000,
            dailyReadTimes: ["2026-08-18": 60_000, "2026-08-19": 60_000]
        )]

        let statistics = ReadingActivityService().statistics(records, now: now, calendar: calendar)

        #expect(statistics.todayReadTime == 0)
        #expect(statistics.currentStreak == 2)
    }

    @Test func filtersAndSortsReadRecords() {
        let records = [
            ReadRecord(deviceId: "a", bookName: "Beta", readTime: 5_000, lastRead: 20),
            ReadRecord(deviceId: "a", bookName: "Alpha", readTime: 1_000, lastRead: 30),
            ReadRecord(deviceId: "b", bookName: "Beta", readTime: 2_000, lastRead: 40)
        ]
        let service = ReadingActivityService()

        #expect(service.displayedSummaries(records, searchKey: "", sortMode: 0).map(\.bookName) == ["Alpha", "Beta"])
        #expect(service.displayedSummaries(records, searchKey: "", sortMode: 1).map(\.bookName) == ["Beta", "Alpha"])
        #expect(service.displayedSummaries(records, searchKey: "", sortMode: 2).map(\.bookName) == ["Beta", "Alpha"])
        #expect(service.displayedSummaries(records, searchKey: "alp", sortMode: 0).map(\.bookName) == ["Alpha"])
    }

    @Test func sortsBookmarksByBookAndPosition() {
        var later = Bookmark(time: 1, bookName: "B", bookAuthor: "作者")
        later.chapterIndex = 1
        later.chapterPosition = 20
        var earlierPosition = Bookmark(time: 2, bookName: "A", bookAuthor: "作者")
        earlierPosition.chapterIndex = 2
        earlierPosition.chapterPosition = 30
        var first = Bookmark(time: 3, bookName: "A", bookAuthor: "作者")
        first.chapterIndex = 1
        first.chapterPosition = 40

        let sorted = ReadingActivityService().sortedBookmarks([later, earlierPosition, first])

        #expect(sorted.map(\.time) == [first.time, earlierPosition.time, later.time])
    }

    @Test func bookmarkSearchPreservesInputOrderAndIgnoresBlankQueries() {
        let bookmarks = [Bookmark(time: 2, bookName: "Book B"), Bookmark(time: 1, bookName: "Book A")]
        let service = ReadingActivityService()
        for query in ["", " \t\n　", "book"] {
            #expect(service.filteredBookmarks(bookmarks, query: query) == bookmarks)
        }
    }

    @Test func bookmarkSearchRequiresEveryKeywordOnTheSameBookmark() {
        var bookmark = Bookmark(time: 1, bookName: "诡秘之主", bookAuthor: "Cuttlefish")
        bookmark.chapterName = "第一章"
        bookmark.bookText = "绯红的月光"
        bookmark.content = "回头重读"
        let bookmarks = [bookmark, Bookmark(time: 2, bookName: "星海")]
        let service = ReadingActivityService()
        for query in ["诡秘", "CUTTLE", "一章", "月光", "重读", " 重读\n诡秘　Fish\t第一   绯红 "] {
            #expect(service.filteredBookmarks(bookmarks, query: query) == [bookmark])
        }
        #expect(service.filteredBookmarks(bookmarks, query: "星海 月光").isEmpty)
    }

    @Test func bookmarkSearchMatchesOrderedSubsequencesAcrossFields() {
        var bookmark = Bookmark(time: 1, bookName: "诡秘之主", bookAuthor: "Cuttlefish")
        bookmark.chapterName = "第一章"
        bookmark.bookText = "1 月 2 日"
        let service = ReadingActivityService()
        #expect(service.filteredBookmarks([bookmark], query: "诡秘一章 cTf") == [bookmark])
        #expect(service.filteredBookmarks([bookmark], query: "第一诡秘").isEmpty)
        #expect(service.filteredBookmarks([bookmark], query: "诡诡").isEmpty)
        #expect(service.filteredBookmarks([bookmark], query: "12").isEmpty)
    }

    @Test func persistsBookmarksAndRecordsAtomically() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = FileReadingActivityRepository(
            bookmarksURL: directory.appending(path: "bookmarks.json"),
            recordsURL: directory.appending(path: "records.json")
        )
        var bookmark = Bookmark(time: 4, bookName: "书")
        bookmark.chapterPosition = 19
        let record = ReadRecord(deviceId: "ios", bookName: "书", readTime: 3_000, lastRead: 5)

        try await repository.saveBookmarks([bookmark])
        try await repository.saveReadRecords([record])

        #expect(try await repository.loadBookmarks() == [bookmark])
        #expect(try await repository.loadReadRecords() == [record])
    }
}
