import Foundation
import Testing
@testable import LegadoAppModels
@testable import LegadoCore

private struct StubChapterContentLoader: ChapterContentLoading {
    let text: String

    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        ChapterContentReport(title: chapter.title, content: text, pagesVisited: 1)
    }
}

@MainActor
struct ReaderAIPurifyRegressionTests {
    @Test func onlineChapterAIRewritePersistsAndRestoresOriginalOffline() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ChapterContentCache(directory: dir)
        let source = BookSource(bookSourceUrl: "https://source.example", bookSourceName: "测试源")
        let book = Book(bookUrl: "https://source.example/book/1", name: "测试网文", origin: source.id)
        let chapters = [BookChapter(url: "https://source.example/book/1/ch1", title: "第一章", bookUrl: book.bookUrl, index: 0)]

        let reader = ReaderViewModel(
            book: book,
            chapters: chapters,
            initialIndex: 0,
            source: source,
            service: StubChapterContentLoader(text: "原始防盗正文"),
            cache: cache,
            chineseConverterMode: .off
        )
        await reader.load(rules: [])
        #expect(reader.content == "原始防盗正文")
        #expect(reader.canAIRefineContent)
        #expect(!reader.hasAIModifiedContent)

        try await reader.saveAIRewrittenContent("润色后的纯净正文", for: chapters[0])
        #expect(reader.content == "润色后的纯净正文")
        #expect(reader.hasAIModifiedContent)

        // Reopening the chapter loads the AI-rewritten text with hasAIModifiedContent preserved.
        let reopened = ReaderViewModel(
            book: book,
            chapters: chapters,
            initialIndex: 0,
            source: source,
            service: StubChapterContentLoader(text: "不应触发网络请求"),
            cache: cache,
            chineseConverterMode: .off
        )
        await reopened.load(rules: [])
        #expect(reopened.content == "润色后的纯净正文")
        #expect(reopened.hasAIModifiedContent)

        // Restoring original reverts cleanly offline without calling network loader.
        try await reopened.restoreOriginalChapterContent(for: chapters[0], rules: [])
        #expect(reopened.content == "原始防盗正文")
        #expect(!reopened.hasAIModifiedContent)
    }

    @Test func localTextBookSupportsReversibleAIRewriteWithoutMutatingSourceFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let txtURL = dir.appendingPathComponent("novel.txt")
        let diskText = "第一章 开始\n本地原文件里的生硬机翻正文。\n"
        try Data(diskText.utf8).write(to: txtURL)

        let service = LocalBookService.live()
        let report = try service.openFile(at: txtURL)
        let cache = ChapterContentCache(directory: dir.appendingPathComponent("cache"))

        let reader = ReaderViewModel(
            book: report.book,
            chapters: report.chapters,
            initialIndex: 0,
            localService: service,
            cache: cache,
            chineseConverterMode: .off
        )
        await reader.load(rules: [])
        #expect(!reader.canEditContent)
        #expect(reader.canAIRefineContent)
        #expect(reader.content.contains("本地原文件里的生硬机翻正文"))
        #expect(!reader.hasAIModifiedContent)

        try await reader.saveAIRewrittenContent("　　本地润色后的流畅正文。", for: report.chapters[0])
        #expect(reader.content == "本地润色后的流畅正文。")
        #expect(reader.hasAIModifiedContent)
        // Original TXT file on disk stays untouched.
        #expect(try String(contentsOf: txtURL, encoding: .utf8) == diskText)

        // Reopening local book reads the AI override.
        let reopened = ReaderViewModel(
            book: report.book,
            chapters: report.chapters,
            initialIndex: 0,
            localService: service,
            cache: cache,
            chineseConverterMode: .off
        )
        await reopened.load(rules: [])
        #expect(reopened.content == "本地润色后的流畅正文。")
        #expect(reopened.hasAIModifiedContent)

        // Restoring falls back to the pristine disk file.
        try await reopened.restoreOriginalChapterContent(for: report.chapters[0], rules: [])
        #expect(reopened.content.contains("本地原文件里的生硬机翻正文"))
        #expect(!reopened.hasAIModifiedContent)
    }
}
