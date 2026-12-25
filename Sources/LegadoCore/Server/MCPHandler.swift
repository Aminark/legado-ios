import Foundation

public struct LocalPassageHit: Codable, Equatable, Sendable {
    public let bookUrl: String
    public let bookName: String
    public let chapterIndex: Int
    public let chapterTitle: String
    public let position: Int
    public let excerpt: String

    public init(bookUrl: String, bookName: String, chapterIndex: Int, chapterTitle: String, position: Int, excerpt: String) {
        self.bookUrl = bookUrl
        self.bookName = bookName
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.position = position
        self.excerpt = excerpt
    }
}

public protocol LocalServerDataProvider: Sendable {
    func loadBooks() async throws -> [Book]
    func loadBookGroups() async throws -> [BookGroup]
    func loadChapters(book: Book) async throws -> [BookChapter]
    func readChapterContent(book: Book, chapter: BookChapter) async throws -> String
    func searchPassages(query: String, bookURL: String?, limit: Int) async throws -> [LocalPassageHit]
    func loadBookmarks(query: String?, bookName: String?) async throws -> [Bookmark]
    func loadReadRecords() async throws -> [ReadRecord]
    func loadBookSources() async throws -> [BookSource]
    func loadReplaceRules() async throws -> [ReplaceRule]

    func saveBookProgress(bookURL: String, chapterIndex: Int, chapterPos: Int, chapterTitle: String?) async throws
    func updateBookRemark(bookURL: String, remark: String) async throws
    func saveHighlightNote(book: Book, chapter: BookChapter, quote: String, note: String) async throws -> Bookmark
    func saveReplaceRules(_ rules: [ReplaceRule]) async throws -> Int
    func saveBookSources(_ sources: [BookSource]) async throws -> Int
    func debugBookSource(url: String, keyword: String) async throws -> BookSourceDebugReport
    func uploadLocalBook(filename: String, data: Data) async throws -> LocalBookImportReport
}

/// Implements Model Context Protocol (MCP) Streamable HTTP (JSON-RPC 2.0, `2025-03-26`).
public struct MCPHandler: Sendable {
    public static let protocolVersion = "2025-03-26"
    public static let serverName = "legado-ios"
    public static let serverTitle = "小浣熊阅读"

    private let provider: any LocalServerDataProvider

    public init(provider: any LocalServerDataProvider) {
        self.provider = provider
    }

    public struct HandleResult: Sendable {
        public let response: LocalHTTPResponse
        public let operation: String
        public let isWrite: Bool
        public let summary: String
    }

    public func handle(
        request: LocalHTTPRequest,
        configuration: LocalServerConfiguration
    ) async -> HandleResult {
        guard request.method == "POST" else {
            if request.method == "DELETE" {
                return HandleResult(response: .empty(statusCode: 204), operation: "mcp.close", isWrite: false, summary: "关闭 MCP 会话")
            }
            return HandleResult(
                response: .json(["error": "MCP Streamable HTTP 端点仅支持 POST /mcp"], statusCode: 405, headers: ["Allow": "POST, DELETE, OPTIONS"]),
                operation: "mcp.methodNotAllowed",
                isWrite: false,
                summary: "不支持的方法 \(request.method)"
            )
        }

        guard let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let method = payload["method"] as? String else {
            let err = jsonRPCError(id: nil, code: -32700, message: "无效的 JSON-RPC 请求体。")
            return HandleResult(response: .json(err, statusCode: 400), operation: "mcp.parseError", isWrite: false, summary: "JSON-RPC 解析失败")
        }

        let id = payload["id"]
        let params = (payload["params"] as? [String: Any]) ?? [:]

        // JSON-RPC notifications omit `id` and expect 202 Accepted with no body.
        if id == nil {
            return HandleResult(
                response: .empty(statusCode: 202),
                operation: "mcp.\(method)",
                isWrite: false,
                summary: "通知 \(method)"
            )
        }

        switch method {
        case "initialize":
            let clientVersion = (params["protocolVersion"] as? String) ?? Self.protocolVersion
            let negotiated = ["2025-03-26", "2024-11-05"].contains(clientVersion) ? clientVersion : Self.protocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false],
                    "resources": ["subscribe": false, "listChanged": false]
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "title": Self.serverTitle,
                    "version": "1.0.0"
                ]
            ]
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: result)),
                operation: "mcp.initialize",
                isWrite: false,
                summary: "初始化 MCP（\(negotiated)）"
            )

        case "ping":
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: [:])),
                operation: "mcp.ping",
                isWrite: false,
                summary: "Ping"
            )

        case "tools/list":
            let result: [String: Any] = ["tools": Self.toolDefinitions(allowWrite: configuration.allowWrite)]
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: result)),
                operation: "mcp.tools/list",
                isWrite: false,
                summary: "查询可用 MCP 工具"
            )

        case "tools/call":
            guard let name = params["name"] as? String, !name.isEmpty else {
                let err = jsonRPCError(id: id, code: -32602, message: "缺少工具名称 name。")
                return HandleResult(response: .json(err, statusCode: 200), operation: "mcp.tools/call", isWrite: false, summary: "缺少工具名")
            }
            let arguments = (params["arguments"] as? [String: Any]) ?? [:]
            return await executeTool(name: name, arguments: arguments, id: id, configuration: configuration)

        case "resources/list":
            let resources: [[String: Any]] = [
                [
                    "uri": "legado://bookshelf",
                    "name": "书架列表",
                    "description": "当前书架上的全部书籍与阅读进度",
                    "mimeType": "application/json"
                ],
                [
                    "uri": "legado://notes",
                    "name": "书签与划线笔记",
                    "description": "全部书签、正文划线与想法批注",
                    "mimeType": "application/json"
                ],
                [
                    "uri": "legado://stats",
                    "name": "阅读统计",
                    "description": "书籍阅读时长汇总与每日阅读记录",
                    "mimeType": "application/json"
                ]
            ]
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: ["resources": resources])),
                operation: "mcp.resources/list",
                isWrite: false,
                summary: "查询 MCP 资源列表"
            )

        case "resources/read":
            guard let uri = params["uri"] as? String else {
                let err = jsonRPCError(id: id, code: -32602, message: "缺少资源 URI。")
                return HandleResult(response: .json(err, statusCode: 200), operation: "mcp.resources/read", isWrite: false, summary: "缺少 URI")
            }
            return await readResource(uri: uri, id: id)

        default:
            let err = jsonRPCError(id: id, code: -32601, message: "不支持的 MCP 方法：\(method)")
            return HandleResult(response: .json(err, statusCode: 200), operation: "mcp.\(method)", isWrite: false, summary: "未知方法 \(method)")
        }
    }

    // MARK: - Tool Execution

    private static let writeTools: Set<String> = [
        "save_highlight_note",
        "update_book_remark",
        "save_replace_rule",
        "save_book_source",
        "debug_book_source"
    ]

    private func executeTool(
        name: String,
        arguments: [String: Any],
        id: Any?,
        configuration: LocalServerConfiguration
    ) async -> HandleResult {
        let isWrite = Self.writeTools.contains(name)
        if isWrite && !configuration.allowWrite {
            let result = toolTextResult(
                text: LocalServerError.writeDisabled.localizedDescription,
                isError: true
            )
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: result)),
                operation: "mcp:\(name)",
                isWrite: true,
                summary: "已拒绝写入（只读模式）"
            )
        }

        do {
            let payload: Any
            let summary: String
            switch name {
            case "list_bookshelf":
                let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let kindFilter = (arguments["kind"] as? String)?.lowercased() ?? "all"
                let limit = min(max((arguments["limit"] as? Int) ?? 100, 1), 500)
                let books = try await provider.loadBooks()
                let filtered = books.filter { book in
                    let matchesQuery = query.isEmpty
                        || book.name.localizedCaseInsensitiveContains(query)
                        || book.author.localizedCaseInsensitiveContains(query)
                        || (book.remark?.localizedCaseInsensitiveContains(query) == true)
                    let matchesKind: Bool
                    switch kindFilter {
                    case "local": matchesKind = book.origin == "local"
                    case "online": matchesKind = book.origin != "local"
                    case "comic": matchesKind = book.type == 2
                    case "audio": matchesKind = book.type == 1
                    default: matchesKind = true
                    }
                    return matchesQuery && matchesKind
                }
                let items = filtered.prefix(limit).map { Self.bookSummaryDictionary($0) }
                payload = ["total": filtered.count, "books": items]
                summary = "返回 \(items.count) 本书"

            case "get_book_chapters":
                let book = try await resolveBook(arguments: arguments)
                let offset = max((arguments["offset"] as? Int) ?? 0, 0)
                let limit = min(max((arguments["limit"] as? Int) ?? 100, 1), 500)
                let chapters = try await provider.loadChapters(book: book)
                let slice = chapters.dropFirst(offset).prefix(limit).map { ch -> [String: Any] in
                    [
                        "index": ch.index,
                        "title": ch.title,
                        "url": ch.url,
                        "isVolume": ch.isVolume
                    ]
                }
                payload = [
                    "bookUrl": book.bookUrl,
                    "bookName": book.name,
                    "totalChapters": chapters.count,
                    "offset": offset,
                    "chapters": slice
                ]
                summary = "《\(book.name)》目录 \(slice.count)/\(chapters.count)"

            case "read_chapter":
                let book = try await resolveBook(arguments: arguments)
                let chapters = try await provider.loadChapters(book: book)
                let index = (arguments["chapterIndex"] as? Int) ?? book.durChapterIndex
                guard chapters.indices.contains(index) else {
                    throw LocalServerError.notFound("章节序号 \(index) 超出目录范围（共 \(chapters.count) 章）。")
                }
                let chapter = chapters[index]
                let fullContent = try await provider.readChapterContent(book: book, chapter: chapter)
                let charOffset = max((arguments["charOffset"] as? Int) ?? 0, 0)
                let maxChars = min(max((arguments["maxChars"] as? Int) ?? 8_000, 200), 30_000)
                let excerpt = Self.sliceString(fullContent, offset: charOffset, limit: maxChars)
                payload = [
                    "bookUrl": book.bookUrl,
                    "bookName": book.name,
                    "chapterIndex": chapter.index,
                    "chapterTitle": chapter.title,
                    "totalChars": fullContent.count,
                    "charOffset": charOffset,
                    "hasMore": charOffset + excerpt.count < fullContent.count,
                    "content": excerpt
                ]
                summary = "读取《\(book.name)》第 \(index + 1) 章"

            case "search_library_passages":
                guard let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
                    throw LocalServerError.badRequest("请提供搜索关键词 query。")
                }
                let bookURL = arguments["bookUrl"] as? String
                let limit = min(max((arguments["limit"] as? Int) ?? 30, 1), 100)
                let hits = try await provider.searchPassages(query: query, bookURL: bookURL, limit: limit)
                payload = [
                    "query": query,
                    "count": hits.count,
                    "hits": hits.map {
                        [
                            "bookUrl": $0.bookUrl,
                            "bookName": $0.bookName,
                            "chapterIndex": $0.chapterIndex,
                            "chapterTitle": $0.chapterTitle,
                            "position": $0.position,
                            "excerpt": $0.excerpt
                        ]
                    }
                ]
                summary = "检索「\(query)」命中 \(hits.count) 处"

            case "list_notes":
                let query = arguments["query"] as? String
                let bookName = arguments["bookName"] as? String
                let limit = min(max((arguments["limit"] as? Int) ?? 100, 1), 500)
                let notes = try await provider.loadBookmarks(query: query, bookName: bookName)
                let items = notes.prefix(limit).map { bm -> [String: Any] in
                    [
                        "time": bm.time,
                        "bookName": bm.bookName,
                        "bookAuthor": bm.bookAuthor,
                        "chapterIndex": bm.chapterIndex,
                        "chapterName": bm.chapterName,
                        "quote": bm.bookText,
                        "note": bm.content,
                        "color": bm.highlightColor?.rawValue ?? ""
                    ]
                }
                payload = ["total": notes.count, "notes": items]
                summary = "返回 \(items.count) 条书签/笔记"

            case "get_reading_stats":
                let records = try await provider.loadReadRecords()
                let service = ReadingActivityService()
                let summaries = service.summaries(records)
                let totalMs = summaries.reduce(Int64(0)) { $0 + $1.readTime }
                payload = [
                    "totalReadMinutes": totalMs / 60_000,
                    "bookCount": summaries.count,
                    "books": summaries.prefix(50).map {
                        [
                            "bookName": $0.bookName,
                            "readMinutes": $0.readTime / 60_000,
                            "lastRead": $0.lastRead
                        ]
                    }
                ]
                summary = "阅读统计（\(summaries.count) 本）"

            case "list_book_sources":
                let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let enabledOnly = (arguments["enabledOnly"] as? Bool) ?? false
                let limit = min(max((arguments["limit"] as? Int) ?? 100, 1), 500)
                let sources = try await provider.loadBookSources()
                let filtered = sources.filter { source in
                    (!enabledOnly || source.enabled)
                        && (query.isEmpty
                            || source.bookSourceName.localizedCaseInsensitiveContains(query)
                            || source.bookSourceUrl.localizedCaseInsensitiveContains(query)
                            || (source.bookSourceGroup?.localizedCaseInsensitiveContains(query) == true))
                }
                let items = filtered.prefix(limit).map { source -> [String: Any] in
                    [
                        "bookSourceUrl": source.bookSourceUrl,
                        "bookSourceName": source.bookSourceName,
                        "bookSourceGroup": source.bookSourceGroup ?? "",
                        "bookSourceType": source.bookSourceType,
                        "enabled": source.enabled,
                        "respondTime": source.respondTime
                    ]
                }
                payload = ["total": filtered.count, "sources": items]
                summary = "返回 \(items.count) 个书源"

            case "list_replace_rules":
                let rules = try await provider.loadReplaceRules()
                let items = rules.prefix(200).map { rule -> [String: Any] in
                    [
                        "id": rule.id,
                        "name": rule.name,
                        "group": rule.group ?? "",
                        "pattern": rule.pattern,
                        "replacement": rule.replacement,
                        "scope": rule.scope ?? "",
                        "isRegex": rule.isRegex,
                        "isEnabled": rule.isEnabled
                    ]
                }
                payload = ["total": rules.count, "rules": items]
                summary = "返回 \(items.count) 条净化规则"

            case "test_replace_rule":
                guard let pattern = arguments["pattern"] as? String, !pattern.isEmpty,
                      let sample = arguments["text"] as? String else {
                    throw LocalServerError.badRequest("请提供 pattern 与待测试文本 text。")
                }
                var rule = ReplaceRule(id: 0, name: "MCP 测试", pattern: pattern, replacement: (arguments["replacement"] as? String) ?? "")
                rule.isRegex = (arguments["isRegex"] as? Bool) ?? true
                let bookName = (arguments["bookName"] as? String) ?? ""
                let result = try ReplaceRuleTester().test(rule: rule, title: "", content: sample, bookName: bookName, sourceURL: "")
                payload = [
                    "resultText": result.report.content,
                    "changed": result.report.content != sample,
                    "elapsedMilliseconds": result.elapsedMilliseconds,
                    "diagnostics": result.report.diagnostics.map(\.message)
                ]
                summary = "测试替换规则"

            case "save_highlight_note":
                let book = try await resolveBook(arguments: arguments)
                let chapters = try await provider.loadChapters(book: book)
                let index = (arguments["chapterIndex"] as? Int) ?? book.durChapterIndex
                let chapter = chapters.indices.contains(index)
                    ? chapters[index]
                    : BookChapter(url: book.bookUrl, title: book.durChapterTitle ?? book.name, bookUrl: book.bookUrl, index: index)
                let quote = (arguments["quote"] as? String) ?? ""
                let note = (arguments["note"] as? String) ?? ""
                guard !quote.isEmpty || !note.isEmpty else {
                    throw LocalServerError.badRequest("quote 与 note 至少填写一项。")
                }
                let saved = try await provider.saveHighlightNote(book: book, chapter: chapter, quote: quote, note: note)
                payload = ["saved": true, "time": saved.time, "bookName": saved.bookName, "chapterName": saved.chapterName]
                summary = "写入《\(book.name)》笔记"

            case "update_book_remark":
                let book = try await resolveBook(arguments: arguments)
                let remark = (arguments["remark"] as? String) ?? ""
                try await provider.updateBookRemark(bookURL: book.bookUrl, remark: remark)
                payload = ["saved": true, "bookUrl": book.bookUrl, "bookName": book.name]
                summary = "更新《\(book.name)》备注"

            case "save_replace_rule":
                guard let pattern = arguments["pattern"] as? String, !pattern.isEmpty else {
                    throw LocalServerError.badRequest("请提供匹配规则 pattern。")
                }
                let name = (arguments["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var rule = ReplaceRule(
                    id: Int64(Date().timeIntervalSince1970 * 1_000),
                    name: (name?.isEmpty == false ? name! : "MCP 规则「\(pattern.prefix(12))」"),
                    pattern: pattern,
                    replacement: (arguments["replacement"] as? String) ?? ""
                )
                rule.isRegex = (arguments["isRegex"] as? Bool) ?? true
                rule.scope = arguments["scope"] as? String
                rule.group = (arguments["group"] as? String) ?? "MCP"
                try ReplaceRuleValidator.validate(rule)
                let count = try await provider.saveReplaceRules([rule])
                payload = ["savedCount": count, "name": rule.name]
                summary = "保存净化规则「\(rule.name)」"

            case "save_book_source":
                guard let rawJSON = arguments["sourceJson"] as? String, !rawJSON.isEmpty else {
                    throw LocalServerError.badRequest("请提供书源 JSON 字符串 sourceJson。")
                }
                let report = try BookSourceImporter().inspect(Data(rawJSON.utf8))
                guard !report.sources.isEmpty else {
                    let reason = report.rejected.first?.issues.first?.message ?? "未解析出有效书源。"
                    throw LocalServerError.badRequest(reason)
                }
                let saved = try await provider.saveBookSources(report.sources)
                payload = ["savedCount": saved, "rejectedCount": report.rejected.count]
                summary = "导入 \(saved) 个书源"

            case "debug_book_source":
                guard let sourceURL = arguments["sourceUrl"] as? String, !sourceURL.isEmpty,
                      let keyword = arguments["keyword"] as? String, !keyword.isEmpty else {
                    throw LocalServerError.badRequest("请提供书源地址 sourceUrl 和测试关键词 keyword。")
                }
                let debugReport = try await provider.debugBookSource(url: sourceURL, keyword: keyword)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let reportData = try encoder.encode(debugReport)
                payload = (try? JSONSerialization.jsonObject(with: reportData)) ?? [:]
                summary = "调试书源 \(sourceURL)"

            default:
                let err = jsonRPCError(id: id, code: -32601, message: "未知工具：\(name)")
                return HandleResult(response: .json(err, statusCode: 200), operation: "mcp:\(name)", isWrite: isWrite, summary: "未知工具")
            }

            let text = Self.stringifyJSON(payload)
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: toolTextResult(text: text, isError: false))),
                operation: "mcp:\(name)",
                isWrite: isWrite,
                summary: summary
            )
        } catch {
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: toolTextResult(text: error.localizedDescription, isError: true))),
                operation: "mcp:\(name)",
                isWrite: isWrite,
                summary: "失败：\(error.localizedDescription)"
            )
        }
    }

    private func readResource(uri: String, id: Any?) async -> HandleResult {
        do {
            let text: String
            switch uri {
            case "legado://bookshelf":
                let books = try await provider.loadBooks()
                text = Self.stringifyJSON(books.map { Self.bookSummaryDictionary($0) })
            case "legado://notes":
                let notes = try await provider.loadBookmarks(query: nil, bookName: nil)
                let encoded = try JSONEncoder().encode(notes)
                text = String(decoding: encoded, as: UTF8.self)
            case "legado://stats":
                let records = try await provider.loadReadRecords()
                let summaries = ReadingActivityService().summaries(records).map {
                    [
                        "bookName": $0.bookName,
                        "readTime": $0.readTime,
                        "readMinutes": $0.readTime / 60_000,
                        "lastRead": $0.lastRead
                    ] as [String: Any]
                }
                text = Self.stringifyJSON(summaries)
            default:
                let err = jsonRPCError(id: id, code: -32002, message: "找不到资源：\(uri)")
                return HandleResult(response: .json(err, statusCode: 200), operation: "mcp.resources/read", isWrite: false, summary: "未知资源 \(uri)")
            }
            let result: [String: Any] = [
                "contents": [
                    ["uri": uri, "mimeType": "application/json", "text": text]
                ]
            ]
            return HandleResult(
                response: .json(jsonRPCResult(id: id, result: result)),
                operation: "mcp.resources/read",
                isWrite: false,
                summary: "读取资源 \(uri)"
            )
        } catch {
            let err = jsonRPCError(id: id, code: -32603, message: error.localizedDescription)
            return HandleResult(response: .json(err, statusCode: 200), operation: "mcp.resources/read", isWrite: false, summary: error.localizedDescription)
        }
    }

    private func resolveBook(arguments: [String: Any]) async throws -> Book {
        let books = try await provider.loadBooks()
        if let bookURL = arguments["bookUrl"] as? String, !bookURL.isEmpty,
           let matched = books.first(where: { $0.bookUrl == bookURL }) {
            return matched
        }
        if let name = arguments["bookName"] as? String, !name.isEmpty {
            if let exact = books.first(where: { $0.name == name }) { return exact }
            if let fuzzy = books.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) { return fuzzy }
        }
        throw LocalServerError.notFound("书架中找不到指定的书籍，请先调用 list_bookshelf 获取 bookUrl。")
    }

    private static func bookSummaryDictionary(_ book: Book) -> [String: Any] {
        [
            "bookUrl": book.bookUrl,
            "name": book.name,
            "author": book.author,
            "origin": book.origin,
            "originName": book.originName,
            "type": book.type,
            "totalChapterNum": book.totalChapterNum,
            "durChapterIndex": book.durChapterIndex,
            "durChapterTitle": book.durChapterTitle ?? "",
            "latestChapterTitle": book.latestChapterTitle ?? "",
            "remark": book.remark ?? ""
        ]
    }

    private static func sliceString(_ text: String, offset: Int, limit: Int) -> String {
        guard offset < text.count else { return "" }
        let start = text.index(text.startIndex, offsetBy: offset)
        let end = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end])
    }

    private static func stringifyJSON(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func jsonRPCResult(id: Any?, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]
    }

    private func jsonRPCError(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    private func toolTextResult(text: String, isError: Bool) -> [String: Any] {
        [
            "content": [["type": "text", "text": text]],
            "isError": isError
        ]
    }

    static func toolDefinitions(allowWrite: Bool) -> [[String: Any]] {
        func tool(
            name: String,
            description: String,
            properties: [String: Any],
            required: [String] = [],
            readOnly: Bool
        ) -> [String: Any] {
            [
                "name": name,
                "description": readOnly || allowWrite ? description : "\(description)（需在 App 开启「允许外部写入」）",
                "inputSchema": [
                    "type": "object",
                    "properties": properties,
                    "required": required
                ],
                "annotations": [
                    "readOnlyHint": readOnly,
                    "destructiveHint": false
                ]
            ]
        }

        return [
            tool(
                name: "list_bookshelf",
                description: "列出小浣熊阅读书架中的书籍、作者、阅读进度与备注。",
                properties: [
                    "query": ["type": "string", "description": "按书名、作者或备注筛选"],
                    "kind": ["type": "string", "enum": ["all", "local", "online", "comic", "audio"]],
                    "limit": ["type": "integer", "description": "返回上限（默认 100）"]
                ],
                readOnly: true
            ),
            tool(
                name: "get_book_chapters",
                description: "分页获取指定书籍的章节目录。",
                properties: [
                    "bookUrl": ["type": "string", "description": "书籍 bookUrl"],
                    "bookName": ["type": "string", "description": "书名（未传 bookUrl 时匹配）"],
                    "offset": ["type": "integer", "description": "起始章节偏移"],
                    "limit": ["type": "integer", "description": "返回章节数（默认 100）"]
                ],
                readOnly: true
            ),
            tool(
                name: "read_chapter",
                description: "读取指定书籍某一章的正文内容（默认当前阅读章，支持字符切片）。",
                properties: [
                    "bookUrl": ["type": "string"],
                    "bookName": ["type": "string"],
                    "chapterIndex": ["type": "integer", "description": "0-based 章节索引，留空读取当前章"],
                    "charOffset": ["type": "integer", "description": "起始字符偏移"],
                    "maxChars": ["type": "integer", "description": "单次最大返回字符数（默认 8000）"]
                ],
                readOnly: true
            ),
            tool(
                name: "search_library_passages",
                description: "在已缓存章节和本地书中全文检索关键词。",
                properties: [
                    "query": ["type": "string", "description": "检索关键词"],
                    "bookUrl": ["type": "string", "description": "可选，限定单本书检索"],
                    "limit": ["type": "integer", "description": "命中条数上限（默认 30）"]
                ],
                required: ["query"],
                readOnly: true
            ),
            tool(
                name: "list_notes",
                description: "查询阅读器中的书签、正文划线与批注想法。",
                properties: [
                    "query": ["type": "string", "description": "关键词筛选"],
                    "bookName": ["type": "string", "description": "按书名筛选"],
                    "limit": ["type": "integer"]
                ],
                readOnly: true
            ),
            tool(
                name: "get_reading_stats",
                description: "获取各本书的阅读总时长与最近阅读时间统计。",
                properties: [:],
                readOnly: true
            ),
            tool(
                name: "list_book_sources",
                description: "列出已导入的 Legado 书源摘要（不暴露 Cookie 等敏感凭据）。",
                properties: [
                    "query": ["type": "string"],
                    "enabledOnly": ["type": "boolean"],
                    "limit": ["type": "integer"]
                ],
                readOnly: true
            ),
            tool(
                name: "list_replace_rules",
                description: "列出已保存的文本替换与净化规则。",
                properties: [:],
                readOnly: true
            ),
            tool(
                name: "test_replace_rule",
                description: "使用本地净化引擎测试一条正则/文本替换规则在示例文本上的效果。",
                properties: [
                    "pattern": ["type": "string", "description": "匹配表达式"],
                    "replacement": ["type": "string", "description": "替换文本（留空即删除）"],
                    "isRegex": ["type": "boolean", "description": "是否为正则（默认 true）"],
                    "text": ["type": "string", "description": "测试正文"],
                    "bookName": ["type": "string"]
                ],
                required: ["pattern", "text"],
                readOnly: true
            ),
            tool(
                name: "save_highlight_note",
                description: "向指定书籍章节写入一条书摘或读书笔记。",
                properties: [
                    "bookUrl": ["type": "string"],
                    "bookName": ["type": "string"],
                    "chapterIndex": ["type": "integer"],
                    "quote": ["type": "string", "description": "摘录原文"],
                    "note": ["type": "string", "description": "想法批注"]
                ],
                readOnly: false
            ),
            tool(
                name: "update_book_remark",
                description: "更新书架中某本书的书籍备注。",
                properties: [
                    "bookUrl": ["type": "string"],
                    "bookName": ["type": "string"],
                    "remark": ["type": "string"]
                ],
                required: ["remark"],
                readOnly: false
            ),
            tool(
                name: "save_replace_rule",
                description: "新增或保存一条文本替换净化规则。",
                properties: [
                    "name": ["type": "string"],
                    "pattern": ["type": "string"],
                    "replacement": ["type": "string"],
                    "isRegex": ["type": "boolean"],
                    "scope": ["type": "string", "description": "留空全局生效，或填写书名"],
                    "group": ["type": "string"]
                ],
                required: ["pattern"],
                readOnly: false
            ),
            tool(
                name: "save_book_source",
                description: "导入或更新 Legado 格式书源 JSON（支持单个对象或数组）。",
                properties: [
                    "sourceJson": ["type": "string", "description": "合法的 Legado 书源 JSON"]
                ],
                required: ["sourceJson"],
                readOnly: false
            ),
            tool(
                name: "debug_book_source",
                description: "在设备端实时调试指定书源的搜索/详情/目录/正文全链路并返回诊断日志。",
                properties: [
                    "sourceUrl": ["type": "string", "description": "书源 bookSourceUrl"],
                    "keyword": ["type": "string", "description": "搜索关键词或书籍网址"]
                ],
                required: ["sourceUrl", "keyword"],
                readOnly: false
            )
        ]
    }
}
