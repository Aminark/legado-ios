import Foundation
import ZIPFoundation

/// Keep the output alive while a document picker or share sheet reads it.
struct EditionPublication: Sendable {
    private let folder: EditionDirectory
    let url: URL
    let removedLines: Int

    fileprivate init(folder: EditionDirectory, url: URL, removedLines: Int) {
        self.folder = folder
        self.url = url
        self.removedLines = removedLines
    }
}

extension EditionComposer {
    /// A selection is valid only if the exact paragraph was offered for review.
    /// No book or cache reads occur between approval and the final write.
    func publish(_ review: EditionReview, removing selected: Set<String>,
                 progress: Progress = { _, _ in }) throws -> EditionPublication {
        let remove = selected.intersection(review.suggestions.map(\.text))
        let directory = try EditionDirectory()
        let output = directory.url.appendingPathComponent(Self.filename(review.book.name))
            .appendingPathExtension(review.options.format.rawValue)
        let input = try FileHandle(forReadingFrom: review.journal)
        defer { try? input.close() }
        var writer: EPUBVolume?
        var text: FileHandle?
        if review.options.format == .epub {
            writer = try EPUBVolume(output: output)
        } else {
            let heading = [review.book.name, review.book.author].filter { !$0.isEmpty }.joined(separator: "\n")
            try Data((heading + "\n").utf8).write(to: output)
            text = try FileHandle(forWritingTo: output)
            try text?.seekToEnd()
        }
        let decoder = PropertyListDecoder()
        var removed = 0
        var volume: String?
        for (offset, chapter) in review.chapters.enumerated() {
            try Task.checkCancellation()
            guard let record = try input.read(upToCount: chapter.bytes), record.count == chapter.bytes else {
                throw EditionError.missingDraft
            }
            let allParts = try decoder.decode([EditionParagraph].self, from: record)
            var parts = allParts.filter {
                if case let .line(value) = $0 { return !remove.contains(value) }
                return true
            }
            removed += allParts.count - parts.count
            if parts.isEmpty { parts.append(.notice("【已移除本章所有重复段落】")) }
            if let text {
                if volume != chapter.volume, let label = chapter.volume {
                    try text.write(contentsOf: Data("\n\(label)\n".utf8))
                }
                volume = chapter.volume
                var content = "\n\(chapter.title)\n\n"
                for part in parts {
                    switch part {
                    case let .line(value), let .notice(value): content += value + "\n"
                    case let .picture(_, alt): content += "【\(alt)】\n"
                    }
                }
                try text.write(contentsOf: Data(content.utf8))
            }
            try writer?.append(chapter, parts: parts, assets: review.folder.url)
            progress(offset + 1, review.chapters.count)
        }
        try Task.checkCancellation()
        try writer?.finish(book: review.book)
        try text?.close()
        return EditionPublication(folder: directory, url: output, removedLines: removed)
    }

    private static func filename(_ title: String) -> String {
        let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        var result = title.components(separatedBy: unsafe).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if result.utf8.count > 180 { result = String(decoding: result.utf8.prefix(180), as: UTF8.self) }
        return result.isEmpty ? "阅读副本" : result
    }
}

/// ZIPFoundation rewrites its central directory on each insertion. Bound the
/// number of entries for long serials by grouping short chapters into a single
/// spine item, with one independent navigation anchor per chapter.
private struct EPUBVolume {
    private let archive: Archive
    private var resources = ""
    private var readingOrder = ""
    private var links = ""
    private var currentVolume: String?
    private var page = 1
    private var headings = 0
    private var body = ""
    private var firstTitle = ""

    init(output: URL) throws {
        archive = try Archive(url: output, accessMode: .create)
        try put("mimetype", "application/epub+zip", compress: false)
        try put("META-INF/container.xml", """
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
          <rootfiles><rootfile full-path="publication.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """)
    }

    mutating func append(_ chapter: EditionReview.Chapter, parts: [EditionParagraph], assets: URL) throws {
        let title = Self.xml(chapter.title.isEmpty ? "第\(chapter.number)章" : chapter.title)
        if currentVolume != chapter.volume {
            if currentVolume != nil { links += "</ol></li>" }
            currentVolume = chapter.volume
            if let volume = currentVolume { links += "<li><span>\(Self.xml(volume))</span><ol>" }
        }
        let id = "chapter-\(chapter.number)"
        links += "<li><a href=\"part-\(page).xhtml#\(id)\">\(title)</a></li>\n"
        if headings == 0 { firstTitle = title }
        body += "<section id=\"\(id)\"><h1>\(title)</h1>\n"
        for part in parts {
            switch part {
            case let .line(value), let .notice(value):
                body += "<p>\(Self.xml(value))</p>\n"
            case let .picture(path, alt):
                try Task.checkCancellation()
                let file = assets.appendingPathComponent(path)
                try archive.addEntry(with: path, fileURL: file)
                let name = file.deletingPathExtension().lastPathComponent
                resources += "<item id=\"\(name)\" media-type=\"image/\(file.pathExtension)\" href=\"\(path)\"/>\n"
                body += "<p><img src=\"\(path)\" alt=\"\(Self.xml(alt))\"/></p>\n"
            }
        }
        body += "</section>\n"
        headings += 1
        if headings == 16 || body.utf8.count >= 256 * 1024 { try flush() }
    }

    private mutating func flush() throws {
        guard headings > 0 else { return }
        let id = "part-\(page)"
        try put(id + ".xhtml", Self.xhtml(firstTitle, body))
        resources += "<item id=\"\(id)\" media-type=\"application/xhtml+xml\" href=\"\(id).xhtml\"/>\n"
        readingOrder += "<itemref idref=\"\(id)\"/>\n"
        page += 1
        headings = 0
        body = ""
    }

    mutating func finish(book: Book) throws {
        try flush()
        if currentVolume != nil { links += "</ol></li>" }
        let nav = "<nav epub:type=\"toc\" role=\"doc-toc\"><h1>目录</h1><ol>\(links)</ol></nav>"
        try put("contents.xhtml", Self.xhtml("目录", nav))
        let creator = book.author.isEmpty ? "" : "<dc:creator>\(Self.xml(book.author))</dc:creator>"
        let modified = ISO8601DateFormatter().string(from: Date())
        try put("publication.opf", """
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
            <dc:title>\(Self.xml(book.name.isEmpty ? "阅读副本" : book.name))</dc:title>
            <dc:language>zh</dc:language>\(creator)
            <meta property="dcterms:modified">\(modified)</meta>
          </metadata>
          <manifest>
            <item href="contents.xhtml" properties="nav" media-type="application/xhtml+xml" id="contents"/>
            \(resources)
          </manifest>
          <spine>\(readingOrder)</spine>
        </package>
        """)
    }

    private static func xhtml(_ title: String, _ body: String) -> String {
        """
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh">
          <head><title>\(title)</title>
          <style>section + section { page-break-before: always } img { max-width: 100%; height: auto }</style></head>
          <body>\(body)</body>
        </html>
        """
    }

    private func put(_ path: String, _ value: String, compress: Bool = true) throws {
        let bytes = Data(value.utf8)
        guard bytes.count <= 32 * 1_024 * 1_024 else { throw EPUBError.resourceTooLarge }
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count),
                             compressionMethod: compress ? .deflate : .none) { position, size in
            let start = Int(position)
            return bytes.subdata(in: start..<min(start + size, bytes.count))
        }
    }

    private static func xml(_ value: String) -> String {
        var safe = ""
        safe.reserveCapacity(value.utf8.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": safe += "&amp;"
            case "<": safe += "&lt;"
            case ">": safe += "&gt;"
            case "\"": safe += "&quot;"
            default:
                if scalar.value == 9 || scalar.value == 10 || scalar.value == 13 ||
                   (scalar.value >= 32 && scalar.value != 0xffff && scalar.value != 0xfffe) {
                    safe.unicodeScalars.append(scalar)
                }
            }
        }
        return safe
    }
}
