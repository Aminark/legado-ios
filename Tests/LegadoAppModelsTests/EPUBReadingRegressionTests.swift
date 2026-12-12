import Foundation
import Testing
import ZIPFoundation
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct EPUBReadingRegressionTests {
    @Test func textDirectoryKeepsChapterIndicesWhileGroupingSearchingAndReversingEPUBNavigation() throws {
        let chapters = ["序", "甲", "夹页", "乙", "插章", "丙", "后记"].enumerated().map {
            BookChapter(url: "epub://book/\($0.offset)", title: $0.element, bookUrl: "book", index: $0.offset)
        }
        func entry(_ title: String, _ target: Int?, _ children: [EPUBNavigationEntry] = []) -> EPUBNavigationEntry {
            .init(title: title, chapterURL: target.map { chapters[$0].url }, children: children)
        }
        let directory = ReaderChapterDirectory(chapters)
        let hierarchy = try #require(ReaderChapterDirectory.Hierarchy(directory: directory, navigation: [
            entry("上卷", nil, [entry("甲", 1, [entry("乙", 3)])]),
            entry("下卷", nil, [entry("丙", 5), entry("另一条入口", 1)])
        ]))
        let all = hierarchy.rows(matching: "", descending: false, collapsed: [])
        #expect(all.map(\.title) == ["序", "上卷", "甲", "夹页", "乙", "插章", "下卷", "丙", "另一条入口", "后记"])
        #expect(all.map(\.depth) == [0, 0, 1, 2, 2, 0, 0, 1, 1, 0])
        #expect(all.compactMap { $0.chapter?.id } == [0, 1, 2, 3, 4, 5, 1, 6])
        #expect(Set(all.map(\.id)).count == all.count)
        let volume = all[1], parent = all[2], leaf = all[4]
        #expect(volume.chapter == nil && volume.hasChildren && parent.hasChildren && !leaf.hasChildren)
        let collapsed: Set = [volume.id, parent.id]
        #expect(hierarchy.visibleID(for: 3, collapsed: collapsed) == volume.id)
        #expect(hierarchy.visibleID(for: 3, collapsed: [parent.id]) == parent.id)
        #expect(hierarchy.ancestors(for: 3) == collapsed)
        #expect(hierarchy.visibleID(for: 3, collapsed: []) == leaf.id)
        #expect(hierarchy.rows(matching: "", descending: false, collapsed: [volume.id]).map(\.title)
                == ["序", "上卷", "插章", "下卷", "丙", "另一条入口", "后记"])
        #expect(hierarchy.rows(matching: "4", descending: true, collapsed: collapsed).map(\.title) == ["上卷", "甲", "乙"])
        #expect(hierarchy.rows(matching: "夹页", descending: false, collapsed: collapsed).map(\.title) == ["上卷", "甲", "夹页"])
        #expect(hierarchy.rows(matching: "", descending: true, collapsed: []).map(\.title)
                == ["后记", "下卷", "另一条入口", "丙", "插章", "上卷", "甲", "乙", "夹页", "序"])
        #expect(directory.readableIndices == Array(chapters.indices))
    }

    @Test func singleLevelOrUnmappedNavigationKeepsTheFlatSpineDirectory() {
        let chapters = ["甲", "乙"].enumerated().map {
            BookChapter(url: "epub://book/\($0.offset)", title: $0.element, bookUrl: "book", index: $0.offset)
        }
        let directory = ReaderChapterDirectory(chapters)
        let flat = chapters.reversed().map { EPUBNavigationEntry(title: $0.title, chapterURL: $0.url, children: []) }
        let unresolved = EPUBNavigationEntry(title: "缺失章节", chapterURL: "epub://book/missing", children: [])
        #expect(ReaderChapterDirectory.Hierarchy(directory: directory, navigation: flat) == nil)
        #expect(ReaderChapterDirectory.Hierarchy(directory: directory, navigation: [
            .init(title: "无可读章节的分类", chapterURL: nil, children: [unresolved])
        ]) == nil)
        #expect(directory.rows(matching: "", descending: false).map(\.title) == ["甲", "乙"])
    }

    @Test func preparesTextDirectoryForAnAlreadyImportedEPUBAndReusesIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try fixture(at: root, navigation: """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><span>卷一</span><ol>
        <li><a href="first.xhtml">第一章</a></li><li><a href="last.xhtml">第二章</a></li></ol></li></ol></nav></body></html>
        """)
        let report = try LocalBookService().openFile(at: url)
        let reader = ReaderViewModel(book: report.book, chapters: report.chapters, initialIndex: 1)
        await reader.prepareEPUBHierarchy()
        let first = try #require(reader.epubHierarchy)
        #expect(first.rows(matching: "", descending: false, collapsed: []).map(\.depth) == [0, 1, 1])
        try FileManager.default.removeItem(at: url)
        await reader.prepareEPUBHierarchy()
        #expect(reader.epubHierarchy?.visibleID(for: 1, collapsed: []) == first.visibleID(for: 1, collapsed: []))
        #expect(reader.currentIndex == 1 && reader.content.isEmpty)
        var replacement = report.book
        replacement.origin = "https://new-source.test"
        reader.applySourceSwitch(.init(book: replacement, chapters: report.chapters, exactChapterMatch: true),
                                 source: .init(bookSourceUrl: replacement.origin, bookSourceName: "新源"))
        await reader.prepareEPUBHierarchy()
        #expect(reader.epubHierarchy == nil)
    }

    @Test func chineseScriptConverterRefreshesLoadedEPUBNavigationAndTextWithoutReopeningTheFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try fixture(at: root, navigation: """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><span>阅读</span><ol>
        <li><a href="first.xhtml">第一章</a></li><li><a href="last.xhtml">第二章</a></li></ol></li></ol></nav></body></html>
        """)
        let report = try LocalBookService().openFile(at: url)
        let reader = ReaderViewModel(book: report.book, chapters: report.chapters, initialIndex: 0,
                                     chineseConverterMode: .traditional)
        await reader.prepareEPUBHierarchy()
        await reader.load(rules: [])
        #expect(reader.content == "第一章測試正文")
        #expect(await reader.nextSpeechContent(rules: []) == "第二章測試正文")
        #expect(reader.epubHierarchy?.rows(matching: "阅读", descending: false, collapsed: []).first?.title == "閱讀")
        try FileManager.default.removeItem(at: url)
        reader.updateChineseConverterMode(.simplified, position: 3)
        #expect(reader.content == "第一章测试正文" && reader.requestedPosition == 3)
        #expect(reader.epubHierarchy?.rows(matching: "閱讀", descending: false, collapsed: []).first?.title == "阅读")
    }

    @Test func epubLocatorSurvivesShelfReloadAndRename() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try fixture(at: root)
        let repository = InMemoryBookRepository()
        let managed = root.appendingPathComponent("managed")
        let library = BookLibraryModel(repository: repository, localDirectory: managed, chapterRepository: InMemoryBookChapterRepository())
        await library.load()
        await library.importLocalFiles([url])
        let book = try #require(library.books.first)
        let chapter = try #require(LocalBookService().loadChapters(book: book).chapters.last)
        let locator = ##"{"href":"last.xhtml","type":"application/xhtml+xml","locations":{"progression":0.42,"cssSelector":"#paragraph-7"}}"##
        await library.updateProgress(for: book, chapter: chapter, epubLocation: locator)
        try await library.renameLocalFile(at: URL(string: book.bookUrl)!, to: "新名字")
        let reloaded = BookLibraryModel(repository: repository, localDirectory: managed, chapterRepository: InMemoryBookChapterRepository())
        await reloaded.load()
        let saved = try #require(reloaded.books.first)
        #expect(saved.readConfig?.epubLocation == locator)
        #expect(saved.durChapterIndex == chapter.index)
        #expect(saved.originName == "新名字.epub")
        // Choosing the existing text reader intentionally replaces the EPUB location.
        await reloaded.updateProgress(for: saved, chapter: chapter, position: 12)
        #expect(reloaded.books.first?.readConfig?.epubLocation == nil)
        #expect(reloaded.books.first?.durChapterPos == 12)
    }
    private func fixture(at root: URL, navigation: String? = nil) throws -> URL {
        let url = root.appendingPathComponent("示例.epub")
        let archive = try Archive(url: url, accessMode: .create)
        let navItem = navigation == nil ? "" : #"<item id="toc" href="toc.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#
        var files = [
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", #"<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>"#),
            ("book.opf", #"<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>回归书籍</dc:title><dc:creator>测试作者</dc:creator></metadata><manifest>\#(navItem)<item id="first" href="first.xhtml" media-type="application/xhtml+xml"/><item id="last" href="last.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="first"/><itemref idref="last"/></spine></package>"#),
            ("first.xhtml", "<html><head><title>第一章</title></head><body><h1>第一章</h1><p>第一章测试正文</p></body></html>"),
            ("last.xhtml", "<html><head><title>第二章</title></head><body><h1>第二章</h1><p>第二章测试正文</p></body></html>")
        ]
        if let navigation { files.append(("toc.xhtml", navigation)) }
        for (path, value) in files {
            let data = Data(value.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return url
    }

    @Test func importedEPUBReadsNavigatesAndResumesAfterRenamingAndReloadingShelf() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try fixture(at: root)
        let repository = InMemoryBookRepository()
        let managed = root.appendingPathComponent("managed", isDirectory: true)
        let library = BookLibraryModel(repository: repository, localDirectory: managed, chapterRepository: InMemoryBookChapterRepository())
        await library.load()
        await library.importLocalFiles([url])
        #expect(library.errorMessage == nil)
        let book = try #require(library.books.first)
        let shelfReader = BookshelfReadViewModel()
        await shelfReader.load(book: book, source: nil)
        #expect(shelfReader.errorMessage == nil && shelfReader.chapters.count == 2)
        let reader = ReaderViewModel(book: book, chapters: shelfReader.chapters, initialIndex: 0, cache: .init(directory: root.appendingPathComponent("cache")))
        #expect(!reader.canEditContent && !reader.usesReplaceRules)
        await reader.load(rules: [])
        #expect(reader.content == "第一章测试正文")
        await reader.prepareContinuousReading(rules: [])
        #expect(reader.scrollChapters.map(\.content) == ["第一章测试正文", "第二章测试正文"])
        reader.goNext()
        await reader.load(rules: [])
        #expect(reader.content == "第二章测试正文")
        await library.updateProgress(for: book, chapter: try #require(reader.currentChapter), position: 4)
        try await library.renameLocalFile(at: URL(string: book.bookUrl)!, to: "改名")
        let reloaded = BookLibraryModel(repository: repository, localDirectory: managed, chapterRepository: InMemoryBookChapterRepository())
        await reloaded.load()
        let saved = try #require(reloaded.books.first)
        #expect(saved.name == "回归书籍" && saved.originName == "改名.epub")
        #expect(saved.durChapterIndex == 1 && saved.durChapterPos == 4)
        let chapters = try LocalBookService().loadChapters(book: saved).chapters
        let resumed = ReaderViewModel(book: saved, chapters: chapters, initialIndex: saved.durChapterIndex)
        await resumed.load(rules: [])
        #expect(resumed.currentIndex == 1 && resumed.requestedPosition == 4)
        #expect(resumed.content == "第二章测试正文")
        #expect(try await reloaded.localFiles.list().count == 1)
    }

    @Test func corruptEPUBImportRollsBackFileAndContinuesOtherImports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let good = try fixture(at: root)
        let bad = root.appendingPathComponent("损坏.epub")
        try Data("bad epub".utf8).write(to: bad)
        let library = BookLibraryModel(repository: InMemoryBookRepository(), localDirectory: root.appendingPathComponent("managed", isDirectory: true), chapterRepository: InMemoryBookChapterRepository())
        await library.load()
        await library.importLocalFiles([bad, good])
        #expect(library.books.count == 1)
        #expect(library.errorMessage?.contains("损坏.epub") == true)
        #expect(try await library.localFiles.list().map { $0.url.lastPathComponent } == ["示例.epub"])
    }
}
