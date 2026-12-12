import Foundation

public protocol ReadingActivityRepository: Sendable {
    func loadBookmarks() async throws -> [Bookmark]
    func saveBookmarks(_ bookmarks: [Bookmark]) async throws
    func loadReadRecords() async throws -> [ReadRecord]
    func saveReadRecords(_ records: [ReadRecord]) async throws
}

public actor FileReadingActivityRepository: ReadingActivityRepository {
    private let bookmarksURL: URL
    private let recordsURL: URL

    public init(bookmarksURL: URL, recordsURL: URL) {
        self.bookmarksURL = bookmarksURL
        self.recordsURL = recordsURL
    }

    public func loadBookmarks() throws -> [Bookmark] { try load([Bookmark].self, from: bookmarksURL) }
    public func saveBookmarks(_ bookmarks: [Bookmark]) throws { try save(bookmarks, to: bookmarksURL) }
    public func loadReadRecords() throws -> [ReadRecord] { try load([ReadRecord].self, from: recordsURL) }
    public func saveReadRecords(_ records: [ReadRecord]) throws { try save(records, to: recordsURL) }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) throws -> T where T: ExpressibleByArrayLiteral {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func save<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}

public actor InMemoryReadingActivityRepository: ReadingActivityRepository {
    private var bookmarks: [Bookmark]
    private var records: [ReadRecord]

    public init(bookmarks: [Bookmark] = [], records: [ReadRecord] = []) {
        self.bookmarks = bookmarks
        self.records = records
    }

    public func loadBookmarks() -> [Bookmark] { bookmarks }
    public func saveBookmarks(_ bookmarks: [Bookmark]) { self.bookmarks = bookmarks }
    public func loadReadRecords() -> [ReadRecord] { records }
    public func saveReadRecords(_ records: [ReadRecord]) { self.records = records }
}

public struct ReadingActivityService: Sendable {
    public init() {}

    public func sortedBookmarks(_ bookmarks: [Bookmark]) -> [Bookmark] {
        bookmarks.sorted {
            let name = $0.bookName.localizedStandardCompare($1.bookName)
            if name != .orderedSame { return name == .orderedAscending }
            let author = $0.bookAuthor.localizedStandardCompare($1.bookAuthor)
            if author != .orderedSame { return author == .orderedAscending }
            if $0.chapterIndex != $1.chapterIndex { return $0.chapterIndex < $1.chapterIndex }
            return $0.chapterPosition < $1.chapterPosition
        }
    }

    public func filteredBookmarks(_ bookmarks: [Bookmark], query: String) -> [Bookmark] {
        let keywords = query.lowercased().split(whereSeparator: \.isWhitespace).map { word in
            (text: String(word), fuzzy: !word.dropFirst().isEmpty && word.contains(where: \.isLetter))
        }
        guard !keywords.isEmpty else { return bookmarks }
        return bookmarks.filter { bookmark in
            let text = [
                bookmark.bookName, bookmark.bookAuthor, bookmark.chapterName,
                bookmark.bookText, bookmark.content
            ].joined(separator: "\n").lowercased()
            return keywords.allSatisfy { keyword in
                if text.contains(keyword.text) { return true }
                // Let words span fields in order, but keep numeric searches exact.
                guard keyword.fuzzy else { return false }
                var remaining = keyword.text[...]
                for character in text where character == remaining.first {
                    remaining.removeFirst()
                    if remaining.isEmpty { return true }
                }
                return false
            }
        }
    }

    public func summaries(_ records: [ReadRecord]) -> [ReadRecordSummary] {
        Dictionary(grouping: records, by: \.bookName)
            .map { name, values in
                ReadRecordSummary(
                    bookName: name,
                    readTime: values.reduce(0) { $0 + max($1.readTime, 0) },
                    lastRead: values.map(\.lastRead).max() ?? 0
                )
            }
            .sorted { $0.lastRead > $1.lastRead }
    }

    public func displayedSummaries(
        _ records: [ReadRecord],
        searchKey: String,
        sortMode: Int
    ) -> [ReadRecordSummary] {
        let values = summaries(records).filter {
            searchKey.isEmpty || $0.bookName.localizedCaseInsensitiveContains(searchKey)
        }
        return values.sorted {
            switch sortMode {
            case 1:
                if $0.readTime != $1.readTime { return $0.readTime > $1.readTime }
            case 2:
                if $0.lastRead != $1.lastRead { return $0.lastRead > $1.lastRead }
            default:
                let order = $0.bookName.localizedStandardCompare($1.bookName)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return $0.bookName.localizedStandardCompare($1.bookName) == .orderedAscending
        }
    }

    public func addingReadTime(
        _ elapsedMilliseconds: Int64,
        deviceID: String,
        bookName: String,
        now: Int64,
        to records: [ReadRecord],
        calendar: Calendar = .current,
        chapterIndex: Int? = nil,
        chapterTitle: String? = nil
    ) -> [ReadRecord] {
        // A single checkpoint cannot reasonably span years. Ignore invalid
        // clock jumps before enumerating calendar days or changing any totals.
        guard elapsedMilliseconds > 0, elapsedMilliseconds <= 366 * 86_400_000, !bookName.isEmpty else { return records }
        let (start, underflow) = now.subtractingReportingOverflow(elapsedMilliseconds)
        guard !underflow else { return records }
        var updated = records
        let index = updated.firstIndex { $0.deviceId == deviceID && $0.bookName == bookName } ?? updated.endIndex
        if index == updated.endIndex {
            updated.append(.init(deviceId: deviceID, bookName: bookName, lastRead: now))
        }
        let (total, overflow) = updated[index].readTime.addingReportingOverflow(elapsedMilliseconds)
        guard !overflow else { return records }
        updated[index].readTime = total
        updated[index].lastRead = now
        let title = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tracksChapter = chapterIndex != nil || !title.isEmpty

        // Split [start, now) at local day boundaries, which may be 23 or 25 hours apart.
        var cursor = start
        while cursor < now {
            let date = Date(timeIntervalSince1970: Double(cursor) / 1_000)
            guard let interval = calendar.dateInterval(of: .day, for: date),
                  let midnight = Int64(exactly: (interval.end.timeIntervalSince1970 * 1_000).rounded()),
                  midnight > cursor else { return records }
            let end = min(midnight, now)
            let day = Self.dayKey(for: date, calendar: calendar)
            let (daily, overflow) = updated[index].dailyReadTimes[day, default: 0].addingReportingOverflow(end - cursor)
            guard !overflow else { return records }
            updated[index].dailyReadTimes[day] = daily
            if tracksChapter {
                var event = ReadChapterEvent(
                    dayKey: day, chapterIndex: chapterIndex ?? -1, chapterTitle: title,
                    readTime: end - cursor, lastRead: min(end, midnight - 1)
                )
                if let previous = updated[index].chapterEvents.firstIndex(where: {
                    $0.dayKey == day && $0.chapterIndex == event.chapterIndex && $0.chapterTitle == title
                }) {
                    let old = updated[index].chapterEvents.remove(at: previous)
                    let (combined, overflow) = old.readTime.addingReportingOverflow(event.readTime)
                    guard !overflow else { return records }
                    event.readTime = combined
                    event.lastRead = max(event.lastRead, old.lastRead)
                }
                updated[index].chapterEvents.append(event)
            }
            cursor = end
        }
        if tracksChapter {
            updated[index].chapterEvents.sort(by: ReadChapterEvent.newestFirst)
            if updated[index].chapterEvents.count > ReadChapterEvent.limit {
                updated[index].chapterEvents.removeSubrange(ReadChapterEvent.limit...)
            }
        }
        return updated
    }

    private func dailyTotals(_ records: [ReadRecord]) -> [String: Int64] {
        records.reduce(into: [String: Int64]()) { result, record in
            for (day, milliseconds) in record.dailyReadTimes where milliseconds > 0 {
                result[day, default: 0] += milliseconds
            }
        }
    }

    public func statistics(
        _ records: [ReadRecord],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> ReadingStatistics {
        let dailyTotals = dailyTotals(records)
        let today = calendar.startOfDay(for: now)
        let todayKey = Self.dayKey(for: today, calendar: calendar)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        var previous: Date?
        var activeDays = 0
        var longestStreak = 0
        var streak = 0
        for key in dailyTotals.keys.sorted() where key <= todayKey {
            guard let date = Self.date(for: key, calendar: calendar) else { continue }
            activeDays += 1
            if let previous, calendar.dateComponents([.day], from: previous, to: date).day == 1 {
                streak += 1
            } else {
                streak = 1
            }
            longestStreak = max(longestStreak, streak)
            previous = date
        }
        let recentDays = (-6...0).compactMap { offset -> DailyReadingTotal? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            return DailyReadingTotal(
                date: date,
                readTime: dailyTotals[Self.dayKey(for: date, calendar: calendar), default: 0]
            )
        }
        return ReadingStatistics(
            todayReadTime: dailyTotals[todayKey, default: 0],
            currentStreak: previous == today || previous == yesterday ? streak : 0,
            totalReadTime: records.reduce(0) { $0 + max($1.readTime, 0) },
            bookCount: Set(records.lazy.map(\.bookName).filter { !$0.isEmpty }).count,
            recentDays: recentDays,
            longestStreak: longestStreak,
            activeDays: activeDays
        )
    }

    public func heatmapDays(
        _ records: [ReadRecord],
        weeks: Int = 16,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [ReadingHeatmapDay] {
        guard weeks > 0, weeks <= Int.max / 7,
              let weekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start else { return [] }
        let totals = dailyTotals(records)
        let today = calendar.startOfDay(for: now)
        return ((1 - weeks) * 7..<7).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: weekStart) else { return nil }
            let date = calendar.startOfDay(for: day)
            let key = Self.dayKey(for: date, calendar: calendar)
            let future = date > today
            let time = future ? 0 : totals[key, default: 0]
            let intensity: Int
            switch time {
            case 0: intensity = 0
            case ..<900_000: intensity = 1
            case ..<1_800_000: intensity = 2
            case ..<3_600_000: intensity = 3
            default: intensity = 4
            }
            return ReadingHeatmapDay(id: key, date: date, readTime: time, intensity: intensity, isFuture: future)
        }
    }

    public func timelineDays(
        _ records: [ReadRecord],
        dayKey: String? = nil,
        searchKey: String = "",
        calendar: Calendar = .current
    ) -> [ReadingTimelineDay] {
        let query = searchKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = [String: ReadingTimelineItem]()
        // Imported daily and chapter counters are validated separately.
        // Their combined total can exceed either counter on a mixed day.
        func combinedTime(_ first: Int64, _ second: Int64) -> Int64 {
            let (sum, overflow) = first.addingReportingOverflow(second)
            return overflow ? .max : sum
        }
        for record in records {
            let bookMatches = query.isEmpty || record.bookName.localizedCaseInsensitiveContains(query)
            func add(day: String, index: Int?, title: String?, time: Int64, lastRead: Int64) {
                let id = "\(day)|\(record.bookName.utf8.count):\(record.bookName)|\(index ?? -1)|\(title ?? "")"
                let previous = items[id]
                items[id] = ReadingTimelineItem(
                    id: id, bookName: record.bookName, dayKey: day, chapterIndex: index, chapterTitle: title,
                    readTime: combinedTime(previous?.readTime ?? 0, time), lastRead: max(previous?.lastRead ?? 0, lastRead)
                )
            }

            // Only the portion without chapter details needs a book-level row.
            // This also covers the day of an upgrade and partially evicted days.
            var remaining = dayKey.map { [$0: record.dailyReadTimes[$0, default: 0]] } ?? record.dailyReadTimes
            for event in record.chapterEvents where event.readTime > 0 && (dayKey == nil || dayKey == event.dayKey) {
                if let total = remaining[event.dayKey] {
                    remaining[event.dayKey] = total > event.readTime ? total - event.readTime : nil
                }
                guard bookMatches || event.chapterTitle.localizedCaseInsensitiveContains(query) else { continue }
                add(day: event.dayKey, index: event.chapterIndex >= 0 ? event.chapterIndex : nil,
                    title: event.chapterTitle.isEmpty ? nil : event.chapterTitle,
                    time: event.readTime, lastRead: event.lastRead)
            }
            guard bookMatches, remaining.values.contains(where: { $0 > 0 }) else { continue }
            let lastDate = Date(timeIntervalSince1970: Double(record.lastRead) / 1_000)
            let lastDay = Self.dayKey(for: lastDate, calendar: calendar)
            for (day, time) in remaining where time > 0 {
                let knownTime = lastDay == day && record.dailyReadTimes[day] == time
                add(day: day, index: nil, title: nil, time: time, lastRead: knownTime ? record.lastRead : 0)
            }
        }
        return Dictionary(grouping: items.values, by: \.dayKey).compactMap { key, values in
            guard let date = Self.date(for: key, calendar: calendar) else { return nil }
            return ReadingTimelineDay(
                id: key, date: date, totalReadTime: values.reduce(0) { combinedTime($0, $1.readTime) },
                items: values.sorted { $0.lastRead == $1.lastRead ? $0.id < $1.id : $0.lastRead > $1.lastRead }
            )
        }.sorted { $0.date > $1.date }
    }

    private static func date(for key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              dayKey(for: date, calendar: calendar) == key else { return nil }
        return date
    }

    private static func dayKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}

public struct DailyReadingTotal: Hashable, Sendable {
    public let date: Date
    public let readTime: Int64

    public init(date: Date, readTime: Int64) {
        self.date = date
        self.readTime = readTime
    }
}

public struct ReadingStatistics: Hashable, Sendable {
    public let todayReadTime: Int64
    public let currentStreak: Int
    public let totalReadTime: Int64
    public let bookCount: Int
    public let recentDays: [DailyReadingTotal]
    public let longestStreak: Int
    public let activeDays: Int

    public init(
        todayReadTime: Int64,
        currentStreak: Int,
        totalReadTime: Int64,
        bookCount: Int,
        recentDays: [DailyReadingTotal],
        longestStreak: Int = 0,
        activeDays: Int = 0
    ) {
        self.todayReadTime = todayReadTime
        self.currentStreak = currentStreak
        self.totalReadTime = totalReadTime
        self.bookCount = bookCount
        self.recentDays = recentDays
        self.longestStreak = longestStreak
        self.activeDays = activeDays
    }
}

public struct ReadingHeatmapDay: Hashable, Identifiable, Sendable {
    public let id: String
    public let date: Date
    public let readTime: Int64
    public let intensity: Int
    public let isFuture: Bool
}

public struct ReadingTimelineItem: Hashable, Identifiable, Sendable {
    public let id: String
    public let bookName: String
    public let dayKey: String
    public let chapterIndex: Int?
    public let chapterTitle: String?
    public let readTime: Int64
    public let lastRead: Int64
}

public struct ReadingTimelineDay: Hashable, Identifiable, Sendable {
    public let id: String
    public let date: Date
    public let totalReadTime: Int64
    public let items: [ReadingTimelineItem]
}

public struct BookProgress: Codable, Hashable, Sendable {
    public var epubLocation: String?
    public var name: String
    public var author: String
    public var durChapterIndex: Int
    public var durChapterPos: Int
    public var durChapterTime: Int64
    public var durChapterTitle: String?

    public struct SyncBaseline: Codable, Sendable {
        public let local: BookProgress
        public let remote: BookProgress
        public init(local: BookProgress, remote: BookProgress) { self.local = local; self.remote = remote }
    }

    public enum SyncAction: Sendable { case upload, synchronized, choose }

    public func syncAction(remote: Self?, since baseline: SyncBaseline?) -> SyncAction {
        guard let remote else { return .upload }
        if sameReadingPlace(as: remote) { return .synchronized }
        guard baseline?.remote.sameReadingPlace(as: remote) == true else { return .choose }
        return baseline?.local.sameReadingPlace(as: self) == true ? .synchronized : .upload
    }

    public func sameReadingPlace(as other: Self) -> Bool {
        durChapterIndex == other.durChapterIndex && durChapterPos == other.durChapterPos
            && durChapterTitle == other.durChapterTitle
    }

    public func destination(in chapters: [BookChapter]) -> (index: Int, position: Int)? {
        guard !chapters.isEmpty else { return nil }
        if let title = durChapterTitle, !title.isEmpty {
            let titles = chapters.indices.filter { !chapters[$0].isVolume && chapters[$0].title == title }
            if let nearest = titles.min(by: { abs($0 - max(0, durChapterIndex)) < abs($1 - max(0, durChapterIndex)) }) {
                return (nearest, max(0, durChapterPos))
            }
            return nil
        }
        guard chapters.indices.contains(durChapterIndex), !chapters[durChapterIndex].isVolume else { return nil }
        return (durChapterIndex, max(0, durChapterPos))
    }

    public init(book: Book) {
        epubLocation = book.readConfig?.epubLocation
        name = book.name
        author = book.author
        durChapterIndex = book.durChapterIndex
        durChapterPos = book.durChapterPos
        durChapterTime = book.durChapterTime
        durChapterTitle = book.durChapterTitle
    }
}
