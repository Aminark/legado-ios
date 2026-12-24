import Foundation
import Combine
#if SWIFT_PACKAGE
import LegadoCore
#endif

struct BookmarkSection: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let name: String
        let author: String
    }

    let id: ID
    var bookmarks: [Bookmark]

    static func grouped(_ bookmarks: [Bookmark]) -> [BookmarkSection] {
        var sections: [BookmarkSection] = []
        var indices: [ID: Int] = [:]
        for bookmark in bookmarks {
            let id = ID(name: bookmark.bookName, author: bookmark.bookAuthor)
            if let index = indices[id] {
                sections[index].bookmarks.append(bookmark)
            } else {
                indices[id] = sections.count
                sections.append(.init(id: id, bookmarks: [bookmark]))
            }
        }
        return sections
    }
}

struct BookmarkListState: Sendable {
    // Folding a search result must leave the original list's disclosure state intact.
    private var collapsedBooks = Set<BookmarkSection.ID>()
    private var collapsedMatches = Set<BookmarkSection.ID>()
    var searchText = "" {
        didSet {
            if searchText != oldValue { collapsedMatches.removeAll() }
        }
    }

    var isSearching: Bool { searchText.contains { !$0.isWhitespace } }

    var collapsed: Set<BookmarkSection.ID> {
        get { isSearching ? collapsedMatches : collapsedBooks }
        set {
            if isSearching { collapsedMatches = newValue }
            else { collapsedBooks = newValue }
        }
    }
}

@MainActor
final class ReadingActivityModel: ObservableObject {
    private struct HighlightKey: Hashable {
        let name: String
        let author: String
        let chapter: Int
    }

    // A scrolling window requests each visible chapter on every position update.
    // Build the index on edits and restores, including a failed save's rollback.
    private struct BookKey: Hashable {
        let name: String
        let author: String
    }
    private var highlightIndex: [HighlightKey: [Bookmark]] = [:]
    private var highlightsByBook: [BookKey: [Bookmark]] = [:]
    @Published private(set) var bookmarks: [Bookmark] = [] {
        didSet {
            let highlights = bookmarks.filter(\.isHighlight)
            highlightIndex = Dictionary(grouping: highlights) {
                HighlightKey(name: $0.bookName, author: $0.bookAuthor, chapter: $0.chapterIndex)
            }
            highlightsByBook = Dictionary(grouping: highlights) {
                BookKey(name: $0.bookName, author: $0.bookAuthor)
            }
        }
    }
    @Published private(set) var readRecords: [ReadRecord] = []
    @Published private(set) var errorMessage: String?

    private let repository: any ReadingActivityRepository
    private let service = ReadingActivityService()
    private let deviceID: String
    private var sessions: [String: Date] = [:]
    private var bookmarkSaveTask: Task<Bool, Never>?
    private var bookmarkSaveGeneration = 0
    private var persistedBookmarks: [Bookmark] = []
    private var hasLoadedBookmarks = false
    private var recordSaveTask: Task<Void, Never>?
    private var recordSaveGeneration = 0
    private var persistedRecords: [ReadRecord] = []
    private var hasLoadedRecords = false

    init(repository: any ReadingActivityRepository, deviceID: String) {
        self.repository = repository
        self.deviceID = deviceID
    }

    static func live() -> ReadingActivityModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        let key = "legado.reading.device-id"
        let defaults = UserDefaults.standard
        let identifier = defaults.string(forKey: key) ?? UUID().uuidString
        defaults.set(identifier, forKey: key)
        let bookmarksURL = base.appendingPathComponent("bookmarks.json")
        let recordsURL = base.appendingPathComponent("read-records.json")
        let repository: any ReadingActivityRepository
        if let database = try? LegadoDatabase.shared(url: base.appendingPathComponent("legado.sqlite3")) {
            repository = SQLiteReadingActivityRepository(
                database: database,
                legacyBookmarksURL: bookmarksURL,
                legacyRecordsURL: recordsURL
            )
        } else {
            repository = FileReadingActivityRepository(bookmarksURL: bookmarksURL, recordsURL: recordsURL)
        }
        return ReadingActivityModel(repository: repository, deviceID: identifier)
    }

    static func demo(bookmarks: [Bookmark] = [], records: [ReadRecord] = []) -> ReadingActivityModel {
        ReadingActivityModel(
            repository: InMemoryReadingActivityRepository(bookmarks: bookmarks, records: records),
            deviceID: "ios-simulator"
        )
    }

    var summaries: [ReadRecordSummary] { service.summaries(readRecords) }
    var statistics: ReadingStatistics { service.statistics(readRecords) }

    func summaries(searchKey: String, sortMode: Int) -> [ReadRecordSummary] {
        service.displayedSummaries(readRecords, searchKey: searchKey, sortMode: sortMode)
    }

    func heatmapDays(weeks: Int = 16) -> [ReadingHeatmapDay] {
        service.heatmapDays(readRecords, weeks: weeks)
    }

    func timelineDays(dayKey: String? = nil, searchKey: String = "") -> [ReadingTimelineDay] {
        service.timelineDays(readRecords, dayKey: dayKey, searchKey: searchKey)
    }

    func waitForLibraryWrites() async {
        _ = await bookmarkSaveTask?.value
        await recordSaveTask?.value
    }

    func load() async {
        async let bookmarksLoaded = loadBookmarks(force: true)
        async let recordsLoaded = loadRecords(force: true)
        _ = await (bookmarksLoaded, recordsLoaded)
    }

    // Each write replaces one complete collection. Load its baseline before
    // editing, even if the reader was opened while startup was still running.
    private func loadBookmarks(force: Bool = false) async -> Bool {
        if hasLoadedBookmarks && !force { return true }
        _ = await bookmarkSaveTask?.value
        let generation = bookmarkSaveGeneration
        do {
            let loadedBookmarks = try await repository.loadBookmarks()
            if generation == bookmarkSaveGeneration, bookmarkSaveTask == nil {
                bookmarks = service.sortedBookmarks(loadedBookmarks)
                persistedBookmarks = bookmarks
                hasLoadedBookmarks = true
            }
        } catch {
            if generation == bookmarkSaveGeneration { hasLoadedBookmarks = false }
            errorMessage = error.localizedDescription
        }
        return hasLoadedBookmarks
    }

    private func loadRecords(force: Bool = false) async -> Bool {
        if hasLoadedRecords && !force { return true }
        await recordSaveTask?.value
        let generation = recordSaveGeneration
        do {
            let loadedRecords = try await repository.loadReadRecords()
            if generation == recordSaveGeneration, recordSaveTask == nil {
                readRecords = loadedRecords
                persistedRecords = loadedRecords
                hasLoadedRecords = true
            }
        } catch {
            if generation == recordSaveGeneration { hasLoadedRecords = false }
            errorMessage = error.localizedDescription
        }
        return hasLoadedRecords
    }

    func filteredBookmarks(query: String) -> [Bookmark] {
        service.filteredBookmarks(bookmarks, query: query)
    }

    func bookmarks(for book: Book) -> [Bookmark] {
        bookmarks.filter { $0.bookName == book.name && $0.bookAuthor == book.author }
            .sorted {
                if $0.chapterIndex == $1.chapterIndex { return $0.chapterPosition < $1.chapterPosition }
                return $0.chapterIndex < $1.chapterIndex
            }
    }

    func highlights(for book: Book, chapterIndex: Int) -> [Bookmark] {
        highlightIndex[HighlightKey(name: book.name, author: book.author, chapter: chapterIndex)] ?? []
    }

    func highlights(for book: Book) -> [Bookmark] {
        highlightsByBook[BookKey(name: book.name, author: book.author)] ?? []
    }

    private func newBookmark(book: Book, chapter: BookChapter, position: Int) -> Bookmark {
        var timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
        while bookmarks.contains(where: { $0.time == timestamp }) { timestamp += 1 }
        var bookmark = Bookmark(time: timestamp, bookName: book.name, bookAuthor: book.author)
        bookmark.chapterIndex = chapter.index
        bookmark.chapterPosition = max(position, 0)
        bookmark.chapterName = chapter.title
        return bookmark
    }

    func addBookmark(book: Book, chapter: BookChapter, position: Int, content: String, epubLocation: String? = nil) async {
        guard await loadBookmarks() else { return }
        var bookmark = newBookmark(book: book, chapter: chapter, position: position)
        bookmark.bookText = excerpt(content, around: position)
        bookmark.epubLocation = epubLocation
        await persistBookmarks(bookmarks + [bookmark])
    }

    @discardableResult
    func addHighlight(book: Book, chapter: BookChapter, position: Int, length: Int, quote: String,
                      color: BookmarkHighlightColor, note: String = "") async -> Bookmark? {
        guard position >= 0, length > 0, length <= Int.max - position,
              !quote.isEmpty, quote.utf16.count <= length, await loadBookmarks() else { return nil }
        var bookmark = newBookmark(book: book, chapter: chapter, position: position)
        bookmark.bookText = quote
        bookmark.selectionLength = length
        bookmark.highlightColor = color
        bookmark.content = note
        guard await persistBookmarks(bookmarks + [bookmark]) else { return nil }
        return bookmark
    }

    func removeBookmark(_ bookmark: Bookmark) async {
        await removeBookmarks([bookmark])
    }

    func removeBookmarks(_ removed: [Bookmark]) async {
        guard await loadBookmarks() else { return }
        let ids = Set(removed.map(\.id))
        await persistBookmarks(bookmarks.filter { !ids.contains($0.id) })
    }

    func updateBookmark(_ bookmark: Bookmark) async {
        guard await loadBookmarks() else { return }
        var updated = bookmarks
        if let index = updated.firstIndex(where: { $0.id == bookmark.id }) {
            updated[index] = bookmark
        } else {
            updated.append(bookmark)
        }
        await persistBookmarks(updated)
    }

    func beginReading(_ book: Book, now: Date = Date()) {
        sessions[book.bookUrl] = sessions[book.bookUrl] ?? now
    }

    func moveReadingSession(from previousURL: String, to newURL: String) {
        guard previousURL != newURL, let start = sessions.removeValue(forKey: previousURL) else { return }
        sessions[newURL] = sessions[newURL] ?? start
    }

    func checkpoint(
        _ book: Book, chapterIndex: Int? = nil, chapterTitle: String? = nil, now: Date = Date()
    ) async {
        guard let start = sessions[book.bookUrl] else {
            // Retain the legacy implicit start, but a queued chapter callback
            // must not reopen a session after changing books or disabling history.
            if chapterIndex == nil && chapterTitle == nil { sessions[book.bookUrl] = now }
            return
        }
        guard now >= start else { return }
        sessions[book.bookUrl] = now
        await record(book: book, chapterIndex: chapterIndex, chapterTitle: chapterTitle, start: start, now: now)
    }

    func endReading(
        _ book: Book, chapterIndex: Int? = nil, chapterTitle: String? = nil, now: Date = Date()
    ) async {
        guard let start = sessions[book.bookUrl], now >= start else { return }
        sessions.removeValue(forKey: book.bookUrl)
        await record(book: book, chapterIndex: chapterIndex, chapterTitle: chapterTitle, start: start, now: now)
    }

    func cancelReading(_ book: Book) {
        sessions.removeValue(forKey: book.bookUrl)
    }

    /// Playback supplies intervals of audible time, independent of foreground reading sessions.
    func recordListening(to book: Book, chapter: BookChapter, from start: Date, to end: Date) async {
        await record(book: book, chapterIndex: chapter.index, chapterTitle: chapter.title, start: start, now: end)
    }

    func removeHistory(bookName: String) async {
        guard await loadRecords() else { return }
        let updated = readRecords.filter { $0.bookName != bookName }
        await persistRecords(updated)
    }

    func clearHistory() async {
        guard await loadRecords() else { return }
        await persistRecords([])
    }

    func clearError() { errorMessage = nil }

    private func record(book: Book, chapterIndex: Int?, chapterTitle: String?, start: Date, now: Date) async {
        // Use the same millisecond boundary for the end of one chapter and the start of the next.
        let end = Int64(now.timeIntervalSince1970 * 1_000)
        let milliseconds = end - Int64(start.timeIntervalSince1970 * 1_000)
        guard milliseconds > 0, await loadRecords() else { return }
        let updated = service.addingReadTime(
            milliseconds,
            deviceID: deviceID,
            bookName: book.name,
            now: end,
            to: readRecords,
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle
        )
        // Keep elapsed time in memory after a failed checkpoint so the next
        // successful checkpoint can retry it instead of silently losing time.
        await persistRecords(updated, preserveOnFailure: true)
    }

    // Publish each change before suspension, and serialize full-snapshot writes
    // so rapid edits cannot overwrite one another or resurrect deleted history.
    @discardableResult
    private func persistBookmarks(_ updated: [Bookmark]) async -> Bool {
        bookmarks = service.sortedBookmarks(updated)
        bookmarkSaveGeneration &+= 1
        let generation = bookmarkSaveGeneration
        let previous = bookmarkSaveTask
        let save = Task { @MainActor [weak self, repository] in
            _ = await previous?.value
            do {
                try await repository.saveBookmarks(updated)
                self?.persistedBookmarks = updated
                return true
            } catch {
                guard let self else { return false }
                if bookmarkSaveGeneration == generation { bookmarks = service.sortedBookmarks(persistedBookmarks) }
                errorMessage = error.localizedDescription
                return false
            }
        }
        bookmarkSaveTask = save
        let saved = await save.value
        if bookmarkSaveGeneration == generation { bookmarkSaveTask = nil }
        return saved
    }

    private func persistRecords(_ updated: [ReadRecord], preserveOnFailure: Bool = false) async {
        readRecords = updated
        recordSaveGeneration &+= 1
        let generation = recordSaveGeneration
        let previous = recordSaveTask
        let save = Task { @MainActor [weak self, repository] in
            await previous?.value
            do {
                try await repository.saveReadRecords(updated)
                self?.persistedRecords = updated
            } catch {
                guard let self else { return }
                if recordSaveGeneration == generation, !preserveOnFailure { readRecords = persistedRecords }
                errorMessage = error.localizedDescription
            }
        }
        recordSaveTask = save
        await save.value
        if recordSaveGeneration == generation { recordSaveTask = nil }
    }

    private func excerpt(_ content: String, around position: Int) -> String {
        guard !content.isEmpty else { return "" }
        let center = min(max(position, 0), content.count)
        let start = max(center - 24, 0)
        let end = min(center + 96, content.count)
        let lower = content.index(content.startIndex, offsetBy: start)
        let upper = content.index(content.startIndex, offsetBy: end)
        return String(content[lower..<upper]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
