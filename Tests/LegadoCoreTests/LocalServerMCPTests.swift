import Foundation
import Testing
@testable import LegadoCore

private actor FakeLocalServerProvider: LocalServerDataProvider {
    var books: [Book]
    var chapters: [String: [BookChapter]]
    var contents: [String: String]
    var bookmarks: [Bookmark]
    var readRecords: [ReadRecord]
    var sources: [BookSource]
    var rules: [ReplaceRule]
    var uploadedFiles: [(String, Int)] = []

    init() {
        var book = Book(bookUrl: "book://1", name: "雪中悍刀行", author: "烽火戏诸侯", origin: "source://a")
        book.totalChapterNum = 2
        book.durChapterIndex = 0
        book.durChapterTitle = "第一章"
        self.books = [book]

        let ch0 = BookChapter(url: "ch://0", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let ch1 = BookChapter(url: "ch://1", title: "第二章", bookUrl: book.bookUrl, index: 1)
        self.chapters = [book.bookUrl: [ch0, ch1]]
        self.contents = [
            "ch://0": "北凉王府门前，风雪渐紧。徐凤年牵着老黄慢慢走过长街。",
            "ch://1": "第二章正文内容。"
        ]
        var bm = Bookmark(time: 1000, bookName: book.name, bookAuthor: book.author)
        bm.chapterName = "第一章"
        bm.bookText = "风雪渐紧"
        bm.content = "开篇氛围很好"
        self.bookmarks = [bm]
        self.readRecords = [ReadRecord(deviceId: "dev", bookName: book.name, readTime: 180_000, lastRead: 2000)]

        var secretSource = BookSource(bookSourceUrl: "https://src.example", bookSourceName: "示例书源")
        secretSource.header = #"{"Cookie":"secret=12345","User-Agent":"Test"}"#
        self.sources = [secretSource]

        self.rules = [ReplaceRule(id: 1, name: "去广告", pattern: "广告", replacement: "")]
    }

    func loadBooks() async throws -> [Book] { books }
    func loadBookGroups() async throws -> [BookGroup] { [] }
    func loadChapters(book: Book) async throws -> [BookChapter] { chapters[book.bookUrl] ?? [] }
    func readChapterContent(book: Book, chapter: BookChapter) async throws -> String { contents[chapter.url] ?? "" }
    func searchPassages(query: String, bookURL: String?, limit: Int) async throws -> [LocalPassageHit] {
        var hits: [LocalPassageHit] = []
        for book in books where bookURL == nil || book.bookUrl == bookURL {
            for ch in chapters[book.bookUrl] ?? [] {
                if let body = contents[ch.url], body.contains(query) {
                    hits.append(LocalPassageHit(
                        bookUrl: book.bookUrl,
                        bookName: book.name,
                        chapterIndex: ch.index,
                        chapterTitle: ch.title,
                        position: 0,
                        excerpt: body
                    ))
                }
            }
        }
        return Array(hits.prefix(limit))
    }
    func loadBookmarks(query: String?, bookName: String?) async throws -> [Bookmark] {
        bookmarks.filter { bm in
            (bookName == nil || bm.bookName.localizedCaseInsensitiveContains(bookName!))
                && (query == nil || bm.bookText.localizedCaseInsensitiveContains(query!) || bm.content.localizedCaseInsensitiveContains(query!))
        }
    }
    func loadReadRecords() async throws -> [ReadRecord] { readRecords }
    func loadBookSources() async throws -> [BookSource] { sources }
    func loadReplaceRules() async throws -> [ReplaceRule] { rules }

    func saveBookProgress(bookURL: String, chapterIndex: Int, chapterPos: Int, chapterTitle: String?) async throws {
        guard let idx = books.firstIndex(where: { $0.bookUrl == bookURL }) else {
            throw LocalServerError.notFound("找不到书籍")
        }
        books[idx].durChapterIndex = chapterIndex
        books[idx].durChapterPos = chapterPos
        books[idx].durChapterTitle = chapterTitle
    }

    func updateBookRemark(bookURL: String, remark: String) async throws {
        guard let idx = books.firstIndex(where: { $0.bookUrl == bookURL }) else {
            throw LocalServerError.notFound("找不到书籍")
        }
        books[idx].remark = remark
    }

    func saveHighlightNote(book: Book, chapter: BookChapter, quote: String, note: String) async throws -> Bookmark {
        var bm = Bookmark(time: Int64(bookmarks.count + 1001), bookName: book.name, bookAuthor: book.author)
        bm.chapterIndex = chapter.index
        bm.chapterName = chapter.title
        bm.bookText = quote
        bm.content = note
        bookmarks.append(bm)
        return bm
    }

    func saveReplaceRules(_ incoming: [ReplaceRule]) async throws -> Int {
        rules.append(contentsOf: incoming)
        return incoming.count
    }

    func saveBookSources(_ incoming: [BookSource]) async throws -> Int {
        sources.append(contentsOf: incoming)
        return incoming.count
    }

    func debugBookSource(url: String, keyword: String) async throws -> BookSourceDebugReport {
        BookSourceDebugReport(sourceID: url, keyword: keyword, steps: [])
    }

    func uploadLocalBook(filename: String, data: Data) async throws -> LocalBookImportReport {
        uploadedFiles.append((filename, data.count))
        let book = Book(bookUrl: "file:///tmp/\(filename)", name: (filename as NSString).deletingPathExtension, origin: "local")
        let chapter = BookChapter(url: "ch://local", title: "第一章", bookUrl: book.bookUrl, index: 0)
        books.append(book)
        return LocalBookImportReport(book: book, chapters: [chapter])
    }
}

private final class MutableConfigBox: @unchecked Sendable {
    private let lock = NSLock()
    var value: LocalServerConfiguration

    init(_ value: LocalServerConfiguration) { self.value = value }

    func read() -> LocalServerConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func update(_ transform: (inout LocalServerConfiguration) -> Void) {
        lock.lock()
        transform(&value)
        lock.unlock()
    }
}

struct LocalServerMCPTests {
    @Test func httpParserHandlesQueryHeadersBodyAndOversizedRejection() {
        let raw = "POST /api/v1/uploadLocalBook?filename=test.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer abc123\r\nContent-Length: 5\r\n\r\nhello"
        let state = LocalHTTPRequestParser.parse(Data(raw.utf8), remoteAddress: "127.0.0.1")
        guard case .ready(let request) = state else {
            Issue.record("Expected ready HTTP request")
            return
        }
        #expect(request.method == "POST")
        #expect(request.path == "/api/v1/uploadLocalBook")
        #expect(request.queryItems["filename"] == "test.txt")
        #expect(request.bearerToken == "abc123")
        #expect(String(decoding: request.body, as: UTF8.self) == "hello")

        let huge = "POST /mcp HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n"
        if case .error(let status, _) = LocalHTTPRequestParser.parse(Data(huge.utf8), remoteAddress: "127.0.0.1") {
            #expect(status == 413)
        } else {
            Issue.record("Expected 413 for oversized payload")
        }
    }

    @Test func routerEnforcesAuthReadOnlyGuardRedactsSourceSecretsAndHandlesMCP() async throws {
        let provider = FakeLocalServerProvider()
        let configBox = MutableConfigBox(LocalServerConfiguration(
            port: 1122,
            allowWrite: false,
            requireToken: true,
            exposeSourceSecrets: false
        ))
        let router = LocalAPIRouter(
            provider: provider,
            configurationProvider: { configBox.read() },
            tokenProvider: { "secret-token-xyz" }
        )

        // Public endpoints do not require auth.
        let health = await router.handle(LocalHTTPRequest(method: "GET", rawTarget: "/health", path: "/health"))
        #expect(health.statusCode == 200)
        let index = await router.handle(LocalHTTPRequest(method: "GET", rawTarget: "/", path: "/"))
        #expect(index.statusCode == 200)
        #expect(String(decoding: index.body, as: UTF8.self).contains("小浣熊阅读"))

        // Missing or wrong token returns 401.
        let unauthorized = await router.handle(LocalHTTPRequest(method: "GET", rawTarget: "/getBookshelf", path: "/getBookshelf"))
        #expect(unauthorized.statusCode == 401)

        let authHeaders = ["Authorization": "Bearer secret-token-xyz"]

        // Source secrets are redacted by default.
        let sourcesRes = await router.handle(LocalHTTPRequest(method: "GET", rawTarget: "/getBookSources", path: "/getBookSources", headers: authHeaders))
        #expect(sourcesRes.statusCode == 200)
        let sourcesText = String(decoding: sourcesRes.body, as: UTF8.self)
        #expect(!sourcesText.contains("secret=12345"))
        #expect(sourcesText.contains("[REDACTED]"))

        // MCP initialize & tools/list.
        let initReq = LocalHTTPRequest(
            method: "POST",
            rawTarget: "/mcp",
            path: "/mcp",
            headers: authHeaders,
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.utf8)
        )
        let initRes = await router.handle(initReq)
        #expect(initRes.statusCode == 200)
        let initJSON = try #require(try JSONSerialization.jsonObject(with: initRes.body) as? [String: Any])
        let initResult = try #require(initJSON["result"] as? [String: Any])
        #expect(initResult["protocolVersion"] as? String == "2025-03-26")

        // MCP read_chapter tool works in read-only mode.
        let readReq = LocalHTTPRequest(
            method: "POST",
            rawTarget: "/mcp",
            path: "/mcp",
            headers: authHeaders,
            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_chapter","arguments":{"bookName":"雪中悍刀行","chapterIndex":0,"maxChars":200}}}"#.utf8)
        )
        let readRes = await router.handle(readReq)
        let readText = String(decoding: readRes.body, as: UTF8.self)
        #expect(readText.contains("徐凤年"))

        // Write MCP tool is rejected while allowWrite == false.
        let blockedWrite = LocalHTTPRequest(
            method: "POST",
            rawTarget: "/mcp",
            path: "/mcp",
            headers: authHeaders,
            body: Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"save_highlight_note","arguments":{"bookUrl":"book://1","quote":"风雪","note":"批注"}}}"#.utf8)
        )
        let blockedRes = await router.handle(blockedWrite)
        let blockedJSON = try #require(try JSONSerialization.jsonObject(with: blockedRes.body) as? [String: Any])
        let blockedResult = try #require(blockedJSON["result"] as? [String: Any])
        #expect(blockedResult["isError"] as? Bool == true)

        // REST upload is blocked with 403 while read-only.
        let blockedUpload = await router.handle(LocalHTTPRequest(
            method: "POST",
            rawTarget: "/api/v1/uploadLocalBook?filename=demo.txt",
            path: "/api/v1/uploadLocalBook",
            queryItems: ["filename": "demo.txt"],
            headers: authHeaders,
            body: Data("第一章\n正文".utf8)
        ))
        #expect(blockedUpload.statusCode == 403)

        // Enable write mode -> MCP note write & REST upload succeed.
        configBox.update { $0.allowWrite = true }

        let allowedNote = await router.handle(blockedWrite)
        let allowedJSON = try #require(try JSONSerialization.jsonObject(with: allowedNote.body) as? [String: Any])
        let allowedResult = try #require(allowedJSON["result"] as? [String: Any])
        #expect(allowedResult["isError"] as? Bool == false)
        #expect((try await provider.loadBookmarks(query: nil, bookName: nil)).count == 2)

        let allowedUpload = await router.handle(LocalHTTPRequest(
            method: "POST",
            rawTarget: "/api/v1/uploadLocalBook?filename=demo.txt",
            path: "/api/v1/uploadLocalBook",
            queryItems: ["filename": "demo.txt"],
            headers: authHeaders,
            body: Data("第一章\n正文".utf8)
        ))
        #expect(allowedUpload.statusCode == 200)
        #expect(await provider.uploadedFiles.count == 1)
    }

    @Test func liveLoopbackHTTPServerServesMCPAndLegadoAPI() async throws {
        let provider = FakeLocalServerProvider()
        let config = LocalServerConfiguration(port: 1122, allowWrite: false, requireToken: true, bindLoopbackOnly: true)
        let router = LocalAPIRouter(
            provider: provider,
            configurationProvider: { config },
            tokenProvider: { "loopback-token" }
        )
        let server = LocalHTTPServer { request in
            await router.handle(request)
        }
        let port = try await server.start(port: 0, loopbackOnly: true)
        defer { Task { await server.stop() } }
        #expect(port > 0)

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/getBookshelf")!)
        req.setValue("Bearer loopback-token", forHTTPHeaderField: "Authorization")
        let (data, rawResp) = try await URLSession.shared.data(for: req)
        let http = try #require(rawResp as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("雪中悍刀行"))

        var mcpReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        mcpReq.httpMethod = "POST"
        mcpReq.setValue("Bearer loopback-token", forHTTPHeaderField: "Authorization")
        mcpReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mcpReq.httpBody = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#.utf8)
        let (mcpData, mcpRawResp) = try await URLSession.shared.data(for: mcpReq)
        let mcpHTTP = try #require(mcpRawResp as? HTTPURLResponse)
        #expect(mcpHTTP.statusCode == 200)
        let mcpText = String(decoding: mcpData, as: UTF8.self)
        #expect(mcpText.contains("list_bookshelf"))
        #expect(mcpText.contains("search_library_passages"))
        #expect(mcpText.contains("debug_book_source"))
    }
}
