import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

struct EditionComposerTests {
    private struct Shelf {
        let root: EditionDirectory
        let cache: ChapterContentCache
        let images: OfflineEditionFiles
        let composer: EditionComposer
        let source = BookSource(bookSourceUrl: "https://archive.invalid", bookSourceName: "远航")
        let book: Book

        init() throws {
            root = try EditionDirectory()
            images = OfflineEditionFiles(root: root.url.appendingPathComponent("snapshots"))
            cache = ChapterContentCache(directory: root.url.appendingPathComponent("cache"), offlineFiles: images)
            composer = EditionComposer(cache: cache, images: images)
            book = Book(bookUrl: "https://archive.invalid/sky", name: "航海 & 星图", author: "甲 <乙>", origin: source.id)
        }

        func row(_ n: Int) -> BookChapter {
            BookChapter(url: book.id + "/\(n)", title: "航段 \(n)", bookUrl: book.id, index: n)
        }

        func cache(_ n: Int, _ body: String, supplemental: String? = nil, origin: String? = nil) async throws {
            try await cache.save(CachedChapterContent(bookURL: book.id, chapterURL: row(n).url, content: body,
                supplementalContent: supplemental, sourceID: origin ?? book.origin))
        }
    }

    @Test func approvalBindsToPreviewIncludingMissingChapterAndSource() async throws {
        let shelf = try Shelf()
        let ad = "请收藏甲板电台的最新网址！"
        try await shelf.cache(2, "范围外的航段")
        try await shelf.cache(5, "锚地\n\(ad)\n“抵达了。”", supplemental: "观察记录")
        try await shelf.cache(7, "其他来源的残留", origin: "different")
        try await shelf.cache(11, "海峡\n\(ad)\n“抵达了。”")
        var header = shelf.row(4)
        header.title = "北方航线"
        header.isVolume = true
        let outline = try EditionOutline(book: shelf.book,
            chapters: [shelf.row(7), shelf.row(2), header, shelf.row(11), shelf.row(5)])
        let rule = ReplaceRule(id: 9, name: "校对", pattern: "锚地", replacement: "港湾")
        let review = try await shelf.composer.review(outline, numbers: 2...4, options: .init(format: .txt),
                                                     rules: [rule])
        #expect(review.missing.count == 1)
        #expect(review.suggestions.map(\.text) == [ad])
        #expect(review.suggestions.first?.count == 2)
        #expect(review.sample.contains("港湾"))
        try await shelf.cache(5, "预览后发生的变化")
        let keep = try await shelf.composer.publish(review, removing: [])
        let clean = try await shelf.composer.publish(review, removing: [ad, "观察记录"])
        let text = try String(contentsOf: clean.url, encoding: .utf8)
        #expect(try String(contentsOf: keep.url, encoding: .utf8).contains(ad))
        #expect(clean.removedLines == 2)
        #expect(!text.contains(ad))
        #expect(text.contains("北方航线"))
        #expect(text.contains("港湾"))
        #expect(text.contains("【缺少缓存】"))
        #expect(text.contains("观察记录"))
        #expect(text.contains("“抵达了。”"))
        #expect(!text.contains("预览后发生的变化"))
        #expect(!text.contains("范围外的航段"))
        #expect(!text.contains("其他来源的残留"))
        let current = try await shelf.cache.searchContent(bookURL: shelf.book.id, chapterURL: shelf.row(11).url)
        #expect(current?.content.contains(ad) == true)
    }

    @Test func localPlainTextRangeUsesPhysicalOffsetsInBothFormats() async throws {
        let directory = try EditionDirectory()
        let url = directory.url.appendingPathComponent("选读.txt")
        let book = Book(bookUrl: url.absoluteString, name: "../选读")
        var chapters: [BookChapter] = []
        var data = Data()
        for (i, paragraph) in ["前一幕\n", "这一幕 & <完> 🌙\n", "下一幕\n"].enumerated() {
            var chapter = BookChapter(url: "local://\(i)", title: "幕 \(i + 1)", bookUrl: book.id, index: i)
            chapter.start = Int64(data.count)
            data.append(contentsOf: paragraph.utf8)
            chapter.end = Int64(data.count)
            chapters.append(chapter)
        }
        try data.write(to: url)
        let composer = EditionComposer()
        let outline = try await composer.outline(for: book, repository: InMemoryBookChapterRepository(values: [book.id: chapters]))
        for format in [EditionOptions.Format.txt, .epub] {
            let preview = try await composer.review(outline, numbers: 2...2, options: .init(format: format, clean: false))
            let output = try await composer.publish(preview, removing: [])
            let actual: String
            if format == .txt {
                actual = try String(contentsOf: output.url, encoding: .utf8)
            } else {
                let imported = try LocalBookService().openFile(at: output.url)
                #expect(imported.chapters.count == 1)
                let chapter = try #require(imported.chapters.first)
                actual = try LocalBookService().loadContent(book: imported.book, chapter: chapter).content
            }
            #expect(actual.contains("这一幕 & <完> 🌙"))
            #expect(!actual.contains("前一幕"))
            #expect(!actual.contains("下一幕"))
        }
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func epubKeepsNavigationAndPicturesWhenExportedAgain() async throws {
        let shelf = try Shelf()
        let picture = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let imageURL = "https://archive.invalid/stars.png?private=test"
        let path = shelf.images.imageFile(imageURL, book: shelf.book, chapter: shelf.row(1), source: shelf.source)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try picture.write(to: path)
        try await shelf.cache(1, "天鹅座\n<img src=\"\(imageURL)\">\n仙王座")
        try await shelf.cache(2, "缺图占位\n<img src=\"https://archive.invalid/unknown.png\">")
        var heading = shelf.row(0)
        heading.title = "冬季 <仰望> & 春季"
        heading.isVolume = true
        let outline = try EditionOutline(book: shelf.book, chapters: [heading, shelf.row(1), shelf.row(2), shelf.row(3)])
        let review = try await shelf.composer.review(outline, numbers: 1...3, options: .init(), source: shelf.source)
        #expect(review.pictureCount == 1)
        #expect(review.missingPictures == 1)
        #expect(review.missing.count == 1)
        try FileManager.default.removeItem(at: path)
        let file = try await shelf.composer.publish(review, removing: [])
        let zip = try Archive(url: file.url, accessMode: .read)
        #expect(zip.first(where: { _ in true })?.path == "mimetype")
        let raw = try Data(contentsOf: file.url)
        #expect(raw[8] == 0 && raw[9] == 0)
        let service = LocalBookService()
        let opened = try service.openFile(at: file.url)
        #expect(opened.book.name == shelf.book.name)
        #expect(opened.book.author == shelf.book.author)
        #expect(opened.chapters.map(\.title) == ["航段 1", "航段 2", "航段 3"])
        let navigation = try service.epubNavigation(book: opened.book)
        #expect(navigation.first?.title == heading.title)
        #expect(navigation.first?.children.count == 3)
        let first = try #require(opened.chapters.first)
        #expect(try service.loadIllustrations(book: opened.book, chapter: first).first?.data == picture)
        let selection = try await shelf.composer.outline(for: opened.book, repository: InMemoryBookChapterRepository())
        let local = try await shelf.composer.review(selection, numbers: 1...1, options: .init(clean: false))
        let extract = try await shelf.composer.publish(local, removing: [])
        let reread = try service.openFile(at: extract.url)
        #expect(reread.chapters.count == 1)
        let extracted = try #require(reread.chapters.first)
        #expect(try service.loadIllustrations(book: reread.book, chapter: extracted).first?.data == picture)
        let text = try service.loadContent(book: reread.book, chapter: extracted).content
        #expect(text.contains("天鹅座") && text.contains("仙王座"))
        #expect(!text.contains("缺图占位"))
        #expect(!text.contains("private=test"))
    }

    @Test func multipleSpineItemsDoNotBleedIntoAdjacentChapters() async throws {
        let shelf = try Shelf()
        let chapters = (0..<19).map { shelf.row($0) }
        for i in chapters.indices { try await shelf.cache(i, "星历【\(i)】") }
        let outline = try EditionOutline(book: shelf.book, chapters: chapters)
        let review = try await shelf.composer.review(outline, numbers: 1...19, options: .init())
        let output = try await shelf.composer.publish(review, removing: [])
        let service = LocalBookService()
        let read = try service.openFile(at: output.url)
        #expect(read.chapters.count == 19)
        for chapter in read.chapters {
            let body = try service.loadContent(book: read.book, chapter: chapter).content
            #expect(body.contains("星历【\(chapter.index)】"))
            #expect(body.components(separatedBy: "星历【").count == 2)
        }
    }

    @Test func previewRequiresOptInForScriptedSubstitutions() async throws {
        let shelf = try Shelf()
        try await shelf.cache(1, "今日航向西南")
        let outline = try EditionOutline(book: shelf.book, chapters: [shelf.row(1)])
        let script = ReplaceRule(id: 31, name: "脚本", pattern: "西南", replacement: "@js:'西北'")
        let ordinary = ReplaceRule(id: 35, name: "常规", pattern: "航向", replacement: "航往")
        let rules = [script, ordinary]
        let plain = try await shelf.composer.review(outline, numbers: 1...1, options: .init(), rules: rules)
        #expect(plain.sample == "今日航往西南")
        let optedIn = try await shelf.composer.review(outline, numbers: 1...1, options: .init(allowScripts: true), rules: rules)
        #expect(optedIn.sample == "今日航往西北")
    }

    @Test func neverPublishesASelectionWithNoReadableContent() async throws {
        let shelf = try Shelf()
        let outline = try EditionOutline(book: shelf.book, chapters: [shelf.row(2)])
        await #expect(throws: EditionError.invalidRange) {
            try await shelf.composer.review(outline, numbers: 0...1, options: .init())
        }
        await #expect(throws: EditionError.noBody) {
            try await shelf.composer.review(outline, numbers: 1...1, options: .init())
        }
    }
}
