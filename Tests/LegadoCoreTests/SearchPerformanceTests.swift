import Foundation
import Network
import Testing
@testable import LegadoCore

struct SearchPerformanceTests {
    @Test(arguments: [3, 64], [20, 80])
    func largeSearchWaitsForConsumerBeforeStartingMoreSources(requested: Int, remaining: Int) async {
        let started = StartedSourceRecorder()
        let consumed = StartedSourceRecorder()
        let sources = (0..<remaining).map { source("catalog-\($0)") }
        let service = BookSearchService(transport: PerformanceSearchTransport(), history: .init())
        await service.forEachSearchOutcome(
            keyword: "书", sources: sources, initialSourceCount: 80, maximumConcurrentSources: requested,
            onSourceStarted: { started.record($0) }
        ) { outcome in
            let outstanding = started.ids().count - consumed.ids().count
            #expect(outstanding <= min(requested, 8))
            consumed.record(outcome.sourceID)
        }
        #expect(Set(consumed.ids()) == Set(sources.map(\.id)))
        #expect(started.ids().count == sources.count)
    }

    @Test func searchChecksResponseSizeEvenWhenTransportIgnoresLimit() async {
        let service = BookSearchService(transport: ManyItemsSearchTransport(itemCount: 20), history: .init())
        for await result in service.searchOutcomes(
            keyword: "书", sources: [source("large")], maximumResponseBytes: 100
        ) {
            #expect(result.books.isEmpty)
            #expect(result.diagnostics.first?.code == "search.request")
        }
    }

    @Test func measuredSourceResponseTimeDoesNotBecomeARequestTimeout() async throws {
        let transport = PerformanceSearchTransport()
        let service = BookSearchService(transport: transport, networkPolicy: .init(), history: .init())
        var measuredFast = source("measured-fast")
        measuredFast.respondTime = 200
        let untested = source("untested")
        // Keep the user's explicit global timeout authoritative; do not mutate
        // the shared settings just to make this regression deterministic.
        let configuredTimeout = ApplicationSettingsStore.shared.settings.timeoutSeconds
        let singleAllowance = configuredTimeout > 0 ? Double(configuredTimeout) : 30
        let multiAllowance = configuredTimeout > 0 ? Double(configuredTimeout) : 8

        _ = await service.search(keyword: "书", page: 1, source: measuredFast)
        let single = try #require(await transport.requests().first)
        #expect(single.timeoutInterval == singleAllowance)

        _ = await service.search(keyword: "书", sources: [measuredFast, untested])
        let multi = await transport.requests().dropFirst()
        #expect(multi.count == 2)
        #expect(multi.allSatisfy { $0.timeoutInterval == multiAllowance })
    }

    @Test @MainActor func complexSourcesCannotOccupyEverySearchSlot() async throws {
        let webView = DelayedPerformanceWebView()
        var sources = (0..<8).map { source("web\($0)") }
        for index in sources.indices {
            sources[index].searchUrl = #"/search,{"webView":true}"#
        }
        let fast = source("fast")
        sources.append(fast)
        var outcomes: [SourceSearchOutcome] = []
        let service = BookSearchService(transport: PerformanceSearchTransport(), webViewExecutor: webView, history: .init())
        for await value in service.searchOutcomes(keyword: "书", sources: sources, maximumConcurrentSources: 8) {
            outcomes.append(value)
        }
        #expect(outcomes.first?.sourceID == fast.id)
        #expect(webView.maximumRunning == 4)
        #expect(outcomes.count == 9)
    }

    @Test func preferredSourcesRunBeforeUnknownSourcesAndDuplicateIDsRunOnce() async {
        let transport = PerformanceSearchTransport()
        let service = BookSearchService(transport: transport, history: .init())
        let sources = [source("a"), source("b"), source("a")]
        var results: [String] = []
        for await outcome in service.searchOutcomes(keyword: "书", sources: sources, maximumConcurrentSources: 1, preferredSourceIDs: [sources[1].id]) {
            results.append(outcome.sourceID)
        }
        #expect(results == [sources[1].id, sources[0].id])
        #expect(await transport.requests().count == 2)
    }

    @Test func prioritizesConsistentlyFastMatchesWithinSuccessfulSources() async {
        let history = BookSearchHistory()
        let slow = source("slow"), fast = source("fast")
        let input = [slow, fast]
        let now = Date()
        for source in input {
            let book = SearchBook(bookURL: "book", origin: source.id, originName: source.bookSourceName, type: 0, name: "书")
            let result = SourceSearchOutcome(sourceID: source.id, books: [book], diagnostics: [])
            for seconds in (source.id == fast.id ? [0.1, 8, 0.2] : [2, 3, 4]) {
                await history.record(result, duration: seconds, now: now)
            }
        }
        #expect(await history.ordered(input, preferred: [], now: now).map(\.id) == [fast.id, slow.id])
        #expect(await history.ordered(input, preferred: [slow.id], now: now) == input)
        #expect(await history.ordered(input, preferred: [], now: now.addingTimeInterval(90_000)) == input)

        let service = BookSearchService(transport: PerformanceSearchTransport(), history: history)
        var arrivals: [String] = []
        for await result in service.searchOutcomes(keyword: "书", sources: input, maximumConcurrentSources: 1) {
            arrivals.append(result.sourceID)
        }
        #expect(arrivals == [fast.id, slow.id])
    }

    @Test func historySurvivesRelaunchAndFailuresRemainEligibleForRecovery() async {
        let suite = "search.history.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let history = BookSearchHistory(defaults: UserDefaults(suiteName: suite)!)
        let a = source("a"), b = source("b")
        let now = Date()
        let book = SearchBook(bookURL: "book", origin: a.id, originName: "A", type: 0, name: "书")
        await history.record(.init(sourceID: a.id, books: [book], diagnostics: []), now: now)
        await history.flush()
        let reloaded = BookSearchHistory(defaults: UserDefaults(suiteName: suite)!)
        #expect(await reloaded.ordered([b, a], preferred: [], now: now).map(\.id) == [a.id, b.id])
        await reloaded.record(.init(sourceID: a.id, books: [], diagnostics: [
            .init(severity: .error, code: "search.request", message: "offline", rule: "")
        ]), now: now)
        #expect(await reloaded.ordered([a, b], preferred: [], now: now).map(\.id) == [b.id, a.id])
        #expect(await reloaded.ordered([a, b], preferred: [], now: now.addingTimeInterval(301)).map(\.id) == [a.id, b.id])
    }

    @Test func multiSourceRequestsHaveShorterTimeoutWithoutChangingSingleSourceAllowance() async {
        let transport = PerformanceSearchTransport()
        let service = BookSearchService(transport: transport, history: .init())
        let a = source("a"), b = source("b")
        _ = await service.search(keyword: "书", sources: [a, b])
        let multi = await transport.requests()
        #expect(multi.allSatisfy { $0.timeoutInterval <= 8 })
        _ = await service.search(keyword: "书", page: 1, source: a)
        #expect(await transport.requests().last?.timeoutInterval == 30)
    }

    @Test func incrementalMergeKeepsRelevanceOriginsAndCanReplaceCachedMetadata() {
        var accumulator = BookSearchAccumulator()
        let cached = SearchBook(bookURL: "old", origin: "a", originName: "A", type: 0, name: "书", author: "作者")
        let fresh = SearchBook(bookURL: "fresh", origin: "b", originName: "B", type: 0, name: "书", author: "作者")
        accumulator.add([.init(bookURL: "other", origin: "a", originName: "A", type: 0, name: "其他"), cached])
        accumulator.add([fresh], replacingExisting: true)
        let results = accumulator.results(keyword: "书")
        #expect(results.map(\.bookURL) == ["fresh", "other"])
        #expect(results[0].origins == ["a", "b"])
    }

    @Test func cacheQueryUsesLiteralKeywordAndDoesNotRequireDecodingSourceCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appending(path: "cache.sqlite3"))
        try await database.replaceBookSources([.init(bookSourceUrl: "source", bookSourceName: "源")])
        let repository = SQLiteSearchBookRepository(database: database)
        let exact = SearchBook(bookURL: "exact", origin: "source", originName: "源", type: 0, name: "Swift")
        let literal = SearchBook(bookURL: "literal", origin: "source", originName: "源", type: 0, name: "100% 小说")
        try await repository.put([exact, literal])
        #expect(try await repository.cachedMatches(keyword: "%").map(\.bookURL) == ["literal"])
        #expect(try await repository.cachedMatches(keyword: "swift").map(\.bookURL) == ["exact"])
        #expect(try await repository.cachedMatches(keyword: "").isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func blockingBodyJavaScriptDoesNotBlockOtherSourcesNetworkPolicy() async throws {
        let gate = BlockingSearchJavaScriptLoader()
        defer { gate.release() }
        let policy = SourceNetworkPolicy(javaScript: .init(networkLoader: gate))
        var prepared = try LegadoURLBuilder().prepare("https://body.example/search")
        prepared.bodyJavaScript = "java.ajax('https://gate.example/body')"
        let blockingPrepared = prepared
        let transport = PerformanceSearchTransport()
        let slow = Task {
            try await policy.execute(blockingPrepared, source: source("body"), transport: transport, timeout: 1)
        }
        var started = gate.started.makeAsyncIterator()
        _ = await started.next()
        let plain = try await policy.execute(LegadoURLBuilder().prepare("https://plain.example/search"),
                                              source: source("plain"), transport: transport, timeout: 1)
        #expect(plain.statusCode == 200)
        #expect(!gate.didTimeOut)
        gate.release()
        #expect(try await slow.value.decodedText == "released")
    }

    @Test @MainActor func batchTestOptionsCapItemsComplexConcurrencyAndSkipHistory() async throws {
        let webView = DelayedPerformanceWebView()
        let history = BookSearchHistory()
        var sources = (0..<4).map { idx -> BookSource in
            var s = source("web-\(idx)")
            s.searchUrl = #"/search,{"webView":true}"#
            return s
        }
        var manyItems = source("many")
        manyItems.searchUrl = "/many?q={{key}}"
        sources.append(manyItems)

        let started = StartedSourceRecorder()
        let service = BookSearchService(
            transport: ManyItemsSearchTransport(itemCount: 80),
            webViewExecutor: webView,
            history: history
        )
        var outcomes: [String: SourceSearchOutcome] = [:]
        for await value in service.searchOutcomes(
            keyword: "书",
            sources: sources,
            maximumConcurrentSources: 6,
            includeDisabled: true,
            maximumConcurrentComplexSources: 1,
            maximumItemsPerSource: 20,
            maximumResponseBytes: 4 * 1_024 * 1_024,
            recordHistory: false,
            onSourceStarted: { id in started.record(id) }
        ) {
            outcomes[value.sourceID] = value
        }
        #expect(outcomes.count == 5)
        #expect(webView.maximumRunning == 1)
        #expect(outcomes[manyItems.id]?.books.count == 20)
        #expect(started.ids().count == 5)
    }

    @Test func urlSessionTransportRejectsResponsesExceedingConfiguredByteLimit() async throws {
        let server = try OversizedResponseLoopbackServer(bodyBytes: 64 * 1_024)
        let port = try await server.start()
        defer { server.stop() }

        let transport = URLSessionHTTPTransport()
        var prepared = try LegadoURLBuilder().prepare("http://127.0.0.1:\(port)/large")
        prepared.maximumResponseBytes = 4 * 1_024

        do {
            _ = try await transport.data(for: prepared.urlRequest(timeout: 5))
            Issue.record("超大响应应被字节上限拦截")
        } catch let error as URLError {
            #expect(error.code == .dataLengthExceedsMaximum)
        }
    }

    @Test func complexSourceDetectionCoversJsLibSearchRulesAndInlineExpressions() {
        let plain = source("plain")
        #expect(!BookSearchService.isComplexSource(plain))

        var withPage = source("paged")
        withPage.searchUrl = "/search?q={{key}}&p={{page}}"
        #expect(!BookSearchService.isComplexSource(withPage))

        var withJsLib = source("jslib")
        withJsLib.jsLib = "function helper() { return 'ok'; }"
        #expect(BookSearchService.isComplexSource(withJsLib))

        var withRuleJS = source("rulejs")
        withRuleJS.ruleSearch?.bookList = "@js:JSON.parse(result).books"
        #expect(BookSearchService.isComplexSource(withRuleJS))

        var withInlineExpr = source("inline")
        withInlineExpr.searchUrl = "/search?q={{java.put('k', key)}}"
        #expect(BookSearchService.isComplexSource(withInlineExpr))

        var withHeaderJS = source("headerjs")
        withHeaderJS.header = #"{"X-Sign":"{{source.getKey()}}"}"#
        #expect(BookSearchService.isComplexSource(withHeaderJS))
    }

    @Test func synchronousJavaScriptRequestsEnforceBatchMaximumResponseBytes() async throws {
        let server = try OversizedResponseLoopbackServer(bodyBytes: 64 * 1_024)
        let port = try await server.start()
        defer { server.stop() }

        var directSource = source("js-direct-large")
        directSource.searchUrl = """
        @js:
        var resp = java.get('http://127.0.0.1:\(port)/large');
        'https://unused.example/search?len=' + resp.body().length
        """

        var ajaxSource = source("js-ajax-large")
        ajaxSource.searchUrl = """
        @js:
        var body = java.ajax('http://127.0.0.1:\(port)/large');
        if (body.length > 4096) { throw new Error('unbounded:' + body.length); }
        throw new Error('bounded:' + body)
        """

        let service = BookSearchService(transport: PerformanceSearchTransport(), history: .init())
        var outcomes: [String: SourceSearchOutcome] = [:]
        for await outcome in service.searchOutcomes(
            keyword: "书",
            sources: [directSource, ajaxSource],
            maximumConcurrentSources: 2,
            includeDisabled: true,
            maximumConcurrentComplexSources: 1,
            maximumResponseBytes: 4 * 1_024,
            recordHistory: false
        ) {
            outcomes[outcome.sourceID] = outcome
        }

        let directError = try #require(outcomes[directSource.id]?.diagnostics.first(where: { $0.severity == .error }))
        #expect(directError.message.contains("JavaScript"))

        let ajaxError = try #require(outcomes[ajaxSource.id]?.diagnostics.first(where: { $0.severity == .error }))
        #expect(ajaxError.message.contains("bounded:"))
        #expect(!ajaxError.message.contains("unbounded:"))
    }

    @Test func oversizedJavaScriptLibraryDiagnosticRuleIsClamped() throws {
        var large = source("large-lib")
        large.jsLib = String(repeating: "a", count: 200_000)
        do {
            _ = try JavaScriptRuleEvaluator().evaluate(
                script: "1",
                result: .null,
                executionContext: .init(source: large)
            )
            Issue.record("超过上限的 jsLib 应抛出资源限制错误")
        } catch let error as RuleEngineError {
            #expect(error.diagnostic.rule.count <= RuleDiagnostic.maximumRuleLength + 1)
            #expect(error.diagnostic.rule.hasSuffix("…"))
        }
    }

    private func source(_ name: String) -> BookSource {
        var value = BookSource(bookSourceUrl: "https://\(name).example", bookSourceName: name)
        value.searchUrl = "/search?q={{key}}"
        value.ruleSearch = .init(bookList: "$.books", name: "$.name", author: "$.author", bookUrl: "$.url")
        return value
    }
}

@MainActor private final class DelayedPerformanceWebView: SourceWebViewRequestExecuting {
    private var running = 0
    private(set) var maximumRunning = 0
    func execute(_ prepared: PreparedRequest, source: BookSource, timeout: TimeInterval) async throws -> HTTPResponse {
        running += 1
        maximumRunning = max(maximumRunning, running)
        defer { running -= 1 }
        try await Task.sleep(for: .milliseconds(200))
        return .init(data: Data(#"{"books":[{"name":"书","author":"作者","url":"/book"}]}"#.utf8),
                     statusCode: 200, headers: [:], finalURL: prepared.url)
    }
}

private actor PerformanceSearchTransport: HTTPTransport {
    private var recorded: [URLRequest] = []
    func data(for request: URLRequest) async throws -> HTTPResponse {
        recorded.append(request)
        return .init(data: Data(#"{"books":[{"name":"书","author":"作者","url":"/book"}]}"#.utf8),
                     statusCode: 200, headers: [:], finalURL: request.url!)
    }
    func requests() -> [URLRequest] { recorded }
}

private final class BlockingSearchJavaScriptLoader: JavaScriptNetworkLoading, @unchecked Sendable {
    let started: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var timedOut = false
    var didTimeOut: Bool { lock.withLock { timedOut } }
    init() {
        (started, continuation) = AsyncStream.makeStream(of: Void.self)
    }
    func load(_ request: URLRequest) throws -> HTTPResponse {
        continuation.yield(())
        if semaphore.wait(timeout: .now() + 2) == .timedOut {
            lock.withLock { timedOut = true }
            throw URLError(.timedOut)
        }
        return .init(data: Data("released".utf8), statusCode: 200, headers: [:], finalURL: request.url!)
    }
    func release() { semaphore.signal() }
}

private final class StartedSourceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func record(_ id: String) { lock.withLock { values.append(id) } }
    func ids() -> [String] { lock.withLock { values } }
}

private actor ManyItemsSearchTransport: HTTPTransport {
    private let payload: Data

    init(itemCount: Int) {
        let books = (0..<itemCount).map { #"{"name":"书\#($0)","author":"作者","url":"/book/\#($0)"}"# }
        payload = Data("{\"books\":[\(books.joined(separator: ","))]}".utf8)
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        .init(data: payload, statusCode: 200, headers: [:], finalURL: request.url!)
    }
}

private final class OversizedResponseLoopbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "legado.oversized.loopback.test")
    private let listener: NWListener
    private let bodyBytes: Int
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(bodyBytes: Int) throws {
        self.bodyBytes = bodyBytes
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.continuation = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self, let continuation = self.continuation else { return }
                    if case .ready = state, let port = self.listener.port {
                        self.continuation = nil
                        continuation.resume(returning: port.rawValue)
                    } else if case .failed(let error) = state {
                        self.continuation = nil
                        continuation.resume(throwing: error)
                    }
                }
                let size = self.bodyBytes
                self.listener.newConnectionHandler = { connection in
                    connection.start(queue: self.queue)
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                        var response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n".utf8)
                        response.append(Data(repeating: 0x41, count: size))
                        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
                self.listener.start(queue: self.queue)
            }
        }
    }

    func stop() { listener.cancel() }
}
