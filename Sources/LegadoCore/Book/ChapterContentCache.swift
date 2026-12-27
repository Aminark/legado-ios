import CryptoKit
import Foundation

public struct CachedChapterContent: Codable, Equatable, Sendable {
    public var bookURL: String
    public var chapterURL: String
    public var title: String?
    public var content: String
    public var supplementalContent: String?
    public var lyric: String?
    public var savedAt: Int64
    public var sourceID: String?
    var configuration: String?
    // The original rule set may be gone when a saved copy is opened.
    var offlineAccount: String?
    var editedByReader: Bool?
    public var editedByAI: Bool?
    public var originalContent: String?

    func isReadable(from sourceID: String, configuration: String?) -> Bool {
        (self.sourceID == nil || self.sourceID == sourceID)
            && (editedByReader == true || configuration == nil || self.configuration == nil || self.configuration == configuration)
    }

    public init(
        bookURL: String,
        chapterURL: String,
        title: String? = nil,
        content: String,
        supplementalContent: String? = nil,
        lyric: String? = nil,
        savedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1_000),
        sourceID: String? = nil
    ) {
        self.bookURL = bookURL
        self.chapterURL = chapterURL
        self.title = title
        self.content = content
        self.supplementalContent = supplementalContent
        self.lyric = lyric
        self.savedAt = savedAt
        self.sourceID = sourceID
        offlineAccount = sourceID.map(OfflineTextCopy.account)
    }
}

/// A read-only opening never supplies a source to the network reader. Keep the
/// original identity separately so each page (including adjacent pages) can be
/// checked without adopting legacy cache entries or refreshing their age.
public struct OfflineTextCopy: Sendable {
    public let bookID: String
    public let origin: String
    private let source: BookSource?

    public init?(book: Book, source: BookSource?) {
        guard book.type == 0, !book.origin.isEmpty, book.origin != "local",
              source == nil || (source?.id == book.origin && source?.bookSourceType == 0) else { return nil }
        self.bookID = book.id
        self.origin = book.origin
        self.source = source
    }

    fileprivate static func account(_ origin: String) -> String {
        let runtime = BookSourceRuntimeStore.shared
        let fields = [origin, runtime.get(sourceID: origin, key: "loginInfo"),
                      runtime.get(sourceID: origin, key: "loginHeader"),
                      runtime.webLoginGeneration(for: origin) ?? ""]
        let input = fields.map { "\($0.utf8.count)#\($0)" }.joined()
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    /// Legacy pages only carry the combined rules/login signature. At source
    /// deletion retain its digest for books on this device, never the source.
    public static func rememberRemovedSource(_ source: BookSource) {
        let key = "offlineSourceSignature." + account(source.id)
        UserDefaults.standard.set(source.chapterConfiguration, forKey: key)
    }

    fileprivate func permits(_ page: CachedChapterContent) -> Bool {
        guard page.sourceID == origin, page.bookURL == bookID else { return false }
        let current = Self.account(origin)
        // Rule changes may be the reason for choosing an offline copy.
        // For newly saved text the account identity is independent of those rules.
        if let recorded = page.offlineAccount { return recorded == current }
        if let source {
            return page.isReadable(from: origin, configuration: source.chapterConfiguration)
        }
        guard let configuration = page.configuration else { return false }
        return UserDefaults.standard.string(forKey: "offlineSourceSignature." + current) == configuration
    }
}

/// Include only inputs to the chapter request and its extraction. Sorting or renaming
/// a source must not invalidate a downloaded book. Persist only the digest.
private struct ChapterRules: Codable, Equatable {
    let type: Int
    let content: ContentRule?
    let headers, library, loginForm: String?
    let usesCookies: Bool?
}

private final class ChapterConfigurationMemo: @unchecked Sendable {
    static let shared = ChapterConfigurationMemo()
    private final class Entry {
        let rules: ChapterRules
        let revision: UInt64
        let digest: String
        init(_ rules: ChapterRules, _ revision: UInt64, _ digest: String) {
            self.rules = rules
            self.revision = revision
            self.digest = digest
        }
    }
    private let values = NSCache<NSString, Entry>()
    private init() {
        values.countLimit = 64
        values.totalCostLimit = 4 * 1_024 * 1_024
    }

    func digest(for source: BookSource) -> String {
        let runtime = BookSourceRuntimeStore.shared
        let revision = runtime.loginRevision(for: source.id)
        let rules = ChapterRules(type: source.bookSourceType, content: source.ruleContent, headers: source.header,
                                 library: source.jsLib, loginForm: source.loginUi, usesCookies: source.enabledCookieJar)
        let key = source.id as NSString
        if let cached = values.object(forKey: key), cached.revision == revision, cached.rules == rules { return cached.digest }
        struct Inputs: Encodable {
            let rules: ChapterRules
            let form, headers: String
            // Omitted until the first web login to preserve existing offline cache signatures.
            let webLoginGeneration: String?
        }
        let inputs = Inputs(rules: rules, form: runtime.get(sourceID: source.id, key: "loginInfo"),
                            headers: runtime.get(sourceID: source.id, key: "loginHeader"),
                            webLoginGeneration: runtime.webLoginGeneration(for: source.id))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Only string, integer and boolean values are encoded.
        let digest = Data(SHA256.hash(data: try! encoder.encode(inputs))).base64EncodedString()
        values.setObject(Entry(rules, revision, digest), forKey: key, cost: source.jsLib?.utf8.count ?? 0)
        return digest
    }
}

extension BookSource {
    public var chapterConfiguration: String { ChapterConfigurationMemo.shared.digest(for: self) }
}

public enum ChapterContentCacheError: Error, LocalizedError, Equatable {
    case entryTooLarge(Int)
    case invalidEntry

    public var errorDescription: String? {
        switch self {
        case .entryTooLarge(let maximum): "章节正文超过缓存上限 \(maximum / 1_024 / 1_024) MB"
        case .invalidEntry: "章节缓存内容无效"
        }
    }
}

/// Identifies one cached revision without reading the filesystem from a UI action.
public struct ChapterContentStamp: Sendable {
    fileprivate let file: URL
    fileprivate let value: UUID
    fileprivate var sourceID: String?
    fileprivate var loginRevision: UInt64 = 0
}

fileprivate struct ChapterWriteRequest {
    let file: URL
    let id: UUID
    let sourceID: String
    let loginRevision: UInt64
    let replacesEdits: Bool
}

public actor ChapterContentCache {
    public static let maximumEntryBytes = 8 * 1_024 * 1_024
    public static let defaultMaximumTotalBytes = 256 * 1_024 * 1_024

    // NSCache synchronizes access. Only the cache actor creates or invalidates stamps.
    private final class Versions: @unchecked Sendable {
        let values = NSCache<NSURL, NSUUID>()
        init() { values.countLimit = 128 }
    }
    private nonisolated let versions = Versions()

    public nonisolated func isCurrent(_ stamp: ChapterContentStamp) -> Bool {
        guard (versions.values.object(forKey: stamp.file as NSURL) as UUID?) == stamp.value else { return false }
        guard let sourceID = stamp.sourceID else { return true }
        return BookSourceRuntimeStore.shared.loginRevision(for: sourceID) == stamp.loginRevision
    }

    private func stamp(for file: URL, sourceID: String? = nil) -> ChapterContentStamp {
        let key = file as NSURL
        let value = versions.values.object(forKey: key) ?? NSUUID()
        versions.values.setObject(value, forKey: key)
        return .init(file: file, value: value as UUID, sourceID: sourceID,
                     loginRevision: sourceID.map { BookSourceRuntimeStore.shared.loginRevision(for: $0) } ?? 0)
    }

    fileprivate func stampedContent(bookURL: String, chapterURL: String, sourceID: String,
                                    configuration: String) throws -> (CachedChapterContent, ChapterContentStamp)? {
        guard var entry = try load(bookURL: bookURL, chapterURL: chapterURL),
              entry.isReadable(from: sourceID, configuration: configuration) else { return nil }
        if entry.configuration == nil, entry.editedByReader != true {
            // Adopt old downloads on first use so upgrading also works offline.
            entry.configuration = configuration
            try? write(entry)
        }
        let file = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        return (entry, stamp(for: file, sourceID: entry.editedByReader == true ? nil : sourceID))
    }

    private var pendingWrites: [URL: UUID] = [:]

    fileprivate func endRequest(_ request: ChapterWriteRequest) {
        if pendingWrites[request.file] == request.id { pendingWrites[request.file] = nil }
    }

    fileprivate func beginRequest(bookURL: String, chapterURL: String, sourceID: String,
                                  replacesEdits: Bool) -> ChapterWriteRequest {
        let file = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        let value = UUID()
        pendingWrites[file] = value
        return .init(file: file, id: value, sourceID: sourceID,
                     loginRevision: BookSourceRuntimeStore.shared.loginRevision(for: sourceID), replacesEdits: replacesEdits)
    }

    fileprivate func storeAndStamp(_ entry: CachedChapterContent, ifCurrent original: ChapterWriteRequest?) throws -> ChapterContentStamp? {
        if let original {
            guard pendingWrites[original.file] == original.id,
                  BookSourceRuntimeStore.shared.loginRevision(for: original.sourceID) == original.loginRevision else { return nil }
        }
        if original?.replacesEdits != true, let current = try load(bookURL: entry.bookURL, chapterURL: entry.chapterURL),
           current.sourceID == entry.sourceID, current.editedByReader == true { return nil }
        try save(entry)
        let file = fileURL(bookURL: entry.bookURL, chapterURL: entry.chapterURL)
        return FileManager.default.fileExists(atPath: file.path) ? stamp(for: file, sourceID: entry.sourceID) : nil
    }

    private let directory: URL
    private let offlineFiles: OfflineEditionFiles?
    private let maximumTotalBytes: Int?
    private let legacyDirectory: URL?
    private var storageReady = false

    private final class MemoryEntry: NSObject {
        let value: CachedChapterContent
        init(_ value: CachedChapterContent) { self.value = value }
    }

    // Only the application's shared owner tracks writes. Independent stores
    // may be opened on the same directory by importers and tests.
    private let recent: NSCache<NSURL, MemoryEntry>?
    private var sizeUpperBound: Int?
    private struct AvailabilityObserver {
        let sourceID: String
        let configuration: String?
        let continuation: AsyncStream<Bool>.Continuation
    }
    private var observers: [URL: [UUID: AvailabilityObserver]] = [:]

    public init(directory: URL, maximumTotalBytes: Int? = nil, offlineFiles: OfflineEditionFiles? = nil) {
        self.offlineFiles = offlineFiles
        self.directory = directory
        self.maximumTotalBytes = maximumTotalBytes.map { max($0, Self.maximumEntryBytes) }
        recent = nil
        legacyDirectory = nil
    }

    init(liveDirectory: URL, legacyDirectory: URL, offlineFiles: OfflineEditionFiles? = nil) {
        self.offlineFiles = offlineFiles
        directory = liveDirectory
        self.legacyDirectory = legacyDirectory
        maximumTotalBytes = nil
        let entries = NSCache<NSURL, MemoryEntry>()
        entries.countLimit = 32
        entries.totalCostLimit = 4 * 1_024 * 1_024
        recent = entries
    }

    private static let shared = ChapterContentCache(
        liveDirectory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/ChapterContent", isDirectory: true),
        legacyDirectory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/Chapters", isDirectory: true),
        offlineFiles: .live
    )

    public static func live() -> ChapterContentCache { shared }

    private func prepareStorage() throws {
        guard !storageReady, let legacyDirectory else { return }
        let files = FileManager.default
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: legacyDirectory.path) {
            if !files.fileExists(atPath: directory.path) {
                try files.moveItem(at: legacyDirectory, to: directory)
            } else {
                // A downgrade or interrupted migration can leave both stores on disk.
                for old in try files.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: nil) {
                    let target = directory.appendingPathComponent(old.lastPathComponent)
                    if !files.fileExists(atPath: target.path) {
                        try files.moveItem(at: old, to: target)
                    } else if old.pathExtension == "json" {
                        let oldData = try Data(contentsOf: old)
                        let currentData = try Data(contentsOf: target)
                        let decoder = JSONDecoder()
                        let current = try? decoder.decode(CachedChapterContent.self, from: currentData)
                        if let previous = try? decoder.decode(CachedChapterContent.self, from: oldData),
                           !previous.content.isEmpty, previous.savedAt > (current?.savedAt ?? .min) {
                            try oldData.write(to: target, options: .atomic)
                        }
                    }
                }
                try files.removeItem(at: legacyDirectory)
            }
        } else {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var url = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
        storageReady = true
    }

    public func load(bookURL: String, chapterURL: String) throws -> CachedChapterContent? {
        try read(bookURL: bookURL, chapterURL: chapterURL, markUsed: true)
    }

    /// Write through the same actor as reader edits. An edit may arrive between
    /// resolving a download and adding its page to the permanent edition.
    @discardableResult
    func retainForOffline(_ page: CachedChapterContent, in files: OfflineEditionFiles) throws -> CachedChapterContent {
        if let current = try searchContent(bookURL: page.bookURL, chapterURL: page.chapterURL),
           current.sourceID == page.sourceID,
           current.editedByReader == true || (current.configuration == page.configuration && current.savedAt >= page.savedAt) {
            try files.save(current)
            return current
        }
        try files.save(page)
        return page
    }

    public func searchContent(bookURL: String, chapterURL: String) throws -> CachedChapterContent? {
        try read(bookURL: bookURL, chapterURL: chapterURL, markUsed: false)
    }

    /// Use the same ownership check when a cached page becomes an export
    /// or a local comparison sample. Neither operation affects eviction order.
    public func offlineEntry(_ copy: OfflineTextCopy, chapter: BookChapter) -> CachedChapterContent? {
        guard !chapter.isVolume, chapter.bookUrl == copy.bookID, !chapter.url.isEmpty,
              let entry = try? searchContent(bookURL: copy.bookID, chapterURL: chapter.url),
              copy.permits(entry), !entry.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return entry
    }

    public func offlineText(_ copy: OfflineTextCopy, chapter: BookChapter) -> ChapterContentReport {
        guard let entry = offlineEntry(copy, chapter: chapter) else {
            return .init(diagnostics: [
                .init(severity: .error, code: "offline.missing",
                      message: "这章没有可用的离线正文。可在目录选择其他章节，或返回书架恢复书源后再下载。", rule: "")
            ])
        }
        let body = [entry.content, entry.supplementalContent].compactMap { $0 }.filter { !$0.isEmpty }
        return .init(title: entry.title ?? chapter.title, content: body.joined(separator: "\n"))
    }

    /// Observing a directory row must not make its chapter more recent for eviction.
    public func availability(bookURL: String, chapterURL: String, sourceID: String, configuration: String? = nil) -> AsyncStream<Bool> {
        let url = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        let id = UUID()
        let entry = try? read(bookURL: bookURL, chapterURL: chapterURL, markUsed: false)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[url, default: [:]][id] = AvailabilityObserver(sourceID: sourceID, configuration: configuration, continuation: continuation)
            continuation.yield(entry?.isReadable(from: sourceID, configuration: configuration) ?? false)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.endObservation(url: url, id: id) }
            }
        }
    }

    private func endObservation(url: URL, id: UUID) {
        observers[url]?[id] = nil
        if observers[url]?.isEmpty == true { observers[url] = nil }
    }

    private func notify(_ url: URL, entry: CachedChapterContent? = nil) {
        versions.values.removeObject(forKey: url as NSURL)
        if entry == nil || entry?.editedByReader == true { pendingWrites[url] = nil }
        guard let observers = observers[url] else { return }
        for observer in observers.values {
            observer.continuation.yield(entry?.isReadable(from: observer.sourceID, configuration: observer.configuration) ?? false)
        }
    }

    private func read(bookURL: String, chapterURL: String, markUsed: Bool) throws -> CachedChapterContent? {
        try prepareStorage()
        let url = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        if let entry = recent?.object(forKey: url as NSURL) {
            if !markUsed, FileManager.default.fileExists(atPath: url.path) { return entry.value }
            do {
                try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                return entry.value
            } catch {
                recent?.removeObject(forKey: url as NSURL)
            }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            if let value = try offlineFiles?.content(book: bookURL, chapter: chapterURL) { return value }
            versions.values.removeObject(forKey: url as NSURL)
            return nil
        }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let value = try JSONDecoder().decode(CachedChapterContent.self, from: data)
            guard value.bookURL == bookURL, value.chapterURL == chapterURL, !value.content.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                notify(url)
                throw ChapterContentCacheError.invalidEntry
            }
            if markUsed { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
            recent?.setObject(MemoryEntry(value), forKey: url as NSURL, cost: data.count)
            return value
        } catch let error as ChapterContentCacheError {
            throw error
        } catch {
            try? FileManager.default.removeItem(at: url)
            notify(url)
            return nil
        }
    }

    public func save(_ entry: CachedChapterContent) throws {
        try write(entry)
        if let sizeUpperBound, recent != nil, sizeUpperBound <= byteLimit { return }
        try pruneIfNeeded()
    }

    private func write(_ entry: CachedChapterContent) throws {
        try prepareStorage()
        guard !entry.bookURL.isEmpty, !entry.chapterURL.isEmpty, !entry.content.isEmpty else {
            throw ChapterContentCacheError.invalidEntry
        }
        let encoder = JSONEncoder()
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumEntryBytes else {
            throw ChapterContentCacheError.entryTooLarge(Self.maximumEntryBytes)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(bookURL: entry.bookURL, chapterURL: entry.chapterURL)
        if let offlineFiles, FileManager.default.fileExists(atPath: offlineFiles.page(entry.bookURL, entry.chapterURL).path) {
            try offlineFiles.save(entry)
        }
        try data.write(to: url, options: .atomic)
        recent?.setObject(MemoryEntry(entry), forKey: url as NSURL, cost: data.count)
        notify(url, entry: entry)
        // Counting the full size of replacements can only overestimate usage.
        if let sizeUpperBound { self.sizeUpperBound = sizeUpperBound + data.count }
    }

    public func remove(bookURL: String) throws {
        try prepareStorage()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let prefix = digest(bookURL) + "-"
        pendingWrites = pendingWrites.filter { !$0.key.lastPathComponent.hasPrefix(prefix) }
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.lastPathComponent.hasPrefix(prefix) {
            try FileManager.default.removeItem(at: url)
            recent?.removeObject(forKey: url as NSURL)
            notify(url)
        }
    }

    /// Copy before removing an obsolete book identity. URL matches are exact;
    /// title matches are allowed only when unique in both chapter lists.
    @discardableResult
    public func copyContents(
        from oldBook: Book, chapters oldChapters: [BookChapter],
        to newBook: Book, chapters newChapters: [BookChapter]
    ) throws -> Int {
        guard oldBook.bookUrl != newBook.bookUrl else { return 0 }
        let oldByURL = Dictionary(oldChapters.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let oldByTitle = Dictionary(grouping: oldChapters.filter { !$0.isVolume }, by: \.title)
        let newByTitle = Dictionary(grouping: newChapters.filter { !$0.isVolume }, by: \.title)
        var copied = 0
        for chapter in newChapters where !chapter.isVolume {
            try Task.checkCancellation()
            let sameTitle = oldByTitle[chapter.title]
            let old = oldByURL[chapter.url] ?? (
                !chapter.title.isEmpty && sameTitle?.count == 1 && newByTitle[chapter.title]?.count == 1
                    ? sameTitle?.first : nil
            )
            guard let old, let cached = try load(bookURL: oldBook.bookUrl, chapterURL: old.url) else { continue }
            guard cached.sourceID == nil || cached.sourceID == oldBook.origin else { continue }
            var updated = cached
            updated.bookURL = newBook.bookUrl
            updated.chapterURL = chapter.url
            updated.sourceID = newBook.origin
            // Copying must not evict the old identity before the caller has
            // committed its book/directory transaction successfully.
            try write(updated)
            copied += 1
        }
        return copied
    }

    public func remove(bookURL: String, chapterURL: String) throws {
        try prepareStorage()
        let url = fileURL(bookURL: bookURL, chapterURL: chapterURL)
        pendingWrites[url] = nil
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
        recent?.removeObject(forKey: url as NSURL)
        notify(url)
    }

    public func removeAll() throws {
        pendingWrites.removeAll()
        try prepareStorage()
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
        recent?.removeAllObjects()
        versions.values.removeAllObjects()
        for url in observers.keys { notify(url) }
        sizeUpperBound = 0
        storageReady = false
    }

    public func statistics() throws -> (entries: Int, bytes: Int) {
        let files = try cacheFiles()
        return (files.count, files.reduce(0) { $0 + $1.size })
    }

    private var byteLimit: Int {
        maximumTotalBytes ?? ApplicationSettingsStore.shared.settings.chapterCacheMB * 1024 * 1024
    }

    public func pruneIfNeeded() throws {
        let limit = byteLimit
        let files = try cacheFiles()
        var total = files.reduce(0) { $0 + $1.size }
        if total > limit {
            for oldest in files.sorted(by: { $0.modified < $1.modified }) {
                try FileManager.default.removeItem(at: oldest.url)
                recent?.removeObject(forKey: oldest.url as NSURL)
                notify(oldest.url)
                total -= oldest.size
                if total <= limit { break }
            }
        }
        sizeUpperBound = total
    }

    private func cacheFiles() throws -> [(url: URL, size: Int, modified: Date)] {
        try prepareStorage()
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ).compactMap { url in
            guard url.pathExtension == "json" else { return nil }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
    }

    private func fileURL(bookURL: String, chapterURL: String) -> URL {
        directory.appendingPathComponent("\(digest(bookURL))-\(digest(chapterURL)).json")
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public protocol ChapterContentLoading: Sendable {
    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport
}

extension NetworkBookService: ChapterContentLoading {}

public struct ChapterCacheJob: Sendable, Equatable {
    public var chapter: BookChapter
    public var nextChapterURL: String?

    public init(chapter: BookChapter, nextChapterURL: String?) {
        self.chapter = chapter
        self.nextChapterURL = nextChapterURL
    }
}

public enum ChapterCachePlanner {
    public static func plan(chapters: [BookChapter], startIndex: Int, limit: Int? = nil) -> [ChapterCacheJob] {
        guard !chapters.isEmpty, limit.map({ $0 > 0 }) ?? true else { return [] }
        let start = min(max(startIndex, 0), chapters.count - 1)
        var jobs: [ChapterCacheJob] = []
        for index in start..<chapters.count where !chapters[index].isVolume {
            let nextURL = chapters[(index + 1)...].first(where: { !$0.isVolume })?.url
            jobs.append(.init(chapter: chapters[index], nextChapterURL: nextURL))
            if let limit, jobs.count >= limit { break }
        }
        return jobs
    }
}

public struct CoordinatedChapterContent: Sendable {
    public var report: ChapterContentReport
    public var loadedFromCache: Bool

    var cacheEntry: CachedChapterContent?
    public var isEditedByAI: Bool { cacheEntry?.editedByAI == true }
    public var stamp: ChapterContentStamp?

    public init(report: ChapterContentReport, loadedFromCache: Bool, stamp: ChapterContentStamp? = nil) {
        self.stamp = stamp
        self.report = report
        self.loadedFromCache = loadedFromCache
    }
}

public actor ChapterContentCoordinator {
    private let loader: any ChapterContentLoading
    private let cache: ChapterContentCache

    public init(loader: any ChapterContentLoading = NetworkBookService(), cache: ChapterContentCache = .live()) {
        self.loader = loader
        self.cache = cache
    }

    public func cachedContent(book: Book, chapter: BookChapter, source: BookSource) async -> CoordinatedChapterContent? {
        guard let (cached, stamp) = try? await cache.stampedContent(bookURL: book.bookUrl, chapterURL: chapter.url,
                                                                 sourceID: source.id, configuration: source.chapterConfiguration) else { return nil }
        // Older releases stored text subContent separately. Keep those downloads readable offline.
        let textSupplement = source.bookSourceType == 0 ? cached.supplementalContent : nil
        let content = [cached.content, textSupplement].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        var result = CoordinatedChapterContent(report: .init(
            title: cached.title,
            content: content,
            supplementalContent: source.bookSourceType == 0 ? nil : cached.supplementalContent,
            lyric: cached.lyric
        ), loadedFromCache: true, stamp: stamp)
        result.cacheEntry = cached
        return result
    }

    public func load(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil,
        maxPages: Int = 20,
        forceRefresh: Bool = false
    ) async -> CoordinatedChapterContent {
        if !forceRefresh, let cached = await cachedContent(book: book, chapter: chapter, source: source) {
            return cached
        }
        guard !Task.isCancelled else { return .init(report: .init(), loadedFromCache: false) }
        let original = await cache.beginRequest(bookURL: book.bookUrl, chapterURL: chapter.url,
                                                sourceID: source.id, replacesEdits: forceRefresh)
        let signature = source.chapterConfiguration
        let report = await loader.loadContent(
            book: book,
            chapter: chapter,
            source: source,
            nextChapterURL: nextChapterURL,
            maxPages: maxPages
        )
        var result = await store(report, book: book, chapter: chapter, source: source,
                                 configuration: signature, original: original)
        await cache.endRequest(original)
        if result.cacheEntry == nil, !report.content.isEmpty,
           !report.diagnostics.contains(where: { $0.severity == .error }),
           let winner = await cachedContent(book: book, chapter: chapter, source: source) {
            result = winner
        }
        if original.loginRevision != BookSourceRuntimeStore.shared.loginRevision(for: source.id), !result.loadedFromCache {
            return .init(report: .init(diagnostics: [.init(severity: .warning, code: "content.configurationChanged",
                                                           message: "书源配置已变更，请重新加载本章。", rule: chapter.url)]),
                         loadedFromCache: false)
        }
        return result
    }

    @discardableResult
    public func saveContent(_ report: ChapterContentReport, book: Book, chapter: BookChapter, source: BookSource) async -> ChapterContentStamp? {
        await store(report, book: book, chapter: chapter, source: source,
                    configuration: source.chapterConfiguration, original: nil).stamp
    }

    private func store(_ report: ChapterContentReport, book: Book, chapter: BookChapter, source: BookSource,
                       configuration: String, original: ChapterWriteRequest?) async -> CoordinatedChapterContent {
        var result = CoordinatedChapterContent(report: report, loadedFromCache: false)
        guard !Task.isCancelled, !report.diagnostics.contains(where: { $0.severity == .error }),
              !report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return result }
        var entry = CachedChapterContent(bookURL: book.bookUrl, chapterURL: chapter.url, title: report.title,
                                         content: report.content, supplementalContent: report.supplementalContent,
                                         lyric: report.lyric, sourceID: source.id)
        entry.configuration = configuration
        result.stamp = try? await cache.storeAndStamp(entry, ifCurrent: original)
        if result.stamp != nil { result.cacheEntry = entry }
        return result
    }

    @discardableResult
    func retainForOffline(_ page: CachedChapterContent, in files: OfflineEditionFiles) async throws -> CachedChapterContent {
        try await cache.retainForOffline(page, in: files)
    }

    public func saveEditedContent(
        book: Book,
        chapter: BookChapter,
        title: String?,
        content: String,
        preservingOriginal original: String? = nil,
        editedByAI: Bool = false
    ) async throws {
        let value = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ChapterContentCacheError.invalidEntry }
        let existing = try? await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url)
        var entry = CachedChapterContent(
            bookURL: book.bookUrl,
            chapterURL: chapter.url,
            title: title ?? existing?.title,
            content: content,
            supplementalContent: existing?.supplementalContent,
            lyric: existing?.lyric,
            sourceID: book.origin
        )
        entry.configuration = existing?.configuration
        entry.editedByReader = true
        entry.editedByAI = editedByAI ? true : existing?.editedByAI
        if let preserved = existing?.originalContent {
            entry.originalContent = preserved
        } else if let existing, existing.editedByReader != true, existing.content != content {
            entry.originalContent = existing.content
        } else if let original, !original.isEmpty, original != content {
            entry.originalContent = original
        }
        try await cache.save(entry)
    }

    public func cachedEditedOverride(book: Book, chapter: BookChapter) async -> CoordinatedChapterContent? {
        guard let cached = try? await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url),
              cached.editedByReader == true,
              cached.sourceID == nil || cached.sourceID == book.origin else {
            return nil
        }
        var result = CoordinatedChapterContent(
            report: .init(title: cached.title, content: cached.content),
            loadedFromCache: true
        )
        result.cacheEntry = cached
        return result
    }

    /// Restores the pre-edit original chapter content when available.
    /// Returns the restored cache entry for online chapters with a preserved snapshot,
    /// or `nil` after deleting the override (local books fall back to disk; online books refetch).
    @discardableResult
    public func restoreOriginalContent(book: Book, chapter: BookChapter) async throws -> CachedChapterContent? {
        guard let existing = try await cache.load(bookURL: book.bookUrl, chapterURL: chapter.url) else {
            return nil
        }
        if book.origin == "local" {
            try await cache.remove(bookURL: book.bookUrl, chapterURL: chapter.url)
            return nil
        }
        if let original = existing.originalContent, !original.isEmpty {
            var restored = existing
            restored.content = original
            restored.originalContent = nil
            restored.editedByReader = nil
            restored.editedByAI = nil
            try await cache.save(restored)
            return restored
        }
        try await cache.remove(bookURL: book.bookUrl, chapterURL: chapter.url)
        return nil
    }

    @discardableResult
    public func prefetch(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil
    ) async -> Bool {
        let result = await load(book: book, chapter: chapter, source: source, nextChapterURL: nextChapterURL)
        return !result.loadedFromCache && !Task.isCancelled && !result.report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !result.report.diagnostics.contains(where: { $0.severity == .error })
    }

    public func copyContents(from oldBook: Book, chapters oldChapters: [BookChapter],
                             to newBook: Book, chapters newChapters: [BookChapter]) async {
        _ = try? await cache.copyContents(from: oldBook, chapters: oldChapters, to: newBook, chapters: newChapters)
    }

    public func invalidate(bookURL: String) async {
        try? await cache.remove(bookURL: bookURL)
    }
}
