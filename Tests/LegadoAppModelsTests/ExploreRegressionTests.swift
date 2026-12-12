import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct ExploreRegressionTests {
    @Test func controlsOnlySourceUsesStoredValuesAndRegeneratesItsMenuOnDemand() async throws {
        var source = BookSource(bookSourceUrl: "https://\(UUID().uuidString).test", bookSourceName: "动态发现")
        source.exploreUrl = #"""
        @js:JSON.stringify([
            {title:'筛选',viewName:"'筛选 · ' + infoMap['排序']"},
            {title:'关键词',type:'text',action:"java.toast('搜索：' + result)"},
            {title:'完结',type:'toggle',chars:['否',null,'是'],default:'是',action:"java.toast(result)"},
            {title:'排序',type:'select',chars:['人气','更新'],action:"infoMap['sort'] = result"},
            {title:'应用',type:'button',viewName:"'应用' + (infoMap['关键词'] || '')",
             action:"infoMap['已应用'] = infoMap['sort']; java.toast('已更新'); java.refreshExplore()"}
        ].concat(infoMap['已应用'] ? [{title:infoMap['已应用'],url:'/books'}] : []))
        """#
        let service = BookExploreService()
        defer { service.saveExploreInfoMap([:], for: source) }
        let model = ExploreSourceViewModel(source: source, service: service, demoBooks: [])
        await model.load()

        #expect(model.state == .choosingKind)
        #expect(model.hasKindMenu)
        #expect(model.selectedKind == nil)
        #expect(model.infoMap == ["完结": "是", "排序": "人气"])
        try #require(model.kinds.map(\.title) == ["关键词", "完结", "排序", "应用"])
        let heading = try #require(model.sections.first?.heading)
        #expect(model.displayName(for: heading) == "筛选 · 人气")
        let controls = model.kinds
        await model.submitText(for: controls[0], value: "银河")
        #expect(model.toastMessage == "搜索：银河")
        #expect(model.displayName(for: controls[3]) == "应用银河")
        await model.cycleToggle(controls[1])
        #expect(model.infoMap["完结"] == "否")
        #expect(model.toastMessage == "否")
        await model.selectOption(for: controls[2], value: "更新")
        #expect(model.displayName(for: heading) == "筛选 · 更新")
        #expect(model.infoMap["sort"] == "更新")
        #expect(model.kinds == controls)
        await model.triggerButton(controls[3])

        #expect(model.diagnostics.isEmpty)
        #expect(model.toastMessage == "已更新")
        #expect(model.state == .choosingKind)
        #expect(model.kinds.map(\.title) == ["关键词", "完结", "排序", "应用", "更新"])
        #expect(model.kinds.last?.navigableURL == "/books")
        #expect(model.infoMap["关键词"] == "银河")
        #expect(model.infoMap["完结"] == "否")
        #expect(model.infoMap["排序"] == "更新")
        #expect(model.infoMap == service.loadExploreInfoMap(for: source))
    }

    @Test func sessionOnlyValuesSurviveRefreshAndPaginationWithoutChangingStoredChoices() async throws {
        let transport = ControlledExploreTransport()
        defer { Task { await transport.cancelAll() } }
        let service = BookExploreService(transport: transport)
        var source = BookSource(bookSourceUrl: "https://\(UUID().uuidString.lowercased()).test", bookSourceName: "临时筛选")
        defer { service.saveExploreInfoMap([:], for: source) }
        source.exploreUrl = #"""
        @js:JSON.stringify([
            {title:'分类',type:'text',action:'infoMap.save(0, false); java.refreshExplore()'},
            {title:infoMap.get('分类'),url:"/list/{{infoMap.get('分类')}}?p={{page}}"}
        ])
        """#
        source.ruleExplore = .init(bookList: "$.books", name: "$.name", bookUrl: "$.url")
        service.saveExploreInfoMap(["分类": "stored"], for: source)
        let model = ExploreSourceViewModel(source: source, service: service)
        await model.load()
        await model.submitText(for: try #require(model.kinds.first), value: "temporary")
        let category = try #require(model.kinds.last)
        #expect(category.title == "temporary")
        let first = Task { await model.select(kind: category) }
        try await waitUntil { await transport.count == 1 }
        try await transport.succeed(0, name: "第一本")
        await first.value
        model.loadNextPageIfNeeded(current: try #require(model.books.first))
        try await waitUntil { await transport.count == 2 }
        try await transport.succeed(1, name: "第二本")
        try await waitUntil { !model.isLoadingMore }
        #expect(await transport.urls() == [1, 2].map { "\(source.id)/list/temporary?p=\($0)" })
        #expect(service.loadExploreInfoMap(for: source) == ["分类": "stored"])
    }

    @Test func mixedMenuPreservesControlOrderAndValuesWithoutActions() async throws {
        var source = BookSource(bookSourceUrl: "https://\(UUID().uuidString).test", bookSourceName: "混合发现")
        source.exploreUrl = #"""
        [{"title":"热门","url":"/hot","viewName":"infoMap['关键词'] || '热门'"},
         {"title":"关键词","type":"text"},{"title":"排序","type":"toggle","chars":[null]},
         {"title":"来源","type":"select","chars":["全部","连载"]}]
        """#
        let service = BookExploreService()
        defer { service.saveExploreInfoMap([:], for: source) }
        let model = ExploreSourceViewModel(source: source, service: service, demoBooks: [])
        await model.load()
        #expect(model.state == .choosingKind)
        try #require(model.kinds.map(\.controlKind) == [.url, .text, .toggle, .select])
        let items = model.kinds
        await model.submitText(for: items[1], value: "传奇")
        await model.cycleToggle(items[2])
        await model.selectOption(for: items[3], value: "无效")
        #expect(model.infoMap["来源"] == "全部")
        await model.selectOption(for: items[3], value: "连载")
        #expect(model.displayName(for: items[0]) == "传奇")
        #expect(service.loadExploreInfoMap(for: source) == ["关键词": "传奇", "来源": "连载"])
        await model.select(kind: items[0])
        #expect(model.state == .ready)
        model.showKindMenu()
        #expect(model.kinds == items)
        #expect(model.infoMap["来源"] == "连载")
    }

    @Test func ungroupedURLSourceStillOpensFirstCategoryAutomatically() async throws {
        let transport = ControlledExploreTransport()
        defer { Task { await transport.cancelAll() } }
        let model = model(transport)
        let initial = Task { await model.load() }
        try await waitUntil { await transport.count == 1 }
        try await transport.succeed(0, name: "首本")
        await initial.value
        #expect(!model.hasKindMenu)
        #expect(model.state == .ready)
        #expect(model.selectedKind == kind("a"))
        #expect(model.books.map(\.name) == ["首本"])
        #expect(await transport.urls() == ["https://explore-model.test/a?page=1"])
    }

    @Test func groupedSourceOpensItsMenuBeforeRequestingABookList() async throws {
        actor MenuTransport: HTTPTransport {
            var urls: [URL] = []
            func data(for request: URLRequest) async throws -> HTTPResponse {
                let url = try #require(request.url)
                urls.append(url)
                return .init(data: Data(#"{"books":[{"name":"本周作品","url":"/novel"}]}"#.utf8),
                             statusCode: 200, headers: [:], finalURL: url)
            }
        }
        let transport = MenuTransport()
        var source = BookSource(bookSourceUrl: "https://explore-model.test", bookSourceName: "分组发现")
        source.exploreUrl = #"@js:JSON.stringify([{title:'关注',url:'/a?page={{page}}'},{title:'榜单',url:''},{title:'本周',url:'/b?page={{page}}'}])"#
        source.ruleExplore = .init(bookList: "$.books", name: "$.name", bookUrl: "$.url")
        let model = ExploreSourceViewModel(source: source, service: .init(transport: transport, networkPolicy: .init()))

        await model.load()
        #expect(model.state == .choosingKind)
        #expect(model.sections.map(\.title) == [nil, "榜单"])
        #expect(await transport.urls.isEmpty)
        let kind = try #require(model.kinds.last)
        await model.select(kind: kind)
        #expect(await transport.urls.map(\.absoluteString) == ["https://explore-model.test/b?page=1"])
        #expect(model.books.map(\.name) == ["本周作品"])
        model.showKindMenu()
        #expect(model.state == .choosingKind)
        #expect(model.selectedKind == nil)
    }

    @Test func failedPageCanBeRetriedWithoutDroppingResultsOrSkippingThePage() async throws {
        let transport = ControlledExploreTransport()
        defer { Task { await transport.cancelAll() } }
        let model = model(transport)
        let initial = Task { await model.load() }
        try await waitUntil { await transport.count == 1 }
        try await transport.succeed(0, name: "first")
        await initial.value
        let first = try #require(model.books.last)

        model.loadNextPageIfNeeded(current: first)
        try await waitUntil { await transport.count == 2 }
        try await transport.fail(1)
        try await waitUntil { !model.isLoadingMore }
        #expect(model.books.map(\.name) == ["first"])
        #expect(model.paginationError != nil)
        #expect(model.state == .ready)

        model.retryNextPage()
        try await waitUntil { await transport.count == 3 }
        try await transport.succeed(2, name: "second")
        try await waitUntil { !model.isLoadingMore }

        #expect(model.books.map(\.name) == ["first", "second"])
        #expect(model.paginationError == nil)
        #expect(await transport.urls() == [
            "https://explore-model.test/a?page=1",
            "https://explore-model.test/a?page=2",
            "https://explore-model.test/a?page=2"
        ])
    }

    @Test func switchingAwayAndBackIgnoresTheEarlierRequestForTheSameKind() async throws {
        let transport = ControlledExploreTransport()
        defer { Task { await transport.cancelAll() } }
        let model = model(transport)
        let firstA = Task { await model.select(kind: kind("a")) }
        try await waitUntil { await transport.count == 1 }
        let middleB = Task { await model.select(kind: kind("b")) }
        try await waitUntil { await transport.count == 2 }
        let latestA = Task { await model.select(kind: kind("a")) }
        try await waitUntil { await transport.count == 3 }

        try await transport.succeed(2, name: "latest-a")
        await latestA.value
        try await transport.succeed(0, name: "obsolete-a")
        await firstA.value
        try await transport.succeed(1, name: "obsolete-b")
        await middleB.value

        #expect(model.selectedKind == kind("a"))
        #expect(model.books.map(\.name) == ["latest-a"])
        #expect(model.state == .ready)
    }

    @Test func cancelledOldPageCannotClearTheNewKindsLoadingState() async throws {
        let transport = ControlledExploreTransport()
        defer { Task { await transport.cancelAll() } }
        let model = model(transport)
        let initialA = Task { await model.select(kind: kind("a")) }
        try await waitUntil { await transport.count == 1 }
        try await transport.succeed(0, name: "a-first")
        await initialA.value
        model.loadNextPageIfNeeded(current: try #require(model.books.last))
        try await waitUntil { await transport.count == 2 }

        let initialB = Task { await model.select(kind: kind("b")) }
        try await waitUntil { await transport.count == 3 }
        #expect(!model.isLoadingMore)
        try await transport.succeed(2, name: "b-first")
        await initialB.value
        model.loadNextPageIfNeeded(current: try #require(model.books.last))
        try await waitUntil { await transport.count == 4 }
        try await transport.succeed(1, name: "a-obsolete-page")
        // Let the cancelled request unwind while B's next page is still held.
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.isLoadingMore)
        #expect(model.books.map(\.name) == ["b-first"])

        try await transport.succeed(3, name: "b-second")
        try await waitUntil { !model.isLoadingMore }
        #expect(model.books.map(\.name) == ["b-first", "b-second"])
    }

    private func kind(_ name: String) -> ExploreKind {
        .init(title: name, url: "/\(name)?page={{page}}")
    }

    private func model(_ transport: ControlledExploreTransport) -> ExploreSourceViewModel {
        var source = BookSource(bookSourceUrl: "https://explore-model.test", bookSourceName: "发现测试")
        source.exploreUrl = "a::/a?page={{page}}&&b::/b?page={{page}}"
        source.ruleExplore = .init(bookList: "$.books", name: "$.name", bookUrl: "$.url")
        return .init(source: source, service: .init(transport: transport, networkPolicy: .init()))
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await !condition() {
            try #require(ContinuousClock.now < deadline, "Explore request did not settle")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor ControlledExploreTransport: HTTPTransport {
    private var requests: [URLRequest] = []
    private var pending: [Int: CheckedContinuation<HTTPResponse, Error>] = [:]
    var count: Int { requests.count }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let index = requests.count
        requests.append(request)
        // Intentionally allow a response after cancellation to reproduce the
        // common case where a transport cannot stop work already in progress.
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }

    func succeed(_ index: Int, name: String) throws {
        let pendingContinuation = pending.removeValue(forKey: index)
        let continuation = try #require(pendingContinuation)
        let url = try #require(requests[index].url)
        continuation.resume(returning: .init(
            data: Data(#"{"books":[{"name":"\#(name)","url":"/book/\#(name)"}]}"#.utf8),
            statusCode: 200, headers: [:], finalURL: url
        ))
    }

    func fail(_ index: Int) throws {
        let pendingContinuation = pending.removeValue(forKey: index)
        let continuation = try #require(pendingContinuation)
        continuation.resume(throwing: URLError(.notConnectedToInternet))
    }

    func urls() -> [String] { requests.compactMap(\.url).map(\.absoluteString) }

    func cancelAll() {
        let values = pending.values
        pending = [:]
        for value in values { value.resume(throwing: CancellationError()) }
    }
}
