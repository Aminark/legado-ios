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

    @Test func speechSegmentMergerJoinsBrokenMidWordAndDialogueLinesWithoutMergingNormalLines() throws {
        let broken = [
            "张来福先问了一件事：「在黑沙口的时候，你见过殷",
            "玉姝吗？」",
            "他没忘了殷玉姝的嘱托，进门必须要把路走",
            "丢。",
            "，??",
            "而这名看守的心智明显存在问题，我们也打算直接灭",
            "口"
        ].joined(separator: "\n")

        let merged = try #require(SpeechSegmentMerger.merge(text: broken, byPage: false))
        #expect(merged.units.map(\.text) == [
            "张来福先问了一件事：「在黑沙口的时候，你见过殷玉姝吗？」",
            "他没忘了殷玉姝的嘱托，进门必须要把路走丢。",
            "而这名看守的心智明显存在问题，我们也打算直接灭口"
        ])
        #expect(merged.units.map(\.paragraphRange) == [0..<2, 2..<5, 5..<7])

        // Starting explicitly at paragraph 1 acts as a merge barrier so earlier lines are not replayed.
        let midStart = try #require(SpeechSegmentMerger.merge(text: broken, byPage: false, startParagraph: 1))
        #expect(midStart.startUnitIndex == 1)
        #expect(midStart.units[1].text == "玉姝吗？」")
        #expect(midStart.units[1].paragraphRange == 1..<2)

        // Plain unpunctuated labels, ASCII lines, and two-line poetry stay separate.
        let labels = try #require(SpeechSegmentMerger.merge(text: "第一段\n\n第二段\n第三段", byPage: false, startParagraph: 2))
        #expect(labels.units.map(\.text) == ["第一段", "第二段", "第三段"])
        #expect(labels.startUnitIndex == 2)

        let ascii = try #require(SpeechSegmentMerger.merge(text: "line1\nline2\nline3", byPage: false))
        #expect(ascii.units.map(\.text) == ["line1", "line2", "line3"])

        let poem = try #require(SpeechSegmentMerger.merge(text: "床前明月光，疑是地上霜\n举头望明月，低头思故乡", byPage: false))
        #expect(poem.units.count == 2)

        // Barrier landing on a pure-symbol line must not merge across it or produce overlapping ranges.
        let symbolBarrierText = [
            "他没忘了殷玉姝的嘱托，进门",
            "必须要把路走",
            "，??",
            "丢。"
        ].joined(separator: "\n")
        let symbolBarrier = try #require(SpeechSegmentMerger.merge(text: symbolBarrierText, byPage: false, startParagraph: 2))
        #expect(symbolBarrier.startUnitIndex == 1)
        #expect(symbolBarrier.units.map(\.text) == ["他没忘了殷玉姝的嘱托，进门必须要把路走", "丢。"])
        #expect(symbolBarrier.units.map(\.paragraphRange) == [0..<2, 2..<4])

        let trailingBarrier = try #require(SpeechSegmentMerger.merge(text: "首段。\n，??\n***", byPage: false, startParagraph: 1))
        #expect(trailingBarrier.startUnitIndex == 1)
        #expect(trailingBarrier.units.map(\.paragraphRange) == [0..<1, 1..<3])
    }
}
