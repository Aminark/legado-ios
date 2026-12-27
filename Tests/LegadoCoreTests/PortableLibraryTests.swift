import Foundation
import SQLite3
import Testing
import ZIPFoundation
@testable import LegadoCore

struct PortableLibraryTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func archive(_ files: [String: String], in root: URL) throws -> AndroidLibraryImport {
        let url = root.appendingPathComponent(UUID().uuidString + ".zip")
        let zip = try Archive(url: url, accessMode: .create)
        for (path, text) in files {
            let data = Data(text.utf8)
            try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { start, length in
                data.subdata(in: Int(start)..<min(Int(start) + length, data.count))
            }
        }
        return try AndroidLibraryImport(url: url)
    }

    @Test(arguments: ["", "backup/"]) func selectedImportPreservesLocalChoices(prefix: String) async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try LegadoDatabase(url: root.appendingPathComponent("db"))
        var current = Book(bookUrl: "book", name: "本机书名", origin: "web")
        current.durChapterTime = 100
        current.durChapterIndex = 5
        try await db.replaceBooks([current])
        let data = try archive([
            prefix + "bookshelf.json": #"[{"bookUrl":"book","origin":"web","name":"旧版","durChapterIndex":4,"durChapterTime":50},{"bookUrl":"new","origin":"web","name":"新增","durChapterIndex":2,"durChapterPos":17}]"#,
            prefix + "bookSource.json": #"[{"bookSourceUrl":"source","bookSourceName":"源"}]"#,
            prefix + "replaceRule.json": #"[{"id":8,"name":"移除页尾","pattern":"（完）"}]"#,
            prefix + "config.xml": #"<map><boolean name="enableReadRecord" value="false"/><boolean name="unsupported" value="true"/></map>"#
        ], in: root)
        #expect(data.preferences == ["enableReadRecord": false])
        let legacy = root.appendingPathComponent("rules.json")
        try await db.restoreLibrary(data, sections: [.rules, .books], legacyRulesURL: legacy)
        try await db.restoreLibrary(data, sections: [.rules, .books], legacyRulesURL: legacy)
        let books = try await db.loadBooks()
        #expect(books.count == 2)
        #expect(books.first == current)
        #expect(books.last?.durChapterPos == 17)
        #expect(try await db.loadBookSources().isEmpty)
        #expect(try await db.storedRules(legacyURL: legacy).map(\.id) == [8])
    }

    @Test func androidShelfRestoresOnlyMissingRemarks() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try LegadoDatabase(url: root.appendingPathComponent("db"))
        var current = Book(bookUrl: "book", name: "本机书", origin: "web")
        current.remark = "本机备注"
        let alternate = Book(bookUrl: "other", name: "已换源", origin: "web")
        try await db.replaceBooks([current, alternate])
        let data = try archive(["bookshelf.json": #"""
            [
                {"bookUrl":"book","name":"本机书","origin":"web","durChapterTime":100,"remark":"旧备注"},
                {"bookUrl":"old","name":"已换源","origin":"web","remark":"旧源备注"},
                {"bookUrl":"new","name":"新增","origin":"web","remark":"新增备注"}
            ]
            """#], in: root)
        try await db.restoreLibrary(data, sections: [.books], legacyRulesURL: root.appendingPathComponent("rules.json"))
        let books = try await db.loadBooks()
        #expect(books.map(\.id) == ["book", "other", "new"])
        #expect(books.compactMap(\.remark) == ["本机备注", "旧源备注", "新增备注"])
        #expect(books.first?.durChapterTime == 100)
    }

    @Test func lateImportFailureRollsBackBooksAndSources() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try LegadoDatabase(url: root.appendingPathComponent("db"))
        let old = Book(bookUrl: "old", name: "旧书")
        try await db.replaceBooks([old])
        let data = try archive(["bookshelf.json": #"[{"bookUrl":"new","name":"新书","origin":"web"}]"#,
                                "bookSource.json": #"[{"bookSourceUrl":"source","bookSourceName":"源"}]"#,
                                "replaceRule.json": #"[{"id":1,"name":"净化","pattern":"x"}]"#], in: root)
        let broken = root.appendingPathComponent("legacy.json")
        try Data("broken".utf8).write(to: broken)
        await #expect(throws: DecodingError.self) {
            try await db.restoreLibrary(data, sections: [.books, .sources, .rules], legacyRulesURL: broken)
        }
        #expect(try await db.loadBooks() == [old])
        #expect(try await db.loadBookSources().isEmpty)
    }

    @Test func rejectsAmbiguousArchiveRoots() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: CocoaError.self) {
            try archive(["bookshelf.json": "[]", "backup/bookshelf.json": "[]"], in: root)
        }
    }

    @Test func searchesAvailableBooksWithLiteralQueriesAndReaderOffsets() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache"))
        let index = try LibraryPassageSearch(cache: cache)
        let localURL = root.appendingPathComponent("甲.txt")
        try Data("第一章 前言\n😀山海之间%_实录。".utf8).write(to: localURL)
        let imported = try LocalBookService().importFile(at: localURL, into: root.appendingPathComponent("local"))
        try await index.collect(book: imported.book, chapters: imported.chapters, rules: [])
        let book = Book(bookUrl: "net", name: "乙", origin: "src")
        let chapter = BookChapter(url: "p1", title: "开始", bookUrl: book.id, index: 0)
        let raw = "😀一起走过山海之间%_的路。"
        try await cache.save(.init(bookURL: book.id, chapterURL: chapter.url, content: raw, sourceID: book.origin))
        try await index.collect(book: book, chapters: [chapter], rules: [])
        for needle in ["山", "之间", "山海之", "%_"] {
            let hits = try await index.matches(needle)
            #expect(Set(hits.map(\.bookID)) == [imported.book.id, book.id])
            let rendered = ContentSanitizer().process(book: book, chapter: chapter, content: raw, rules: []).content
            #expect(hits.last?.position == (rendered as NSString).range(of: needle).location)
        }
        try await cache.save(.init(bookURL: book.id, chapterURL: chapter.url, content: "清风又见清风", sourceID: book.origin))
        let edited = try LibraryPassageSearch(cache: cache)
        try await edited.collect(book: book, chapters: [chapter], rules: [])
        try await edited.collect(book: book, chapters: [chapter], rules: [])
        let repeated = try await edited.matches("清风")
        #expect(repeated.count == 2)
        #expect(Set(repeated.map(\.id)).count == 2)
        let first = try #require(repeated.first)
        let last = try #require(repeated.last)
        #expect(last.position - first.position == 4)
        #expect(try await edited.matches("山海之").isEmpty)
        try await cache.removeAll()
        let next = try LibraryPassageSearch(cache: cache)
        try await next.collect(book: book, chapters: [chapter], rules: [])
        #expect(try await next.matches("山").isEmpty)
    }

    @Test func selectionSearchUsesLiveTextAndScriptConversionInCachedChapters() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache"))
        let book = Book(bookUrl: "net", name: "海上", origin: "src")
        let chapters = (0..<2).map { BookChapter(url: "p\($0)", title: "章节\($0)", bookUrl: book.id, index: $0) }
        try await cache.save(.init(bookURL: book.id, chapterURL: "p1", content: "轻风吹来。", sourceID: book.origin))
        let search = try LibraryPassageSearch(cache: cache)
        let image = "<img src='https://example.org/book.png'>"
        try await search.collect(book: book, chapters: chapters, rules: [],
                                 displayed: [0: "🌙\(image)輕風\(image)吹來。"], converterMode: .traditional)
        let results = try await search.matches("輕風吹來")
        #expect(results.map(\.chapterOffset) == [0, 1])
        #expect(results.first?.position == 2 + image.utf16.count)
        #expect(results.first?.excerpt == "🌙輕風吹來。")
    }

    @Test func offlineCopyRequiresBookOriginAndLoginIdentity() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ChapterContentCache(directory: root)
        let source = BookSource(bookSourceUrl: UUID().uuidString, bookSourceName: "测试库")
        let book = Book(bookUrl: "novel", name: "秋日", origin: source.id)
        let row = BookChapter(url: "page", title: "序章", bookUrl: book.id, index: 0)
        let copy = try #require(OfflineTextCopy(book: book, source: nil))
        let runtime = BookSourceRuntimeStore.shared
        defer { runtime.put(sourceID: source.id, key: "loginInfo", value: "") }
        runtime.put(sourceID: source.id, key: "loginInfo", value: "first")
        let entry = CachedChapterContent(bookURL: book.id, chapterURL: row.url, content: "原页", sourceID: source.id)
        var unrelated = entry
        unrelated.sourceID = "another"
        try await cache.save(unrelated)
        #expect(await cache.offlineText(copy, chapter: row).content.isEmpty)
        try await cache.save(entry)
        #expect(await cache.offlineText(copy, chapter: row).content == "原页")
        let outline = try EditionOutline(book: book, chapters: [row])
        let composer = EditionComposer(cache: cache, images: OfflineEditionFiles(root: root))
        let allowed = try await composer.review(outline, numbers: 1...1, options: .init(), source: source)
        #expect(allowed.missing.isEmpty)
        var unexpected = row
        unexpected.bookUrl = "different"
        #expect(await cache.offlineText(copy, chapter: unexpected).content.isEmpty)
        runtime.put(sourceID: source.id, key: "loginInfo", value: "second")
        #expect(await cache.offlineEntry(copy, chapter: row) == nil)
        await #expect(throws: EditionError.noBody) {
            try await composer.review(outline, numbers: 1...1, options: .init(), source: source)
        }
        #expect(await cache.offlineText(copy, chapter: row).content.isEmpty)
        let search = try LibraryPassageSearch(cache: cache)
        try await search.collect(book: book, chapters: [row], rules: [], offlineCopy: copy)
        #expect(try await search.matches("原页").isEmpty)
    }

    @Test func automaticPlanRequiresAStableAppendAndSkipsVolumeRows() {
        let book = Book(bookUrl: "test", name: "正文", origin: "site")
        var rows = (0...3).map { BookChapter(url: "u\($0)", title: "第\($0)章", bookUrl: book.id, index: $0) }
        rows[2].isVolume = true
        let old = Array(rows.prefix(2))
        #expect(NewChapterPlan.appended(to: [], in: rows, book: book).isEmpty)
        #expect(NewChapterPlan.appended(to: old, in: rows, book: book) == [rows[3]])
        rows.swapAt(1, 2)
        #expect(NewChapterPlan.appended(to: old, in: rows, book: book).isEmpty)
        rows.swapAt(1, 2)
        rows[3].url = rows[0].url
        #expect(NewChapterPlan.appended(to: old, in: rows, book: book).isEmpty)
    }

    @Test func automaticDownloadOnlyAddsNewChaptersAndHonorsManualPause() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = OfflineEditionFiles(root: root.appendingPathComponent("books"))
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache"), offlineFiles: files)
        let loader = OfflineTestLoader()
        let queue = OfflineEditions(files: files, coordinator: .init(loader: loader, cache: cache))
        let source = BookSource(bookSourceUrl: "read", bookSourceName: "测试库")
        let book = Book(bookUrl: "test", name: "正文", origin: source.id)
        let rows = (0...4).map { BookChapter(url: "u\($0)", title: "第\($0)章", bookUrl: book.id, index: $0) }
        let first = Array(rows.prefix(2))
        let next = Array(rows.prefix(4))
        #expect(try await !queue.cacheUpdate(previous: book, oldChapters: first, updated: book,
                                              chapters: next, source: source))
        await queue.updateAccess(enabled: true, wifiOnly: true, onWiFi: false)
        #expect(try await queue.cacheUpdate(previous: book, oldChapters: first, updated: book,
                                             chapters: next, source: source))
        #expect(await queue.progress.first?.message == "等待 Wi-Fi 连接")
        #expect(await loader.calls.isEmpty)
        await queue.updateAccess(enabled: true, wifiOnly: true, onWiFi: true)
        let status = try await completion(queue)
        #expect(status.saved == 2 && status.total == 2)
        #expect(await loader.calls == ["u2", "u3"])
        try await cache.removeAll()
        #expect(try await cache.load(bookURL: book.id, chapterURL: "u3")?.content == "正文 u3")
        try await queue.pause(book.id)
        #expect(try await !queue.cacheUpdate(previous: book, oldChapters: next, updated: book,
                                              chapters: rows, source: source))
        #expect(await queue.progress.first?.state == .paused)
        #expect(await loader.calls == ["u2", "u3"])
    }

    @Test func resumesAfterRestartAndRetriesOnlyFailedPages() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = OfflineEditionFiles(root: root.appendingPathComponent("editions"))
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache"), offlineFiles: files)
        let source = BookSource(bookSourceUrl: "src", bookSourceName: "test")
        let book = Book(bookUrl: "book", name: "离线", origin: source.id)
        let chapters = (0..<4).map { BookChapter(url: "p\($0)", title: "第\($0)章", bookUrl: book.id, index: $0) }
        var volume = chapters[0]
        volume.isVolume = true
        let loader = OfflineTestLoader()
        let coordinator = ChapterContentCoordinator(loader: loader, cache: cache)
        let queue = OfflineEditions(files: files, coordinator: coordinator)
        try await queue.enqueue(book: book, chapters: [volume] + chapters.dropFirst(), source: source)
        let first = try await completion(queue)
        #expect(first.failed == 1 && first.saved == 2)
        try await cache.removeAll()
        #expect(try await cache.load(bookURL: book.id, chapterURL: "p1")?.content == "正文 p1")
        let reopened = OfflineEditions(files: files, coordinator: coordinator)
        try await reopened.activate(sources: [source])
        try await reopened.resume(book.id)
        let second = try await completion(reopened)
        #expect(second.saved == 3 && second.failed == 0)
        #expect(await loader.calls == ["p1", "p2", "p3", "p2"])
        var updated = source
        updated.header = #"{"X-Layout":"new"}"#
        try await reopened.enqueue(book: book, chapters: chapters, source: updated)
        #expect(try await completion(reopened).saved == 3)
        #expect(await loader.calls.suffix(3) == ["p1", "p2", "p3"])
        try await reopened.remove(book.id)
        #expect(try files.content(book: book.id, chapter: "p1") == nil)
    }

    @Test(arguments: [false, true]) func lateChapterResponseCannotOverwriteNewSettingsOrAnEdit(edit: Bool) async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = BookSource(bookSourceUrl: UUID().uuidString, bookSourceName: "源")
        let book = Book(bookUrl: "book", name: "书", origin: source.id)
        let chapter = BookChapter(url: "p1", title: "章", bookUrl: book.id, index: 0)
        let cache = ChapterContentCache(directory: root)
        let gate = InterruptedLoader()
        let coordinator = ChapterContentCoordinator(loader: gate, cache: cache)
        let request = Task { await coordinator.load(book: book, chapter: chapter, source: source, forceRefresh: true) }
        for _ in 0..<200 {
            if await gate.waiting { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await gate.waiting)
        defer { BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "loginInfo", value: "") }
        if edit {
            try await coordinator.saveEditedContent(book: book, chapter: chapter, title: nil, content: "校正")
        } else {
            BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "loginInfo", value: "新版式")
        }
        await gate.release()
        let result = await request.value
        #expect(result.report.content == (edit ? "校正" : ""))
        #expect(try await cache.load(bookURL: book.id, chapterURL: chapter.url)?.content == (edit ? "校正" : nil))
    }

    @Test func interruptedBatchRecoversChaptersWrittenBeforeCheckpoint() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = OfflineEditionFiles(root: root.appendingPathComponent("editions"))
        let cache = ChapterContentCache(directory: root.appendingPathComponent("cache"), offlineFiles: files)
        let source = BookSource(bookSourceUrl: "src", bookSourceName: "test")
        let book = Book(bookUrl: "book", name: "断点", origin: source.id)
        let chapters = (0..<2).map { BookChapter(url: "p\($0)", title: "第\($0)章", bookUrl: book.id, index: $0) }
        let gate = InterruptedLoader()
        let queue = OfflineEditions(files: files, coordinator: .init(loader: gate, cache: cache))
        try await queue.enqueue(book: book, chapters: chapters, source: source)
        for _ in 0..<500 {
            if await gate.waiting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Snapshot precisely while chapter two is in flight and the first batch
        // has not checkpointed. Reopen the snapshot with an empty transient cache.
        let stopped = OfflineEditionFiles(root: root.appendingPathComponent("snapshot"))
        do {
            try #require(await gate.waiting)
            try FileManager.default.copyItem(at: files.root, to: stopped.root)
            try await queue.pause(book.id)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        let freshCache = ChapterContentCache(directory: root.appendingPathComponent("fresh-cache"), offlineFiles: stopped)
        let loader = OfflineTestLoader()
        let restored = OfflineEditions(files: stopped, coordinator: .init(loader: loader, cache: freshCache))
        try await restored.activate(sources: [source])
        #expect(try await completion(restored).saved == 2)
        #expect(await loader.calls == ["p1"])
    }

    @Test func offlineComicRetriesOnlyMissingAssetsAndReadsWithNetworkDown() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = OfflineEditionFiles(root: root.appendingPathComponent("offline"))
        let cache = ChapterContentCache(directory: root.appendingPathComponent("transient"), offlineFiles: files)
        let transport = OfflineImageTransport()
        let images = ChapterImageLoader(transport: transport, policy: .init())
        let coordinator = ChapterContentCoordinator(loader: ComicPageLoader(), cache: cache)
        let queue = OfflineEditions(files: files, coordinator: coordinator, imageLoader: images)
        var source = BookSource(bookSourceUrl: "https://comic.invalid", bookSourceName: "图源")
        source.bookSourceType = 2
        var book = Book(bookUrl: "comic", name: "漫画", origin: source.id)
        book.durChapterIndex = 2
        let chapters = (0..<14).map { BookChapter(url: "https://comic.invalid/ch/\($0)", title: "第\($0)话", bookUrl: book.id, index: $0) }
        try await queue.enqueue(book: book, chapters: chapters, source: source, scope: .nextTen)
        let partial = try await completion(queue)
        #expect(partial.total == 10 && partial.imagesFound == 20 && partial.imagesSaved == 19 && partial.failed == 1)
        let reopened = OfflineEditions(files: files, coordinator: coordinator, imageLoader: images)
        try await reopened.activate(sources: [source])
        await transport.delayRetry()
        try await reopened.resume(book.id)
        for _ in 0..<200 {
            if await transport.isWaiting { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await transport.isWaiting)
        do { try await reopened.pause(book.id) }
        catch { await transport.release(); throw error }
        await transport.release()
        let resumed = OfflineEditions(files: files, coordinator: coordinator, imageLoader: images)
        try await resumed.activate(sources: [source])
        try await resumed.resume(book.id)
        let complete = try await completion(resumed)
        #expect(complete.failed == 0 && complete.imagesSaved == 20)
        #expect(await transport.calls == 22)
        try await resumed.enqueue(book: book, chapters: chapters, source: source, scope: .wholeBook)
        #expect(try await completion(resumed).total == 14)
        try await cache.removeAll()
        await transport.disconnect()
        let calls = await transport.calls
        let chapter = chapters[9]
        let page = try #require(try await cache.load(bookURL: book.id, chapterURL: chapter.url))
        for image in ChapterImageParser().blocks(in: page.content, baseURL: nil, allowBareURLs: true) {
            guard case .image(let address) = image.content else { continue }
            let bytes = try await images.load(address, source: source, book: book, chapter: chapter, offlineFiles: files)
            #expect(bytes.starts(with: [137, 80, 78, 71]))
        }
        #expect(await transport.calls == calls)
        try await resumed.remove(book.id)
        await #expect(throws: (any Error).self) {
            _ = try await images.load("https://comic.invalid/9-a.png", source: source, book: book, chapter: chapter, offlineFiles: files)
        }
    }

    private func completion(_ queue: OfflineEditions) async throws -> OfflineEditionProgress {
        for _ in 0..<500 {
            if let value = await queue.progress.first, value.state == .finished { return value }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }
}

private actor OfflineTestLoader: ChapterContentLoading {
    var calls: [String] = []
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        let fail = chapter.url == "p2" && !calls.contains(chapter.url)
        calls.append(chapter.url)
        return .init(content: fail ? "" : "正文 " + chapter.url)
    }
}

private actor InterruptedLoader: ChapterContentLoading {
    private var suspended: CheckedContinuation<Void, Never>?
    private var released = false
    var waiting: Bool { suspended != nil }

    func release() {
        released = true
        suspended?.resume()
        suspended = nil
    }

    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        if chapter.url == "p1", !released { await withCheckedContinuation { suspended = $0 } }
        return .init(content: "正文 " + chapter.url)
    }
}

private struct ComicPageLoader: ChapterContentLoading {
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: "https://comic.invalid/\(chapter.index)-a.png\nhttps://comic.invalid/\(chapter.index)-b.png")
    }
}

private actor OfflineImageTransport: HTTPTransport {
    var calls = 0
    private var online = true
    private var failedOnce = false
    private var hold = false
    private var suspended: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { suspended != nil }
    func delayRetry() { hold = true }
    func release() {
        hold = false
        suspended?.resume()
        suspended = nil
    }
    func disconnect() { online = false }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        calls += 1
        guard online, let url = request.url else { throw URLError(.notConnectedToInternet) }
        if url.lastPathComponent == "2-b.png", !failedOnce {
            failedOnce = true
            throw URLError(.cannotLoadFromNetwork)
        }
        if hold && url.lastPathComponent == "2-b.png" {
            await withCheckedContinuation { suspended = $0 }
        }
        let data = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aV9sAAAAASUVORK5CYII=")!
        return HTTPResponse(data: data, statusCode: 200, headers: [:], finalURL: url)
    }
}
