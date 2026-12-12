import Foundation
import Testing
@testable import LegadoCore

struct NestedRuleBridgeTests {
    @Test func structuredInputStringifiesWithoutChangingPlainExpressionsOrDataProperties() throws {
        let value = try JavaScriptRuleEvaluator().evaluate(script: """
            result.id++;
            [JSON.parse(String(result)).id, result.toString, JSON.parse(String($)).id,
             Object.keys(result).sort().join(','), String({id: 9}), String([8,9])]
            """, result: .object(["id": .number(4), "toString": .string("字段")]), executionContext: .init())
        #expect(value.value == .array([
            .number(5), .string("字段"), .number(4), .string("id,toString"), .string("[object Object]"), .string("8,9")
        ]))

        let list = try JavaScriptRuleEvaluator().evaluate(script: """
            [JSON.parse(String(result)), 'ids=' + result, result.join('-'), result.map(v => v * 2)]
            """, result: .array([.number(2), .number(7)]), executionContext: .init())
        #expect(list.value == .array([
            .array([.number(2), .number(7)]), .string("ids=2,7"), .string("2-7"), .array([.number(4), .number(14)])
        ]))
    }

    @Test func htmlContentCanBeQueriedWithoutBoxingStringsOrPollutingLists() throws {
        let html = #"<a href="/chapter"><span data-rank="2">第二回</span><span>序言</span></a>"#
        let output = try JavaScriptRuleEvaluator().evaluate(script: """
            const labels = result.select('span');
            const empty = result.select('.missing');
            [typeof result, result === $, result.attr('href'), result.absUrl('href'), labels.size(),
             labels.text(), labels.hasAttr('data-rank'), labels.first().attr('data-rank'),
             labels.eachText().get(1), labels.last().outerHtml(), labels[0].html(),
             labels.get(0).replace('回','章').text(), Object.keys(labels).join('-'),
             empty.text(), empty.attr('src'), empty.first(), empty.isEmpty(),
             typeof '普通文本'.select, typeof [1].size, typeof ({name:'A'}).attr].join('|')
            """, result: .string(html), executionContext: .init(baseURL: "https://books.test/shelf"))
        #expect(output.value.stringValue == "string|true|/chapter|https://books.test/chapter|2|第二回 序言|true|2|序言|<span>序言</span>|第二回|第二章|0-1||||true|undefined|undefined|undefined")
    }

    @Test func directDOMAndNestedRuleSelectionsPreserveRowsAcrossJavaScriptBridge() throws {
        let rows: JSONValue = .array([
            .string("<tr><td>月</td></tr>"), .string("<tr><td>日</td></tr>")
        ])
        let output = try JavaScriptRuleEvaluator().evaluate(script: """
            const cells = result.select('td');
            [result, cells.eachText(), $.get(1).selectFirst('td').text(), result.text()]
            """, result: rows, executionContext: .init())
        #expect(output.value == .array([rows, .array([.string("月"), .string("日")]), .string("日"), .string("月 日")]))
    }

    @Test func documentQueriesAndNestedContentRemainLocalToOneRule() throws {
        let html = #"<ul><li class="current page"><a href="/a">甲</a></li><li class="page"><a href="/b">乙</a></li></ul>"#
        let evaluator = JavaScriptRuleEvaluator()
        let output = try evaluator.evaluate(script: """
            const doc = org.jsoup.Jsoup.parse(result);
            const links = doc.getElementsByTag('li').select('a');
            const route = doc.getElementsByClass('page current').first().selectFirst('a');
            const first = java.getElement('tag.a');
            java.setContent('<p>新内容</p>');
            [links.eachAttr('href').join(','), route.text(), first.attr('href'),
             first.get(1).text(), java.getString('tag.p@text'), java.getString('tag.a@text', result)]
            """, result: .string(html), executionContext: .init())
        #expect(output.value == .array([
            .string("/a,/b"), .string("甲"), .string("/a"), .string("乙"), .string("新内容"), .string("甲\n乙")
        ]))
        let fresh = try evaluator.evaluate(script: "java.getString('tag.p@text')", result: .string("<p>其他</p>"), executionContext: .init())
        #expect(fresh.value == .string("其他"))
    }

    @Test func exceptionsWhoseStringConversionThrowsAreReportedWithoutHandlerRecursion() async throws {
        let script = "throw {toString: function () { throw new Error('string conversion failed'); }}"
        #expect(throws: (any Error).self) {
            try JavaScriptRuleEvaluator().evaluate(script: script, result: .null, executionContext: .init())
        }
        let titles = try await JavaScriptRuleEvaluator().formatChapterTitles(script: script, chapters: [
            .init(url: "/one", title: "original", bookUrl: "book", index: 0)
        ])
        #expect(titles.chapters.first?.title == "original")
        #expect(titles.diagnostics.count == 1)
    }

    @Test func nestedStringsShareCurrentVariablesInlinePutGetAndArticleMutations() throws {
        let result = try JavaScriptRuleEvaluator().evaluate(script: """
            java.put('token', 'current');
            var before = java.getString('@js:java.get("token")');
            var stored = java.getString('@put:{copied:$.value}@get:{copied}', {value:'from-put'});
            var nested = java.getString('@js:java.put("child", "saved"); rssArticle.title = "changed"; "done"');
            [before, stored, nested, java.get('copied'), java.get('child'), rssArticle.title].join('|')
            """, result: .string("input"), executionContext: .init(variables: ["token": "old"], rssArticle: .init(title: "initial")))
        #expect(result.value.stringValue == "current|from-put|done|from-put|saved|changed")
        #expect(result.rssArticle?.title == "changed")
        #expect(result.variables["child"] == "saved")
    }

    @Test func stringListResolvesAndDeduplicatesURLsAndKeepsJavaListAccessors() throws {
        let result = try JavaScriptRuleEvaluator().evaluate(script: """
            var urls = java.getStringList('$.items', {items:['/one', '/one', '/two']}, true);
            var lines = java.getStringList('@js:"first\\\\nsecond"');
            [urls.size(), urls.get(1), lines.length, lines[0], lines[1], java.getStringList('') === null].join('|')
            """, result: .null, executionContext: .init(baseURL: "https://nested-rule.test/base/"))
        #expect(result.value.stringValue == "2|https://nested-rule.test/two|2|first|second|true")
    }

    @Test func stringListReplacesEachExtractedValueWithoutTurningTextIntoHTMLFragments() throws {
        let result = try JavaScriptRuleEvaluator().evaluate(script: """
            var html = java.getStringList('@CSS:p@text##^##X', '<p>a</p><p>b</p>');
            var json = java.getStringList('$.items[*]##^##Y', {items:['a','b']});
            html.join(',') + '|' + json.join(',')
            """, result: .null, executionContext: .init())
        #expect(result.value.stringValue == "Xa,Xb|Ya,Yb")
    }

    @Test func getStringBooleanOverloadControlsEntityUnescapingAndNullUsesOriginalContent() throws {
        let result = try JavaScriptRuleEvaluator().evaluate(script: """
            [java.getString('text', false), java.getString('text', true), java.getString('text'),
             java.getString('link', null, true), java.getString('blank', null, true)].join('|')
            """, result: .object(["text": .string("a&amp;b&#33;"), "link": .string("/article"), "blank": .string("")]),
            executionContext: .init(baseURL: "https://nested-rule.test/base/"))
        #expect(result.value.stringValue == "a&amp;b&#33;|a&b!|a&b!|https://nested-rule.test/article|https://nested-rule.test/base/")
    }

    @Test func elementsPreserveJSONObjectsRegexCapturesAndRealHTMLFragments() throws {
        let html = #"<ul><li data-id="1"><a href="/one">One</a></li><li data-id="2"><a href="/two">Two</a></li></ul>"#
        let result = try JavaScriptRuleEvaluator().evaluate(script: """
            var rows = java.getElements('@CSS:li');
            var second = rows.get(1);
            var first = java.getElement('@CSS:li').get(0);
            var json = java.getElements('$.items', {items:[{name:'JSON'}]});
            var object = java.getElement('$.book', {book:{title:'object'}});
            var captures = java.getElements(':(a)(b)', 'ab');
            [rows.size(), second.text(), second.attr('data-id'), second.select('a').get(0).attr('href'),
             java.getString('a@text', first), json[0].name, object.title, captures[0].join(','), captures.get(0).get(2)].join('|')
            """, result: .string(html), executionContext: .init(baseURL: "https://nested-rule.test"))
        #expect(result.value.stringValue == "2|Two|2|/two|One|JSON|object|ab,a,b|b")
    }

    @Test func everyNestedEntryReturnsVariableAndArticleUpdates() throws {
        for method in ["getString", "getStringList", "getElement", "getElements"] {
            let result = try JavaScriptRuleEvaluator().evaluate(script: """
                java.\(method)('@js:java.put("child", "saved"); rssArticle.title = "changed"; ["value"]');
                java.get('child') + ':' + rssArticle.title
                """, result: .string("body"), executionContext: .init(rssArticle: .init(title: "initial")))
            #expect(result.value.stringValue == "saved:changed")
            #expect(result.rssArticle?.title == "changed")
        }
    }

    @Test func caughtNestedFailureKeepsOuterVariablesArticleAndLargeVariableStorageUnchanged() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nested-rollback-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RSSVariableStore(directory: directory)
        let result = try JavaScriptRuleEvaluator(rssVariableStore: store).evaluate(script: """
            java.put('outer', 'keep');
            var caught = false;
            try {
              java.getString('@put:{temp:$.value}<js>java.put("child", "lost"); rssArticle.title="partial"; rssArticle.putBigVariable("pending", "lost"); result</js><js>throw new Error("nested fail")</js>', {value:'temporary'});
            } catch (error) { caught = String(error).indexOf('nested fail') >= 0; }
            [caught, java.get('outer'), java.get('temp'), java.get('child'), rssArticle.title,
             rssArticle.getBigVariable('pending') === null].join('|')
            """, result: .null, executionContext: .init(rssArticle: .init(origin: "source", title: "original", link: "article")))
        #expect(result.value.stringValue == "true|keep|||original|true")
        #expect(result.variables == ["outer": "keep"])
        #expect(try store.get(origin: "source", link: "article", key: "pending") == nil)
    }

    @Test func concurrentRecursiveNestedRulesCompleteWithoutWaitingOnOtherWorkers() async throws {
        var source = BookSource(bookSourceUrl: "https://nested-rule.test", bookSourceName: "nested")
        source.jsLib = "function nested(n) { return n <= 0 ? java.get('token') : java.getString('@js:nested(' + (n - 1) + ')'); }"
        let context = RuleExecutionContext(variables: ["token": "done"], source: source)
        await withTaskGroup(of: RuleEvaluation.self) { group in
            for _ in 0..<24 {
                group.addTask { await RuleEngine().evaluate("@js:nested(6)", in: .null, context: context) }
            }
            for await result in group {
                #expect(result.diagnostics.isEmpty)
                #expect(result.joinedString == "done")
            }
        }
        let tooDeep = await RuleEngine().evaluate("@js:nested(30)", in: .null, context: context)
        #expect(tooDeep.diagnostics.contains { $0.severity == .error && $0.message.contains("深度上限") })
    }

    @Test(arguments: ["nested", "put"])
    func cancellationStopsLaterRequestsAndLargeVariableCommits(mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nested-cancel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RSSVariableStore(directory: directory)
        let loader = NestedCancellationLoader()
        let first = "@js:rssArticle.putBigVariable('pending','uncommitted'); java.ajax('https://cancel.test/first'); java.put('changed','uncommitted'); 'first'"
        let second = "@js:java.ajax('https://cancel.test/second')"
        let rule: String
        if mode == "put" {
            rule = "@put:" + String(decoding: try JSONEncoder().encode(["a": first, "b": second]), as: UTF8.self) + "@get:{a}"
        } else {
            let quoted = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
            rule = "@js:java.getString(\(quoted)); java.ajax('https://cancel.test/second'); 'done'"
        }
        let engine = RuleEngine(javaScript: .init(networkLoader: loader, rssVariableStore: store))
        let context = RuleExecutionContext(variables: ["initial": "kept"], rssArticle: .init(origin: "source", title: "original", link: "article"))
        let task = Task { await engine.evaluate(rule, in: .null, context: context) }
        defer { task.cancel(); loader.release() }
        for _ in 0..<500 {
            if loader.hasStarted { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(loader.hasStarted)
        task.cancel()
        loader.release()
        let result = await task.value

        #expect(loader.paths == ["/first"])
        #expect(result.diagnostics.contains { $0.severity == .error })
        #expect(result.variables == ["initial": "kept"])
        #expect(result.rssArticle?.title == "original")
        #expect(try store.get(origin: "source", link: "article", key: "pending") == nil)
    }
}

private final class NestedCancellationLoader: JavaScriptNetworkLoading, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var recorded: [String] = []
    var paths: [String] { lock.withLock { recorded } }
    var hasStarted: Bool { lock.withLock { !recorded.isEmpty } }
    func release() { gate.signal() }

    func load(_ request: URLRequest) throws -> HTTPResponse {
        let first = lock.withLock {
            recorded.append(request.url?.path ?? "")
            return recorded.count == 1
        }
        if first, gate.wait(timeout: .now() + 10) != .success { throw URLError(.timedOut) }
        return .init(data: Data("response".utf8), statusCode: 200, headers: [:], finalURL: request.url!)
    }
}
