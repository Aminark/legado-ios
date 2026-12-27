import Combine
import CryptoKit
import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

final class LocalBookImportFile: @unchecked Sendable {
    let url: URL
    private let hasSecurityScope: Bool

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

private struct BookDirectoryRestoreError: LocalizedError {
    let saveError: String
    let restoreError: String
    var errorDescription: String? {
        "书籍与目录保存失败：\(saveError)。原目录恢复也失败：\(restoreError)。请重新加载原书源目录。"
    }
}

enum AppBookChapterRepository {
    static func live() -> any BookChapterRepository {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        guard let database = try? LegadoDatabase.shared(url: base.appendingPathComponent("legado.sqlite3")) else {
            return FileBookChapterRepository.live()
        }
        return SQLiteBookChapterRepository(
            database: database,
            legacyDirectory: base.appendingPathComponent("Chapters", isDirectory: true)
        )
    }
}

enum BookshelfSort: Int, CaseIterable, Identifiable {
    case recentRead = 0, recentUpdate, name, custom, recentReadOrUpdate, author

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .recentRead: "最近阅读"
        case .recentUpdate: "最近更新"
        case .name: "书名"
        case .custom: "自定义顺序"
        case .recentReadOrUpdate: "阅读或更新"
        case .author: "作者"
        }
    }
}

extension Book {
    var hasStartedReading: Bool {
        durChapterIndex > 0 || durChapterPos > 0 || durChapterTime > 0
    }

    /// Count chapters after the current one, consistent with the shelf's reading status.
    var unreadChapterCount: Int? {
        guard totalChapterNum > 0 else { return nil }
        guard hasStartedReading, durChapterIndex >= 0 else { return totalChapterNum }
        return max(0, totalChapterNum - 1 - durChapterIndex)
    }

    fileprivate var readingStatus: BookshelfSmartFilter {
        guard hasStartedReading else { return .unread }
        return totalChapterNum > 0 && durChapterIndex >= totalChapterNum - 1 ? .finished : .reading
    }
}

extension BookReadConfig {
    mutating func applyAudioSettings(from config: BookReadConfig) {
        playSpeed = config.playSpeed
        playMode = config.playMode
        openCredits = config.openCredits
        closeCredits = config.closeCredits
    }
}

enum BookshelfSmartFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case reading = "在读"
    case unread = "未读"
    case finished = "已读完"
    case updated = "有更新"
    case local = "本地"
    case remarked = "有备注"

    var id: String { rawValue }

    fileprivate func matches(_ book: Book) -> Bool {
        switch self {
        case .all: true
        case .reading, .unread, .finished: book.readingStatus == self
        case .updated: book.origin != "local" && book.lastCheckCount > 0
        case .local: book.origin == "local"
        case .remarked: book.displayRemark != nil
        }
    }
}

struct ShelfUpdateProgress: Equatable {
    let total: Int
    var checked = 0
    var added = 0
    var failed = 0
    var skipped = 0
    var isCancelling = false

    var summary: String {
        if isCancelling { return "更新已取消，已检查 \(checked) 本，发现 \(added) 个新章节。" }
        guard total > 0 else { return "书架里暂时没有可更新的网络书籍。" }
        if failed == 0, skipped == 0 {
            return added > 0 ? "更新完成，共发现 \(added) 个新章节。" : "更新完成，已是最新目录。"
        }
        var text = "已检查 \(checked) 本，发现 \(added) 个新章节。"
        if failed > 0 { text += "\(failed) 本因书源不可用、解析或保存失败未更新。" }
        if skipped > 0 { text += "\(skipped) 本因书籍或书源已变更而跳过。" }
        return text
    }
}

/// Each ticket permits one outstanding directory request for its source.
/// Offer one to every source before filling spare slots from the same site.
private struct ShelfUpdateQueue {
    static let limit = 4
    private var pending: [String: ArraySlice<Book>]
    private var tickets: [String] = []
    private var cursor = 0
    private(set) var unavailable = 0

    init(books: [Book], sources: [String: BookSource]) {
        pending = Dictionary(grouping: books, by: \.origin).mapValues { $0[...] }
        var seen = Set<String>()
        var limits: [(String, Int)] = []
        for book in books where seen.insert(book.origin).inserted {
            let count = pending[book.origin]?.count ?? 0
            guard let source = sources[book.origin], source.enabled else {
                unavailable += count
                continue
            }
            // The HTTP layer still enforces the actual time window on every page.
            let allowed = SourceRateLimit(rawValue: source.concurrentRate)?.accessLimit ?? Self.limit
            limits.append((book.origin, min(count, allowed)))
        }
        for slot in 0..<Self.limit {
            for (origin, limit) in limits where slot < limit { tickets.append(origin) }
        }
    }

    mutating func take() -> Book? {
        while cursor < tickets.count {
            let origin = tickets[cursor]
            cursor += 1
            if let book = pending[origin]?.popFirst() { return book }
        }
        return nil
    }

    mutating func release(_ origin: String) {
        if pending[origin]?.isEmpty == false { tickets.append(origin) }
    }
}

@MainActor
final class BookLibraryModel: ObservableObject {
    let bookURLChanges = PassthroughSubject<(from: String, to: String), Never>()
    @Published private(set) var books: [Book] = []
    @Published private(set) var groups: [BookGroup] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var updateMessage: String?
    @Published private(set) var shelfUpdate: ShelfUpdateProgress?
    var isCheckingUpdates: Bool { shelfUpdate != nil }
    private var shelfUpdateTask: Task<Void, Never>?
    private var discardedUpdateURLs = Set<String>()

    private let repository: any BookRepository
    private let localDirectory: URL
    let localFiles: LocalFileService
    private let localService = LocalBookService.live()
    private let txtTocRuleRepository: SQLiteConfigurationRepository?
    let updateCoordinator: BookUpdateCoordinator
    private let chapterRepository: any BookChapterRepository
    private let chapterCache: ChapterContentCache
    private let offlineEditions: OfflineEditions
    private let groupRepository: any BookGroupRepository
    private let pendingProgressKey = "pendingBookReadingProgress"
    private let progressDefaults: UserDefaults
    private var pendingProgress: [String: BookProgress]
    private var bookSaveTask: Task<Bool, Never>?
    private var bookSaveGeneration = 0
    private var persistedBooks: [Book] = []
    private var groupSaveTask: Task<Bool, Never>?
    private var groupSaveGeneration = 0
    private var persistedGroups: [BookGroup] = []
    private var deletingGroupIDs: Set<Int64> = []
    private var sourceSwitchSaveTask: Task<Bool, Never>?
    private var loadGeneration = 0
    private var hasLoadedShelf = false
    private var initialLoad: Task<Void, Never>?

    init(
        repository: any BookRepository,
        localDirectory: URL? = nil,
        updateCoordinator: BookUpdateCoordinator = .init(),
        chapterRepository: any BookChapterRepository = FileBookChapterRepository.live(),
        groupRepository: any BookGroupRepository = InMemoryBookGroupRepository(),
        chapterCache: ChapterContentCache = .live(),
        offlineEditions: OfflineEditions = .shared,
        progressDefaults: UserDefaults = .standard,
        txtTocRuleRepository: SQLiteConfigurationRepository? = nil
    ) {
        self.repository = repository
        self.localDirectory = localDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("LegadoLocalBooks")
        localFiles = LocalFileService(directory: self.localDirectory)
        self.updateCoordinator = updateCoordinator
        self.chapterRepository = chapterRepository
        self.chapterCache = chapterCache
        self.offlineEditions = offlineEditions
        self.groupRepository = groupRepository
        self.progressDefaults = progressDefaults
        self.txtTocRuleRepository = txtTocRuleRepository
        pendingProgress = (progressDefaults.data(forKey: pendingProgressKey)
            .flatMap { try? JSONDecoder().decode([String: BookProgress].self, from: $0) }) ?? [:]
    }

    static func live() -> BookLibraryModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        let legacyBooks = base.appendingPathComponent("books.json")
        guard let database = try? LegadoDatabase.shared(url: base.appendingPathComponent("legado.sqlite3")) else {
            return BookLibraryModel(
                repository: FileBookRepository(fileURL: legacyBooks),
                localDirectory: base.appendingPathComponent("LocalBooks", isDirectory: true),
                groupRepository: FileBookGroupRepository(fileURL: base.appendingPathComponent("book-groups.json"))
            )
        }
        let chapters = SQLiteBookChapterRepository(
            database: database,
            legacyDirectory: base.appendingPathComponent("Chapters", isDirectory: true)
        )
        return BookLibraryModel(
            repository: SQLiteBookRepository(database: database, legacyFileURL: legacyBooks),
            localDirectory: base.appendingPathComponent("LocalBooks", isDirectory: true),
            updateCoordinator: BookUpdateCoordinator(repository: chapters),
            chapterRepository: chapters,
            groupRepository: SQLiteBookGroupRepository(
                database: database,
                legacyFileURL: base.appendingPathComponent("book-groups.json")
            ),
            txtTocRuleRepository: SQLiteConfigurationRepository(database: database)
        )
    }

    static func demo(books: [Book]) -> BookLibraryModel {
        BookLibraryModel(repository: InMemoryBookRepository(books: books))
    }

    func waitForLibraryWrites() async {
        await waitForSourceSwitch()
        _ = await bookSaveTask?.value
        _ = await groupSaveTask?.value
    }

    func load() async {
        guard !Task.isCancelled else { return }
        if hasLoadedShelf { await reloadShelf(); return }
        // Startup and incoming files may request the first snapshot together.
        if let initialLoad { await initialLoad.value; return }
        let first = Task { await reloadShelf() }
        initialLoad = first
        await first.value
        initialLoad = nil
    }

    private func reloadShelf() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let booksGeneration = bookSaveGeneration
        let groupsGeneration = groupSaveGeneration
        await waitForSourceSwitch()
        _ = await bookSaveTask?.value
        _ = await groupSaveTask?.value
        guard generation == loadGeneration, !Task.isCancelled else { return }
        do {
            async let storedBooks = repository.load()
            async let storedGroups = groupRepository.load()
            let loadedBooks = try await storedBooks
            let loadedGroups = try await storedGroups
            guard generation == loadGeneration, !Task.isCancelled else { return }
            if booksGeneration == bookSaveGeneration, sourceSwitchSaveTask == nil {
                cancelShelfUpdate()
                books = loadedBooks
                persistedBooks = loadedBooks
                hasLoadedShelf = true
            }
            if groupsGeneration == groupSaveGeneration {
                groups = loadedGroups
                persistedGroups = loadedGroups
                if groups.isEmpty {
                    await persistGroups([.init(groupId: BookGroup.idAll, groupName: "全部", order: 0)])
                }
            }
            for book in books where book.origin == "local" && book.coverUrl?.isEmpty != false {
                guard !Task.isCancelled,
                      let url = LocalBookService.resolveLocalFileURL(
                          for: book.bookUrl,
                          supportDirectory: localDirectory.deletingLastPathComponent()
                      ),
                      url.isFileURL, ["epub", "cbz", "zip"].contains(url.pathExtension.lowercased()) else { continue }
                if let cover = try? await Task.detached(priority: .utility, operation: { [localService] in
                    try localService.loadCover(at: url)
                }).value {
                    await restoreLocalCover(for: book, dataURL: "data:image/png;base64,\(cover.base64EncodedString())")
                }
            }
        } catch {
            if generation == loadGeneration, booksGeneration == bookSaveGeneration, groupsGeneration == groupSaveGeneration {
                errorMessage = error.localizedDescription
            }
        }
    }

    // A full-shelf save prunes books and their chapters. Never use the empty
    // startup state as a snapshot if the first read is pending or failed.
    private func ensureShelfLoaded() async -> Bool {
        if !hasLoadedShelf { await load() }
        if !hasLoadedShelf, errorMessage == nil { errorMessage = "书架尚未加载完成，请稍后重试。" }
        return hasLoadedShelf
    }

    func contains(_ book: Book) -> Bool {
        books.contains { $0.bookUrl == book.bookUrl }
    }

    func pendingReadingProgress(for book: Book) -> BookProgress? {
        pendingProgress[book.bookUrl]
    }

    // Like preview progress, listening preferences can precede adding the book
    // to the shelf. Keep only the four audio fields and scope them to the edition.
    private func previewAudioKey(_ book: Book) -> String {
        let edition = Data((book.origin + "\u{0}" + book.bookUrl).utf8)
        return "pendingAudioConfig." + Data(SHA256.hash(data: edition)).base64EncodedString()
    }

    private func previewAudioConfig(_ book: Book) -> BookReadConfig? {
        guard let data = progressDefaults.data(forKey: previewAudioKey(book)) else { return nil }
        return try? JSONDecoder().decode(BookReadConfig.self, from: data)
    }

    func audioConfig(for book: Book) -> BookReadConfig {
        if let stored = books.first(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) {
            return stored.readConfig ?? BookReadConfig()
        }
        var config = book.readConfig ?? BookReadConfig()
        if let preview = previewAudioConfig(book) { config.applyAudioSettings(from: preview) }
        return config
    }

    @discardableResult
    func saveAudioConfig(_ config: BookReadConfig, for book: Book) async -> Bool {
        await waitForSourceSwitch()
        if contains(book) {
            return await updateReadConfig(for: book) { $0.applyAudioSettings(from: config) }
        }
        var preview = BookReadConfig()
        preview.applyAudioSettings(from: config)
        guard let data = try? JSONEncoder().encode(preview) else { return false }
        progressDefaults.set(data, forKey: previewAudioKey(book))
        return true
    }

    func toggleCanUpdate(for book: Book) async {
        await waitForSourceSwitch()
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) else { return }
        var updated = books
        updated[index].canUpdate.toggle()
        await persist(updated, progressBook: updated[index])
    }

    /// A reader holds a snapshot. Save only the setting it changed, retaining
    /// current shelf metadata/progress and leaving unshelved previews unshelved.
    @discardableResult
    func updateReadConfig(for book: Book, _ change: (inout BookReadConfig) -> Void) async -> Bool {
        await waitForSourceSwitch()
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) else { return false }
        var updated = books
        var config = updated[index].readConfig ?? BookReadConfig()
        change(&config)
        updated[index].readConfig = config
        return await persist(updated, progressBook: updated[index])
    }

    @discardableResult
    func addOrUpdate(_ book: Book, chapters: [BookChapter] = []) async -> Bool {
        guard await ensureShelfLoaded() else { return false }
        if chapters.isEmpty {
            await waitForSourceSwitch()
            return await saveBook(book, chapters: [])
        }
        return await commitShelfChange { [self] in await saveBook(book, chapters: chapters) }
    }

    // Keep other mutations from carrying a failed optimistic change into their snapshots.
    private func commitShelfChange(_ change: @escaping @MainActor () async -> Bool) async -> Bool {
        await waitForSourceSwitch()
        let save = Task { @MainActor in
            defer { sourceSwitchSaveTask = nil }
            _ = await bookSaveTask?.value
            return await change()
        }
        sourceSwitchSaveTask = save
        return await save.value
    }

    private func saveBook(_ book: Book, chapters: [BookChapter]) async -> Bool {
        var book = book
        let preview = previewAudioConfig(book)
        if let existing = books.first(where: { $0.bookUrl == book.bookUrl }) {
            // The detail snapshot may predate the latest edit, including a deliberate clear.
            book.remark = existing.remark
            if existing.durChapterTime > book.durChapterTime {
                applyProgress(BookProgress(book: existing), to: &book)
            }
            if existing.origin == book.origin, let config = existing.readConfig,
               existing.type == 1 || config.playMode != 0 || config.playSpeed != 1 || config.openCredits != 0 || config.closeCredits != 0 {
                if book.readConfig == nil { book.readConfig = BookReadConfig() }
                book.readConfig?.applyAudioSettings(from: config)
            }
        } else if let preview {
            if book.readConfig == nil { book.readConfig = BookReadConfig() }
            book.readConfig?.applyAudioSettings(from: preview)
        }
        let pending = pendingProgress[book.bookUrl]
        if let pending {
            if pending.durChapterTime > book.durChapterTime {
                applyProgress(pending, to: &book)
            }
        }
        var updated = books
        if let index = updated.firstIndex(where: { $0.bookUrl == book.bookUrl }) {
            updated[index] = book
        } else {
            updated.append(book)
        }
        let succeeded: Bool
        if chapters.isEmpty {
            succeeded = await persist(updated)
        } else {
            let snapshot = updated
            let bookURL = book.bookUrl
            succeeded = await persist(snapshot) { [repository, chapterRepository] in
                try await Self.writeBooksAndChapters(snapshot, chapters: chapters, bookURL: bookURL,
                                                     repository: repository, chapterRepository: chapterRepository)
            }
        }
        if succeeded, let preview, previewAudioConfig(book) == preview {
            progressDefaults.removeObject(forKey: previewAudioKey(book))
        }
        if succeeded, isCheckingUpdates { discardedUpdateURLs.insert(book.bookUrl) }
        if succeeded, let pending, pendingProgress[book.bookUrl] == pending {
            pendingProgress[book.bookUrl] = nil
            persistPendingProgress()
        }
        return succeeded
    }

    @discardableResult
    func replace(oldBookURL: String, with book: Book) async -> Bool {
        guard await ensureShelfLoaded() else { return false }
        await waitForSourceSwitch()
        guard books.contains(where: { $0.bookUrl == oldBookURL }) else {
            return await addOrUpdate(book)
        }
        var updated = books.filter { $0.bookUrl == oldBookURL || $0.bookUrl != book.bookUrl }
        guard let index = updated.firstIndex(where: { $0.bookUrl == oldBookURL }) else { return false }
        var replacement = book
        replacement.remark = updated[index].remark
        updated[index] = replacement
        let succeeded = await persist(updated)
        if succeeded, isCheckingUpdates { discardedUpdateURLs.formUnion([oldBookURL, book.bookUrl]) }
        if succeeded, oldBookURL != book.bookUrl {
            await cleanupRemovedBooks([oldBookURL])
        }
        return succeeded
    }

    func sourceSwitchConflict(oldBookURL: String, targetURL: String) -> String? {
        guard oldBookURL != targetURL, books.contains(where: { $0.bookUrl == targetURL }) else { return nil }
        return "此书源的版本已在书架中。请从书架打开该版本，或选择其他书源。两本书的目录和阅读进度均已保留。"
    }

    /// Commit only after validation. Keep other shelf mutations outside the
    /// commit so a failed optimistic snapshot cannot leak into a later save.
    func commitSourceSwitch(oldBookURL: String, report: BookSourceSwitchReport) async -> Bool {
        await waitForSourceSwitch()
        guard !Task.isCancelled else { return false }
        let save = Task { @MainActor [self, repository, chapterRepository] in
            defer { sourceSwitchSaveTask = nil }
            _ = await bookSaveTask?.value
            guard let index = books.firstIndex(where: { $0.bookUrl == oldBookURL }),
                  !report.chapters.isEmpty else { return false }
            // A second edition may have joined the shelf while the preview was open.
            if let conflict = sourceSwitchConflict(oldBookURL: oldBookURL, targetURL: report.book.bookUrl) {
                errorMessage = conflict
                return false
            }
            var updated = books
            let customCover = updated[index].customCoverUrl
            updated[index] = report.book
            updated[index].customCoverUrl = customCover
            updated[index].remark = books[index].remark
            let snapshot = updated
            let succeeded = await persist(snapshot) {
                try await Self.writeBooksAndChapters(snapshot, chapters: report.chapters, bookURL: report.book.bookUrl,
                                                     repository: repository, chapterRepository: chapterRepository)
            }
            if succeeded, isCheckingUpdates { discardedUpdateURLs.formUnion([oldBookURL, report.book.bookUrl]) }
            if succeeded, oldBookURL != report.book.bookUrl {
                bookURLChanges.send((oldBookURL, report.book.bookUrl))
                await cleanupRemovedBooks([oldBookURL])
            }
            return succeeded
        }
        sourceSwitchSaveTask = save
        return await save.value
    }

    private nonisolated static func writeBooksAndChapters(
        _ books: [Book], chapters: [BookChapter], bookURL: String,
        repository: any BookRepository, chapterRepository: any BookChapterRepository
    ) async throws {
        if let atomic = repository as? any SourceSwitchBookRepository {
            try await atomic.saveSourceSwitch(books, chapters: chapters, bookURL: bookURL)
            return
        }
        let previous = try await chapterRepository.load(bookURL: bookURL)
        do {
            try await chapterRepository.save(chapters, bookURL: bookURL)
            try await repository.save(books)
        } catch {
            let saveError = error
            do {
                try await chapterRepository.save(previous, bookURL: bookURL)
            } catch {
                let failure = BookDirectoryRestoreError(saveError: saveError.localizedDescription, restoreError: error.localizedDescription)
                DiagnosticLog.shared.record(.error, category: "存储", message: failure.localizedDescription)
                throw failure
            }
            throw saveError
        }
    }

    private func waitForSourceSwitch() async {
        while let save = sourceSwitchSaveTask { _ = await save.value }
    }

    func updateProgress(for book: Book, chapter: BookChapter, position: Int = 0, epubLocation: String? = nil) async {
        await waitForSourceSwitch()
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }) else {
            var reading = book
            if epubLocation != nil, reading.readConfig == nil { reading.readConfig = BookReadConfig() }
            reading.readConfig?.epubLocation = epubLocation
            reading.durChapterIndex = chapter.index
            reading.durChapterTitle = chapter.title
            reading.durChapterPos = max(position, 0)
            reading.durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
            pendingProgress[book.bookUrl] = BookProgress(book: reading)
            persistPendingProgress()
            return
        }
        guard books[index].origin == book.origin else { return }
        var updated = books
        if epubLocation != nil, updated[index].readConfig == nil { updated[index].readConfig = BookReadConfig() }
        updated[index].readConfig?.epubLocation = epubLocation
        updated[index].durChapterIndex = chapter.index
        updated[index].durChapterTitle = chapter.title
        updated[index].durChapterPos = max(position, 0)
        updated[index].durChapterTime = Int64(Date().timeIntervalSince1970 * 1_000)
        updated[index].lastCheckCount = 0
        updated[index].totalChapterNum = max(updated[index].totalChapterNum, book.totalChapterNum, chapter.index + 1)
        await persist(updated, progressBook: updated[index])
    }

    private func applyProgress(_ progress: BookProgress, to book: inout Book) {
        if progress.epubLocation != nil, book.readConfig == nil { book.readConfig = BookReadConfig() }
        book.readConfig?.epubLocation = progress.epubLocation
        book.durChapterIndex = progress.durChapterIndex
        book.durChapterTitle = progress.durChapterTitle
        book.durChapterPos = progress.durChapterPos
        book.durChapterTime = progress.durChapterTime
    }

    func setCustomCover(_ dataURL: String?, for book: Book) async -> Bool {
        await waitForSourceSwitch()
        _ = await bookSaveTask?.value
        await waitForSourceSwitch()
        guard !Task.isCancelled else { return false }
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) else { return false }
        var updated = books
        updated[index].customCoverUrl = dataURL
        return await persist(updated, progressBook: updated[index])
    }

    @discardableResult
    func updateRemark(_ remark: String?, for book: Book) async -> Bool {
        guard await ensureShelfLoaded() else { return false }
        return await commitShelfChange { [self] in
            guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) else {
                return false
            }
            let trimmed = (remark ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var updated = books
            updated[index].remark = trimmed.isEmpty ? nil : trimmed
            return await persist(updated, progressBook: updated[index])
        }
    }

    func restoreLocalCover(for book: Book, dataURL: String) async {
        await waitForSourceSwitch()
        guard let index = books.firstIndex(where: { $0.bookUrl == book.bookUrl }),
              books[index].origin == "local", books[index].coverUrl?.isEmpty != false else { return }
        var updated = books
        updated[index].coverUrl = dataURL
        await persist(updated, progressBook: updated[index])
    }

    private func persistPendingProgress() {
        if pendingProgress.isEmpty {
            progressDefaults.removeObject(forKey: pendingProgressKey)
        } else if let data = try? JSONEncoder().encode(pendingProgress) {
            progressDefaults.set(data, forKey: pendingProgressKey)
        }
    }

    func cancelShelfUpdate() {
        guard let shelfUpdateTask, !shelfUpdateTask.isCancelled else { return }
        shelfUpdate?.isCancelling = true
        shelfUpdateTask.cancel()
    }

    func checkForUpdates(sourceLibrary: SourceLibraryModel, onlyRead: Bool = false, group: BookGroup? = nil) async {
        await checkForUpdates(sources: sourceLibrary.sources, onlyRead: onlyRead, group: group, sourceLibrary: sourceLibrary)
    }

    func checkForUpdates(
        sources: [BookSource], onlyRead: Bool = false, group: BookGroup? = nil,
        sourceLibrary: SourceLibraryModel? = nil
    ) async {
        guard !isCheckingUpdates else { return }
        await waitForSourceSwitch()
        guard !isCheckingUpdates, !Task.isCancelled else { return }

        let onlyCaughtUp = group?.onlyUpdateRead ?? onlyRead
        let candidates = group.map { books(in: $0) } ?? books
        let requested = candidates.filter {
            $0.canUpdate && $0.origin != "local"
                && (!onlyCaughtUp || $0.durChapterIndex >= max($0.totalChapterNum, 1) - 1)
        }
        let origins = Set(requested.map(\.origin))
        var byOrigin: [String: BookSource] = [:]
        for source in sources where origins.contains(source.id) { byOrigin[source.id] = source }

        updateMessage = nil
        shelfUpdate = ShelfUpdateProgress(total: requested.count)
        let task = Task { await refreshDirectories(requested, sources: byOrigin, sourceLibrary: sourceLibrary) }
        shelfUpdateTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if task.isCancelled || Task.isCancelled { shelfUpdate?.isCancelling = true }
        let summary = shelfUpdate?.summary
        shelfUpdateTask = nil
        discardedUpdateURLs.removeAll()
        shelfUpdate = nil
        updateMessage = summary
    }

    private func refreshDirectories(
        _ requested: [Book], sources: [String: BookSource], sourceLibrary: SourceLibraryModel?
    ) async {
        var queue = ShelfUpdateQueue(books: requested, sources: sources)
        var progress = ShelfUpdateProgress(total: requested.count, checked: queue.unavailable, failed: queue.unavailable)
        guard !Task.isCancelled else { return }
        shelfUpdate = progress
        let coordinator = updateCoordinator
        await withTaskGroup(of: (Book, BookUpdateReport).self) { tasks in
            var active = 0
            while !Task.isCancelled {
                while active < ShelfUpdateQueue.limit, !Task.isCancelled, let book = queue.take() {
                    guard let source = sources[book.origin],
                          updateIsCurrent(book, source: source, sourceLibrary: sourceLibrary) else {
                        queue.release(book.origin)
                        progress.skipped += 1
                        progress.checked += 1
                        continue
                    }
                    guard tasks.addTaskUnlessCancelled(operation: {
                        let report = await coordinator.refresh(book: book, source: source, persistDirectory: false)
                        return (book, report)
                    }) else { break }
                    active += 1
                }
                if shelfUpdate != progress, !Task.isCancelled { shelfUpdate = progress }
                guard let (book, report) = await tasks.next(), !Task.isCancelled else { break }
                active -= 1
                queue.release(book.origin)
                await waitForSourceSwitch()
                guard !Task.isCancelled else { break }

                // Only network preparation runs in parallel. Read the current shelf
                // again after waiting for the previous atomic directory write.
                if let source = sources[book.origin],
                   updateIsCurrent(book, source: source, sourceLibrary: sourceLibrary) {
                    if !report.refreshed {
                        progress.failed += 1
                    } else if await commitPreparedUpdate(requestedBook: book, report: report, cacheUsing: source, stillCurrent: {
                        self.updateIsCurrent(book, source: source, sourceLibrary: sourceLibrary)
                    }) {
                        progress.added += report.addedChapterCount
                    } else if Task.isCancelled {
                        break
                    } else if updateIsCurrent(book, source: source, sourceLibrary: sourceLibrary) {
                        progress.failed += 1
                    } else {
                        progress.skipped += 1
                    }
                } else {
                    progress.skipped += 1
                }
                progress.checked += 1
                progress.isCancelling = Task.isCancelled
                shelfUpdate = progress
            }
        }
    }

    private func updateIsCurrent(_ requested: Book, source: BookSource, sourceLibrary: SourceLibraryModel?) -> Bool {
        guard !discardedUpdateURLs.contains(requested.bookUrl),
              let current = books.first(where: { $0.bookUrl == requested.bookUrl }),
              current.canUpdate, current.origin == requested.origin, current.tocUrl == requested.tocUrl,
              current.lastCheckTime == requested.lastCheckTime else { return false }
        if let sourceLibrary, sourceLibrary.source(id: source.id) != source { return false }
        return true
    }

    func commitPreparedUpdate(
        requestedBook: Book, report: BookUpdateReport, cacheUsing source: BookSource? = nil,
        stillCurrent: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        await waitForSourceSwitch()
        guard !Task.isCancelled else { return false }
        let save = Task { @MainActor [self, repository, chapterRepository, chapterCache] in
            defer { sourceSwitchSaveTask = nil }
            _ = await bookSaveTask?.value
            guard !Task.isCancelled, stillCurrent?() != false,
                  let index = books.firstIndex(where: {
                      $0.bookUrl == requestedBook.bookUrl && $0.origin == requestedBook.origin
                  }) else { return false }
            if report.book.bookUrl != requestedBook.bookUrl,
               books.contains(where: { $0.bookUrl == report.book.bookUrl }) {
                errorMessage = "更新前脚本返回的书籍地址已属于另一条书架记录，已保留原书籍。"
                return false
            }
            let merger = BookUpdateMerger()
            let prepared = merger.applyingPreparation(original: requestedBook, current: books[index], prepared: report.book)
            let oldChapters: [BookChapter]
            do { oldChapters = try await chapterRepository.load(bookURL: requestedBook.bookUrl) }
            catch { errorMessage = error.localizedDescription; return false }
            guard !Task.isCancelled, stillCurrent?() != false else { return false }
            var updated = books
            updated[index] = merger.merge(book: prepared, oldChapters: oldChapters, newChapters: report.chapters,
                                           now: report.book.lastCheckTime).book
            let replacement = updated[index]
            let snapshot = updated
            let succeeded = await persist(snapshot) {
                if requestedBook.bookUrl != replacement.bookUrl {
                    try await chapterCache.copyContents(from: requestedBook, chapters: oldChapters,
                                                        to: replacement, chapters: report.chapters)
                }
                try await Self.writeBooksAndChapters(snapshot, chapters: report.chapters, bookURL: replacement.bookUrl,
                                                     repository: repository, chapterRepository: chapterRepository)
            }
            if succeeded, !Task.isCancelled, report.refreshed, report.addedChapterCount > 0, let source {
                do {
                    try await offlineEditions.cacheUpdate(previous: requestedBook, oldChapters: oldChapters,
                                                          updated: replacement, chapters: report.chapters, source: source)
                } catch {
                    DiagnosticLog.shared.record(.warning, category: "追更缓存", message: error.localizedDescription)
                }
            }
            if succeeded, requestedBook.bookUrl != replacement.bookUrl {
                bookURLChanges.send((requestedBook.bookUrl, replacement.bookUrl))
                await cleanupRemovedBooks([requestedBook.bookUrl])
            }
            return succeeded
        }
        sourceSwitchSaveTask = save
        return await withTaskCancellationHandler { await save.value } onCancel: { save.cancel() }
    }

    func remove(at offsets: IndexSet) async {
        await waitForSourceSwitch()
        guard !offsets.isEmpty, offsets.allSatisfy(books.indices.contains) else { return }
        var updated = books
        updated.remove(atOffsets: offsets)
        let removed = Set(books.map(\.bookUrl)).subtracting(updated.map(\.bookUrl))
        if await persist(updated) { await cleanupRemovedBooks(removed) }
    }

    var visibleGroups: [BookGroup] {
        groups.filter(\.show).sorted {
            $0.order == $1.order ? $0.groupId < $1.groupId : $0.order < $1.order
        }
    }

    private func members(of group: BookGroup) -> [Book] {
        let customMask = groups.filter { $0.groupId > 0 }.reduce(Int64(0)) { $0 | $1.groupId }
        switch group.groupId {
        case BookGroup.idAll: return books
        case BookGroup.idLocal: return books.filter { $0.origin == "local" }
        case BookGroup.idNetNone: return books.filter { $0.origin != "local" && $0.group & customMask == 0 }
        case BookGroup.idLocalNone: return books.filter { $0.origin == "local" && $0.group & customMask == 0 }
        default:
            return group.groupId > 0 ? books.filter { ($0.group & group.groupId) != 0 } : books
        }
    }

    func smartFilterCounts(in group: BookGroup) -> [BookshelfSmartFilter: Int] {
        let filters = BookshelfSmartFilter.allCases
        var counts = Dictionary(uniqueKeysWithValues: filters.map { ($0, 0) })
        for book in members(of: group) {
            for filter in filters where filter.matches(book) {
                counts[filter, default: 0] += 1
            }
        }
        return counts
    }

    func books(
        in group: BookGroup, smartFilter: BookshelfSmartFilter = .all,
        defaultSort: Int = BookshelfSort.recentRead.rawValue
    ) -> [Book] {
        let groupBooks = members(of: group)
        let filtered = smartFilter == .all ? groupBooks : groupBooks.filter(smartFilter.matches)
        let sort = BookshelfSort(rawValue: group.bookSort < 0 ? defaultSort : group.bookSort) ?? .recentRead
        return filtered.sorted { lhs, rhs in
            switch sort {
            case .recentRead: return lhs.durChapterTime > rhs.durChapterTime
            case .recentUpdate: return lhs.latestChapterTime > rhs.latestChapterTime
            case .name:
                return lhs.name.compare(rhs.name, locale: Locale(identifier: "zh_CN")) == .orderedAscending
            case .custom: return lhs.order < rhs.order
            case .recentReadOrUpdate:
                return max(lhs.latestChapterTime, lhs.durChapterTime) > max(rhs.latestChapterTime, rhs.durChapterTime)
            case .author:
                return lhs.author.compare(rhs.author, locale: Locale(identifier: "zh_CN")) == .orderedAscending
            }
        }
    }

    func setGroupSort(_ group: BookGroup, sort: Int) async {
        guard sort == -1 || BookshelfSort(rawValue: sort) != nil else { return }
        await updateGroup(group) { $0.bookSort = sort }
    }

    func setGroupRefreshEnabled(_ group: BookGroup, enabled: Bool) async {
        await updateGroup(group) { $0.enableRefresh = enabled }
    }

    func setGroupOnlyUpdateRead(_ group: BookGroup, enabled: Bool) async {
        await updateGroup(group) { $0.onlyUpdateRead = enabled }
    }

    private func updateGroup(_ group: BookGroup, change: (inout BookGroup) -> Void) async {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        var updated = groups
        change(&updated[index])
        await persistGroups(updated)
    }

    func moveBooks(in group: BookGroup, from offsets: IndexSet, to destination: Int) async {
        await waitForSourceSwitch()
        let memberIDs = Set(books(in: group).map(\.id))
        var ordered = books.sorted { $0.order < $1.order }
        let slots = ordered.indices.filter { memberIDs.contains(ordered[$0].id) }
        guard !offsets.isEmpty, offsets.allSatisfy(slots.indices.contains), (0...slots.count).contains(destination) else { return }
        var members = slots.map { ordered[$0] }
        members.move(fromOffsets: offsets, toOffset: destination)
        for (index, slot) in slots.enumerated() { ordered[slot] = members[index] }
        for index in ordered.indices { ordered[index].order = index }
        await persist(ordered)
    }

    func createGroup(name: String) async {
        guard await ensureShelfLoaded() else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !groups.contains(where: { $0.groupName == name }) else { return }
        let used = groups.filter { $0.groupId > 0 }.reduce(Int64(0)) { $0 | $1.groupId }
            | books.reduce(Int64(0)) { $0 | $1.group }
            | deletingGroupIDs.reduce(Int64(0), |)
        guard let nextID = (0..<63).map({ Int64(1) << $0 }).first(where: { used & $0 == 0 }) else {
            errorMessage = "自定义分组已达到上限（63 个），请先删除不再使用的分组。"
            return
        }
        await persistGroups(groups + [.init(groupId: nextID, groupName: name, order: groups.count)])
    }

    func renameGroup(_ group: BookGroup, name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        var updated = groups
        updated[index].groupName = name
        await persistGroups(updated)
    }

    func setGroupVisible(_ group: BookGroup, visible: Bool) async {
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        var updated = groups
        updated[index].show = visible
        await persistGroups(updated)
    }

    func moveGroups(from offsets: IndexSet, to destination: Int) async {
        var editable = groups.filter { $0.groupId > 0 }.sorted { $0.order < $1.order }
        guard !offsets.isEmpty, offsets.allSatisfy(editable.indices.contains), (0...editable.count).contains(destination) else { return }
        editable.move(fromOffsets: offsets, toOffset: destination)
        var updated = groups
        for (order, group) in editable.enumerated() {
            if let index = updated.firstIndex(where: { $0.id == group.id }) {
                updated[index].order = order + 1
            }
        }
        await persistGroups(updated)
    }

    func deleteGroup(_ group: BookGroup) async {
        guard group.groupId > 0, !deletingGroupIDs.contains(group.id),
              let stored = groups.first(where: { $0.id == group.id }) else { return }
        deletingGroupIDs.insert(group.id)
        defer { deletingGroupIDs.remove(group.id) }
        guard await persistGroups(groups.filter { $0.id != group.id }) else { return }
        await waitForSourceSwitch()
        var updated = books
        for index in updated.indices { updated[index].group &= ~group.groupId }
        if !(await persist(updated)) {
            let saveError = errorMessage
            await persistGroups(groups + [stored])
            errorMessage = saveError
        }
    }

    func setBook(_ book: Book, in group: BookGroup, included: Bool) async {
        await waitForSourceSwitch()
        guard group.groupId > 0, let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        var updated = books
        if included { updated[index].group |= group.groupId }
        else { updated[index].group &= ~group.groupId }
        await persist(updated, progressBook: updated[index])
    }

    func setBook(_ book: Book, groupIDs: Set<Int64>) async {
        await waitForSourceSwitch()
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        let customMask = groups.reduce(Int64(0)) { value, group in
            group.groupId > 0 ? value | group.groupId : value
        }
        let selectedMask = groupIDs.reduce(Int64(0), |)
        var updated = books
        updated[index].group = (updated[index].group & ~customMask) | selectedMask
        await persist(updated, progressBook: updated[index])
    }

    func remove(bookURL: String) async {
        guard await ensureShelfLoaded() else { return }
        await waitForSourceSwitch()
        if await persist(books.filter { $0.bookUrl != bookURL }) {
            await cleanupRemovedBooks([bookURL])
        }
    }

    private func cleanupRemovedBooks(_ urls: Set<String>) async {
        if isCheckingUpdates { discardedUpdateURLs.formUnion(urls) }
        for url in urls where !books.contains(where: { $0.bookUrl == url }) {
            pendingProgress[url] = nil
            await offlineEditions.stopAutomaticCaching(for: url)
            try? await chapterRepository.remove(bookURL: url)
        }
        persistPendingProgress()
    }

    func importLocalFiles(_ urls: [URL]) async {
        await importPickedLocalFiles(urls.map { LocalBookImportFile(url: $0) })
    }

    // Missing files still own their names, including paths from an earlier
    // app container that the reader resolves by filename.
    private var localBookFilenames: Set<String> {
        Set(books.compactMap { book in
            guard book.origin == "local", let url = URL(string: book.bookUrl), url.isFileURL else { return nil }
            return url.lastPathComponent
        })
    }

    func importPickedLocalFiles(_ files: [LocalBookImportFile]) async {
        // Keep the picker grants alive through the review and asynchronous copy.
        defer { withExtendedLifetime(files) {} }
        guard await ensureShelfLoaded() else { return }
        var failures: [String] = []
        for file in files {
            let url = file.url
            do {
                await waitForSourceSwitch()
                let stored = try await localFiles.importFile(from: url, reserving: localBookFilenames)
                do {
                    try await addLocalFile(at: stored)
                } catch {
                    if let staged = try? await localFiles.stageRemoval(stored) {
                        try? await localFiles.finishRemoval(staged)
                    }
                    throw error
                }
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    func importMergedComicArchives(_ files: [LocalBookImportFile], seriesName: String) async {
        defer { withExtendedLifetime(files) {} }
        guard await ensureShelfLoaded() else { return }
        let urls = files.map(\.url).filter { LocalBookService.isComicArchive($0) }
        guard !urls.isEmpty else {
            errorMessage = ComicArchiveError.noImages.localizedDescription
            return
        }
        await waitForSourceSwitch()
        let directory = localDirectory
        let reserved = localBookFilenames
        do {
            let mergedURL = try await Task.detached(priority: .userInitiated) {
                try ComicArchiveBook.mergeArchives(
                    at: urls,
                    seriesName: seriesName,
                    into: directory,
                    reserving: reserved
                )
            }.value
            do {
                try await addLocalFile(at: mergedURL)
                errorMessage = nil
            } catch {
                if let staged = try? await localFiles.stageRemoval(mergedURL) {
                    try? await localFiles.finishRemoval(staged)
                }
                throw error
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func managedLocalBook(matching url: URL) -> Book? {
        if let exact = books.first(where: { $0.origin == "local" && $0.bookUrl == url.absoluteString }) {
            return exact
        }
        let matches = books.filter {
            $0.origin == "local" && LocalBookService.matchesManagedLocalFile(
                bookURL: $0.bookUrl,
                fileURL: url,
                managedDirectory: localDirectory
            )
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func matchedLocalBookURLs(for url: URL) -> Set<String> {
        var urls = Set<String>()
        for book in books where book.origin == "local" {
            if LocalBookService.matchesManagedLocalFile(
                bookURL: book.bookUrl,
                fileURL: url,
                managedDirectory: localDirectory
            ) {
                urls.insert(book.bookUrl)
            }
        }
        return urls
    }

    func addLocalFile(at url: URL) async throws {
        guard await ensureShelfLoaded() else { throw LocalFileError.saveFailed(errorMessage ?? "无法读取书架") }
        guard managedLocalBook(matching: url) == nil else { return }
        let service: LocalBookService
        if let txtTocRuleRepository {
            service = try await localService.usingStoredTocRules(from: txtTocRuleRepository)
        } else { service = localService }
        let report = try await Task.detached { try service.openFile(at: url) }.value
        try await commitLocalFileChange { [self] in
            guard managedLocalBook(matching: url) == nil else { return }
            guard FileManager.default.fileExists(atPath: url.path) else { throw LocalFileError.missingFile }
            guard await persist(books + [report.book]) else {
                throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
            }
        }
    }

    func localTocRules() async throws -> [TxtTocRule] {
        if let txtTocRuleRepository {
            return try await txtTocRuleRepository.loadTxtTocRules(initialDefaults: localService.tocRules)
                .filter(\.enable).sorted { $0.serialNumber < $1.serialNumber }
        }
        return localService.tocRules
    }

    /// Rebuild and commit on the same local identity. The barrier also protects
    /// reading progress and file renames while byte offsets are being mapped.
    func rebuildLocalBook(bookURL: String, rule: TxtTocRule?, splitLongChapter: Bool) async -> Bool {
        await waitForSourceSwitch()
        guard !Task.isCancelled else { return false }
        let save = Task { @MainActor [self, repository, chapterRepository, chapterCache] in
            defer { sourceSwitchSaveTask = nil }
            _ = await bookSaveTask?.value
            guard let index = books.firstIndex(where: { $0.bookUrl == bookURL && $0.origin == "local" }) else {
                errorMessage = "本地书已不在书架中，请重新打开。"
                return false
            }
            let current = books[index]
            do {
                try Task.checkCancellation()
                let service: LocalBookService
                if let txtTocRuleRepository {
                    service = try await localService.usingStoredTocRules(from: txtTocRuleRepository)
                } else { service = localService }
                let stored = try await chapterRepository.load(bookURL: bookURL)
                let parsing = Task.detached {
                    let previous = stored.isEmpty ? try service.loadChapters(book: current).chapters : stored
                    return try service.rebuildTextFile(book: current, rule: rule, splitLongChapter: splitLongChapter,
                                                       previousChapters: previous)
                }
                let report = try await withTaskCancellationHandler { try await parsing.value } onCancel: { parsing.cancel() }
                try Task.checkCancellation()
                var updated = books
                updated[index] = report.book
                let snapshot = updated
                let succeeded = await persist(snapshot) {
                    try await Self.writeBooksAndChapters(snapshot, chapters: report.chapters, bookURL: bookURL,
                                                         repository: repository, chapterRepository: chapterRepository)
                }
                if succeeded {
                    // Only derived chapter content for this identity is stale;
                    // the original file and bookmarks are never removed.
                    do { try await chapterCache.remove(bookURL: bookURL) }
                    catch { DiagnosticLog.shared.record(.warning, category: "本地书", message: "目录已重建，旧正文缓存清理失败：\(error.localizedDescription)") }
                }
                return succeeded
            } catch is CancellationError {
                return false
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        sourceSwitchSaveTask = save
        return await withTaskCancellationHandler { await save.value } onCancel: { save.cancel() }
    }

    // Keep the file and shelf rollback together. A concurrent shelf write
    // must not persist a temporary path or removal after its own save failed.
    private func commitLocalFileChange(_ change: @escaping @MainActor () async throws -> Void) async throws {
        await waitForSourceSwitch()
        let write = Task { @MainActor in
            defer { sourceSwitchSaveTask = nil }
            _ = await bookSaveTask?.value
            try await change()
        }
        sourceSwitchSaveTask = Task { (try? await write.value) != nil }
        try await write.value
    }

    func renameLocalFile(at url: URL, to name: String) async throws {
        guard await ensureShelfLoaded() else { throw LocalFileError.saveFailed(errorMessage ?? "无法读取书架") }
        try await commitLocalFileChange { [self] in try await renameFileAndBook(at: url, to: name) }
    }

    private func renameFileAndBook(at url: URL, to name: String) async throws {
        let matchedURLs = matchedLocalBookURLs(for: url)
        let target = try await localFiles.rename(url, to: name, reserving: localBookFilenames)
        guard target != url else { return }
        var updated = books
        for index in updated.indices where updated[index].origin == "local"
            && (updated[index].bookUrl == url.absoluteString || matchedURLs.contains(updated[index].bookUrl)) {
            updated[index].bookUrl = target.absoluteString
            updated[index].originName = target.lastPathComponent
        }
        guard await persist(updated) else {
            _ = try await localFiles.rename(target, to: url.lastPathComponent)
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        let changedURLs = matchedURLs.union([url.absoluteString])
        var pendingChanged = false
        for oldURL in changedURLs {
            if let progress = pendingProgress.removeValue(forKey: oldURL) {
                pendingProgress[target.absoluteString] = progress
                pendingChanged = true
            }
        }
        if pendingChanged { persistPendingProgress() }
        for oldURL in changedURLs {
            bookURLChanges.send((oldURL, target.absoluteString))
            try? await chapterRepository.remove(bookURL: oldURL)
        }
    }

    func deleteLocalFile(at url: URL) async throws {
        guard await ensureShelfLoaded() else { throw LocalFileError.saveFailed(errorMessage ?? "无法读取书架") }
        try await commitLocalFileChange { [self] in try await deleteFileAndBook(at: url) }
    }

    private func deleteFileAndBook(at url: URL) async throws {
        let matchedURLs = matchedLocalBookURLs(for: url)
        let staged: StagedLocalFile?
        if url.isFileURL,
           books.contains(where: { $0.origin == "local" && $0.bookUrl == url.absoluteString }),
           !FileManager.default.fileExists(atPath: url.path) {
            // Stale shelf paths can belong to a previous app container. Only
            // remove their metadata; existing files still require containment.
            staged = nil
        } else {
            staged = try await localFiles.stageRemoval(url)
        }
        let removedURLs = matchedURLs.union([url.absoluteString])
        guard await persist(books.filter { !removedURLs.contains($0.bookUrl) }) else {
            if let staged { try await localFiles.restore(staged) }
            throw LocalFileError.saveFailed(errorMessage ?? "无法写入数据库")
        }
        for removedURL in removedURLs {
            pendingProgress[removedURL] = nil
        }
        persistPendingProgress()
        for removedURL in removedURLs {
            try? await chapterRepository.remove(bookURL: removedURL)
        }
        if let staged { try await localFiles.finishRemoval(staged) }
    }

    func clearError() { errorMessage = nil }

    func clearUpdateMessage() { updateMessage = nil }

    func reportError(_ error: Error) { errorMessage = error.localizedDescription }

    @discardableResult
    private func persist(_ updated: [Book], progressBook: Book? = nil, write: (@Sendable () async throws -> Void)? = nil) async -> Bool {
        // Publish before suspending so the next mutation sees the latest
        // shelf. Serialize disk writes to keep their order identical to it.
        books = updated
        bookSaveGeneration &+= 1
        let generation = bookSaveGeneration
        let previousSave = bookSaveTask
        let save = Task { @MainActor [weak self, repository] in
            let previousSucceeded = await previousSave?.value ?? true
            do {
                if let write { try await write() }
                else if let progressBook, previousSucceeded { try await repository.saveProgress(progressBook, in: updated) }
                else { try await repository.save(updated) }
                self?.persistedBooks = updated
                if self?.bookSaveGeneration == generation { self?.errorMessage = nil }
                return true
            } catch {
                if let self, bookSaveGeneration == generation {
                    books = persistedBooks
                    errorMessage = friendlySaveError(error, attempted: updated)
                }
                return false
            }
        }
        bookSaveTask = save
        let succeeded = await save.value
        if bookSaveGeneration == generation { bookSaveTask = nil }
        return succeeded
    }

    private func friendlySaveError(_ error: Error, attempted: [Book]) -> String {
        let message = error.localizedDescription
        if message.localizedCaseInsensitiveContains("books.name, books.author") {
            let persistedURLs = Set(persistedBooks.map(\.bookUrl))
            if let added = attempted.first(where: { !persistedURLs.contains($0.bookUrl) }),
               let existing = persistedBooks.first(where: { $0.name == added.name && $0.author == added.author }) {
                let sourceName = existing.originName.isEmpty ? existing.origin : existing.originName
                return "《\(added.name)》已在书架中（当前来源：\(sourceName)）。如需更换书源，请从书架打开后使用“换源”。"
            }
            return "书架中已存在同名同作者的书籍，如需更换书源请从书架打开后使用“换源”。"
        }
        return message
    }

    @discardableResult
    private func persistGroups(_ updated: [BookGroup]) async -> Bool {
        groups = updated
        groupSaveGeneration &+= 1
        let generation = groupSaveGeneration
        let previousSave = groupSaveTask
        let save = Task { @MainActor [weak self, groupRepository] in
            _ = await previousSave?.value
            do {
                try await groupRepository.save(updated)
                self?.persistedGroups = updated
                if self?.groupSaveGeneration == generation { self?.errorMessage = nil }
                return true
            } catch {
                if let self, groupSaveGeneration == generation {
                    groups = persistedGroups
                    errorMessage = error.localizedDescription
                }
                return false
            }
        }
        groupSaveTask = save
        let succeeded = await save.value
        if groupSaveGeneration == generation { groupSaveTask = nil }
        return succeeded
    }
}
