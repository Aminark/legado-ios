import Combine
import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct SourceCatalogIndexTests {
    @Test func catalogIndexTracksGroupsCountsAndDirectLookup() async {
        var alpha = BookSource(bookSourceUrl: "https://alpha.example.com", bookSourceName: "星辰小说")
        alpha.bookSourceGroup = "玄幻,精选"
        alpha.enabled = true
        alpha.weight = 10

        var beta = BookSource(bookSourceUrl: "https://beta.example.com", bookSourceName: "古风书屋")
        beta.bookSourceGroup = "精选"
        beta.enabled = false
        beta.weight = 5

        var gamma = BookSource(bookSourceUrl: "https://gamma.example.com", bookSourceName: "散落站")
        gamma.bookSourceGroup = nil
        gamma.enabled = true
        gamma.weight = 1

        let model = SourceLibraryModel.demo(sources: [alpha, beta, gamma])
        await model.load()

        #expect(model.enabledCount == 2)
        #expect(model.groups == ["精选", "玄幻"])
        #expect(model.groupCounts["精选"] == 2)
        #expect(model.groupCounts["玄幻"] == 1)
        #expect(model.catalogIndex.ungroupedCount == 1)
        #expect(model.entries(inGroup: "精选").map(\.id) == [alpha.id, beta.id])
        #expect(model.source(id: beta.id)?.bookSourceName == "古风书屋")

        let revisionBefore = model.catalogRevision
        await model.setEnabled(false, for: alpha.id)
        #expect(model.catalogRevision != revisionBefore)
        #expect(model.enabledCount == 1)
        #expect(model.source(id: alpha.id)?.enabled == false)

        await model.remove(sourceIDs: [beta.id])
        #expect(model.groupCounts["精选"] == 1)
        #expect(model.entries(inGroup: "精选").map(\.id) == [alpha.id])
    }

    @Test func catalogIndexFiltersAndSortsLargeListsAccurately() {
        let sources: [BookSource] = (0..<1500).map { i in
            var s = BookSource(
                bookSourceUrl: "https://site-\(i).example.org",
                bookSourceName: i == 777 ? "目标独角兽书源" : "测试书源 \(i)"
            )
            s.bookSourceGroup = i % 3 == 0 ? "玄幻" : (i % 3 == 1 ? "都市" : nil)
            s.enabled = i % 2 == 0
            s.weight = 1500 - i
            s.respondTime = Int64(i * 10)
            s.customOrder = i
            return s
        }

        let index = SourceCatalogIndex(sources: sources)
        #expect(index.entries.count == 1500)
        #expect(index.enabledCount == 750)
        #expect(index.ungroupedCount == 500)

        let byKeyword = index.query(group: nil, searchText: "独角兽", sort: .manual, descending: false)
        #expect(byKeyword.map(\.id) == ["https://site-777.example.org"])

        let byHost = index.query(group: "都市", searchText: "SITE-100.EXAMPLE", sort: .manual, descending: false)
        #expect(byHost.map(\.id) == ["https://site-100.example.org"])

        let sortedWeight = index.query(group: "", searchText: "", sort: .weight, descending: false)
        #expect(sortedWeight.count == 500)
        #expect(sortedWeight.first?.weight == 1)
        #expect(sortedWeight.last?.weight == 1498)
    }

    @Test func batchTestHandlesSixHundredSourcesWithDuplicatesSkippedAndThrottledPublishes() async {
        var sources: [BookSource] = (0..<600).map { index in
            var source = BookSource(
                bookSourceUrl: "https://batch-\(index).example.org",
                bookSourceName: "批量源 \(index)"
            )
            if index % 20 == 0 {
                source.searchUrl = nil
            } else {
                source.searchUrl = "/search?q={{key}}"
                source.ruleSearch = .init(
                    bookList: "$.books",
                    name: "$.name",
                    author: "$.author",
                    bookUrl: "$.url"
                )
            }
            return source
        }
        // Append duplicate IDs to verify batch test never traps on duplicate keys.
        sources[1].ruleSearch?.checkKeyWord = "限定书名"
        sources.append(sources[1])
        sources.append(sources[2])

        let service = BookSearchService(
            transport: BatchScaleTestTransport(),
            networkPolicy: .init(),
            history: .init()
        )
        let model = SourceBatchTestModel(
            service: service,
            publishInterval: 0.15,
            maximumConcurrentSources: 32
        )

        var publishCount = 0
        let cancellable = model.$snapshot.dropFirst().sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        model.start(sources: sources, keyword: "测试")
        await model.waitUntilFinished()

        #expect(!model.isTesting)
        #expect(model.skippedCount == 30)
        #expect(model.totalCount == 570)
        #expect(model.completedCount == 570)
        // Empty result pages are inconclusive and never selected for cleanup.
        let passed = model.statuses.values.filter {
            if case .passed = $0 { return true }
            return false
        }.count
        let stillTesting = model.statuses.values.filter { $0 == .testing }.count
        #expect(stillTesting == 0)
        let misses = model.statuses.values.filter { if case .noMatch = $0 { return true }; return false }.count
        #expect(model.statuses[sources[1].id] == .noMatch("限定书名"))
        #expect(misses == 299)
        #expect(passed + misses + model.failedCount == 570)
        #expect(model.selectedFailedIDs == [sources[3].id])
        #expect(model.selectedFailedIDs.count == model.failedCount)
        #expect(publishCount < 100)
    }

    @Test func batchTestClampsOversizedDiagnosticErrorMessages() async {
        var broken = BookSource(bookSourceUrl: "https://broken-long-error.example", bookSourceName: "长错误源")
        broken.searchUrl = "@js:throw new Error('" + String(repeating: "错", count: 600) + "')"
        let model = SourceBatchTestModel(
            service: BookSearchService(transport: BatchScaleTestTransport(), networkPolicy: .init(), history: .init()),
            publishInterval: 0
        )

        model.start(sources: [broken], keyword: "测试")
        await model.waitUntilFinished()

        guard case .failed(let message)? = model.statuses[broken.id] else {
            Issue.record("预期记录为失败状态")
            return
        }
        #expect(message.count <= 241)
        #expect(message.hasSuffix("…"))
    }

    @Test func failedBulkSaveForcesFullSaveOnQueuedSingleUpdate() async throws {
        let first = BookSource(bookSourceUrl: "https://a.test", bookSourceName: "源A")
        let second = BookSource(bookSourceUrl: "https://b.test", bookSourceName: "源B")
        let repository = FailingFirstSaveSourceRepository(sources: [first, second])
        let model = SourceLibraryModel(repository: repository)
        await model.load()

        let deleteTask = Task { await model.remove(sourceIDs: [first.id]) }
        await repository.waitForFirstSave()
        let toggleTask = Task { await model.setEnabled(false, for: second.id) }
        while model.sources.first(where: { $0.id == second.id })?.enabled != false {
            await Task.yield()
        }
        await repository.finishFirstSave()
        await deleteTask.value
        await toggleTask.value

        #expect(await repository.load().map(\.id) == [second.id])
        #expect(await repository.load().first?.enabled == false)
        #expect(await repository.singleUpdateCallCount == 0)
    }
}

private actor FailingFirstSaveSourceRepository: BookSourceRepository {
    private var stored: [BookSource]
    private var failedFirst = false
    private var paused = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var singleUpdateCallCount = 0

    init(sources: [BookSource]) { self.stored = sources }

    func load() -> [BookSource] { stored }

    func save(_ sources: [BookSource]) async throws {
        if !failedFirst {
            failedFirst = true
            paused = true
            await withCheckedContinuation { continuation = $0 }
            throw CocoaError(.fileWriteOutOfSpace)
        }
        stored = sources
    }

    func saveUpdate(_ source: BookSource, in sources: [BookSource]) async throws {
        singleUpdateCallCount += 1
        if let index = stored.firstIndex(where: { $0.id == source.id }) {
            stored[index] = source
        }
    }

    func waitForFirstSave() async { while !paused { await Task.yield() } }
    func finishFirstSave() { continuation?.resume(); continuation = nil }
}

private actor BatchScaleTestTransport: HTTPTransport {
    private let okPayload = Data(#"{"books":[{"name":"测试书","author":"作者","url":"/b/1"}]}"#.utf8)
    private let emptyPayload = Data(#"{"books":[]}"#.utf8)

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let host = request.url?.host ?? ""
        let number = Int(host.split(separator: ".").first?.replacingOccurrences(of: "batch-", with: "") ?? "") ?? 0
        if number == 3 { throw URLError(.cannotConnectToHost) }
        if number == 1, URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value != "限定书名" {
            throw URLError(.badURL)
        }
        let payload = number.isMultiple(of: 2) ? okPayload : emptyPayload
        return .init(data: payload, statusCode: 200, headers: [:], finalURL: request.url!)
    }
}
