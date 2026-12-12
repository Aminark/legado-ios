import Foundation
import Testing
@testable import LegadoCore

struct BookIntroContentTests {
    @Test func parsesSigmaWrappersWithoutRewritingThePayload() {
        let web = #"<div><img src="illustration.png"><b>说明</b></div>"#
        let html = "<p>一 &amp; 二</p>\n<i>三</i>"
        let markdown = "# 书名\n\n**简介**\n\n- 示例 < 3"
        #expect(BookIntroContent.parse("<useweb>\(web)</useweb>") == .web(html: web))
        #expect(BookIntroContent.parse("<usehtml>\(html)</usehtml>") == .html(html))
        #expect(BookIntroContent.parse("<md>\(markdown)</md>") == .markdown(markdown))
        #expect(BookIntroContent.parse("<useweb>内容</other>") == .web(html: "内容"))
        #expect(BookIntroContent.parse("<md>缺少尾标签") == .plain("<md>缺少尾标签"))
        #expect(BookIntroContent.summary("<usehtml><b>说明</b><script>hidden</script></usehtml>") == "说明")
        #expect(BookIntroContent.summary("<md>**简介**</md>") == "简介")
    }

    @Test func plainMetadataKeepsTheExistingSanitizerAndEmptyFallback() {
        let value = "  <p>第一行</p><script>不可见</script><p>第二行 &amp; 第三行</p>  "
        let clean = MetadataTextSanitizer().clean(value)
        #expect(clean == "第一行\n第二行 & 第三行")
        #expect(BookIntroContent.clean(value) == clean)
        #expect(BookIntroContent.parse(value) == .plain(clean ?? ""))
        #expect(BookIntroContent.clean(nil) == nil)
        #expect(BookIntroContent.clean("<p></p>") == nil)
        #expect(BookIntroContent.parse("普通 <md>内容</md>") == .plain("普通 内容"))
    }

    @Test func userIntroOverridesSourceWithoutModifyingIt() {
        var book = Book(bookUrl: "https://intro.example/book", name: "书")
        book.intro = "<md>源简介</md>"
        book.customIntro = "<usehtml><i>自定义</i></usehtml>"
        #expect(book.displayIntro == book.customIntro)
        book.customIntro = ""
        #expect(book.displayIntro == "<md>源简介</md>")
    }

    @Test func markdownKeepsBlocksEmphasisAndSafeRelativeLinks() throws {
        let base = try #require(BookIntroContent.baseURL(for: #"https://intro.example/book/1,{"method":"POST"}"#))
        #expect(base.absoluteString == "https://intro.example/book/1")
        let markdown = """
        # 简介
        正文 *斜体*
        **加粗**

        1. [下一页](next.html)
        2. [忽略](javascript:alert(1))

        - 内容
        """
        let text = BookIntroContent.renderMarkdown(markdown, baseURL: base)
        #expect(String(text.characters) == "简介\n正文 斜体\n加粗\n1. 下一页\n2. 忽略\n• 内容")
        #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(text.runs.compactMap { $0.link?.absoluteString } == ["https://intro.example/book/next.html"])
        #expect(BookIntroContent.baseURL(for: "file:///private/book") == nil)
        #expect(BookIntroContent.baseURL(for: "https://name:pass@intro.example/book") == nil)
    }

    @Test(arguments: [
        "<useweb><article>网页</article></useweb>",
        "<usehtml><b>简介</b></usehtml>",
        "<md># 标题\n\n正文</md>",
        "<p>纯文本</p>"
    ])
    func searchExploreAndDetailPreserveOnlyWrappedIntros(_ raw: String) async throws {
        let expected = raw.hasPrefix("<p>") ? "纯文本" : raw
        let transport = IntroTransport(intro: raw)
        var source = BookSource(bookSourceUrl: "https://intro.example", bookSourceName: "简介")
        source.searchUrl = "/search"
        source.ruleSearch = .init(bookList: "$.books", name: "$.name", intro: "$.intro", bookUrl: "$.url")
        source.ruleExplore = .init(bookList: "$.books", name: "$.name", intro: "$.intro", bookUrl: "$.url")
        let search = await BookSearchService(transport: transport).search(keyword: "测试", page: 1, source: source)
        let result = try #require(search.books.first)
        #expect(result.intro == expected)
        let explore = await BookExploreService(transport: transport)
            .explore(source: source, kind: .init(title: "热门", url: "/hot"))
        #expect(explore.books.first?.intro == expected)

        let service = NetworkBookService(transport: transport)
        var detail = BookInfoRule()
        detail.name = "$.name"
        source.ruleBookInfo = detail
        let fallback = await service.loadDetail(searchBook: result, source: source)
        #expect(fallback.book.intro == expected)
        detail.intro = "$.intro"
        source.ruleBookInfo = detail
        var original = result
        original.intro = "旧简介"
        let refreshed = await service.loadDetail(searchBook: original, source: source)
        #expect(refreshed.book.intro == expected)
    }
}

private struct IntroTransport: HTTPTransport {
    let intro: String

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        let book = ["name": "测试", "intro": intro, "url": "/detail"]
        let data = url.path == "/detail"
            ? try JSONEncoder().encode(book)
            : try JSONEncoder().encode(["books": [book]])
        return .init(data: data, statusCode: 200, headers: [:], finalURL: url)
    }
}
