import Foundation

public struct SourceSearchOutcome: Sendable {
    public var sourceID: String
    public var books: [SearchBook]
    public var diagnostics: [RuleDiagnostic]
    public var elapsedMilliseconds: Int?

    public init(
        sourceID: String,
        books: [SearchBook],
        diagnostics: [RuleDiagnostic],
        elapsedMilliseconds: Int? = nil
    ) {
        self.sourceID = sourceID
        self.books = books
        self.diagnostics = diagnostics
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

public struct BookSearchReport: Sendable {
    public var books: [SearchBook]
    public var outcomes: [SourceSearchOutcome]

    public init(books: [SearchBook], outcomes: [SourceSearchOutcome]) {
        self.books = books
        self.outcomes = outcomes
    }
}

public actor BookSearchHistory {
    public static let shared = BookSearchHistory(defaults: .standard)
    private struct Entry: Codable, Sendable {
        var success: Date?
        var failure: Date?
        var failures = 0
        var lastTiming: Date?
        var successfulDurations: [TimeInterval]?
    }
    private var entries: [String: Entry]
    private let defaults: UserDefaults?
    private static let key = "legado.searchSourceHistory.v1"
    private var saveTask: Task<Void, Never>?

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        entries = defaults?.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    public func ordered(_ sources: [BookSource], preferred: Set<String>, now: Date = Date()) -> [BookSource] {
        func rank(_ source: BookSource) -> Int {
            if preferred.contains(source.id) { return 0 }
            guard let entry = entries[source.id] else { return 2 }
            if let failure = entry.failure, now.timeIntervalSince(failure) < 300, entry.failures > 0 { return 3 }
            if let success = entry.success, now.timeIntervalSince(success) < 7 * 86_400 { return 1 }
            return 2
        }
        // A cold source can still precede a consistently slow source. Only compare
        // timings within the recent-success group, keeping user choices first.
        func latencyBand(_ source: BookSource) -> Int {
            guard let entry = entries[source.id], let measured = entry.lastTiming,
                  now.timeIntervalSince(measured) <= 86_400,
                  let samples = entry.successfulDurations, samples.count >= 3 else { return 4 }
            let median = samples.sorted()[samples.count / 2]
            return Int(min(120, max(0, median)) * 4)
        }
        return sources.enumerated().map { item in
            let group = rank(item.element)
            return (source: item.element, group: group, band: group == 1 ? latencyBand(item.element) : 0, index: item.offset)
        }.sorted {
            ($0.group, $0.band, $0.index) < ($1.group, $1.band, $1.index)
        }.map(\.source)
    }

    public func record(_ outcome: SourceSearchOutcome, duration: TimeInterval? = nil, now: Date = Date()) {
        guard !outcome.diagnostics.contains(where: { $0.code == "search.cancelled" }) else { return }
        var entry = entries[outcome.sourceID] ?? Entry()
        if !outcome.books.isEmpty {
            if let duration, duration.isFinite, duration >= 0 {
                let recent = entry.lastTiming.map { now.timeIntervalSince($0) <= 86_400 } ?? false
                var samples = recent ? entry.successfulDurations ?? [] : []
                entry.lastTiming = now
                samples.append(duration)
                entry.successfulDurations = Array(samples.suffix(5))
            }
            entry.success = now
            entry.failures = 0
        } else if outcome.diagnostics.contains(where: { $0.severity == .error }) {
            entry.failure = now
            entry.failures += 1
        } else { return }
        entries[outcome.sourceID] = entry
        guard defaults != nil, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    public func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard let defaults else { return }
        let retained = entries.sorted {
            if ($0.value.success != nil) != ($1.value.success != nil) { return $0.value.success != nil }
            return ($0.value.success ?? $0.value.failure ?? .distantPast) > ($1.value.success ?? $1.value.failure ?? .distantPast)
        }.prefix(512)
        entries = retained.reduce(into: [String: Entry](minimumCapacity: retained.count)) { table, pair in
            table[pair.key] = pair.value
        }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.key) }
    }
}

public enum SearchResultSortOrder: String, CaseIterable, Sendable {
    case relevance
    case originCount
}

public struct BookSearchAccumulator: Sendable {
    private var books: [SearchBook] = []
    private var indices: [String: Int] = [:]
    public init() {}

    public mutating func add(_ incoming: [SearchBook], replacingExisting: Bool = false) {
        for book in incoming {
            let identity = BookSearchService.mergeIdentity(for: book)
            if let index = indices[identity] {
                let origins = books[index].origins.union(book.origins)
                if replacingExisting { books[index] = book }
                books[index].origins = origins
            } else {
                indices[identity] = books.count
                books.append(book)
            }
        }
    }

    public func results(keyword: String, sortOrder: SearchResultSortOrder = .relevance) -> [SearchBook] {
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKeyword = BookSearchService.normalizedIdentityText(trimmedKeyword)
        let normalizedAuthorKeyword = BookSearchService.normalizedAuthor(trimmedKeyword)

        func relevanceRank(for book: SearchBook) -> Int {
            guard !trimmedKeyword.isEmpty else { return 3 }
            let normalizedName = BookSearchService.normalizedIdentityText(book.name)
            let normalizedAuthor = BookSearchService.normalizedAuthor(book.author)
            if (!normalizedKeyword.isEmpty && normalizedName == normalizedKeyword)
                || (!normalizedAuthorKeyword.isEmpty && normalizedAuthor == normalizedAuthorKeyword) {
                return 0
            }
            if (!normalizedKeyword.isEmpty && normalizedName.contains(normalizedKeyword))
                || (!normalizedAuthorKeyword.isEmpty && normalizedAuthor.contains(normalizedAuthorKeyword))
                || book.name.localizedCaseInsensitiveContains(trimmedKeyword)
                || book.author.localizedCaseInsensitiveContains(trimmedKeyword) {
                return 1
            }
            if book.kind?.localizedCaseInsensitiveContains(trimmedKeyword) == true {
                return 2
            }
            return 3
        }

        switch sortOrder {
        case .relevance:
            var buckets = Array(repeating: [(offset: Int, book: SearchBook)](), count: 4)
            for (offset, book) in books.enumerated() {
                buckets[relevanceRank(for: book)].append((offset, book))
            }
            // Rank every relevance tier by available source count descending,
            // preserving arrival order on ties.
            for index in buckets.indices {
                buckets[index].sort {
                    if $0.book.origins.count != $1.book.origins.count {
                        return $0.book.origins.count > $1.book.origins.count
                    }
                    return $0.offset < $1.offset
                }
            }
            return buckets.flatMap { $0.map(\.book) }
        case .originCount:
            return books.enumerated().map { item in
                (offset: item.offset, rank: relevanceRank(for: item.element), book: item.element)
            }.sorted {
                if $0.book.origins.count != $1.book.origins.count {
                    return $0.book.origins.count > $1.book.origins.count
                }
                if $0.rank != $1.rank {
                    return $0.rank < $1.rank
                }
                return $0.offset < $1.offset
            }.map(\.book)
        }
    }
}

public struct BookSearchService: Sendable {
    private let transport: any HTTPTransport
    private let urlBuilder: LegadoURLBuilder
    private let engine: RuleEngine
    private let networkPolicy: SourceNetworkPolicy
    private let webViewExecutor: (any SourceWebViewRequestExecuting)?
    private let snapshotRecorder: (any DifferentialSnapshotRecording)?
    private let history: BookSearchHistory

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        urlBuilder: LegadoURLBuilder = .init(),
        engine: RuleEngine = .init(),
        networkPolicy: SourceNetworkPolicy = .shared,
        webViewExecutor: (any SourceWebViewRequestExecuting)? = nil,
        snapshotRecorder: (any DifferentialSnapshotRecording)? = nil,
        history: BookSearchHistory = .shared
    ) {
        self.transport = transport
        self.urlBuilder = urlBuilder
        self.engine = engine
        self.networkPolicy = networkPolicy
        self.webViewExecutor = webViewExecutor
        self.snapshotRecorder = snapshotRecorder
        self.history = history
    }

    public func search(
        keyword: String,
        page: Int = 1,
        sources: [BookSource]
    ) async -> BookSearchReport {
        let enabled = sources.filter { $0.enabled && $0.searchUrl?.isEmpty == false }
        let sourceOrder = Dictionary(enabled.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var outcomes: [SourceSearchOutcome] = []
        for await outcome in searchOutcomes(keyword: keyword, page: page, sources: enabled) {
            outcomes.append(outcome)
        }
        outcomes.sort { (sourceOrder[$0.sourceID] ?? .max) < (sourceOrder[$1.sourceID] ?? .max) }
        return .init(books: merge(outcomes: outcomes, keyword: keyword), outcomes: outcomes)
    }

    public func searchOutcomes(
        keyword: String,
        page: Int = 1,
        sources: [BookSource],
        maximumConcurrentSources: Int = ApplicationSettingsStore.shared.settings.concurrentSources,
        includeDisabled: Bool = false,
        preferredSourceIDs: Set<String> = [],
        maximumConcurrentComplexSources: Int? = nil,
        maximumItemsPerSource: Int = 200,
        maximumResponseBytes: Int = 8 * 1_024 * 1_024,
        recordHistory: Bool = true,
        usesSourceTestKeywords: Bool = false,
        onSourceStarted: (@Sendable (String) -> Void)? = nil
    ) -> AsyncStream<SourceSearchOutcome> {
        AsyncStream { continuation in
            let task = Task {
                await forEachSearchOutcome(
                    keyword: keyword, page: page, sources: sources,
                    maximumConcurrentSources: maximumConcurrentSources, includeDisabled: includeDisabled,
                    preferredSourceIDs: preferredSourceIDs, maximumConcurrentComplexSources: maximumConcurrentComplexSources,
                    maximumItemsPerSource: maximumItemsPerSource, maximumResponseBytes: maximumResponseBytes,
                    recordHistory: recordHistory, usesSourceTestKeywords: usesSourceTestKeywords,
                    onSourceStarted: onSourceStarted
                ) { outcome in
                    continuation.yield(outcome)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Wait for the consumer (including cache writes) before scheduling a replacement
    /// source. Completed responses then occupy at most one task group's worth of memory.
    public func forEachSearchOutcome(
        keyword: String,
        page: Int = 1,
        sources: [BookSource],
        initialSourceCount: Int? = nil,
        maximumConcurrentSources: Int = ApplicationSettingsStore.shared.settings.concurrentSources,
        includeDisabled: Bool = false,
        preferredSourceIDs: Set<String> = [],
        maximumConcurrentComplexSources: Int? = nil,
        maximumItemsPerSource: Int = 200,
        maximumResponseBytes: Int = 8 * 1_024 * 1_024,
        recordHistory: Bool = true,
        usesSourceTestKeywords: Bool = false,
        onSourceStarted: (@Sendable (String) -> Void)? = nil,
        receive: @Sendable (SourceSearchOutcome) async -> Void
    ) async {
        var seen = Set<String>()
        let enabled = sources.filter { (includeDisabled || $0.enabled) && $0.searchUrl?.isEmpty == false && seen.insert($0.id).inserted }
        guard !enabled.isEmpty, !Task.isCancelled else { return }
        // Large catalogs can otherwise keep up to 64 decoded responses and
        // several JavaScript contexts alive throughout a search.
        // Keep the same limits when resuming or paging a smaller subset.
        let largeCatalog = max(initialSourceCount ?? 0, enabled.count) >= 64
        let concurrency = min(enabled.count, max(maximumConcurrentSources, 1), largeCatalog ? 8 : enabled.count)
        let complexLimit = min(concurrency, max(maximumConcurrentComplexSources ?? 4, 1), largeCatalog ? 2 : concurrency)
        let ordered = recordHistory ? await history.ordered(enabled, preferred: preferredSourceIDs) : enabled
        await withTaskGroup(of: (SourceSearchOutcome, TimeInterval).self) { group in
            var complexRunning = 0
            let complexIDs = Set(ordered.filter(Self.isComplexSource).map(\.id))
            let normal = ordered.enumerated().filter { !complexIDs.contains($0.element.id) }.map(\.offset)
            let complex = ordered.enumerated().filter { complexIDs.contains($0.element.id) }.map(\.offset)
            var normalIndex = 0
            var complexIndex = 0
            func enqueue() -> Bool {
                guard !Task.isCancelled else { return false }
                let nextNormal = normalIndex < normal.count ? normal[normalIndex] : Int.max
                let nextComplex = complexIndex < complex.count && complexRunning < complexLimit ? complex[complexIndex] : Int.max
                guard min(nextNormal, nextComplex) != Int.max else { return false }
                let source: BookSource
                if nextComplex < nextNormal {
                    source = ordered[nextComplex]
                    complexIndex += 1
                    complexRunning += 1
                } else {
                    source = ordered[nextNormal]
                    normalIndex += 1
                }
                onSourceStarted?(source.id)
                group.addTask {
                    let start = ProcessInfo.processInfo.systemUptime
                    var outcome = await search(
                        keyword: usesSourceTestKeywords ? source.testKeyword(fallback: keyword) : keyword,
                        page: page,
                        source: source,
                        timeoutLimit: enabled.count > 1 ? 8 : 30,
                        maximumItemsPerSource: maximumItemsPerSource,
                        maximumResponseBytes: maximumResponseBytes
                    )
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    outcome.elapsedMilliseconds = max(0, Int((elapsed * 1_000).rounded()))
                    return (outcome, elapsed)
                }
                return true
            }
            for _ in 0..<concurrency { if !enqueue() { break } }
            while let (outcome, duration) = await group.next() {
                if complexIDs.contains(outcome.sourceID) { complexRunning -= 1 }
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if recordHistory { await history.record(outcome, duration: page == 1 ? duration : nil) }
                await receive(outcome)
                _ = enqueue()
            }
        }
        if recordHistory { await history.flush() }
    }

    private static let inlineTemplateRegex = try? NSRegularExpression(pattern: #"\{\{([\s\S]*?)\}\}"#)

    static func isComplexSource(_ source: BookSource) -> Bool {
        if let jsLib = source.jsLib?.trimmingCharacters(in: .whitespacesAndNewlines), !jsLib.isEmpty {
            return true
        }
        let template = (source.searchUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let loweredTemplate = template.lowercased()
        if loweredTemplate.contains("@js:") || loweredTemplate.contains("<js>")
            || loweredTemplate.contains("webview") || loweredTemplate.contains("webjs")
            || containsComplexTemplateExpression(template) {
            return true
        }
        let header = (source.header ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let loweredHeader = header.lowercased()
        if loweredHeader.contains("@js:") || loweredHeader.contains("<js>") || header.contains("{{") {
            return true
        }
        if let rules = source.ruleSearch {
            let fields = [
                rules.bookList, rules.name, rules.author, rules.kind,
                rules.wordCount, rules.lastChapter, rules.intro, rules.coverUrl, rules.bookUrl
            ]
            for field in fields {
                guard let field, !field.isEmpty else { continue }
                let lowered = field.lowercased()
                if lowered.contains("@js:") || lowered.contains("<js>")
                    || containsComplexTemplateExpression(field) {
                    return true
                }
            }
        }
        return false
    }

    private static func containsComplexTemplateExpression(_ text: String) -> Bool {
        guard text.contains("{{"), let regex = inlineTemplateRegex else { return false }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let expr = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            switch expr {
            case "key", "searchKey", "page", "searchPage":
                continue
            default:
                return true
            }
        }
        return false
    }

    public func search(keyword: String, page: Int, source: BookSource) async -> SourceSearchOutcome {
        await search(keyword: keyword, page: page, source: source, timeoutLimit: 30)
    }

    private func search(
        keyword: String,
        page: Int,
        source: BookSource,
        timeoutLimit: TimeInterval,
        maximumItemsPerSource: Int = 200,
        maximumResponseBytes: Int = 8 * 1_024 * 1_024
    ) async -> SourceSearchOutcome {
        guard let template = source.searchUrl else {
            return failure(source, code: "search.configuration", message: "书源缺少搜索地址或规则")
        }
        let rules = source.ruleSearch ?? .init()
        do {
            let prepCancellation = RuleExecutionCancellation()
            var prepared = try await withTaskCancellationHandler {
                try await RuleExecutionWorker.run {
                    let headers = try BookSourceHeaderResolver().resolve(
                        source,
                        cancellation: prepCancellation,
                        requestTimeout: timeoutLimit,
                        maximumResponseBytes: maximumResponseBytes
                    )
                    var templateContext = URLTemplateContext(key: keyword, page: page, source: source)
                    templateContext.cancellation = prepCancellation
                    templateContext.requestTimeout = timeoutLimit
                    templateContext.maximumResponseBytes = maximumResponseBytes
                    let prepared = try urlBuilder.prepare(
                        template,
                        context: templateContext,
                        baseURL: URL(string: source.bookSourceUrl),
                        defaultHeaders: headers
                    )
                    RuleExecutionWorker.recycleVirtualMachineIfNeeded()
                    return prepared
                }
            } onCancel: {
                prepCancellation.cancel()
            }
            if timeoutLimit < 30 { prepared.retry = min(prepared.retry, 1) }
            prepared.maximumResponseBytes = maximumResponseBytes
            // respondTime is the last measured source-check duration used for
            // sorting. A previously fast response is not a request deadline.
            let timeout = timeoutLimit
            let listRule = rules.bookList ?? ""

            // Scope the raw HTTPResponse and decoded page text so large HTML/JSON
            // buffers are released before evaluating individual search result items.
            enum ListStage {
                case detail(SourceSearchOutcome)
                case items(
                    items: [JSONValue],
                    diagnostics: [RuleDiagnostic],
                    variables: [String: String],
                    finalURL: URL,
                    isHTML: Bool
                )
            }

            let stage: ListStage = try await {
                let response = try await networkPolicy.execute(
                    prepared,
                    source: source,
                    transport: transport,
                    timeout: timeout,
                    webViewExecutor: webViewExecutor,
                    snapshotRecorder: snapshotRecorder,
                    snapshotStage: .search
                )
                // WebView and transformed responses may bypass URLSession's byte limit.
                guard response.data.count <= maximumResponseBytes else {
                    throw URLError(.dataLengthExceedsMaximum)
                }
                let detailService = NetworkBookService(
                    transport: transport,
                    urlBuilder: urlBuilder,
                    engine: engine,
                    networkPolicy: networkPolicy,
                    webViewExecutor: webViewExecutor
                )
                let detailURL = response.finalURL == prepared.url ? prepared.resolvedRuleURL : response.finalURL.absoluteString
                func detailOutcome(
                    variables: [String: String],
                    predecoded: (text: String, json: JSONValue?)? = nil
                ) async -> SourceSearchOutcome {
                    var detailContext = RuleExecutionContext(variables: variables, key: keyword, page: page)
                    detailContext.requestTimeout = timeoutLimit
                    detailContext.maximumResponseBytes = maximumResponseBytes
                    return await detailService.analyzeSearchDetail(
                        response: response,
                        bookURL: detailURL,
                        source: source,
                        context: detailContext,
                        predecoded: predecoded
                    )
                }
                if let pattern = source.bookUrlPattern, !pattern.isEmpty {
                    let matches = try await RuleExecutionWorker.run {
                        try RegexEvaluator().captureGroups(pattern: "\\A(?:" + pattern + ")\\z", input: response.finalURL.absoluteString)
                    }
                    if !matches.isEmpty { return .detail(await detailOutcome(variables: response.requestVariables)) }
                }
                let (body, root) = response.decodeTextAndJSON()
                var listContext = RuleExecutionContext(
                    variables: response.requestVariables,
                    baseURL: response.finalURL.absoluteString,
                    key: keyword,
                    page: page,
                    source: source
                )
                listContext.requestTimeout = timeoutLimit
                listContext.maximumResponseBytes = maximumResponseBytes
                let listEvaluation = if listRule.isEmpty {
                    RuleEvaluation(variables: response.requestVariables)
                } else if let root {
                    await engine.evaluate(
                        listRule.trimmingListPrefix,
                        in: root,
                        listMode: true,
                        context: listContext
                    )
                } else {
                    await engine.evaluate(
                        listRule.trimmingListPrefix,
                        inText: body,
                        baseURL: response.finalURL.absoluteString,
                        listMode: true,
                        context: listContext
                    )
                }
                let diagnostics = listEvaluation.diagnostics
                let items = listEvaluation.listItems(rule: listRule.trimmingListPrefix)
                if items.isEmpty, source.bookUrlPattern?.isEmpty != false,
                   !diagnostics.contains(where: { $0.severity == .error }) {
                    var outcome = await detailOutcome(variables: listEvaluation.variables, predecoded: (body, root))
                    outcome.diagnostics = diagnostics + outcome.diagnostics
                    return .detail(outcome)
                }
                return .items(
                    items: items,
                    diagnostics: diagnostics,
                    variables: listEvaluation.variables,
                    finalURL: response.finalURL,
                    isHTML: root == nil
                )
            }()

            let items: [JSONValue]
            var diagnostics: [RuleDiagnostic]
            let listVariables: [String: String]
            let finalURL: URL
            let isHTML: Bool
            switch stage {
            case .detail(let outcome):
                return outcome
            case .items(let stageItems, let stageDiagnostics, let stageVariables, let stageURL, let stageIsHTML):
                items = stageItems
                diagnostics = stageDiagnostics
                listVariables = stageVariables
                finalURL = stageURL
                isHTML = stageIsHTML
            }

            var books: [SearchBook] = []
            if !items.isEmpty {
                let cancellation = RuleExecutionCancellation()
                let baseURLString = finalURL.absoluteString
                let orderedItems: [JSONValue]
                let itemLimit = max(maximumItemsPerSource, 1)
                if listRule.hasPrefix("-") {
                    orderedItems = Array(items.reversed().prefix(itemLimit))
                } else {
                    orderedItems = Array(items.prefix(itemLimit))
                }
                let evaluated = try await withTaskCancellationHandler {
                    try await RuleExecutionWorker.runRule {
                        var parsed: [SearchBook] = []
                        var itemDiagnostics: [RuleDiagnostic] = []
                        parsed.reserveCapacity(orderedItems.count)
                        for item in orderedItems {
                            try cancellation.check()
                            // Drain JavaScriptCore temporaries after each result.
                            let fields = autoreleasepool {
                                evaluateFieldsSynchronously(
                                    rules,
                                    item: item,
                                    isHTML: isHTML,
                                    baseURL: baseURLString,
                                    source: source,
                                    variables: listVariables,
                                    keyword: keyword,
                                    page: page,
                                    cancellation: cancellation,
                                    requestTimeout: timeoutLimit,
                                    maximumResponseBytes: maximumResponseBytes
                                )
                            }
                            RuleExecutionWorker.recycleVirtualMachineIfNeeded()
                            itemDiagnostics += fields.diagnostics
                            guard let name = fields.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                            let bookURLValue = fields.bookURL?.nilIfEmpty ?? baseURLString
                            let bookURL = resolve(bookURLValue, against: finalURL)
                            var book = SearchBook(
                                bookURL: bookURL,
                                origin: source.bookSourceUrl,
                                originName: source.bookSourceName,
                                type: source.bookSourceType,
                                name: name,
                                author: fields.author ?? ""
                            )
                            book.kind = fields.kind
                            book.coverURL = fields.coverURL.map { resolve($0, against: finalURL) }
                            book.intro = fields.intro
                            book.wordCount = fields.wordCount
                            book.latestChapterTitle = fields.lastChapter
                            book.originOrder = source.customOrder
                            book.variables = fields.variables
                            parsed.append(book)
                        }
                        return (parsed, itemDiagnostics)
                    }
                } onCancel: {
                    cancellation.cancel()
                }
                books = evaluated.0
                diagnostics += evaluated.1
            }
            var seenURLs = Set<String>()
            let unique = books.filter { seenURLs.insert($0.bookURL).inserted }
            return .init(sourceID: source.id, books: unique, diagnostics: diagnostics)
        } catch is CancellationError {
            return failure(source, code: "search.cancelled", message: "搜索已取消")
        } catch let error as RuleEngineError {
            return .init(sourceID: source.id, books: [], diagnostics: [error.diagnostic])
        } catch {
            return failure(source, code: "search.request", message: error.localizedDescription)
        }
    }

    private func evaluateFieldsSynchronously(
        _ rules: SearchRule,
        item: JSONValue,
        isHTML: Bool,
        baseURL: String,
        source: BookSource,
        variables: [String: String],
        keyword: String,
        page: Int,
        cancellation: RuleExecutionCancellation,
        requestTimeout: TimeInterval,
        maximumResponseBytes: Int
    ) -> FieldEvaluation {
        var result = FieldEvaluation()
        var currentBook = Book(bookUrl: baseURL, name: "", origin: source.bookSourceUrl)
        currentBook.originName = source.bookSourceName
        currentBook.originOrder = source.customOrder
        currentBook.type = source.bookSourceType
        var context = RuleExecutionContext(
            variables: variables,
            baseURL: baseURL,
            key: keyword,
            page: page,
            source: source,
            book: currentBook,
            isHTMLFragment: true
        )
        context.cancellation = cancellation
        context.requestTimeout = requestTimeout
        context.maximumResponseBytes = maximumResponseBytes
        let name = evaluateSynchronously(rules.name, item: item, baseURL: baseURL, context: context)
        context.variables = name.variables
        context.book?.name = name.joinedString ?? ""
        let author = evaluateSynchronously(rules.author, item: item, baseURL: baseURL, context: context)
        context.variables = author.variables
        context.book?.author = author.joinedString ?? ""
        let kind = evaluateSynchronously(rules.kind, item: item, baseURL: baseURL, context: context)
        context.variables = kind.variables
        let joinedKind = kind.strings.filter { !$0.isEmpty }.joined(separator: ",").nilIfEmpty
        context.book?.kind = joinedKind
        // Match BookList.getSearchItem: metadata and variables produced by an
        // earlier field are visible to the rules evaluated after it.
        let wordCount = evaluateSynchronously(rules.wordCount, item: item, baseURL: baseURL, context: context)
        context.variables = wordCount.variables
        context.book?.wordCount = wordCount.joinedString
        let lastChapter = evaluateSynchronously(rules.lastChapter, item: item, baseURL: baseURL, context: context)
        context.variables = lastChapter.variables
        context.book?.latestChapterTitle = lastChapter.joinedString
        let intro = evaluateSynchronously(rules.intro, item: item, baseURL: baseURL, context: context)
        context.variables = intro.variables
        let cleanedIntro = BookIntroContent.clean(intro.joinedString)
        context.book?.intro = cleanedIntro
        let coverURL = evaluateSynchronously(rules.coverUrl, item: item, baseURL: baseURL, context: context)
        context.variables = coverURL.variables
        context.book?.coverUrl = coverURL.joinedString.flatMap { value in
            URL(string: baseURL).map { resolve(value, against: $0) }
        }
        let bookURL = evaluateSynchronously(rules.bookUrl, item: item, baseURL: baseURL, context: context)
        context.variables = bookURL.variables
        result.name = name.joinedString
        result.author = author.joinedString
        result.kind = joinedKind
        result.bookURL = isHTML ? bookURL.leadingString : bookURL.joinedString
        result.coverURL = coverURL.joinedString
        result.intro = cleanedIntro
        result.wordCount = wordCount.joinedString
        result.lastChapter = lastChapter.joinedString
        result.diagnostics = [name, author, kind, bookURL, coverURL, intro, wordCount, lastChapter]
            .flatMap(\.diagnostics)
        result.variables = context.variables
        return result
    }

    private func evaluateSynchronously(
        _ rule: String?,
        item: JSONValue,
        baseURL: String,
        context: RuleExecutionContext = .init()
    ) -> RuleEvaluation {
        guard let rule, !rule.isEmpty else { return .init(variables: context.variables) }
        if case .string(let text) = item {
            return engine.evaluateSynchronously(rule, inText: text, baseURL: baseURL, context: context)
        }
        return engine.evaluateSynchronously(rule, in: item, context: context)
    }

    private func resolve(_ value: String, against baseURL: URL) -> String {
        LegadoURLBuilder.resolve(value, against: baseURL)
    }

    private func failure(_ source: BookSource, code: String, message: String) -> SourceSearchOutcome {
        .init(
            sourceID: source.id,
            books: [],
            diagnostics: [.init(severity: .error, code: code, message: message, rule: source.searchUrl ?? "")]
        )
    }

    public func merge(outcomes: [SourceSearchOutcome], keyword: String) -> [SearchBook] {
        merge(outcomes.flatMap(\.books), keyword: keyword)
    }

    private func merge(_ books: [SearchBook], keyword: String) -> [SearchBook] {
        var accumulator = BookSearchAccumulator()
        accumulator.add(books)
        return accumulator.results(keyword: keyword)
    }

    public static func mergeIdentity(for book: SearchBook) -> String {
        "\(normalizedIdentityText(book.name))\u{0}\(normalizedAuthor(book.author))"
    }

    static func normalizedIdentityText(_ value: String) -> String {
        var normalized = String(value.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }).lowercased()
        // Preserve punctuation and symbols inside names: they can distinguish
        // different books/authors. Only remove sentence-edge decoration and
        // balanced title quotation marks, retaining the existing source cleanup.
        let decoration = CharacterSet(charactersIn: "！!？?。．.，,；;：:、…")
        let wrappers: [(Character, Character)] = [
            ("《", "》"), ("〈", "〉"), ("「", "」"), ("『", "』"),
            ("“", "”"), ("‘", "’"), ("\"", "\""), ("'", "'")
        ]
        while true {
            let trimmed = normalized.trimmingCharacters(in: decoration)
            if !trimmed.isEmpty { normalized = trimmed }
            guard normalized.count > 2,
                  wrappers.contains(where: { normalized.first == $0.0 && normalized.last == $0.1 }) else { break }
            normalized = String(normalized.dropFirst().dropLast())
        }
        return normalized
    }

    static func normalizedAuthor(_ value: String) -> String {
        var value = normalizedIdentityText(value)
        for prefix in ["作者", "author", "著者"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        for suffix in ["著", "撰"] where value.hasSuffix(suffix) {
            value.removeLast(suffix.count)
        }
        return normalizedIdentityText(value)
    }

    private struct FieldEvaluation {
        var name: String?
        var author: String?
        var kind: String?
        var bookURL: String?
        var coverURL: String?
        var intro: String?
        var wordCount: String?
        var lastChapter: String?
        var diagnostics: [RuleDiagnostic] = []
        var variables: [String: String] = [:]
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
