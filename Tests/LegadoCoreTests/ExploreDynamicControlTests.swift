import Foundation
import Testing
@testable import LegadoCore

private struct DynamicExploreTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        #expect(url.path == "/list/sci")
        #expect(url.query == "p=2")
        #expect(request.value(forHTTPHeaderField: "X-Category") == "sci")
        let body = #"{"books":[{"name":"BOOK","url":"/b","intro":"<md>**简介**</md>"}]}"#
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

struct ExploreDynamicControlTests {
    private func makeSource() -> BookSource {
        .init(bookSourceUrl: "https://\(UUID().uuidString.lowercased()).invalid", bookSourceName: "动态发现")
    }

    @Test func decodesKindsAndInitializesOnlyMissingChoices() async throws {
        var source = makeSource()
        source.exploreUrl = #"""
            [
              {"title":"书单"},
              {"title":"最新","type":"url","url":"/new"},
              {"title":"过滤","type":"text","viewName":"'搜索'"},
              {"title":"过滤","type":"button","action":"java.refreshExplore()"},
              {"title":"连载","type":"toggle","chars":[null,"是","否"],"default":"否"},
              {"title":"排序","type":"select","chars":[null,1,2]}
            ]
            """#
        let service = BookExploreService()
        defer { service.saveExploreInfoMap([:], for: source) }
        let report = await service.kinds(for: source)
        #expect(report.diagnostics.isEmpty)
        #expect(report.kinds.map(\.controlKind) == [.groupHeader, .url, .text, .button, .toggle, .select])
        #expect(Set(report.kinds.map(\.id)).count == report.kinds.count)
        let input = try #require(report.kinds.first { $0.controlKind == .text })
        #expect(input.viewName == "'搜索'")
        #expect(await service.evaluateViewName(for: input, source: source, infoMap: [:]) == "搜索")
        #expect(report.kinds.last?.options == ["1", "2"])
        #expect(report.infoMap == ["连载": "否", "排序": "1"])
        #expect(service.loadExploreInfoMap(for: source) == ["连载": "否", "排序": "1"])
        service.saveExploreInfoMap(["连载": "是"], for: source)
        _ = await service.kinds(for: source)
        #expect(service.loadExploreInfoMap(for: source) == ["连载": "是", "排序": "1"])
    }

    @Test func actionReadsLoginAndCurrentValueThenPersistsOnlyControlState() async throws {
        var source = makeSource()
        source.jsLib = "function user() { return source.getLoginInfoMap().get('nickname'); }"
        let service = BookExploreService()
        let store = BookSourceRuntimeStore.shared
        let login = #"{"nickname":"小熊"}"#
        store.put(sourceID: source.id, key: "loginInfo", value: login)
        defer {
            service.saveExploreInfoMap([:], for: source)
            store.put(sourceID: source.id, key: "loginInfo", value: "")
        }
        let kind = ExploreKind(title: "关键词", type: "text", action: """
            infoMap.put('分类', result + '小说');
            infoMap.remove('旧值');
            infoMap['次数'] = 2;
            infoMap.putAll({状态: '已选'});
            infoMap.save();
            java.toast(user() + '选择了' + infoMap.get('分类'));
            java.refreshExplore();
            """, viewName: "@js:source.getTag() + '·' + infoMap['分类']")
        let action = await service.executeAction(for: kind, source: source, infoMap: ["关键词": "科幻", "旧值": "1"])
        #expect(action.diagnostics.isEmpty)
        #expect(action.infoMap == ["关键词": "科幻", "分类": "科幻小说", "次数": "2", "状态": "已选"])
        #expect(action.shouldRefreshExplore)
        #expect(action.toastMessage == "小熊选择了科幻小说")
        #expect(await service.evaluateViewName(for: kind, source: source, infoMap: action.infoMap) == "动态发现·科幻小说")
        #expect(BookExploreService().loadExploreInfoMap(for: source) == action.infoMap)
        #expect(service.loadExploreInfoMap(for: makeSource()).isEmpty)
        #expect(store.get(sourceID: source.id, key: "loginInfo") == login)
        let json = try #require(PersistentRuntimeCache.shared.get("infoMap_\(source.id)"))
        #expect(try JSONDecoder().decode([String: String].self, from: Data(json.utf8)) == action.infoMap)
    }

    @Test func failedScriptReportsDiagnosticWithoutLosingInput() async {
        let source = makeSource()
        let service = BookExploreService()
        defer { service.saveExploreInfoMap([:], for: source) }
        let input = ["内容": "读书"]
        let kind = ExploreKind(title: "内容", type: "text", action: "<js>throw new Error('测试')</js>")
        let action = await service.executeAction(for: kind, source: source, infoMap: input)
        #expect(action.diagnostics.first?.severity == .error)
        #expect(action.shouldRefreshExplore == false)
        #expect(action.toastMessage == nil)
        #expect(service.loadExploreInfoMap(for: source) == input)
    }

    @Test func deferredSaveUsesSecondsAndAllowsExplicitOptOut() async {
        let source = makeSource()
        let service = BookExploreService()
        let cache = PersistentRuntimeCache.shared
        let key = "infoMap_\(source.id)"
        defer { service.saveExploreInfoMap([:], for: source) }
        var button = ExploreKind(title: "设置", type: "button", action: "infoMap.save(60); infoMap.mode = 'saved'")
        let before = Int64(Date().timeIntervalSince1970 * 1_000)
        let result = await service.executeAction(for: button, source: source, infoMap: [:])
        let after = Int64(Date().timeIntervalSince1970 * 1_000)
        #expect(result.diagnostics.isEmpty)
        #expect(service.loadExploreInfoMap(for: source) == ["mode": "saved"])
        #expect(cache.get(key, now: before + 59_999) != nil)
        #expect(cache.get(key, now: after + 60_000) == nil)

        button.action = "infoMap.mode = 'temporary'; infoMap.save(0, false)"
        let skipped = await service.executeAction(for: button, source: source, infoMap: result.infoMap)
        #expect(skipped.diagnostics.isEmpty)
        #expect(skipped.infoMap == ["mode": "temporary"])
        #expect(service.loadExploreInfoMap(for: source) == result.infoMap)
        #expect(cache.get(key, now: after + 60_000) == nil)
    }

    @Test func saveNowCommitsOnlyTheSnapshotAtTheCallSite() async {
        let source = makeSource()
        let service = BookExploreService()
        defer { service.saveExploreInfoMap([:], for: source) }
        let kind = ExploreKind(title: "保存", type: "button", action: """
            infoMap.save(90, false);
            infoMap.mode = 'snapshot';
            infoMap.saveNow();
            java.toast(JSON.parse(source.get('exploreInfoMap')).mode);
            infoMap.mode = 'later';
            """, viewName: "infoMap.clear(); infoMap.saveNow(); '显示'")
        let result = await service.executeAction(for: kind, source: source, infoMap: [:])
        #expect(result.diagnostics.isEmpty)
        #expect(result.toastMessage == "snapshot")
        #expect(result.infoMap == ["mode": "later"])
        #expect(await service.evaluateViewName(for: kind, source: source, infoMap: result.infoMap) == "显示")
        #expect(service.loadExploreInfoMap(for: source) == ["mode": "snapshot"])
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        #expect(PersistentRuntimeCache.shared.get("infoMap_\(source.id)", now: now + 90_000) == nil)
    }

    @Test func quotedLabelsAvoidRunningLibrariesAndMapReplacementStaysInDiscovery() async throws {
        var source = makeSource()
        let service = BookExploreService()
        defer { service.saveExploreInfoMap([:], for: source) }
        let kind = ExploreKind(title: "关键词", type: "button", action: """
            infoMap.set({分类:result});
            infoMap.saveNow();
            java.longToast(infoMap.get()['分类']);
            """, viewName: "'立即筛选'")
        source.jsLib = "throw new Error('未配置用户')"
        #expect(await service.evaluateViewName(for: kind, source: source, infoMap: [:]) == "立即筛选")
        source.jsLib = nil
        let action = await service.executeAction(for: kind, source: source, infoMap: ["关键词": "冒险"])
        #expect(action.diagnostics.isEmpty)
        #expect(action.infoMap == ["分类": "冒险"])
        #expect(action.toastMessage == "冒险")
        let ordinary = try JavaScriptRuleEvaluator().evaluate(
            script: "typeof infoMap", result: .null, executionContext: .init(source: source)
        )
        #expect(ordinary.value == .string("undefined"))
    }

    @Test(arguments: ["@js:", "<js>"])
    func sharesStateWithGeneratedKindsAndRequestScripts(prefix: String) async throws {
        var source = makeSource()
        let script = #"""
            infoMap.put("标记", "已读");
            [{title:infoMap.get("分类"), url:"/list/{{infoMap.get('分类')}}?p={{page}},{\"bodyJs\":\"result.replace('BOOK',infoMap['分类'])\"}"}]
            """#
        source.exploreUrl = prefix + script + (prefix == "@js:" ? "" : "</js>")
        source.header = "@js:JSON.stringify({'X-Category':infoMap.get('分类')})"
        source.ruleExplore = .init(bookList: "$.books", name: "$.name@js:infoMap.temporary = '1'; infoMap.saveNow(); result + infoMap.get('标记')",
                                   intro: "$.intro", bookUrl: "$.url")
        let service = BookExploreService(transport: DynamicExploreTransport())
        service.saveExploreInfoMap(["分类": "sci"], for: source)
        defer { service.saveExploreInfoMap([:], for: source) }
        let report = await service.kinds(for: source)
        #expect(report.diagnostics.isEmpty)
        let kind = try #require(report.kinds.first)
        #expect(kind.title == "sci")
        #expect(kind.url?.contains("{{infoMap.get('分类')}}") == true)
        let outcome = await service.explore(source: source, kind: kind, page: 2)
        #expect(outcome.diagnostics.isEmpty)
        #expect(outcome.books.first?.name == "sci已读")
        #expect(outcome.books.first?.intro == "<md>**简介**</md>")
        #expect(outcome.books.first?.variables.isEmpty == true)
        #expect(service.loadExploreInfoMap(for: source) == ["分类": "sci", "标记": "已读"])
    }
}
