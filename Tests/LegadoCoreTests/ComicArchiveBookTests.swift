import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

private enum ComicTestFixture {
    // Valid 1x1 red PNG bytes for ImageIO thumbnail & decoding verification.
    static let samplePNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )!

    static func writeArchive(at url: URL, files: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in files {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .none) { pos, size in
                let start = Int(pos)
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
    }
}

struct ComicArchiveBookTests {
    @Test func nestedCBZParsesComicInfoNaturalOrderAndLoadsArchiveImages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cbzURL = dir.appendingPathComponent("demo.cbz")
        let comicInfo = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <ComicInfo>
              <Series>星海物语</Series>
              <Writer>测试作者</Writer>
              <Summary>一部测试漫画简介。</Summary>
            </ComicInfo>
            """.utf8)
        try ComicTestFixture.writeArchive(at: cbzURL, files: [
            ("ComicInfo.xml", comicInfo),
            ("__MACOSX/._01.png", ComicTestFixture.samplePNG),
            ("星海物语/第10话/01.png", ComicTestFixture.samplePNG),
            ("星海物语/第2话/10.png", ComicTestFixture.samplePNG),
            ("星海物语/第2话/2.png", ComicTestFixture.samplePNG),
            ("星海物语/第2话/._ignored.png", ComicTestFixture.samplePNG)
        ])

        #expect(LocalBookService.supports(cbzURL))
        #expect(LocalBookService.isComicArchive(cbzURL))
        #expect(IncomingURLRoute.classify(cbzURL) == .localBook)

        let service = LocalBookService.live()
        let report = try service.openFile(at: cbzURL)
        #expect(report.book.name == "星海物语")
        #expect(report.book.author == "测试作者")
        #expect(report.book.intro == "一部测试漫画简介。")
        #expect(report.book.type == 2)
        #expect(report.book.coverUrl?.hasPrefix("data:image/png;base64,") == true)
        #expect(report.chapters.map(\.title) == ["第2话", "第10话"])
        #expect(report.chapters[0].wordCount == "2 页")

        let contentReport = try service.loadContent(book: report.book, chapter: report.chapters[0])
        let blocks = ChapterImageParser().blocks(in: contentReport.content, baseURL: nil, allowBareURLs: true)
        #expect(blocks.count == 2)

        let addresses: [String] = blocks.compactMap {
            if case .image(let addr) = $0.content { return addr }
            return nil
        }
        #expect(ComicArchiveBook.entryPath(fromImageAddress: addresses[0]) == "星海物语/第2话/2.png")
        #expect(ComicArchiveBook.entryPath(fromImageAddress: addresses[1]) == "星海物语/第2话/10.png")

        let loader = ChapterImageLoader()
        let dummySource = BookSource(bookSourceUrl: "local", bookSourceName: "local")
        let loadedBytes = try await loader.load(addresses[0], source: dummySource, book: report.book, chapter: report.chapters[0])
        #expect(loadedBytes == ComicTestFixture.samplePNG)
    }

    @Test func nonComicZIPRejectsWithNoImagesError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let zipURL = dir.appendingPathComponent("backup.zip")
        try ComicTestFixture.writeArchive(at: zipURL, files: [
            ("bookshelf.json", Data("[]".utf8))
        ])

        #expect(!ComicArchiveBook.containsImages(at: zipURL))
        #expect(throws: ComicArchiveError.self) {
            _ = try LocalBookService.live().openFile(at: zipURL)
        }
    }

    @Test func mergeArchivesCreatesNaturallyOrderedMultiChapterCBZ() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outDir = dir.appendingPathComponent("LocalBooks")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ch10 = dir.appendingPathComponent("海贼王 第10话.cbz")
        let ch2 = dir.appendingPathComponent("海贼王 第2话.zip")
        try ComicTestFixture.writeArchive(at: ch10, files: [("01.png", ComicTestFixture.samplePNG)])
        try ComicTestFixture.writeArchive(at: ch2, files: [
            ("01.png", ComicTestFixture.samplePNG),
            ("02.png", ComicTestFixture.samplePNG)
        ])

        let merged = try ComicArchiveBook.mergeArchives(at: [ch10, ch2], seriesName: "海贼王", into: outDir)
        #expect(merged.lastPathComponent == "海贼王.cbz")

        let service = LocalBookService.live()
        let report = try service.openFile(at: merged)
        #expect(report.book.name == "海贼王")
        #expect(report.chapters.count == 2)
        #expect(report.chapters[0].title == "海贼王 第2话")
        #expect(report.chapters[0].wordCount == "2 页")
        #expect(report.chapters[1].title == "海贼王 第10话")
        #expect(report.chapters[1].wordCount == "1 页")

        let pageReport = try service.loadContent(book: report.book, chapter: report.chapters[0])
        let blocks = ChapterImageParser().blocks(in: pageReport.content, baseURL: nil, allowBareURLs: true)
        #expect(blocks.count == 2)

        // Passage search skips comic archives cleanly without failing.
        let search = try LibraryPassageSearch(cache: ChapterContentCache(directory: dir.appendingPathComponent("cache")))
        try await search.collect(book: report.book, chapters: report.chapters, rules: [])
        #expect(try await search.matches("海贼王").isEmpty)
    }
}
