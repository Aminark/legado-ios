import CryptoKit
import Foundation
import ImageIO

/// Each edition has an immutable chapter list, a small checkpoint, and independently replaceable chapters.
/// Writing a chapter before advancing its checkpoint makes interrupted batches safe to replay.
public struct OfflineEditionFiles: Sendable {
    let root: URL
    public init(root: URL) { self.root = root }
    public static let live = Self(root: LegadoDatabase.defaultURL().deletingLastPathComponent().appendingPathComponent("OfflineBooks"))
    func folder(_ book: String) -> URL { root.appendingPathComponent(Self.key(book), isDirectory: true) }
    private static func key(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func page(_ book: String, _ chapter: String) -> URL { folder(book).appendingPathComponent(Self.key(chapter) + ".page") }

    func imageFile(_ address: String, book: Book, chapter: BookChapter, source: BookSource) -> URL {
        let context = [source.id, source.chapterConfiguration, chapter.url, chapter.baseUrl, book.variable ?? "", chapter.variable ?? "", address]
        let name = Self.key(context.map { "\($0.utf8.count):\($0)" }.joined())
        return folder(book.id).appendingPathComponent(name + ".image")
    }

    func content(book: String, chapter: String) throws -> CachedChapterContent? {
        let file = page(book, chapter)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let value = try JSONDecoder().decode(CachedChapterContent.self, from: Data(contentsOf: file))
        guard value.bookURL == book, value.chapterURL == chapter, !value.content.isEmpty else {
            throw ChapterContentCacheError.invalidEntry
        }
        return value
    }

    func save(_ entry: CachedChapterContent) throws {
        let bytes = try JSONEncoder().encode(entry)
        guard bytes.count <= ChapterContentCache.maximumEntryBytes else {
            throw ChapterContentCacheError.entryTooLarge(ChapterContentCache.maximumEntryBytes)
        }
        try bytes.write(to: page(entry.bookURL, entry.chapterURL), options: .atomic)
    }
}

public struct OfflineEditionProgress: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let total: Int
    public let saved: Int
    public let textSaved: Int
    public let imagesSaved: Int
    public let imagesFound: Int
    public let failed: Int
    public let state: OfflineEditions.State
    public let message: String?
}

public actor OfflineEditions {
    public enum State: String, Codable, Sendable { case waiting, paused, finished }

    private struct Catalogue: Codable {
        let book: Book
        let chapters: [BookChapter]
        var nextURLs: [String: String]?
    }
    private struct Checkpoint: Codable {
        var configuration: String?
        var cursor = 0
        var failures: [Int: String] = [:]
        var retry: [Int] = []
        var state: State = .waiting
        var message: String?
        var mediaVersion: Int? = 1
        var media: [Int: ImageCount]?
    }
    private struct ImageCount: Codable {
        var found: Int
        var saved: Int
    }
    private struct Edition {
        let catalogue: Catalogue
        var checkpoint: Checkpoint
        var generation = UUID()
    }

    public static let shared = OfflineEditions(files: .live)
    private let files: OfflineEditionFiles
    private let imageLoader: ChapterImageLoader
    private let coordinator: ChapterContentCoordinator
    private var entries: [String: Edition] = [:]
    private var sources: [String: BookSource] = [:]
    private var opened = false
    private var worker: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<[OfflineEditionProgress]>.Continuation] = [:]

    public init(files: OfflineEditionFiles, coordinator: ChapterContentCoordinator = .init(), imageLoader: ChapterImageLoader = .init()) {
        self.imageLoader = imageLoader
        self.files = files
        self.coordinator = coordinator
    }

    private func open() throws {
        guard !opened else { return }
        let manager = FileManager.default
        try manager.createDirectory(at: files.root, withIntermediateDirectories: true)
        var folder = files.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        var loaded: [String: Edition] = [:]
        for url in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let manifest = url.appendingPathComponent("catalogue.json")
            guard manager.fileExists(atPath: manifest.path) else { continue }
            let catalogue = try JSONDecoder().decode(Catalogue.self, from: Data(contentsOf: manifest))
            let checkpointURL = url.appendingPathComponent("checkpoint.json")
            var checkpoint = manager.fileExists(atPath: checkpointURL.path)
                ? try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: checkpointURL)) : Checkpoint()
            guard files.folder(catalogue.book.id).lastPathComponent == url.lastPathComponent,
                  (0...catalogue.chapters.count).contains(checkpoint.cursor),
                  checkpoint.retry.allSatisfy(catalogue.chapters.indices.contains) else { throw CocoaError(.fileReadCorruptFile) }
            if checkpoint.mediaVersion == nil {
                let state = checkpoint.state
                checkpoint = Checkpoint(configuration: checkpoint.configuration)
                checkpoint.state = state == .paused ? .paused : .waiting
            } else if checkpoint.state == .finished, checkpoint.cursor < catalogue.chapters.count {
                checkpoint.state = .waiting
            }
            loaded[catalogue.book.id] = Edition(catalogue: catalogue, checkpoint: checkpoint)
        }
        entries = loaded
        opened = true
    }

    public func activate(sources available: [BookSource]) throws {
        try open()
        let updated = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, entry) in entries where entry.checkpoint.state == .waiting {
            let origin = entry.catalogue.book.origin
            if let previous = sources[origin], previous != updated[origin] {
                entries[id]?.generation = UUID()
            }
        }
        sources = updated
        startWorker()
    }

    public enum Scope: Sendable { case nextTen, wholeBook }

    public func enqueue(book: Book, chapters: [BookChapter], source: BookSource, scope: Scope? = nil) throws {
        try open()
        guard book.origin == source.id, book.origin != "local", [0, 2].contains(source.bookSourceType) else { throw CocoaError(.featureUnsupported) }
        sources[source.id] = source
        if entries[book.id] != nil, scope == nil { try resume(book.id); return }
        var seen = Set<String>()
        let readable = chapters.filter { !$0.isVolume && !$0.url.isEmpty && seen.insert($0.url).inserted }
        guard !readable.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let selected = scope == .nextTen ? Array(readable.filter { $0.index >= book.durChapterIndex }.prefix(10)) : readable
        guard !selected.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
        let previous = entries[book.id]
        let existing = previous?.catalogue.chapters ?? []
        let known = Set(existing.map(\.url))
        let plan = existing + selected.filter { !known.contains($0.url) }
        var successors = previous?.catalogue.nextURLs ?? [:]
        let plannedURLs = Set(plan.map(\.url))
        for (current, next) in zip(readable, readable.dropFirst()) where plannedURLs.contains(current.url) {
            successors[current.url] = next.url
        }
        if let last = readable.last { successors[last.url] = nil }
        let catalogue = Catalogue(book: book, chapters: plan, nextURLs: successors)
        let folder = files.folder(book.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(catalogue).write(to: folder.appendingPathComponent("catalogue.json"), options: .atomic)
        var checkpoint = previous?.checkpoint ?? Checkpoint()
        checkpoint.state = .waiting
        checkpoint.retry = checkpoint.failures.keys.sorted(by: >)
        checkpoint.message = nil
        try commit(Edition(catalogue: catalogue, checkpoint: checkpoint))
        startWorker()
    }

    public func pause(_ id: String) throws {
        guard var entry = entries[id] else { return }
        entry.generation = UUID()
        entry.checkpoint.state = .paused
        try commit(entry)
    }

    public func resume(_ id: String) throws {
        guard var entry = entries[id] else { return }
        if let source = sources[entry.catalogue.book.origin],
           entry.checkpoint.configuration != source.chapterConfiguration {
            entry.checkpoint = Checkpoint(configuration: source.chapterConfiguration)
        } else if entry.checkpoint.state == .waiting { startWorker(); return }
        entry.generation = UUID()
        entry.checkpoint.state = .waiting
        entry.checkpoint.message = nil
        entry.checkpoint.retry = entry.checkpoint.failures.keys.sorted(by: >)
        try commit(entry)
        startWorker()
    }

    public func remove(_ id: String) throws {
        guard entries[id] != nil else { return }
        try FileManager.default.removeItem(at: files.folder(id))
        entries[id] = nil
        publish()
    }

    public func observe() throws -> AsyncStream<[OfflineEditionProgress]> {
        try open()
        let key = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            listeners[key] = stream
            stream.yield(progress)
            stream.onTermination = { [weak self] _ in Task { await self?.unsubscribe(key) } }
        }
    }

    private func unsubscribe(_ id: UUID) { listeners[id] = nil }

    public var progress: [OfflineEditionProgress] {
        entries.values.map { entry in
            let state = entry.checkpoint
            let textFailures = state.failures.keys.filter { state.media?[$0] == nil }.count
            return .init(id: entry.catalogue.book.id, title: entry.catalogue.book.name, total: entry.catalogue.chapters.count,
                         saved: state.cursor - state.failures.count, textSaved: state.cursor - textFailures, imagesSaved: state.media?.values.reduce(0) { $0 + $1.saved } ?? 0,
                         imagesFound: state.media?.values.reduce(0) { $0 + $1.found } ?? 0,
                         failed: state.failures.count, state: state.state,
                         message: state.message ?? state.failures.min(by: { $0.key < $1.key })?.value)
        }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }

    private func publish() { for stream in listeners.values { stream.yield(progress) } }

    private func commit(_ entry: Edition) throws {
        let id = entry.catalogue.book.id
        try JSONEncoder().encode(entry.checkpoint).write(to: files.folder(id).appendingPathComponent("checkpoint.json"), options: .atomic)
        entries[id] = entry
        publish()
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { await drain() }
    }

    private static func imageRequests(_ body: String, chapter: BookChapter, source: BookSource) -> [String] {
        guard body.contains("://") || body.contains("<") || source.bookSourceType == 2 || body.contains("/") else { return [] }
        let base = URL(string: chapter.baseUrl.isEmpty ? chapter.url : chapter.baseUrl)
        let blocks = ChapterImageParser().blocks(in: body, baseURL: base,
            allowBareURLs: source.bookSourceType == 2 || source.ruleContent?.imageStyle?.uppercased() == "FULL")
        let inline = ChapterInlineMedia(body, baseURL: base)
        let imageStyle = source.ruleContent?.imageStyle?.uppercased()
        let mixed = source.bookSourceType != 2
            && blocks.contains { if case .text = $0.content { return true }; return false }
            && (imageStyle != "FULL" || inline.items.contains(where: \.isCard))
        let requests = mixed ? inline.items.map(\.request) : blocks.compactMap { if case .image(let address) = $0.content { return address }; return nil }
        var seen = Set<String>()
        return requests.filter { !$0.lowercased().hasPrefix("data:") && seen.insert($0).inserted }
    }

    private static func isImage(_ data: Data) -> Bool {
        if let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0 { return true }
        let start = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        return start.contains("<svg") && !start.contains("<html")
    }

    private func saveImages(for page: CachedChapterContent, chapter: BookChapter, source: BookSource,
                            index: Int, entry: inout Edition) async -> Bool {
        let book = entry.catalogue.book
        let configuration = entry.checkpoint.configuration
        let body = [page.content, source.bookSourceType == 0 ? page.supplementalContent : nil].compactMap { $0 }.joined(separator: "\n")
        let addresses = Self.imageRequests(body, chapter: chapter, source: source)
        guard !addresses.isEmpty else { entry.checkpoint.media?[index] = nil; return true }
        var count = ImageCount(found: addresses.count, saved: 0)
        if entry.checkpoint.media == nil { entry.checkpoint.media = [:] }
        var firstError: String?
        for address in addresses {
            let file = files.imageFile(address, book: book, chapter: chapter, source: source)
            do {
                if !FileManager.default.fileExists(atPath: file.path) {
                    let data = try await imageLoader.load(address, source: source, book: book, chapter: chapter, offlineFiles: files)
                    guard entries[book.id]?.generation == entry.generation, source.chapterConfiguration == configuration else { return false }
                    guard Self.isImage(data) else { throw ChapterImageError.emptyImage }
                    try data.write(to: file, options: .atomic)
                }
                count.saved += 1
            } catch { firstError = firstError ?? error.localizedDescription }
            guard entries[book.id]?.generation == entry.generation else { return false }
            entry.checkpoint.media?[index] = count
            // Keep the pending chapter and its retry status until every asset
            // finishes. A pause can persist this snapshot during the next request.
            entries[book.id]?.checkpoint.media = entry.checkpoint.media
            publish()
        }
        if let firstError { entry.checkpoint.failures[index] = "图片 \(count.saved)/\(count.found) · " + firstError }
        return true
    }

    private func drain() async {
        defer { worker = nil }
        while let id = entries.keys.sorted().first(where: { entries[$0]?.checkpoint.state == .waiting }),
              var entry = entries[id] {
            let book = entry.catalogue.book
            do {
                guard let source = sources[book.origin], source.enabled else {
                    entry.checkpoint.state = .paused
                    entry.checkpoint.message = "启用原书源后可继续下载"
                    try commit(entry)
                    continue
                }
                let configuration = source.chapterConfiguration
                if entry.checkpoint.configuration != configuration {
                    entry.checkpoint = Checkpoint(configuration: configuration)
                    try commit(entry)
                }
                // Bound each batch. An interrupted batch reuses its already written pages.
                for _ in 0..<12 {
                    let index = entry.checkpoint.retry.popLast() ?? entry.checkpoint.cursor
                    guard entry.catalogue.chapters.indices.contains(index) else {
                        entry.checkpoint.state = .finished
                        break
                    }
                    let chapter = entry.catalogue.chapters[index]
                    let chapters = entry.catalogue.chapters
                    var imagePage: CachedChapterContent?
                    let saved = try? files.content(book: id, chapter: chapter.url)
                    if var saved, saved.isReadable(from: source.id, configuration: configuration) {
                        if saved.configuration == nil, saved.editedByReader != true {
                            saved.configuration = configuration
                            saved = try await coordinator.retainForOffline(saved, in: files)
                            guard entries[id]?.generation == entry.generation else { break }
                        }
                        imagePage = saved
                        entry.checkpoint.failures[index] = nil
                    } else {
                        let next = entry.catalogue.nextURLs.map { $0[chapter.url] } ?? (index + 1 < chapters.count ? chapters[index + 1].url : nil)
                        let result = await coordinator.load(book: book, chapter: chapter, source: source, nextChapterURL: next)
                        guard entries[id]?.generation == entry.generation else { break }
                        let report = result.report
                        if let failure = report.diagnostics.first(where: { $0.severity == .error }) {
                            entry.checkpoint.failures[index] = failure.message
                        } else if report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            entry.checkpoint.failures[index] = "本章正文为空"
                        } else if let page = result.cacheEntry, page.isReadable(from: source.id, configuration: configuration) {
                            imagePage = try await coordinator.retainForOffline(page, in: files)
                            guard entries[id]?.generation == entry.generation else { break }
                            entry.checkpoint.failures[index] = nil
                        } else {
                            entry.checkpoint.failures[index] = "正文已变化或未能保存，请重试"
                        }
                    }
                    if let page = imagePage {
                        guard await saveImages(for: page, chapter: chapter, source: source, index: index, entry: &entry) else { break }
                    } else { entry.checkpoint.media?[index] = nil }
                    entry.checkpoint.cursor = max(entry.checkpoint.cursor, index + 1)
                    entries[id] = entry
                    publish()
                }
                if entries[id]?.generation == entry.generation { try commit(entry) }
            } catch {
                guard var previous = entries[id], previous.generation == entry.generation else { continue }
                previous.checkpoint.state = .paused
                previous.checkpoint.message = error.localizedDescription
                entries[id] = previous
                try? commit(previous)
                publish()
            }
            await Task.yield()
        }
    }
}
