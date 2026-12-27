import Foundation
import Testing
@testable import LegadoCore

private actor ComparisonHTTP: HTTPTransport {
    private(set) var paths = [String]()
    let text: String
    let headings: [String]
    init(text: String, headings: [String]) {
        self.text = text
        self.headings = headings
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        paths.append(url.path)
        let value: String
        switch url.path {
        case "/lookup":
            value = #"[{"t":"Sandglass","a":"Iris","b":"/edition"}]"#
        case "/edition":
            value = headings.enumerated().map { "<a class='leaf' href='/leaf/\($0.offset)'>\($0.element)</a>" }.joined()
        case "/leaf/1":
            value = "<main>\(text)</main>"
        default: throw URLError(.resourceUnavailable)
        }
        return HTTPResponse(data: Data(value.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

struct ChapterComparisonTests {
    private let passage = "一枚硬币落在站台上，滚出一条长长的折线。检票员从椅子上站起来，拾起那枚硬币，交给靠窗的小男孩。男孩把它放进口袋，推开车厢的门。"
    private var reference: ChapterReference {
        .init(title: "Sandglass", author: "Iris", chapter: "晚班列车", text: passage)
    }
    private var source: BookSource {
        var source = BookSource(bookSourceUrl: "https://sandglass.invalid", bookSourceName: "样本")
        source.searchUrl = "/lookup?title={{key}}"
        source.ruleSearch = .init(bookList: "$[*]", name: "$.t", author: "$.a", bookUrl: "$.b")
        var toc = TocRule()
        toc.chapterList = "@CSS:a.leaf"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        var body = ContentRule()
        body.content = "@CSS:main@text"
        source.ruleContent = body
        return source
    }

    @Test func locatesTheRequestedChapterAfterTheFirstOne() async throws {
        let transport = ComparisonHTTP(text: passage, headings: ["前言", "晚班列车", "加班车"])
        let service = ChapterComparisonService(transport: transport)
        let result = try await service.inspect(source, against: reference)
        #expect(result.finding == .consistent)
        #expect(result.coverage == 100)
        #expect(result.sample == passage)
        #expect(await transport.paths == ["/lookup", "/edition", "/leaf/1"])
    }

    @Test func skipsAmbiguousChaptersAndOtherAuthorsWithoutFetchingTheirText() async throws {
        for headings in [["晚班列车", "晚班列车"], ["晚班列车（上）", "晚班列车（上）"], ["目录一"]] {
            let transport = ComparisonHTTP(text: passage, headings: headings)
            let service = ChapterComparisonService(transport: transport)
            #expect(try await service.inspect(source, against: reference).finding == .uncertain)
            #expect(await transport.paths == ["/lookup", "/edition"])
        }
        var other = reference
        other.author = "Nova"
        let transport = ComparisonHTTP(text: passage, headings: [])
        #expect(try await ChapterComparisonService(transport: transport).inspect(source, against: other).finding == .noMatch)
        #expect(await transport.paths == ["/lookup"])
    }

    @Test func doesNotAcceptOrFetchHalfOfASplitChapter() async throws {
        let transport = ComparisonHTTP(text: passage, headings: ["晚班列车（1/3）", "晚班列车（3/3）"])
        let result = try await ChapterComparisonService(transport: transport).inspect(source, against: reference)
        #expect(result.finding == .incomplete)
        #expect(await transport.paths == ["/lookup", "/edition"])
        for titles in [["晚班列车(下)", "晚班列车(上)"], ["晚班列车【2/2】", "晚班列车【1/2】"]] {
            let entries = titles.enumerated().map {
                BookChapter(url: "p\($0.offset)", title: $0.element, bookUrl: "test", index: $0.offset)
            }
            guard case .matches(let order) = ChapterComparisonService.locate(reference.chapter, in: entries) else {
                Issue.record("完整的分节未识别")
                return
            }
            #expect(order == [1, 0])
        }
    }

    @Test func distinguishesFormattingDifferencesTruncationAndUnrelatedText() {
        let same = ChapterComparisonService.compare(reference: passage, candidate: passage)
        let alternate = passage.replacingOccurrences(of: "，", with: "\n").replacingOccurrences(of: "长", with: "長")
        let normalized = ChapterComparisonService.compare(reference: passage, candidate: alternate)
        #expect(normalized.finding == .consistent)
        #expect(normalized.fingerprint == same.fingerprint)
        #expect(ChapterComparisonService.compare(reference: passage, candidate: String(passage.prefix(31))).finding == .incomplete)
        let wrong = String(repeating: "正在加载，请稍候。", count: 12)
        #expect(ChapterComparisonService.compare(reference: passage, candidate: wrong).finding == .different)
        #expect(ChapterComparisonService.compare(reference: passage, candidate: "登录").finding == .uncertain)
        #expect(!ChapterReference(title: "a", chapter: "b", text: String(repeating: "。", count: 90)).isValid)
    }
}
