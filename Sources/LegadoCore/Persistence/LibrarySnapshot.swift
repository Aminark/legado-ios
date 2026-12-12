import Foundation

public enum LibraryBackupError: Error, LocalizedError, Equatable {
    case invalid(String), changed, tooLarge, unsupportedVersion
    public var errorDescription: String? {
        switch self {
        case .invalid(let detail): "备份无效：\(detail)"
        case .changed: "本机数据正在变化，请稍后重试。"
        case .tooLarge: "书库记录或附件超过备份大小限制。"
        case .unsupportedVersion: "此备份由更新版本创建，请先更新应用。"
        }
    }
}

/// Portable user data. Login cookies, diagnostic logs and transient search caches are excluded.
public struct LibrarySnapshot: Codable, Equatable, Sendable {
    public var books: [Book] = []
    public var sources: [BookSource] = []
    public var groups: [BookGroup] = []
    public var bookmarks: [Bookmark] = []
    public var records: [ReadRecord] = []
    public var searchKeywords: [SearchKeyword] = []
    public var rssSources: [RssSource] = []
    public var rssReadRecords: [RssReadRecord] = []
    public var rssStars: [RssStar] = []
    public var txtRules: [TxtTocRule] = []
    public var tts: [HttpTTS] = []
    public var subscriptions: [RuleSub] = []
    public var keyboardAssists: [KeyboardAssist] = []
    public var replaceRules: [ReplaceRule] = []
    public var chapters: [String: [BookChapter]] = [:]
    public var preferences: [String: JSONValue] = [:]
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case books, sources, groups, bookmarks, records, searchKeywords, rssSources, rssReadRecords, rssStars
        case txtRules, tts, subscriptions, keyboardAssists, replaceRules, chapters, preferences
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        books = try values.decode([Book].self, forKey: .books)
        sources = try values.decode([BookSource].self, forKey: .sources)
        groups = try values.decode([BookGroup].self, forKey: .groups)
        bookmarks = try values.decode([Bookmark].self, forKey: .bookmarks)
        records = try values.decode([ReadRecord].self, forKey: .records)
        // Archives created before history backup was added have neither of these fields.
        searchKeywords = try values.decodeIfPresent([SearchKeyword].self, forKey: .searchKeywords) ?? []
        rssReadRecords = try values.decodeIfPresent([RssReadRecord].self, forKey: .rssReadRecords) ?? []
        rssSources = try values.decode([RssSource].self, forKey: .rssSources)
        rssStars = try values.decode([RssStar].self, forKey: .rssStars)
        txtRules = try values.decode([TxtTocRule].self, forKey: .txtRules)
        tts = try values.decode([HttpTTS].self, forKey: .tts)
        subscriptions = try values.decode([RuleSub].self, forKey: .subscriptions)
        keyboardAssists = try values.decode([KeyboardAssist].self, forKey: .keyboardAssists)
        replaceRules = try values.decode([ReplaceRule].self, forKey: .replaceRules)
        chapters = try values.decode([String: [BookChapter]].self, forKey: .chapters)
        preferences = try values.decode([String: JSONValue].self, forKey: .preferences)
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    public func validated() throws -> Self {
        guard books.count <= 50_000, sources.count <= 50_000,
              bookmarks.count <= 100_000, records.count <= 100_000, searchKeywords.count <= 100_000,
              rssReadRecords.count <= 100_000, chapters.values.reduce(0, { $0 + $1.count }) <= 500_000 else {
            throw LibraryBackupError.tooLarge
        }
        func unique<T: Hashable>(_ ids: [T]) throws {
            guard Set(ids).count == ids.count else { throw LibraryBackupError.invalid("存在重复记录") }
        }
        try unique(books.map(\.id))
        try unique(books.map { [$0.name, $0.author] })
        try unique(sources.map(\.id))
        try unique(groups.map(\.id))
        try unique(bookmarks.map(\.id))
        try unique(records.map(\.id))
        try unique(rssSources.map(\.id))
        try unique(rssStars.map(\.id))
        try unique(searchKeywords.map(\.id))
        try unique(rssReadRecords.map(\.id))
        try unique(txtRules.map(\.id))
        try unique(tts.map(\.id))
        try unique(subscriptions.map(\.id))
        try unique(keyboardAssists.map(\.id))
        try unique(replaceRules.map(\.id))
        guard books.allSatisfy({ !$0.bookUrl.isEmpty && !$0.name.isEmpty && (0...500_000).contains($0.durChapterIndex) && (0...100_000_000).contains($0.durChapterPos) }),
              bookmarks.allSatisfy({ (0...500_000).contains($0.chapterIndex) && (0...100_000_000).contains($0.chapterPosition) }),
              searchKeywords.allSatisfy({ !$0.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.usage >= 0 }),
              rssReadRecords.allSatisfy({ !$0.record.isEmpty && (0...100_000_000).contains($0.durPos) }),
              sources.allSatisfy({ !$0.id.isEmpty }), groups.allSatisfy({ $0.id <= 0 || $0.id.nonzeroBitCount == 1 }) else {
            throw LibraryBackupError.invalid("书籍、书源或设置字段不正确")
        }
        let bookIDs = Set(books.map(\.id))
        for (bookURL, values) in chapters {
            guard bookIDs.contains(bookURL), values.allSatisfy({ $0.bookUrl == bookURL }) else {
                throw LibraryBackupError.invalid("目录不属于备份内的书籍")
            }
            try unique(values.map(\.url))
        }
        var totalReadTime: Int64 = 0
        var totalDailyReadTime: Int64 = 0
        var totalChapterReadTime: Int64 = 0
        for record in records {
            let (total, overflow) = totalReadTime.addingReportingOverflow(record.readTime)
            guard record.readTime >= 0, !overflow else { throw LibraryBackupError.invalid("阅读统计时长不正确") }
            totalReadTime = total
            for milliseconds in record.dailyReadTimes.values {
                let (daily, overflow) = totalDailyReadTime.addingReportingOverflow(milliseconds)
                guard milliseconds >= 0, !overflow else { throw LibraryBackupError.invalid("每日阅读统计不正确") }
                totalDailyReadTime = daily
            }
            for event in record.chapterEvents {
                let (chapter, overflow) = totalChapterReadTime.addingReportingOverflow(event.readTime)
                guard event.readTime >= 0, !overflow else { throw LibraryBackupError.invalid("章节阅读统计不正确") }
                totalChapterReadTime = chapter
            }
        }
        return self
    }

    /// Restore merges, preserving existing books when another URL has the same name/author.
    public func merging(_ incoming: Self) -> Self {
        func firstIndexMap<T: Identifiable>(_ items: [T]) -> [T.ID: Int] {
            var map: [T.ID: Int] = [:]
            map.reserveCapacity(items.count)
            for (offset, item) in items.enumerated() where map[item.id] == nil {
                map[item.id] = offset
            }
            return map
        }
        func union<T: Identifiable>(_ a: [T], _ b: [T]) -> [T] {
            var result = a
            var indices = firstIndexMap(result)
            for value in b {
                if let index = indices[value.id] {
                    result[index] = value
                } else {
                    indices[value.id] = result.count
                    result.append(value)
                }
            }
            return result
        }
        func unionKeepingLocal<T: Identifiable>(_ a: [T], _ b: [T]) -> [T] {
            let existing = Set(a.map(\.id))
            return a + b.filter { !existing.contains($0.id) }
        }
        func latestBooksByID(_ items: [Book]) -> [String: Book] {
            items.reduce(into: [String: Book](minimumCapacity: items.count)) { table, book in
                if let existing = table[book.id], existing.backupProgress > book.backupProgress { return }
                table[book.id] = book
            }
        }
        var result = incoming
        var positions = firstIndexMap(books)
        var works = Book.indicesByWork(books)
        result.books = books
        for book in incoming.books {
            if let index = positions[book.id] {
                result.books[index].mergeRemark(from: book)
                if book.backupProgress >= result.books[index].backupProgress {
                    result.books[index].copyProgress(from: book)
                    if book.totalChapterNum > result.books[index].totalChapterNum {
                        result.books[index].totalChapterNum = book.totalChapterNum
                    }
                    if book.latestChapterTime > result.books[index].latestChapterTime
                        || (result.books[index].latestChapterTitle?.isEmpty != false && book.latestChapterTitle?.isEmpty == false) {
                        result.books[index].latestChapterTitle = book.latestChapterTitle
                        result.books[index].latestChapterTime = max(result.books[index].latestChapterTime, book.latestChapterTime)
                    }
                }
                result.books[index].group |= book.group
            } else if let index = works[[book.name, book.author]] {
                result.books[index].mergeRemark(from: book)
            } else {
                works[[book.name, book.author]] = result.books.count
                positions[book.id] = result.books.count
                result.books.append(book)
            }
        }
        result.sources = unionKeepingLocal(sources, incoming.sources)
        result.groups = unionKeepingLocal(groups, incoming.groups)
        result.bookmarks = unionKeepingLocal(bookmarks, incoming.bookmarks)
        var recordIndices: [ReadRecord.ID: Int] = [:]
        result.records = []
        for record in records + incoming.records {
            if let index = recordIndices[record.id] {
                result.records[index].mergeReadTime(record)
            } else {
                recordIndices[record.id] = result.records.count
                result.records.append(record)
            }
        }
        for index in result.records.indices {
            result.records[index].chapterEvents = ReadChapterEvent.merged(result.records[index].chapterEvents)
        }
        let localKeywords = searchKeywords.reduce(into: [SearchKeyword.ID: SearchKeyword](minimumCapacity: searchKeywords.count)) { table, keyword in
            if let existing = table[keyword.id] {
                table[keyword.id] = .init(
                    word: keyword.word,
                    usage: max(existing.usage, keyword.usage),
                    lastUseTime: max(existing.lastUseTime, keyword.lastUseTime)
                )
            } else {
                table[keyword.id] = keyword
            }
        }
        result.searchKeywords = union(searchKeywords, incoming.searchKeywords).map { keyword in
            guard let local = localKeywords[keyword.id] else { return keyword }
            return .init(word: keyword.word, usage: max(local.usage, keyword.usage), lastUseTime: max(local.lastUseTime, keyword.lastUseTime))
        }
        result.rssSources = unionKeepingLocal(rssSources, incoming.rssSources)
        result.rssStars = unionKeepingLocal(rssStars, incoming.rssStars)
        let localRSS = rssReadRecords.reduce(into: [RssReadRecord.ID: RssReadRecord](minimumCapacity: rssReadRecords.count)) { table, record in
            if let existing = table[record.id], (existing.readTime ?? 0) > (record.readTime ?? 0) { return }
            table[record.id] = record
        }
        result.rssReadRecords = union(rssReadRecords, incoming.rssReadRecords).map { record in
            guard let local = localRSS[record.id], (local.readTime ?? 0) > (record.readTime ?? 0) else { return record }
            return local
        }
        result.txtRules = unionKeepingLocal(txtRules, incoming.txtRules)
        result.tts = unionKeepingLocal(tts, incoming.tts)
        result.subscriptions = unionKeepingLocal(subscriptions, incoming.subscriptions)
        result.keyboardAssists = unionKeepingLocal(keyboardAssists, incoming.keyboardAssists)
        result.replaceRules = unionKeepingLocal(replaceRules, incoming.replaceRules)
        let localBooks = latestBooksByID(books)
        let incomingBooks = latestBooksByID(incoming.books)
        result.chapters = chapters.merging(incoming.chapters) { old, _ in old }
        for index in result.books.indices {
            let book = result.books[index]
            let old = chapters[book.id] ?? []
            let new = incoming.chapters[book.id] ?? []
            // Select the directory from the same snapshot as the winning progress, with an empty-directory fallback.
            let incomingProgress = incomingBooks[book.id]?.backupProgress ?? (0, 0, 0)
            let localProgress = localBooks[book.id]?.backupProgress ?? (0, 0, 0)
            if !new.isEmpty && (old.isEmpty || incomingProgress >= localProgress) {
                result.chapters[book.id] = new
                result.books[index].totalChapterNum = new.count
                if result.books[index].latestChapterTitle?.isEmpty != false, let latest = new.last?.title {
                    result.books[index].latestChapterTitle = latest
                }
            } else if !old.isEmpty {
                result.books[index].totalChapterNum = max(result.books[index].totalChapterNum, old.count)
            }
        }
        result.chapters = result.chapters.filter { positions[$0.key] != nil }
        result.preferences = [:] // Version 1 reserves this field. Device settings stay on the device.
        return result
    }
}

private extension ReadRecord {
    mutating func mergeReadTime(_ other: Self) {
        // These are cumulative counters for the same device/book, so adding snapshots would count twice.
        readTime = max(readTime, other.readTime)
        lastRead = max(lastRead, other.lastRead)
        dailyReadTimes.merge(other.dailyReadTimes, uniquingKeysWith: max)
        chapterEvents.append(contentsOf: other.chapterEvents)
    }
}

private extension ReadChapterEvent {
    static func merged(_ events: [Self]) -> [Self] {
        guard events.count > 1 else { return events }
        var byID: [String: Self] = [:]
        for var event in events {
            let id = event.id
            if let previous = byID[id] {
                event.readTime = max(previous.readTime, event.readTime)
                event.lastRead = max(previous.lastRead, event.lastRead)
            }
            byID[id] = event
        }
        return Array(byID.values.sorted(by: newestFirst).prefix(limit))
    }
}

extension Book {
    fileprivate var backupProgress: (Int64, Int, Int) { (durChapterTime, durChapterIndex, durChapterPos) }

    static func indicesByWork(_ books: [Book]) -> [[String]: Int] {
        Dictionary(books.enumerated().lazy.map { ([$0.element.name, $0.element.author], $0.offset) },
                   uniquingKeysWith: { first, _ in first })
    }

    // Reading timestamps don't indicate which remark was edited last.
    mutating func mergeRemark(from other: Book) {
        if displayRemark == nil, let text = other.displayRemark { remark = text }
    }

    mutating func copyProgress(from other: Book) {
        durChapterTitle = other.durChapterTitle
        durChapterIndex = other.durChapterIndex
        durChapterPos = other.durChapterPos
        durChapterTime = other.durChapterTime
        durVolumeIndex = other.durVolumeIndex
        chapterInVolumeIndex = other.chapterInVolumeIndex
        if other.readConfig?.epubLocation != nil, readConfig == nil { readConfig = BookReadConfig() }
        readConfig?.epubLocation = other.readConfig?.epubLocation
    }
}
