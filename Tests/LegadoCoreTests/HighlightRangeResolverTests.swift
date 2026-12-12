import Foundation
import Testing
import LegadoCore

struct HighlightRangeResolverTests {
    private func highlight(_ quote: String, at offset: Int, length: Int? = nil) -> Bookmark {
        var mark = Bookmark(time: 27, bookName: "山海记")
        mark.bookText = quote
        mark.chapterPosition = offset
        mark.highlightColor = .sky
        mark.selectionLength = length ?? quote.utf16.count
        return mark
    }

    @Test func optionalFieldsPreserveLegacyAndAndroidBookmarks() throws {
        let data = Data(#"{"time":27,"bookName":"山海记","chapterPos":7,"content":"笔记"}"#.utf8)
        var mark = try JSONDecoder().decode(Bookmark.self, from: data)
        #expect(mark.chapterPosition == 7)
        #expect(!mark.isHighlight)
        #expect(mark.highlightColor == nil && mark.selectionLength == nil)
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(mark)) as? [String: Any])
        #expect(fields["highlightColor"] == nil && fields["selectionLength"] == nil)
        #expect(fields["chapterPos"] as? Int == 7)

        #expect(BookmarkHighlightColor.allCases.map(\.name) == ["暖黄", "青绿", "天蓝", "粉红", "淡紫"])
        for color in BookmarkHighlightColor.allCases {
            mark.bookText = "夜🌙"
            mark.highlightColor = color
            mark.selectionLength = mark.bookText.utf16.count
            #expect(mark.isHighlight)
            let decoded = try JSONDecoder().decode(Bookmark.self, from: JSONEncoder().encode(mark))
            #expect(decoded == mark)
        }
    }

    @Test func exactUTF16RangeIncludesCompleteComposedCharacters() {
        let body = "🌙海上👨‍👩‍👧日出"
        let quote = "上👨‍👩‍👧"
        let range = NSRange(location: 3, length: quote.utf16.count)
        let saved = highlight(quote, at: range.location)
        #expect(HighlightRangeResolver.resolve(saved, in: body) == range)
        let noQuote = highlight("", at: range.location, length: range.length)
        #expect(HighlightRangeResolver.resolve(noQuote, in: body) == range)
    }

    @Test func driftSearchChoosesNearestIncludingOverlappingMatchesAndWholeChapterFallback() {
        let repeated = "海风🌊吹来海风"
        #expect(HighlightRangeResolver.resolve(highlight("海风", at: 5), in: repeated) == NSRange(location: 6, length: 2))
        #expect(HighlightRangeResolver.resolve(highlight("海风", at: 9), in: repeated) == NSRange(location: 6, length: 2))
        #expect(HighlightRangeResolver.resolve(highlight("哈哈", at: 2), in: "哈哈哈。") == NSRange(location: 1, length: 2))
        let body = "山" + String(repeating: "。", count: 999) + "山"
        #expect(HighlightRangeResolver.resolve(highlight("山", at: 600), in: body) == NSRange(location: 1000, length: 1))
    }

    @Test func rangesAcrossInlineImagesUseVisibleQuotesAndSourceOffsets() {
        let image = #"<img src="https://example.org/page.png">"#
        let source = "左" + image + "右"
        let mark = highlight("左右", at: 2, length: source.utf16.count)
        #expect(HighlightRangeResolver.resolve(mark, in: "🌙" + source) == NSRange(location: 2, length: source.utf16.count))
        let prefix = image + "🌙🌊"
        let changed = source.replacingOccurrences(of: "page", with: "cover")
        let resolved = HighlightRangeResolver.resolve(mark, in: prefix + changed + image)
        #expect(resolved == NSRange(location: prefix.utf16.count, length: changed.utf16.count))

        let largeImage = image.replacingOccurrences(of: "page", with: String(repeating: "x", count: 900))
        let chapter = "风" + String(repeating: "。", count: 400) + largeImage + "风"
        #expect(HighlightRangeResolver.resolve(highlight("风", at: 300), in: chapter) == NSRange(location: 0, length: 1))
    }

    @Test func missingQuotesInvalidOrSplitRangesAndPlainBookmarksAreSkipped() {
        var plain = highlight("山", at: 0)
        plain.highlightColor = nil
        let invalid = [plain, highlight("雨", at: 1), highlight("山", at: -1),
                       highlight("", at: 1, length: 1), highlight("", at: 0, length: 9),
                       highlight("山", at: .max), highlight("", at: 1, length: .max),
                       highlight("山", at: 0, length: 0)]
        for mark in invalid {
            #expect(HighlightRangeResolver.resolve(mark, in: "山🌙") == nil)
        }
    }

    @Test func quickPurifyPreservesLiteralPatternAndLimitsOnlyTheName() {
        let book = Book(bookUrl: "book", name: "山海记")
        let selected = " 广告.*\n" + String(repeating: "👩‍🏫", count: 40)
        let local = ReplaceRule.quickPurify(selectedText: selected, book: book, global: false)
        let global = ReplaceRule.quickPurify(selectedText: selected, book: book, global: true)
        #expect(local.scope == book.name && global.scope == nil)
        #expect(local.id != global.id)
        #expect(local == ReplaceRule.quickPurify(selectedText: selected, book: book))
        #expect(local.pattern == selected && local.replacement.isEmpty)
        #expect(!local.isRegex && local.scopeContent && !local.scopeTitle && local.isEnabled)
        #expect(local.name.contains("广告.*") && local.name.contains("…") && local.name.count <= 21)
        #expect(!local.name.contains("\n"))
    }
}
