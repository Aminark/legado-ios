import Foundation
import Testing
@testable import LegadoAppModels
@testable import LegadoCore

@Suite("Listening Follow Policy and Catalog Index")
struct ListeningFollowAndCatalogIndexTests {
    @Test("ListeningFollowTracker distinguishes programmatic jumps from manual browsing")
    func followTrackerPagedAndScrollLifecycle() {
        var tracker = ListeningFollowTracker()
        tracker.beginSession(chapterIndex: 3, offset: 200)
        #expect(tracker.isFollowing == true)

        // Programmatic jump within grace window keeps following active.
        tracker.updateSpokenLocation(chapterIndex: 3, offset: 650)
        tracker.recordProgrammaticJump(chapterIndex: 3, offset: 650, now: 10.0)
        let detachedByJump = tracker.viewportDidMove(
            chapterIndex: 3,
            offset: 660,
            visiblePageRange: NSRange(location: 600, length: 400),
            now: 10.2
        )
        #expect(detachedByJump == false)
        #expect(tracker.isFollowing == true)

        // Manual page turn to a later page detaches following and points behind.
        let detachedByTurn = tracker.viewportDidMove(
            chapterIndex: 3,
            offset: 1200,
            visiblePageRange: NSRange(location: 1000, length: 400),
            now: 12.0
        )
        #expect(detachedByTurn == true)
        #expect(tracker.isFollowing == false)
        #expect(tracker.anchorDirection(fromChapter: 3, offset: 1200) == .behind)

        // Flipping back to the page containing spokenOffset automatically re-attaches.
        let stillDetached = tracker.viewportDidMove(
            chapterIndex: 3,
            offset: 600,
            visiblePageRange: NSRange(location: 600, length: 400),
            now: 13.0
        )
        #expect(stillDetached == false)
        #expect(tracker.isFollowing == true)

        // Scroll mode hysteresis: > 360 away detaches, <= 160 re-attaches.
        _ = tracker.viewportDidMove(chapterIndex: 3, offset: 1100, visiblePageRange: nil, now: 14.0)
        #expect(tracker.isFollowing == false)
        _ = tracker.viewportDidMove(chapterIndex: 3, offset: 900, visiblePageRange: nil, now: 14.5)
        #expect(tracker.isFollowing == false)
        _ = tracker.viewportDidMove(chapterIndex: 3, offset: 720, visiblePageRange: nil, now: 15.0)
        #expect(tracker.isFollowing == true)

        // Snap back and resume from viewport work as expected.
        _ = tracker.viewportDidMove(chapterIndex: 3, offset: 1500, visiblePageRange: nil, now: 16.0)
        #expect(tracker.isFollowing == false)
        let target = tracker.snapBackToSpeech(now: 16.5)
        #expect(target.chapterIndex == 3)
        #expect(target.offset == 650)
        #expect(tracker.isFollowing == true)

        tracker.resumeSpeechAtViewport(chapterIndex: 3, offset: 1800)
        #expect(tracker.spokenOffset == 1800)
        #expect(tracker.isFollowing == true)
    }

    @Test("SourceCatalogIndex precomputes exploreEntries and memoizes repeated queries")
    func catalogIndexExploreEntriesAndMemo() {
        var s1 = BookSource(bookSourceUrl: "https://a.example", bookSourceName: "乙源")
        s1.enabled = true
        s1.enabledExplore = true
        s1.exploreUrl = "玄幻::/xuanhuan"
        s1.customOrder = 2
        s1.bookSourceGroup = "精选"

        var s2 = BookSource(bookSourceUrl: "https://b.example", bookSourceName: "甲源")
        s2.enabled = true
        s2.enabledExplore = true
        s2.exploreUrl = "科幻::/scifi"
        s2.customOrder = 1
        s2.bookSourceGroup = "精选"

        var s3 = BookSource(bookSourceUrl: "https://c.example", bookSourceName: "停用源")
        s3.enabled = false
        s3.enabledExplore = true
        s3.exploreUrl = "历史::/history"

        let index = SourceCatalogIndex(sources: [s1, s2, s3])
        #expect(index.exploreEntries.map(\.id) == [s2.id, s1.id])
        #expect(index.enabledCount == 2)

        let q1 = index.query(group: "精选", searchText: "甲", sort: .name, descending: false)
        let q2 = index.query(group: "精选", searchText: "甲", sort: .name, descending: false)
        #expect(q1.map(\.id) == [s2.id])
        #expect(q2 == q1)
    }

    @Test("ReaderSpokenSpan resolves paragraph, mid-paragraph, cast, page, and inactive states")
    @MainActor
    func spokenSpanResolvesAcrossModesAndInlineMedia() {
        let image = #"<img src="https://assets.test/pic.png">"#
        let content = "　　\(image)第一段🌙海上👨‍👩‍👧日出  \n\n第二段\(image)正文内容。\n第三段结尾。"
        let nsContent = content as NSString
        let book = Book(bookUrl: "demo://spoken", name: "听书标红", origin: "local")
        let chapter = BookChapter(url: "demo://spoken/1", title: "第一章", bookUrl: book.bookUrl, index: 2)
        let model = ReaderViewModel(demoBook: book, chapters: [chapter], initialIndex: 0, content: content)
        #expect(model.paragraphs.count == 3)

        // Initial segment (index 0) trims leading image and outer whitespace.
        let first = ReaderSpokenSpan.resolve(
            isActive: true,
            chapterIndex: 2,
            content: content,
            paragraphs: model.paragraphs,
            segmentIndex: 0,
            speechStartPoint: nil,
            castRange: nil,
            readByPage: false,
            pageRanges: [],
            pageIndex: 0,
            spokenOffset: 0
        )
        #expect(first?.chapterIndex == 2)
        #expect(first.map { nsContent.substring(with: $0.range) } == "第一段🌙海上👨‍👩‍👧日出")

        // Mid-paragraph start aligns to composed character sequence and highlights to paragraph end.
        let familyLoc = nsContent.range(of: "👨‍👩‍👧").location
        let midStart = ReaderSpokenSpan.resolve(
            isActive: true,
            chapterIndex: 2,
            content: content,
            paragraphs: model.paragraphs,
            segmentIndex: 0,
            speechStartPoint: (segment: 0, position: familyLoc + 1),
            castRange: nil,
            readByPage: false,
            pageRanges: [],
            pageIndex: 0,
            spokenOffset: familyLoc + 1
        )
        #expect(midStart.map { nsContent.substring(with: $0.range) } == "👨‍👩‍👧日出")

        // Advancing to segment 1 keeps inline image inside the spoken range.
        let second = ReaderSpokenSpan.resolve(
            isActive: true,
            chapterIndex: 2,
            content: content,
            paragraphs: model.paragraphs,
            segmentIndex: 1,
            speechStartPoint: (segment: 0, position: familyLoc),
            castRange: nil,
            readByPage: false,
            pageRanges: [],
            pageIndex: 0,
            spokenOffset: model.paragraphs[1].id
        )
        #expect(second.map { nsContent.substring(with: $0.range) } == "第二段\(image)正文内容。")

        // Multi-voice castRange takes priority over paragraph index.
        let quoteRange = nsContent.range(of: "正文内容。")
        let castSpan = ReaderSpokenSpan.resolve(
            isActive: true,
            chapterIndex: 2,
            content: content,
            paragraphs: model.paragraphs,
            segmentIndex: 1,
            speechStartPoint: nil,
            castRange: quoteRange,
            readByPage: false,
            pageRanges: [],
            pageIndex: 0,
            spokenOffset: quoteRange.location
        )
        #expect(castSpan == ReaderSpokenSpan(chapterIndex: 2, range: quoteRange))

        // Read-by-page uses [max(page.location, spokenOffset), pageEnd).
        let page = NSRange(location: model.paragraphs[1].id, length: nsContent.length - model.paragraphs[1].id)
        let pageSpan = ReaderSpokenSpan.resolve(
            isActive: true,
            chapterIndex: 2,
            content: content,
            paragraphs: model.paragraphs,
            segmentIndex: 0,
            speechStartPoint: nil,
            castRange: nil,
            readByPage: true,
            pageRanges: [page],
            pageIndex: 0,
            spokenOffset: quoteRange.location
        )
        #expect(pageSpan.map { nsContent.substring(with: $0.range) } == "正文内容。\n第三段结尾。")

        // Inactive or awaiting-continuation states always clear the highlight.
        let stopped = ReaderSpokenSpan.resolve(
            isActive: false,
            chapterIndex: 2,
            content: content,
            paragraphs: model.paragraphs,
            segmentIndex: 1,
            speechStartPoint: nil,
            castRange: quoteRange,
            readByPage: false,
            pageRanges: [page],
            pageIndex: 0,
            spokenOffset: quoteRange.location
        )
        #expect(stopped == nil)
    }
}
