import Foundation
import Testing
import ZIPFoundation
@testable import LegadoAppModels
@testable import LegadoCore

@MainActor
struct ComicArchiveRegressionTests {
    private static let samplePNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )!

    @Test func localCBZLoadsIntoReaderAsComicModeAndSupportsBatchMerge() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let localDir = dir.appendingPathComponent("LocalBooks")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeCBZ(_ name: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let archive = try Archive(url: url, accessMode: .create)
            try archive.addEntry(with: "001.png", type: .file, uncompressedSize: Int64(Self.samplePNG.count), compressionMethod: .none) { pos, size in
                let start = Int(pos)
                return Self.samplePNG.subdata(in: start..<min(start + size, Self.samplePNG.count))
            }
            return url
        }

        let part1 = try makeCBZ("测试漫画 01.cbz")
        let part2 = try makeCBZ("测试漫画 02.cbz")

        let library = BookLibraryModel(
            repository: InMemoryBookRepository(),
            localDirectory: localDir,
            chapterRepository: InMemoryBookChapterRepository(),
            groupRepository: InMemoryBookGroupRepository()
        )
        await library.load()
        await library.importMergedComicArchives([LocalBookImportFile(url: part1), LocalBookImportFile(url: part2)], seriesName: "测试漫画")
        #expect(library.errorMessage == nil)
        #expect(library.books.count == 1)

        let comic = try #require(library.books.first)
        #expect(comic.type == 2)
        #expect(comic.totalChapterNum == 2)

        let chapters = try LocalBookService.live().loadChapters(book: comic).chapters
        let reader = ReaderViewModel(
            book: comic,
            chapters: chapters,
            initialIndex: 0,
            localService: LocalBookService.live(),
            cache: ChapterContentCache(directory: dir.appendingPathComponent("cache")),
            chineseConverterMode: .off
        )
        await reader.load(rules: [])
        #expect(reader.hasImageContent)
        #expect(reader.imageBlocks.count == 1)
        #expect(!reader.canAIRefineContent)
    }
}
