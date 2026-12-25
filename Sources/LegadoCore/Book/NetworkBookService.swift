import Foundation

protocol BookUpdateJavaScriptRefreshing: Sendable {
    func refreshBook(_ book: Book, research: Bool) throws -> Book
}

private struct BookUpdatePreparationError: LocalizedError {
    var diagnostics: [RuleDiagnostic]
    var errorDescription: String? { diagnostics.map(\.message).joined(separator: "\n") }
}

public struct BookDetailReport: Sendable {
    public var book: Book
    public var diagnostics: [RuleDiagnostic]

    public init(book: Book, diagnostics: [RuleDiagnostic] = []) {
        self.book = book
        self.diagnostics = diagnostics
    }
}

/// JavaScript native methods are synchronous. Run their async I/O on detached
/// tasks, and wake the JS worker immediately when its owning update is cancelled.
private final class BookUpdateScriptOperations: JavaScriptNetworkLoading, BookUpdateJavaScriptRefreshing, @unchecked Sendable {
    private let transport: any HTTPTransport
    private let refresh: @Sendable (Book, Bool) async throws -> Book
    private let lock = NSLock()
    private var cancelled = false
    private var cancellations: [UUID: @Sendable () -> Void] = [:]

    init(transport: any HTTPTransport, refresh: @escaping @Sendable (Book, Bool) async throws -> Book) {
        self.transport = transport
        self.refresh = refresh
    }

    func load(_ request: URLRequest) throws -> HTTPResponse {
        try wait(timeout: max(request.timeoutInterval, 1) + 1) { [transport] in
            try await transport.data(for: request)
        }
    }

    func refreshBook(_ book: Book, research: Bool) throws -> Book {
        try wait(timeout: 1_800) { [refresh] in try await refresh(book, research) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let pending = Array(cancellations.values)
        lock.unlock()
        pending.forEach { $0() }
    }

    private func wait<Value: Sendable>(
        timeout: TimeInterval,
        operation: @escaping @Sendable () async throws -> Value
    ) throws -> Value {
        let result = BookUpdateBlockingResult<Value>()
        let task = Task.detached {
            do { result.complete(.success(try await operation())) }
            catch { result.complete(.failure(error)) }
        }
        let cancel: @Sendable () -> Void = { task.cancel(); result.complete(.failure(CancellationError())) }
        let id = UUID()
        lock.lock()
        let wasCancelled = cancelled
        if !wasCancelled { cancellations[id] = cancel }
        lock.unlock()
        defer {
            lock.lock()
            cancellations[id] = nil
            lock.unlock()
        }
        if wasCancelled { cancel() }
        guard result.semaphore.wait(timeout: .now() + timeout) == .success else {
            cancel()
            throw URLError(.timedOut)
        }
        return try result.value().get()
    }
}

private final class BookUpdateBlockingResult<Value: Sendable>: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: Result<Value, Error>?

    func complete(_ value: Result<Value, Error>) {
        lock.lock()
        guard stored == nil else { lock.unlock(); return }
        stored = value
        lock.unlock()
        semaphore.signal()
    }

    func value() -> Result<Value, Error> {
        lock.lock()
        defer { lock.unlock() }
        return stored ?? .failure(CancellationError())
    }
}

public struct ChapterListReport: Sendable {
    public var chapters: [BookChapter]
    public var diagnostics: [RuleDiagnostic]
    public var pagesVisited: Int

    public init(chapters: [BookChapter], diagnostics: [RuleDiagnostic] = [], pagesVisited: Int = 0) {
        self.chapters = chapters
        self.diagnostics = diagnostics
        self.pagesVisited = pagesVisited
    }
}

public struct ChapterContentReport: Sendable {
    public var title: String?
    public var content: String
    public var supplementalContent: String?
    public var lyric: String?
    public var diagnostics: [RuleDiagnostic]
    public var pagesVisited: Int

    public init(
        title: String? = nil,
        content: String = "",
        supplementalContent: String? = nil,
        lyric: String? = nil,
        diagnostics: [RuleDiagnostic] = [],
        pagesVisited: Int = 0
    ) {
        self.title = title
        self.content = content
        self.supplementalContent = supplementalContent
        self.lyric = lyric
        self.diagnostics = diagnostics
        self.pagesVisited = pagesVisited
    }
}

public struct ChapterComment: Identifiable, Hashable, Sendable {
    public let id: String
    public let content: String
    public let author: String?
    public let avatarURL: URL?
    public let postedAt: String?

    public init(id: String, content: String, author: String? = nil, avatarURL: URL? = nil, postedAt: String? = nil) {
        self.id = id
        self.content = content
        self.author = author
        self.avatarURL = avatarURL
        self.postedAt = postedAt
    }
}

public struct ChapterCommentPage: Sendable {
    public let comments: [ChapterComment]
    public let nextPageURL: URL?

    public init(comments: [ChapterComment], nextPageURL: URL? = nil) {
        self.comments = comments
        self.nextPageURL = nextPageURL
    }
}

public struct NetworkBookService: Sendable {
    private let transport: any HTTPTransport
    private let urlBuilder: LegadoURLBuilder
    private let engine: RuleEngine
    private let networkPolicy: SourceNetworkPolicy
    private let webViewExecutor: (any SourceWebViewRequestExecuting)?
    private let snapshotRecorder: (any DifferentialSnapshotRecording)?

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        urlBuilder: LegadoURLBuilder = .init(),
        engine: RuleEngine = .init(),
        networkPolicy: SourceNetworkPolicy = .shared,
        webViewExecutor: (any SourceWebViewRequestExecuting)? = nil,
        snapshotRecorder: (any DifferentialSnapshotRecording)? = nil
    ) {
        self.transport = transport
        self.urlBuilder = urlBuilder
        self.engine = engine
        self.networkPolicy = networkPolicy
        self.webViewExecutor = webViewExecutor
        self.snapshotRecorder = snapshotRecorder
    }

    public func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport {
        var book = Book(
            bookUrl: searchBook.bookURL,
            name: searchBook.name,
            author: searchBook.author,
            origin: source.bookSourceUrl
        )
        book.originName = source.bookSourceName
        book.type = searchBook.type
        book.kind = searchBook.kind
        book.coverUrl = searchBook.coverURL
        book.intro = BookIntroContent.clean(searchBook.intro)
        book.wordCount = searchBook.wordCount
        book.latestChapterTitle = searchBook.latestChapterTitle
        book.tocUrl = searchBook.tocURL
        book.originOrder = searchBook.originOrder
        book.variable = encodeVariables(searchBook.variables)

        guard source.ruleBookInfo != nil else {
            return .init(book: book, diagnostics: [diagnostic(
                code: "detail.configuration", message: "书源缺少详情规则", rule: searchBook.bookURL
            )])
        }
        do {
            let response = try await request(
                searchBook.bookURL, source: source, stage: .detail,
                context: .init(variables: searchBook.variables, source: source, book: book)
            )
            return await analyzeDetail(response: response, book: book, source: source)
        } catch {
            return .init(book: book, diagnostics: [diagnostic(error, stage: "detail", rule: searchBook.bookURL)])
        }
    }

    /// Parse an already fetched page so search/explore redirects use the same
    /// detail rules without issuing a second request or losing request state.
    func analyzeDetail(
        response: HTTPResponse,
        book initialBook: Book,
        source: BookSource,
        context: RuleExecutionContext = .init(),
        predecoded: (text: String, json: JSONValue?)? = nil,
        requireName: Bool = false
    ) async -> BookDetailReport {
        var book = initialBook
        guard let rules = source.ruleBookInfo else {
            return .init(book: book, diagnostics: [diagnostic(
                code: "detail.configuration", message: "书源缺少详情规则", rule: book.bookUrl
            )])
        }
        var document = if let predecoded {
            PageDocument(text: predecoded.text, json: predecoded.json, baseURL: response.finalURL.absoluteString)
        } else {
            PageDocument(response: response)
        }
        var diagnostics: [RuleDiagnostic] = []
        var execution = context
        execution.variables = decodeVariables(book.variable).merging(response.requestVariables) { _, value in value }
            .merging(context.variables) { _, value in value }
        execution.baseURL = response.finalURL.absoluteString
        execution.source = source
        execution.book = book
        if let initialRule = nonempty(rules.`init`) {
            let initial = await evaluate(initialRule, in: document, listMode: true, context: execution)
            diagnostics += initial.diagnostics
            execution.variables = initial.variables
            if let first = initial.values.first {
                document = .init(value: first, baseURL: document.baseURL, isFragment: true)
            }
        }

        // Android treats canReName as an opt-in marker, not a boolean rule.
        // Each field is published before the next rule executes, in Android order.
        let canRename = nonempty(rules.canReName) != nil
        let name = await evaluate(rules.name, in: document, context: execution)
        execution.variables = name.variables
        if canRename || book.name.isEmpty { book.name = nonempty(name.joinedString) ?? book.name }
        if requireName, book.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .init(book: book, diagnostics: diagnostics + name.diagnostics)
        }
        execution.book = book
        let author = await evaluate(rules.author, in: document, context: execution)
        execution.variables = author.variables
        if canRename || book.author.isEmpty { book.author = nonempty(author.joinedString) ?? book.author }
        execution.book = book
        let kind = await evaluate(rules.kind, in: document, context: execution)
        execution.variables = kind.variables
        book.kind = nonempty(kind.strings.filter { !$0.isEmpty }.joined(separator: ",")) ?? book.kind
        execution.book = book
        let wordCount = await evaluate(rules.wordCount, in: document, context: execution)
        execution.variables = wordCount.variables
        book.wordCount = nonempty(wordCount.joinedString) ?? book.wordCount
        execution.book = book
        let lastChapter = await evaluate(rules.lastChapter, in: document, context: execution)
        execution.variables = lastChapter.variables
        book.latestChapterTitle = nonempty(lastChapter.joinedString) ?? book.latestChapterTitle
        execution.book = book
        let intro = await evaluate(rules.intro, in: document, context: execution)
        execution.variables = intro.variables
        book.intro = BookIntroContent.clean(intro.joinedString) ?? book.intro
        execution.book = book
        let cover = await evaluate(rules.coverUrl, in: document, context: execution)
        execution.variables = cover.variables
        if let value = nonempty(cover.joinedString) { book.coverUrl = resolve(value, against: response.finalURL) }
        execution.book = book
        let toc = await evaluate(rules.tocUrl, in: document, context: execution)
        execution.variables = toc.variables
        let tocValue = document.isHTML ? toc.leadingString : toc.joinedString
        let samePageRequest: String? = book.bookUrl.range(of: #",\s*(?=\{)"#, options: .regularExpression).flatMap { range in
            let requestURL = URL(string: String(book.bookUrl[..<range.lowerBound]))
            return requestURL == response.finalURL ? book.bookUrl : nil
        }
        book.tocUrl = nonempty(tocValue).map { resolve($0, against: response.finalURL) }
            ?? nonempty(book.tocUrl)
            ?? samePageRequest
            ?? response.finalURL.absoluteString
        book.variable = encodeVariables(execution.variables)
        diagnostics += [name, author, kind, wordCount, lastChapter, intro, cover, toc].flatMap(\.diagnostics)
        return .init(book: book, diagnostics: diagnostics)
    }

    func analyzeSearchDetail(
        response: HTTPResponse,
        bookURL: String,
        source: BookSource,
        context: RuleExecutionContext,
        predecoded: (text: String, json: JSONValue?)? = nil
    ) async -> SourceSearchOutcome {
        // An empty list with no detail rules is a legitimate no-result page.
        guard source.ruleBookInfo != nil else { return .init(sourceID: source.id, books: [], diagnostics: []) }
        var seed = Book(bookUrl: bookURL, name: "", origin: source.id)
        seed.originName = source.bookSourceName
        seed.type = source.bookSourceType
        seed.originOrder = source.customOrder
        let detail = await analyzeDetail(
            response: response,
            book: seed,
            source: source,
            context: context,
            predecoded: predecoded,
            requireName: true
        )
        let book = detail.book
        guard !book.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .init(sourceID: source.id, books: [], diagnostics: detail.diagnostics)
        }
        var found = SearchBook(bookURL: book.bookUrl, origin: book.origin, originName: book.originName,
                               type: book.type, name: book.name, author: book.author)
        found.kind = book.kind
        found.coverURL = book.coverUrl
        found.intro = book.intro
        found.wordCount = book.wordCount
        found.latestChapterTitle = book.latestChapterTitle
        found.tocURL = book.tocUrl
        found.originOrder = book.originOrder
        found.variable = book.variable
        return .init(sourceID: source.id, books: [found], diagnostics: detail.diagnostics)
    }

    public func prepareUpdate(
        book: Book, source: BookSource, runPreUpdateScript: Bool = true, isFromBookInfo: Bool = false
    ) async -> BookDetailReport {
        do {
            try Task.checkCancellation()
            // Shelf refresh fills a missing TOC from details, and does not run
            // preUpdateJs a second time on that freshly obtained detail page.
            if !isFromBookInfo, nonempty(book.tocUrl) == nil {
                return try await refreshBookDetails(book: book, source: source, canRename: true)
            }
            guard runPreUpdateScript, let script = nonempty(source.ruleToc?.preUpdateJs) else {
                return .init(book: book)
            }
            let operations = BookUpdateScriptOperations(transport: transport) { current, research in
                try Task.checkCancellation()
                if isFromBookInfo && !research { return current }
                var updated = current
                if research {
                    let searcher = BookSearchService(transport: transport, urlBuilder: urlBuilder, engine: engine,
                                                    networkPolicy: networkPolicy, webViewExecutor: webViewExecutor)
                    let found = await searcher.search(keyword: current.name, page: 1, source: source)
                    try Task.checkCancellation()
                    guard let match = found.books.first(where: { $0.name == current.name && $0.author == current.author }) else {
                        throw RuleEngineError.invalidInput(rule: script, expected: "未搜索到 \(current.name)(\(current.author)) 书籍")
                    }
                    updated.bookUrl = match.bookURL
                    updated.variable = encodeVariables(decodeVariables(current.variable).merging(match.variables) { _, value in value })
                }
                return try await refreshBookDetails(book: updated, source: source, canRename: false).book
            }
            let updated = try await withTaskCancellationHandler {
                try await JavaScriptRuleEvaluator(networkLoader: operations).evaluateBookUpdateAsync(
                    script: script, book: book, source: source, refresher: operations
                )
            } onCancel: { operations.cancel() }
            try Task.checkCancellation()
            guard nonempty(updated.bookUrl) != nil else {
                throw RuleEngineError.invalidInput(rule: script, expected: "更新前脚本返回了空书籍地址")
            }
            return .init(book: updated)
        } catch is CancellationError {
            return .init(book: book, diagnostics: [diagnostic(code: "toc.cancelled", message: "目录更新准备已取消", rule: book.bookUrl)])
        } catch let error as BookUpdatePreparationError {
            if Task.isCancelled {
                return .init(book: book, diagnostics: [diagnostic(code: "toc.cancelled", message: "目录更新准备已取消", rule: book.bookUrl)])
            }
            return .init(book: book, diagnostics: error.diagnostics)
        } catch {
            if Task.isCancelled {
                return .init(book: book, diagnostics: [diagnostic(code: "toc.cancelled", message: "目录更新准备已取消", rule: book.bookUrl)])
            }
            return .init(book: book, diagnostics: [diagnostic(code: "toc.pre_update", message: error.localizedDescription,
                                                            rule: source.ruleToc?.preUpdateJs ?? book.bookUrl)])
        }
    }

    private func refreshBookDetails(book: Book, source: BookSource, canRename: Bool) async throws -> BookDetailReport {
        try Task.checkCancellation()
        guard source.ruleBookInfo != nil else {
            var updated = book
            if nonempty(updated.tocUrl) == nil { updated.tocUrl = updated.bookUrl }
            return .init(book: updated)
        }
        let response = try await request(book.bookUrl, source: source, stage: .detail,
                                         context: .init(variables: decodeVariables(book.variable), source: source, book: book))
        try Task.checkCancellation()
        var effectiveSource = source
        if !canRename { effectiveSource.ruleBookInfo?.canReName = nil }
        // An explicit refresh must replace a rotating TOC address, even when
        // the new detail rule falls back to the detail page itself.
        var initial = book
        initial.tocUrl = ""
        let report = await analyzeDetail(response: response, book: initial, source: effectiveSource)
        try Task.checkCancellation()
        if report.diagnostics.contains(where: { $0.severity == .error }) {
            throw BookUpdatePreparationError(diagnostics: report.diagnostics)
        }
        return report
    }

    public func loadChapters(
        book: Book,
        source: BookSource,
        maxPages: Int = 20
    ) async -> ChapterListReport {
        guard let rules = source.ruleToc,
              var listRule = nonempty(rules.chapterList) else {
            return .init(chapters: [], diagnostics: [diagnostic(
                code: "toc.configuration",
                message: "书源缺少目录列表规则",
                rule: book.tocUrl
            )])
        }
        let reverse = listRule.hasPrefix("-")
        if listRule.hasPrefix("-") || listRule.hasPrefix("+") { listRule.removeFirst() }
        let directAudio = source.bookSourceType == 1 && nonempty(source.ruleContent?.content) == nil
        let firstURL = nonempty(book.tocUrl) ?? book.bookUrl
        var queue = [firstURL]
        var visited = Set<String>()
        var requested = Set<String>()
        var chapters: [BookChapter] = []
        var diagnostics: [RuleDiagnostic] = []
        var sharedContext = RuleExecutionContext(
            variables: decodeVariables(book.variable),
            source: source,
            book: book
        )

        while let pageURL = queue.first, visited.count < max(maxPages, 1) {
            queue.removeFirst()
            guard requested.insert(pageURL).inserted else { continue }
            do {
                let response = try await request(
                    pageURL,
                    source: source,
                    stage: .toc,
                    baseURL: URL(string: book.bookUrl),
                    context: .init(variables: sharedContext.variables, source: source, book: book)
                )
                let canonicalURL = response.finalURL.absoluteString
                guard visited.insert(pageIdentity(pageURL, finalURL: canonicalURL)).inserted else { continue }
                let document = PageDocument(response: response)
                var pageContext = sharedContext
                pageContext.variables.merge(response.requestVariables) { _, requestValue in requestValue }
                pageContext.baseURL = document.baseURL
                let list = await evaluate(listRule, in: document, listMode: true, context: pageContext)
                diagnostics += list.diagnostics
                pageContext.variables = list.variables
                let items = list.listItems(rule: listRule)
                if !items.isEmpty {
                    let cancellation = RuleExecutionCancellation()
                    let baseURL = document.baseURL
                    let finalURL = response.finalURL
                    let bookURL = book.bookUrl
                    let pageContextSnapshot = pageContext
                    let initialCount = chapters.count
                    let parsed = try await withTaskCancellationHandler {
                        try await RuleExecutionWorker.runRule {
                            var pageChapters: [BookChapter] = []
                            var pageDiagnostics: [RuleDiagnostic] = []
                            pageChapters.reserveCapacity(items.count)
                            for item in items {
                                try cancellation.check()
                                let fragment = PageDocument(value: item, baseURL: baseURL, isFragment: true)
                                var itemContext = pageContextSnapshot
                                itemContext.cancellation = cancellation
                                var chapter = BookChapter(url: "", title: "", bookUrl: bookURL, index: 0)
                                chapter.baseUrl = canonicalURL
                                itemContext.chapter = chapter
                                let name = evaluateSynchronously(rules.chapterName, in: fragment, context: itemContext)
                                itemContext.variables = name.variables
                                chapter.title = name.joinedString ?? ""
                                itemContext.chapter = chapter
                                let url = evaluateSynchronously(rules.chapterUrl, in: fragment, context: itemContext)
                                itemContext.variables = url.variables
                                chapter.url = (fragment.isHTML && !directAudio ? url.leadingString : url.joinedString) ?? ""
                                itemContext.chapter = chapter
                                let info = evaluateSynchronously(rules.updateTime, in: fragment, context: itemContext)
                                itemContext.variables = info.variables
                                let volume = evaluateSynchronously(rules.isVolume, in: fragment, context: itemContext)
                                itemContext.variables = volume.variables
                                chapter.isVolume = truthy(volume.joinedString)
                                chapter.tag = nonempty(info.joinedString)
                                if nonempty(chapter.url) == nil {
                                    chapter.url = chapter.isVolume ? "#volume-\(initialCount + pageChapters.count)" : canonicalURL
                                }
                                itemContext.chapter = chapter
                                let vip = evaluateSynchronously(rules.isVip, in: fragment, context: itemContext)
                                itemContext.variables = vip.variables
                                chapter.isVip = truthy(vip.joinedString)
                                itemContext.chapter = chapter
                                let pay = evaluateSynchronously(rules.isPay, in: fragment, context: itemContext)
                                itemContext.variables = pay.variables
                                pageDiagnostics += [name, url, volume, vip, pay, info].flatMap(\.diagnostics)
                                guard nonempty(chapter.title) != nil else { continue }
                                // A playlist is not a single URL. Keep it intact so each
                                // segment can later resolve against the saved TOC base.
                                let playlist = directAudio && (chapter.url.hasPrefix("[") || chapter.url.contains(where: \.isNewline))
                                if !playlist { chapter.url = resolve(chapter.url, against: finalURL) }
                                chapter.isPay = truthy(pay.joinedString)
                                chapter.variable = encodeVariables(itemContext.variables)
                                pageChapters.append(chapter)
                            }
                            return (pageChapters, pageDiagnostics)
                        }
                    } onCancel: {
                        cancellation.cancel()
                    }
                    chapters += parsed.0
                    diagnostics += parsed.1
                }
                let next = await evaluate(rules.nextTocUrl, in: document, context: pageContext)
                diagnostics += next.diagnostics
                sharedContext.variables = next.variables
                for value in next.strings where !value.isEmpty {
                    let absolute = resolve(value, against: response.finalURL)
                    if !requested.contains(absolute), !queue.contains(absolute) { queue.append(absolute) }
                }
            } catch is CancellationError {
                diagnostics.append(diagnostic(code: "toc.cancelled", message: "目录加载已取消", rule: pageURL))
                break
            } catch {
                diagnostics.append(diagnostic(error, stage: "toc", rule: pageURL))
            }
        }

        if !queue.isEmpty, visited.count >= max(maxPages, 1) {
            diagnostics.append(diagnostic(code: "toc.page_limit", message: "目录超过分页上限，未能完整加载，请调整书源分页规则。", rule: firstURL))
        }
        // Deduplicate from the end of the logical reading order, as Android's
        // reverse -> LinkedHashSet -> reverse sequence does. Overlapping TOC
        // pages can contain a stale title/VIP status for the same chapter URL.
        if !reverse { chapters.reverse() }
        var unique = Set<String>()
        chapters = chapters.filter { unique.insert($0.url).inserted }
        if book.readConfig?.reverseToc != true { chapters.reverse() }
        for index in chapters.indices { chapters[index].index = index }
        if let script = nonempty(rules.formatJs), !chapters.isEmpty {
            do {
                let formatted = try await JavaScriptRuleEvaluator().formatChapterTitles(script: script, chapters: chapters)
                chapters = formatted.chapters
                diagnostics += formatted.diagnostics
            } catch is CancellationError {
                diagnostics.append(diagnostic(code: "toc.cancelled", message: "目录加载已取消", rule: firstURL))
            } catch {
                diagnostics.append(.init(severity: .warning, code: "toc.format", message: error.localizedDescription, rule: script))
            }
        }
        if chapters.isEmpty {
            diagnostics.append(diagnostic(code: "toc.empty", message: "目录规则未解析到章节", rule: listRule))
        }
        return .init(chapters: chapters, diagnostics: diagnostics, pagesVisited: visited.count)
    }

    public func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String? = nil,
        maxPages: Int = 20
    ) async -> ChapterContentReport {
        if chapter.isVolume, chapter.url.hasPrefix(chapter.title) {
            return .init(content: chapter.tag ?? "")
        }
        let isAudio = source.bookSourceType == 1
        guard let rules = source.ruleContent,
              let contentRule = nonempty(rules.content) else {
            if isAudio {
                return .init(title: chapter.title, content: chapter.url, lyric: chapter.audioLyric)
            }
            return .init(diagnostics: [diagnostic(
                code: "content.configuration",
                message: "书源缺少正文规则",
                rule: chapter.url
            )])
        }
        var queue = [chapter.url]
        var visited = Set<String>()
        var requested = Set<String>()
        var contents: [String] = []
        var supplemental: String?
        var title: String?
        var firstDocument: PageDocument?
        var diagnostics: [RuleDiagnostic] = []
        var contentVariables = decodeVariables(book.variable)
        contentVariables.merge(decodeVariables(chapter.variable)) { _, chapterValue in chapterValue }
        let stopURL = nextChapterURL.map { value in
            URL(string: chapter.baseUrl).map { resolve(value, against: $0) } ?? value
        }

        while let pageURL = queue.first, visited.count < max(maxPages, 1) {
            queue.removeFirst()
            guard pageURL != stopURL, requested.insert(pageURL).inserted else { continue }
            do {
                let response = try await request(
                    pageURL,
                    source: source,
                    stage: .content,
                    baseURL: URL(string: chapter.baseUrl),
                    context: .init(
                        variables: contentVariables,
                        source: source,
                        book: book,
                        chapter: chapter
                    ),
                    contentRules: rules
                )
                let canonicalURL = response.finalURL.absoluteString
                guard canonicalURL != stopURL,
                      visited.insert(pageIdentity(pageURL, finalURL: canonicalURL)).inserted else { continue }
                let document = PageDocument(response: response)
                if firstDocument == nil { firstDocument = document }
                var execution = RuleExecutionContext(
                    variables: contentVariables.merging(response.requestVariables) { _, requestValue in requestValue },
                    baseURL: canonicalURL,
                    source: source,
                    book: book,
                    chapter: chapter
                )
                let content = await evaluate(contentRule, in: document, context: execution)
                diagnostics += content.diagnostics
                execution.variables = content.variables
                contentVariables = execution.variables
                var pageContent = content.strings.filter { !$0.isEmpty }.joined(separator: "\n")
                if !isAudio {
                    pageContent = ChapterImageParser().normalize(pageContent, baseURL: response.finalURL,
                        allowBareURLs: source.bookSourceType == 2 || rules.imageStyle?.uppercased() == "FULL")
                }
                if source.bookSourceType == 0 || source.bookSourceType == 2 {
                    pageContent = ChapterHTMLFormatter().format(pageContent, baseURL: response.finalURL)
                }
                if !pageContent.isEmpty { contents.append(pageContent) }
                let next = await evaluate(rules.nextContentUrl, in: document, context: execution)
                diagnostics += next.diagnostics
                contentVariables = next.variables
                for value in next.strings where !value.isEmpty {
                    let absolute = resolve(value, against: response.finalURL)
                    if absolute != stopURL, !requested.contains(absolute), !queue.contains(absolute) {
                        queue.append(absolute)
                    }
                }
            } catch is CancellationError {
                diagnostics.append(diagnostic(code: "content.cancelled", message: "正文加载已取消", rule: pageURL))
                break
            } catch {
                diagnostics.append(diagnostic(error, stage: "content", rule: pageURL))
            }
        }

        if !queue.isEmpty, visited.count >= max(maxPages, 1) {
            diagnostics.append(diagnostic(code: "content.page_limit", message: "正文超过分页上限，未能完整加载，请调整书源分页规则。", rule: chapter.url))
        }
        var execution = RuleExecutionContext(
            variables: contentVariables, baseURL: firstDocument?.baseURL ?? chapter.baseUrl,
            source: source, book: book, chapter: chapter
        )
        if let firstDocument {
            let value = await evaluate(rules.subContent, in: firstDocument, context: execution)
            diagnostics += value.diagnostics
            execution.variables = value.variables
            supplemental = nonempty(value.strings.filter { !$0.isEmpty }.joined(separator: "\n"))
            if source.bookSourceType == 0, let supplemental {
                // Text subContent is part of the chapter, including for whole
                // chapter replacement, reading, caching, TTS and TXT export.
                contents.append(supplemental)
            }
        }
        // Keep this field for media metadata, not a second copy of text.
        if source.bookSourceType == 0 { supplemental = nil }
        var content = contents.joined(separator: "\n")
        if let replacement = nonempty(rules.replaceRegex) {
            let replaced = await engine.evaluate(
                replacement, inText: content,
                context: execution
            )
            diagnostics += replaced.diagnostics
            execution.variables = replaced.variables
            if !replaced.diagnostics.contains(where: { $0.severity == .error }) {
                content = replaced.strings.joined(separator: "\n")
            }
        }
        if let firstDocument {
            let value = await evaluate(rules.title, in: firstDocument, context: execution)
            diagnostics += value.diagnostics
            title = nonempty(value.joinedString)
            execution.variables = value.variables
        }
        if isAudio { content = AudioBookSourceResolver.extractAudioMarkup(content) }
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !chapter.isVolume {
            diagnostics.append(diagnostic(code: "content.empty", message: "正文规则未解析到内容", rule: contentRule))
        }
        return .init(
            title: title,
            content: content,
            supplementalContent: supplemental,
            lyric: isAudio ? nonempty(execution.variables["lyric"]) ?? chapter.audioLyric : nil,
            diagnostics: diagnostics,
            pagesVisited: visited.count
        )
    }

    /// Read the comment list supplied by the active chapter's book source.
    public func loadChapterComments(book: Book, chapter: BookChapter, source: BookSource) async throws -> [ChapterComment] {
        try await loadChapterCommentsPage(book: book, chapter: chapter, source: source).comments
    }

    public func loadChapterCommentsPage(book: Book, chapter: BookChapter, source: BookSource,
                                        nextPageURL: URL? = nil) async throws -> ChapterCommentPage {
        guard let rules = source.ruleReview, rules.supportsChapterComments else {
            throw RuleEngineError.invalidInput(rule: "ruleReview", expected: "书源缺少评论地址或内容规则")
        }
        var prepared = try await prepareCommentsRequest(book: book, chapter: chapter, source: source, destination: .comments)
        let firstURL = prepared.url
        if let nextPageURL {
            guard nonempty(rules.nextReviewUrl) != nil, let url = ReviewPageAddress.normalized(nextPageURL),
                  ReviewPageAddress.sameOrigin(url, firstURL) else {
                throw RuleEngineError.invalidInput(rule: "nextReviewUrl", expected: "评论分页地址与书源不匹配")
            }
            prepared.url = url
            prepared.ruleURL = url.absoluteString
            prepared.resolvedRuleURL = url.absoluteString
            prepared.method = .get
            prepared.body = nil
            prepared.headers = prepared.headers.filter { !["content-length", "content-type"].contains($0.key.lowercased()) }
            prepared.useWebView = false
            prepared.webJavaScript = nil
            prepared.redirectOrigin = firstURL
        }
        let response = try await execute(prepared, source: source, stage: .review)
        try Task.checkCancellation()
        guard response.statusCode != 202 else {
            throw RuleEngineError.invalidInput(rule: "ruleReview", expected: "评论服务仍在处理请求，请稍后重试")
        }
        if response.statusCode == 204 { return .init(comments: []) }
        guard !response.data.isEmpty else {
            throw RuleEngineError.invalidInput(rule: prepared.ruleURL, expected: "书源返回了空响应")
        }
        let document = PageDocument(response: response)
        var context = RuleExecutionContext(
            variables: prepared.variables.merging(response.requestVariables) { _, current in current },
            baseURL: document.baseURL, source: source, book: book, chapter: chapter
        )

        let rows: [JSONValue]
        let evaluatesRows: Bool
        if let listRule = nonempty(rules.reviewList)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            // Preserve an empty array as a successful match. Flattening the trailing
            // wildcard too early makes an error envelope look like a valid empty list.
            let simpleArrayPath = !document.isHTML &&
                listRule.range(of: #"^\$(?:\.[\w-]+)*(?:\[\*\])?$"#, options: .regularExpression) != nil
            let selector = simpleArrayPath && listRule.hasSuffix("[*]") ? String(listRule.dropLast(3)) : listRule
            let list = try await evaluateReviewRule(selector, document: document, listMode: true, context: &context)
            if simpleArrayPath {
                guard case .array = list.values.first else {
                    throw RuleEngineError.invalidInput(rule: listRule, expected: "评论列表与书源规则不匹配，预期返回数组")
                }
            }
            rows = list.listItems(rule: selector)
            evaluatesRows = true
        } else if case .array(let items) = document.value {
            rows = items
            evaluatesRows = true
        } else {
            // Older sources select a column of bodies from the entire response.
            rows = [document.value]
            evaluatesRows = false
        }

        var comments: [ChapterComment] = []
        var knownIDs = Set<String>()
        for row in rows {
            try Task.checkCancellation()
            let fragment = evaluatesRows ? PageDocument(value: row, baseURL: document.baseURL, isFragment: true) : document
            var local = context
            func field(_ rule: String?, isID: Bool = false) async throws -> [String] {
                let evaluation = try await evaluateReviewRule(rule, document: fragment, context: &local)
                return try evaluation.listItems(rule: rule ?? "").map { value in
                    switch value {
                    case .number(let number) where isID && abs(number) >= 9_007_199_254_740_992:
                        // JSONValue represents numbers as Double. Keep both comments when
                        // different numeric IDs round to the same value.
                        return ""
                    case .string, .number, .bool, .null:
                        return value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    default:
                        throw RuleEngineError.invalidInput(rule: rule ?? "", expected: "评论字段规则应返回文本")
                    }
                }
            }
            let texts = try await field(rules.contentRule)
            let bodies = evaluatesRows ? [texts.filter { !$0.isEmpty }.joined(separator: "\n")] : texts
            let ids = try await field(rules.idRule, isID: true)
            let authors = try await field(rules.authorRule)
            let avatars = try await field(rules.avatarRule)
            let times = try await field(rules.postTimeRule)
            for (index, body) in bodies.enumerated() where !body.isEmpty {
                // A missing optional field in a flat selector can shorten its column.
                // Only pair columns of equal length, so the next reader's name cannot shift up.
                func paired(_ values: [String]) -> String? {
                    values.count == bodies.count ? nonempty(values[index]) : nil
                }
                let id = paired(ids).map { "source:" + $0 } ?? "row:\(prepared.url.absoluteString):\(comments.count)"
                guard knownIDs.insert(id).inserted else { continue }
                let avatar = paired(avatars).flatMap { URL(string: $0, relativeTo: response.finalURL)?.absoluteURL }
                comments.append(.init(id: id, content: body, author: paired(authors),
                    avatarURL: avatar.flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil },
                    postedAt: paired(times)))
            }
        }
        try Task.checkCancellation()
        if !rows.isEmpty, comments.isEmpty {
            throw RuleEngineError.invalidInput(rule: rules.contentRule ?? "", expected: "未能从评论响应中解析到内容")
        }
        let next = try await evaluateReviewRule(rules.nextReviewUrl, document: document, context: &context)
        var nextURL: URL?
        if let raw = nonempty(next.firstString),
           let target = URL(string: raw, relativeTo: response.finalURL)?.absoluteURL,
           let url = ReviewPageAddress.normalized(target),
           ReviewPageAddress.sameOrigin(url, firstURL), ReviewPageAddress.sameOrigin(url, response.finalURL),
           ![firstURL, prepared.url, response.finalURL].compactMap(ReviewPageAddress.normalized).contains(url) {
            nextURL = url
        }
        return .init(comments: comments, nextPageURL: nextURL)
    }

    /// Expand a source-supplied, display-ready comments page without fetching it.
    public func chapterCommentsPageURL(book: Book, chapter: BookChapter, source: BookSource) async throws -> URL {
        guard source.ruleReview?.supportsChapterCommentsPage == true else {
            throw RuleEngineError.invalidInput(rule: "ruleReview", expected: "书源未提供可直接打开的评论网页")
        }
        let prepared = try await prepareCommentsRequest(book: book, chapter: chapter, source: source, destination: .browser)
        try Task.checkCancellation()
        return prepared.url
    }

    private func prepareCommentsRequest(book: Book, chapter: BookChapter, source: BookSource,
                                        destination: LegadoURLBuilder.Destination) async throws -> PreparedRequest {
        try Task.checkCancellation()
        guard !chapter.isVolume, source.id == book.origin, chapter.bookUrl == book.bookUrl else {
            throw RuleEngineError.invalidInput(rule: chapter.url, expected: "章节与当前书籍或书源不匹配")
        }
        let cancellation = RuleExecutionCancellation()
        return try await withTaskCancellationHandler {
            try await RuleExecutionWorker.run {
                var variables = decodeVariables(book.variable).merging(decodeVariables(chapter.variable)) { _, local in local }
                if let official = OfficialCommentChapter.resolve(book: book, chapter: chapter) {
                    variables["reviewChapterId"] = official.chapterID
                    if let bookID = official.bookID { variables["reviewBookId"] = bookID }
                }
                // The browser uses its own login session. Source-wide HTTP credentials belong
                // only to native requests. Explicit per-page headers are checked by the builder.
                let headers = destination == .browser ? [:] : try BookSourceHeaderResolver().resolve(
                    source,
                    cancellation: cancellation,
                    requestTimeout: nil,
                    variables: variables
                )
                var context = URLTemplateContext(page: 1, variables: variables, source: source, book: book, chapter: chapter)
                context.cancellation = cancellation
                let prepared = try urlBuilder.prepare(source.ruleReview?.reviewUrl ?? "",
                    context: context,
                    baseURL: URL(string: source.bookSourceUrl), defaultHeaders: headers,
                    destination: destination)
                let url = prepared.url
                guard ["http", "https"].contains(url.scheme?.lowercased()), nonempty(url.host) != nil,
                      url.user == nil, url.password == nil else {
                    throw RuleEngineError.invalidInput(rule: "ruleReview.reviewUrl", expected: "评论地址必须是有效的 HTTP 或 HTTPS 网址")
                }
                return prepared
            }
        } onCancel: { cancellation.cancel() }
    }

    private func evaluateReviewRule(_ rule: String?, document: PageDocument, listMode: Bool = false,
                                    context: inout RuleExecutionContext) async throws -> RuleEvaluation {
        let result = await evaluate(rule, in: document, listMode: listMode, context: context)
        try Task.checkCancellation()
        if let error = result.diagnostics.first(where: { $0.severity == .error }) {
            throw RuleEngineError.invalidInput(rule: error.rule, expected: error.message)
        }
        context.variables = result.variables
        return result
    }

    private func request(
        _ value: String,
        source: BookSource,
        stage: DifferentialStage,
        baseURL: URL? = nil,
        context: URLTemplateContext? = nil,
        contentRules: ContentRule? = nil
    ) async throws -> HTTPResponse {
        let cancellation = RuleExecutionCancellation()
        let timeout = min(max(Double(source.respondTime) / 1_000, 5), 180)
        var prepared = try await withTaskCancellationHandler {
            try await RuleExecutionWorker.run {
                var templateContext = context ?? .init(source: source)
                templateContext.cancellation = cancellation
                if templateContext.requestTimeout == nil { templateContext.requestTimeout = timeout }
                let headers = try BookSourceHeaderResolver().resolve(
                    source,
                    cancellation: cancellation,
                    requestTimeout: templateContext.requestTimeout,
                    maximumResponseBytes: templateContext.maximumResponseBytes,
                    variables: templateContext.variables
                )
                return try urlBuilder.prepare(
                    value,
                    context: templateContext,
                    baseURL: baseURL ?? URL(string: source.bookSourceUrl),
                    defaultHeaders: headers
                )
            }
        } onCancel: { cancellation.cancel() }
        if prepared.useWebView {
            if prepared.webJavaScript == nil { prepared.webJavaScript = contentRules?.webJs }
            prepared.sourceRegex = nonempty(contentRules?.sourceRegex)
        }
        return try await execute(prepared, source: source, stage: stage)
    }

    private func execute(_ prepared: PreparedRequest, source: BookSource, stage: DifferentialStage) async throws -> HTTPResponse {
        let timeout = min(max(Double(source.respondTime) / 1_000, 5), 180)
        return try await networkPolicy.execute(
            prepared,
            source: source,
            transport: transport,
            timeout: timeout,
            webViewExecutor: webViewExecutor,
            snapshotRecorder: snapshotRecorder,
            snapshotStage: stage
        )
    }

    private func evaluate(
        _ rule: String?,
        in document: PageDocument,
        listMode: Bool = false,
        context: RuleExecutionContext = .init()
    ) async -> RuleEvaluation {
        guard let rule = nonempty(rule) else { return .init(variables: context.variables) }
        var context = context
        context.isHTMLFragment = document.isFragment
        if document.isHTML {
            return await engine.evaluate(
                rule,
                inText: document.value.stringValue,
                baseURL: document.baseURL,
                listMode: listMode,
                context: context
            )
        }
        return await engine.evaluate(rule, in: document.value, listMode: listMode, context: context)
    }

    private func evaluateSynchronously(
        _ rule: String?,
        in document: PageDocument,
        listMode: Bool = false,
        context: RuleExecutionContext = .init()
    ) -> RuleEvaluation {
        guard let rule = nonempty(rule) else { return .init(variables: context.variables) }
        var context = context
        context.isHTMLFragment = document.isFragment
        if document.isHTML {
            return engine.evaluateSynchronously(
                rule,
                inText: document.value.stringValue,
                baseURL: document.baseURL,
                listMode: listMode,
                context: context
            )
        }
        return engine.evaluateSynchronously(rule, in: document.value, listMode: listMode, context: context)
    }

    private func resolve(_ value: String, against baseURL: URL) -> String {
        LegadoURLBuilder.resolve(value, against: baseURL)
    }

    private func pageIdentity(_ request: String, finalURL: String) -> String {
        guard let range = request.range(of: #",\s*(?=\{)"#, options: .regularExpression) else { return finalURL }
        return finalURL + request[range.lowerBound...]
    }

    private func truthy(_ value: String?) -> Bool {
        // StringExtensions.isTrue: selector text/attributes are true unless
        // blank, the null sentinel, or one of Android's explicit false values.
        guard let value, value != "null" else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !["false", "no", "not", "0", "0.0"].contains(trimmed.lowercased())
    }

    private func encodeVariables(_ variables: [String: String]) -> String? {
        guard !variables.isEmpty,
              let data = try? JSONEncoder().encode(variables) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decodeVariables(_ source: String?) -> [String: String] {
        guard let source, let data = source.data(using: .utf8),
              let variables = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return variables
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private func diagnostic(_ error: Error, stage: String, rule: String) -> RuleDiagnostic {
        if let error = error as? RuleEngineError { return error.diagnostic }
        return diagnostic(code: "\(stage).request", message: error.localizedDescription, rule: rule)
    }

    private func diagnostic(code: String, message: String, rule: String) -> RuleDiagnostic {
        .init(severity: .error, code: code, message: message, rule: rule)
    }

    private struct PageDocument: Sendable {
        var value: JSONValue
        var isHTML: Bool
        var baseURL: String
        var isFragment = false

        init(response: HTTPResponse) {
            let (text, json) = response.decodeTextAndJSON()
            self.init(text: text, json: json, baseURL: response.finalURL.absoluteString)
        }

        init(text: String, json: JSONValue?, baseURL: String) {
            if let json {
                value = json
                isHTML = false
            } else {
                value = .string(text)
                isHTML = true
            }
            self.baseURL = baseURL
        }

        init(value: JSONValue, baseURL: String, isFragment: Bool = false) {
            self.value = value
            if case .string = value { self.isHTML = true }
            else { self.isHTML = false }
            self.baseURL = baseURL
            self.isFragment = isFragment
        }
    }
}
