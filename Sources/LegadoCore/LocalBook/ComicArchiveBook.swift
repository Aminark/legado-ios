import Foundation
import ImageIO
import ZIPFoundation

public enum ComicArchiveError: Error, LocalizedError, Sendable {
    case invalidArchive
    case noImages
    case resourceTooLarge
    case missingEntry(String)
    case mergeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArchive: "漫画压缩包已损坏或不是有效的 ZIP / CBZ 文件"
        case .noImages: "压缩包中没有可阅读的漫画图片"
        case .resourceTooLarge: "漫画压缩包条目过多或单张图片过大，无法安全读取"
        case .missingEntry(let path): "漫画压缩包中缺少图片：\(path)"
        case .mergeFailed(let detail): "合并漫画包失败：\(detail)"
        }
    }
}

public struct ComicArchiveMetadata: Equatable, Sendable {
    public var title: String?
    public var series: String?
    public var author: String?
    public var summary: String?
}

/// Reads local `.cbz` and `.zip` comic archives on demand via ZIPFoundation
/// without unpacking archive contents to disk.
public struct ComicArchiveBook {
    public static let archiveImageScheme = "legado-archive"
    public static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "avif", "bmp", "heic", "heif"
    ]
    private static let maximumEntryCount = 50_000
    private static let maximumImageBytes = 32 * 1_024 * 1_024
    private static let maximumMetadataBytes = 2 * 1_024 * 1_024

    struct ChapterGroup {
        let title: String
        let entryPaths: [String]
    }

    private let archive: Archive
    private let entries: [String: Entry]
    private let imagePaths: [String]
    private let metadata: ComicArchiveMetadata

    public init(url: URL) throws {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { throw ComicArchiveError.invalidArchive }

        var entries: [String: Entry] = [:]
        var images: [String] = []
        var comicInfoEntry: Entry?

        for entry in archive {
            guard entries.count < Self.maximumEntryCount else { throw ComicArchiveError.resourceTooLarge }
            guard entry.type == .file else { continue }
            guard Self.safePath(entry.path), entries[entry.path] == nil else { continue }
            if Self.isIgnoredSystemEntry(entry.path) { continue }
            entries[entry.path] = entry

            let fileName = (entry.path as NSString).lastPathComponent
            if comicInfoEntry == nil && fileName.caseInsensitiveCompare("ComicInfo.xml") == .orderedSame {
                comicInfoEntry = entry
            }
            let ext = (fileName as NSString).pathExtension.lowercased()
            if Self.supportedImageExtensions.contains(ext) {
                images.append(entry.path)
            }
        }

        guard !images.isEmpty else { throw ComicArchiveError.noImages }
        self.archive = archive
        self.entries = entries
        self.imagePaths = images
        if let comicInfoEntry,
           let xmlData = try? Self.readEntry(comicInfoEntry, from: archive, limit: Self.maximumMetadataBytes) {
            self.metadata = Self.parseComicInfo(xmlData)
        } else {
            self.metadata = ComicArchiveMetadata()
        }
    }

    public static func containsImages(at url: URL) -> Bool {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { return false }
        var seen = 0
        for entry in archive {
            seen += 1
            if seen > maximumEntryCount { return false }
            guard entry.type == .file, safePath(entry.path), !isIgnoredSystemEntry(entry.path) else { continue }
            let ext = ((entry.path as NSString).lastPathComponent as NSString).pathExtension.lowercased()
            if supportedImageExtensions.contains(ext) {
                return true
            }
        }
        return false
    }

    public func report(url: URL, originalName: String) throws -> LocalBookImportReport {
        let stem = (originalName as NSString).deletingPathExtension
        let displayName = [metadata.series, metadata.title]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? stem
        var book = Book(bookUrl: url.absoluteString, name: displayName.isEmpty ? stem : displayName,
                        author: metadata.author ?? "", origin: "local")
        book.originName = originalName
        book.type = 2
        book.canUpdate = false
        book.intro = metadata.summary
        var config = BookReadConfig()
        config.useReplaceRule = false
        config.imageStyle = "FULL"
        book.readConfig = config

        if let thumbnail = coverThumbnail() {
            book.coverUrl = "data:image/png;base64,\(thumbnail.base64EncodedString())"
        }

        let chapters = chapters(book: book)
        book.totalChapterNum = chapters.count
        book.latestChapterTitle = chapters.last?.title
        return LocalBookImportReport(book: book, chapters: chapters)
    }

    public func chapters(book: Book) -> [BookChapter] {
        let groups = groupedChapters(fallbackTitle: book.name)
        return groups.enumerated().map { index, group in
            var chapter = BookChapter(
                url: Self.chapterURL(index: index, title: group.title),
                title: group.title,
                bookUrl: book.bookUrl,
                index: index
            )
            chapter.wordCount = "\(group.entryPaths.count) 页"
            return chapter
        }
    }

    public func content(book: Book, chapter: BookChapter) throws -> ChapterContentReport {
        let groups = groupedChapters(fallbackTitle: book.name)
        let target: ChapterGroup
        if groups.indices.contains(chapter.index) {
            target = groups[chapter.index]
        } else if let matched = groups.first(where: { $0.title == chapter.title }) {
            target = matched
        } else {
            throw ComicArchiveError.missingEntry(chapter.title)
        }
        let body = target.entryPaths.map { path in
            ChapterImageParser.markup(for: Self.imageAddress(forEntryPath: path))
        }.joined(separator: "\n")
        return ChapterContentReport(title: chapter.title, content: body, pagesVisited: 1)
    }

    public func coverThumbnail() -> Data? {
        let groups = groupedChapters(fallbackTitle: "")
        guard let firstPath = groups.first?.entryPaths.first,
              let entry = entries[firstPath],
              let data = try? Self.readEntry(entry, from: archive, limit: Self.maximumImageBytes) else {
            return nil
        }
        return Self.downsampleThumbnail(data)
    }

    public func readImageData(entryPath: String) throws -> Data {
        guard Self.safePath(entryPath), let entry = entries[entryPath] else {
            throw ComicArchiveError.missingEntry(entryPath)
        }
        return try Self.readEntry(entry, from: archive, limit: Self.maximumImageBytes)
    }

    // MARK: - Address Encoding / Decoding

    public static func imageAddress(forEntryPath path: String) -> String {
        var components = URLComponents()
        components.scheme = archiveImageScheme
        components.host = "entry"
        components.queryItems = [URLQueryItem(name: "p", value: path)]
        return components.string ?? "\(archiveImageScheme)://entry"
    }

    public static func entryPath(fromImageAddress address: String) -> String? {
        guard let components = URLComponents(string: address),
              components.scheme?.lowercased() == archiveImageScheme,
              let path = components.queryItems?.first(where: { $0.name == "p" })?.value,
              safePath(path) else {
            return nil
        }
        return path
    }

    // MARK: - Multi-CBZ Merging

    /// Merges multiple `.cbz` / `.zip` comic archives into a single `.cbz` archive
    /// where each source archive becomes a naturally sorted chapter folder.
    public static func mergeArchives(
        at sourceURLs: [URL],
        seriesName: String,
        into directory: URL,
        reserving reservedNames: Set<String> = []
    ) throws -> URL {
        guard !sourceURLs.isEmpty else {
            throw ComicArchiveError.mergeFailed("没有选择要合并的漫画文件。")
        }
        let ordered = sourceURLs.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        let trimmedSeries = seriesName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmedSeries.isEmpty
            ? ordered[0].deletingPathExtension().lastPathComponent
            : sanitizePathComponent(trimmedSeries)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let occupied = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).map { $0.lowercased() })
            .union(reservedNames.map { $0.lowercased() })
        var target = directory.appendingPathComponent("\(baseName).cbz")
        var suffix = 2
        while occupied.contains(target.lastPathComponent.lowercased()) || FileManager.default.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(baseName) (\(suffix)).cbz")
            suffix += 1
        }

        let staging = directory.appendingPathComponent(".\(UUID().uuidString).cbz.tmp")
        defer { try? FileManager.default.removeItem(at: staging) }

        let destination: Archive
        do {
            destination = try Archive(url: staging, accessMode: .create)
        } catch {
            throw ComicArchiveError.mergeFailed("无法创建目标压缩包。")
        }

        var writtenCount = 0
        let width = max(3, String(ordered.count).count)

        for (index, sourceURL) in ordered.enumerated() {
            let book = try ComicArchiveBook(url: sourceURL)
            let stem = sanitizePathComponent(sourceURL.deletingPathExtension().lastPathComponent)
            let prefix = String(format: "%0\(width)d_%@", index + 1, stem)
            let groups = book.groupedChapters(fallbackTitle: stem)

            for (groupOffset, group) in groups.enumerated() {
                let folderName: String
                if groups.count == 1 {
                    folderName = prefix
                } else {
                    folderName = "\(prefix)/\(String(format: "%03d_%@", groupOffset + 1, sanitizePathComponent(group.title)))"
                }
                let pageWidth = max(4, String(group.entryPaths.count).count)
                for (pageOffset, entryPath) in group.entryPaths.enumerated() {
                    let data = try book.readImageData(entryPath: entryPath)
                    let ext = ((entryPath as NSString).lastPathComponent as NSString).pathExtension.lowercased()
                    let pageName = String(format: "%0\(pageWidth)d.%@", pageOffset + 1, ext.isEmpty ? "jpg" : ext)
                    let destPath = "\(folderName)/\(pageName)"
                    try destination.addEntry(
                        with: destPath,
                        type: .file,
                        uncompressedSize: Int64(data.count),
                        compressionMethod: .none
                    ) { position, size in
                        let start = Int(position)
                        let end = min(start + size, data.count)
                        return data.subdata(in: start..<end)
                    }
                    writtenCount += 1
                }
            }
        }

        guard writtenCount > 0 else {
            throw ComicArchiveError.noImages
        }
        try FileManager.default.moveItem(at: staging, to: target)
        return target
    }

    // MARK: - Helpers

    func groupedChapters(fallbackTitle: String) -> [ChapterGroup] {
        var byFolder: [String: [String]] = [:]
        for path in imagePaths {
            let folder = (path as NSString).deletingLastPathComponent
            byFolder[folder, default: []].append(path)
        }

        let sortedFolders = byFolder.keys.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }

        // Strip a redundant single root directory when every chapter sits beneath it.
        let commonRoot: String? = {
            let nonEmpty = sortedFolders.filter { !$0.isEmpty }
            guard nonEmpty.count == sortedFolders.count else { return nil }
            let firstComponents = nonEmpty.map { $0.split(separator: "/").first.map(String.init) ?? "" }
            guard let candidate = firstComponents.first, !candidate.isEmpty,
                  firstComponents.allSatisfy({ $0 == candidate }),
                  nonEmpty.allSatisfy({ $0.count > candidate.count + 1 }) else {
                return nil
            }
            return candidate + "/"
        }()

        var groups: [ChapterGroup] = []
        groups.reserveCapacity(sortedFolders.count)
        for folder in sortedFolders {
            let pages = (byFolder[folder] ?? []).sorted {
                ($0 as NSString).lastPathComponent.localizedStandardCompare(($1 as NSString).lastPathComponent) == .orderedAscending
            }
            guard !pages.isEmpty else { continue }
            let rawTitle: String
            if folder.isEmpty {
                rawTitle = sortedFolders.count == 1 ? (fallbackTitle.isEmpty ? "全一卷" : fallbackTitle) : "序章"
            } else {
                let stripped = commonRoot.flatMap { folder.hasPrefix($0) ? String(folder.dropFirst($0.count)) : nil } ?? folder
                rawTitle = Self.cleanChapterTitle(stripped)
            }
            groups.append(ChapterGroup(title: rawTitle.isEmpty ? "第 \(groups.count + 1) 话" : rawTitle, entryPaths: pages))
        }
        return groups
    }

    private static func cleanChapterTitle(_ folder: String) -> String {
        let components = folder.split(separator: "/").map(String.init)
        let cleaned = components.map { part -> String in
            // Strip numeric merge prefix like "001_第1话" when displaying merged archive chapters.
            if let range = part.range(of: #"^\d{2,}_"#, options: .regularExpression) {
                let remainder = String(part[range.upperBound...])
                return remainder.isEmpty ? part : remainder
            }
            return part
        }
        return cleaned.joined(separator: " / ")
    }

    private static func chapterURL(index: Int, title: String) -> String {
        let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return "\(archiveImageScheme)://chapter/\(index)?t=\(encoded)"
    }

    private static func sanitizePathComponent(_ value: String) -> String {
        let cleaned = value
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "漫画" : cleaned
    }

    private static func isIgnoredSystemEntry(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        if parts.contains("__MACOSX") { return true }
        if let last = parts.last, last.hasPrefix("._") || last == ".DS_Store" || last.caseInsensitiveCompare("Thumbs.db") == .orderedSame {
            return true
        }
        return false
    }

    private static func safePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private static func readEntry(_ entry: Entry, from archive: Archive, limit: Int) throws -> Data {
        guard entry.uncompressedSize <= UInt64(limit) else { throw ComicArchiveError.resourceTooLarge }
        var data = Data()
        data.reserveCapacity(Int(min(entry.uncompressedSize, UInt64(limit))))
        _ = try archive.extract(entry) { chunk in
            guard data.count + chunk.count <= limit else { throw ComicArchiveError.resourceTooLarge }
            data.append(chunk)
        }
        return data
    }

    private static func downsampleThumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else {
            return nil
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func parseComicInfo(_ data: Data) -> ComicArchiveMetadata {
        let parser = ComicInfoXMLParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.metadata
    }
}

private final class ComicInfoXMLParser: NSObject, XMLParserDelegate {
    var metadata = ComicArchiveMetadata()
    private var currentElement = ""
    private var buffer = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.lowercased()
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        switch currentElement {
        case "series":
            if metadata.series == nil { metadata.series = value }
        case "title":
            if metadata.title == nil { metadata.title = value }
        case "writer", "author":
            if metadata.author == nil { metadata.author = value }
        case "penciller":
            if metadata.author == nil { metadata.author = value }
        case "summary":
            if metadata.summary == nil { metadata.summary = value }
        default:
            break
        }
        currentElement = ""
        buffer = ""
    }
}

/// Caches open comic archives in memory so scrolling through pages reads entries
/// without re-scanning the ZIP central directory for every image.
public actor ComicArchiveImageStore {
    public static let shared = ComicArchiveImageStore()

    private struct CachedArchive {
        let book: ComicArchiveBook
        let fileSize: Int64
        let modifiedAt: Date?
        var lastUsed: UInt64
    }

    private var cache: [URL: CachedArchive] = [:]
    private var clock: UInt64 = 0
    private let capacity = 4

    public func imageData(forEntryPath entryPath: String, in archiveURL: URL) throws -> Data {
        let values = try archiveURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let modified = values.contentModificationDate
        clock &+= 1

        if var existing = cache[archiveURL], existing.fileSize == size, existing.modifiedAt == modified {
            existing.lastUsed = clock
            cache[archiveURL] = existing
            return try existing.book.readImageData(entryPath: entryPath)
        }

        let book = try ComicArchiveBook(url: archiveURL)
        if cache.count >= capacity, let oldest = cache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[archiveURL] = CachedArchive(book: book, fileSize: size, modifiedAt: modified, lastUsed: clock)
        return try book.readImageData(entryPath: entryPath)
    }

    public func invalidate(url: URL) {
        cache.removeValue(forKey: url)
    }
}
