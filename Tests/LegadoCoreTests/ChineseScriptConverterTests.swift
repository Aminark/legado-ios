import Testing
import LegadoCore

struct ChineseScriptConverterTests {
    @Test func preferencesMatchAndroidAndIgnoreUnknownValues() {
        #expect(ChineseConverterMode.preferenceKey == "chineseConverterType")
        #expect(ChineseConverterMode.allCases.map(\.title) == ["关闭", "繁转简", "简转繁"])
        #expect(ChineseConverterMode(rawPreference: 0) == .off)
        #expect(ChineseConverterMode(rawPreference: 1) == .simplified)
        #expect(ChineseConverterMode(rawPreference: 2) == .traditional)
        #expect(ChineseConverterMode(rawPreference: -1) == .off)
        #expect(ChineseConverterMode(rawPreference: 3) == .off)
    }

    @Test func convertsTextInBothDirections() {
        let converter = ChineseScriptConverter()
        let traditional = "「閱讀與書籍系統」"
        let simplified = "「阅读与书籍系统」"
        #expect(converter.convert(traditional, mode: .off) == traditional)
        #expect(converter.convert(traditional, mode: .simplified) == simplified)
        #expect(converter.convert(simplified, mode: .traditional) == traditional)
        #expect(converter.convertChapterContent(traditional, mode: .simplified) == simplified)
        #expect(converter.convertChapterContent("", mode: .traditional).isEmpty)
    }

    @Test func preservesInlineImagesRequestOptionsAndParagraphBoundaries() {
        let image = #"<img src="https://example.com/繁體路徑.png" alt="書籍 > 閱讀">"#
        let comment = #"<mip-img src="https://example.com/评论.png,{"style":"TEXT","click":"閱讀>书籍"}"/>"#
        let traditional = "閱讀\(image)\(comment)書籍\n\n\(image)\n系統"
        let simplified = "阅读\(image)\(comment)书籍\n\n\(image)\n系统"
        let converter = ChineseScriptConverter()

        #expect(converter.convertChapterContent(traditional, mode: .off) == traditional)
        #expect(converter.convertChapterContent(traditional, mode: .simplified) == simplified)
        #expect(converter.convertChapterContent(simplified, mode: .traditional) == traditional)
    }

    @Test func sanitizerRemovesOriginalTitleAndAppliesSimplifiedRulesAfterResegmentation() {
        var book = Book(bookUrl: "book", name: "書")
        book.readConfig = BookReadConfig()
        book.readConfig?.reSegment = true
        let chapter = BookChapter(url: "1", title: "第一章 閱讀", bookUrl: book.bookUrl, index: 0)
        var title = ReplaceRule(id: 1, name: "改标题", pattern: "阅读", replacement: "开卷")
        title.scopeTitle = true
        title.scopeContent = false
        let ad = ReplaceRule(id: 2, name: "去广告", pattern: "广告。")
        let image = #"<img src="https://example.com/繁體路徑.png">"#
        let report = ContentSanitizer().process(
            book: book, chapter: chapter, content: "第一章 閱讀\n書籍系統。廣\n告。\n\(image)\n閱讀。",
            rules: [title, ad], chineseConverterMode: .simplified
        )

        #expect(report.removedDuplicateTitle)
        #expect(report.title == "第一章 开卷")
        #expect(report.content == "书籍系统。\n\(image)\n阅读。")
        #expect(report.effectiveRuleIDs == [1, 2])
    }
}
