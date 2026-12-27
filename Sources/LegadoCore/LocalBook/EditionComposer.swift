import Foundation
import ImageIO

/// Positions in the picker count readable chapters, including when the book
/// starts with a volume heading or has gaps in its stored chapter indices.
struct EditionOutline: Sendable {
    struct Row: Sendable {
        let chapter: BookChapter
        let volume: String?
    }

    let book: Book
    let rows: [Row]

    init(book: Book, chapters: [BookChapter]) throws {
        var volume: String?
        var entries: [Row] = []
        for chapter in chapters.sorted(by: { $0.index < $1.index }) {
            if chapter.isVolume {
                volume = chapter.title
            } else {
                entries.append(Row(chapter: chapter, volume: volume))
            }
        }
        guard !entries.isEmpty else { throw LocalFileError.missingDirectory }
        self.book = book
        rows = entries
    }

    var currentNumber: Int {
        rows.lastIndex { $0.chapter.index <= book.durChapterIndex }.map { $0 + 1 } ?? 1
    }
}

struct EditionOptions: Sendable {
    enum Format: String, Sendable { case txt, epub }
    var format: Format = .epub
    var clean = true
    var allowScripts = false
    var includePictures = true
    var conversion: ChineseConverterMode = .off
    var wantsPictures: Bool { includePictures && format == .epub }

    // Script replacements may use the JS network bridge. Ordinary offline
    // previews must stay local even if the reader has enabled such a rule.
    static func usesScript(_ rule: ReplaceRule) -> Bool {
        rule.isRegex && rule.replacement.hasPrefix("@js:")
    }

    func activeRules(_ rules: [ReplaceRule], book: Book) -> [ReplaceRule] {
        guard clean, book.readConfig?.useReplaceRule != false else { return [] }
        let enabled = allowScripts ? rules : rules.filter { !Self.usesScript($0) }
        return ContentSanitizer.applicableRules(enabled, for: book)
    }
}

enum EditionError: LocalizedError, Equatable {
    case invalidRange, noBody, missingDraft, wrongBook

    var errorDescription: String? {
        switch self {
        case .invalidRange: "章节范围已失效，请重新选择。"
        case .noBody: "选中的章节都没有可读正文。请检查缓存或关闭净化后重试。"
        case .missingDraft: "临时文件已清理，请重新预览。"
        case .wrongBook: "目录与当前书籍不匹配，请重新打开书籍。"
        }
    }
}

/// Keeps the preview immutable even if a background update replaces the cache.
/// Only one chapter needs to be decoded at a time during publication.
final class EditionDirectory: Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("edition-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

enum EditionParagraph: Codable, Sendable {
    case line(String)
    case picture(path: String, alt: String)
    case notice(String)
}

struct EditionReview: Sendable {
    struct Chapter: Sendable {
        let number: Int
        let title: String
        let volume: String?
        let bytes: Int
    }

    struct Repetition: Sendable, Identifiable {
        let text: String
        let first: Int
        var count: Int
        var id: String { text }
    }

    let folder: EditionDirectory
    let book: Book
    let options: EditionOptions
    var chapters: [Chapter] = []
    var missing: [String] = []
    var warnings = 0
    var pictureCount = 0
    var missingPictures = 0
    var suggestions: [Repetition] = []
    var sample = ""
    var journal: URL { folder.url.appendingPathComponent("sections.bin") }
}

private struct RecurringParagraphs {
    private static let signals = ["http://", "https://", "www.", "公众号", "加群", "求票", "求订阅",
                                  "求收藏", "请收藏", "收藏本站", "最新网址", "章节更新", "下载app",
                                  "手机阅读", "首发于", "关注我们", "投月票", "推荐票", "求月票", "无广告"]
    private var hits: [String: EditionReview.Repetition] = [:]

    mutating func record(_ parts: [EditionParagraph], chapter: Int) {
        var seen = Set<String>()
        for (index, part) in parts.enumerated() {
            guard case let .line(line) = part, (3...900).contains(line.utf8.count),
                  !line.hasPrefix("“"), !line.hasPrefix("「"), !line.hasPrefix("『"),
                  seen.insert(line).inserted else { continue }
            let margin = index < 2 || index >= parts.count - 2
            let lower = line.lowercased()
            let promotional = Self.signals.contains { lower.contains($0) }
            guard promotional || (margin && line.count >= 14) else { continue }
            hits[line, default: .init(text: line, first: chapter, count: 0)].count += 1
        }
    }

    var suggestions: [EditionReview.Repetition] {
        hits.values.filter { item in
            if item.count >= 3 { return true }
            let lower = item.text.lowercased()
            return item.count >= 2 && Self.signals.contains { lower.contains($0) }
        }.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.first != $1.first { return $0.first < $1.first }
            return $0.text < $1.text
        }
    }
}

actor EditionComposer {
    typealias Progress = @Sendable (Int, Int) -> Void

    private let cache: ChapterContentCache
    private let images: OfflineEditionFiles
    private let local = LocalBookService.live()

    init(cache: ChapterContentCache = .live(), images: OfflineEditionFiles = .live) {
        self.cache = cache
        self.images = images
    }

    func outline(for book: Book, repository: any BookChapterRepository) async throws -> EditionOutline {
        var chapters = try await repository.load(bookURL: book.bookUrl)
        if book.origin == "local" {
            guard let url = LocalBookService.resolveLocalFileURL(for: book.bookUrl) else { throw LocalBookError.missingFile }
            guard !LocalBookService.isComicArchive(url) else { throw LocalBookError.unsupportedFormat }
            if chapters.isEmpty { chapters = try local.loadChapters(book: book).chapters }
        }
        guard chapters.allSatisfy({ $0.bookUrl == book.bookUrl }) else { throw EditionError.wrongBook }
        return try EditionOutline(book: book, chapters: chapters)
    }

    func review(_ outline: EditionOutline, numbers: ClosedRange<Int>, options: EditionOptions,
                source: BookSource? = nil, rules: [ReplaceRule] = [],
                progress: Progress = { _, _ in }) async throws -> EditionReview {
        guard numbers.lowerBound >= 1, numbers.upperBound <= outline.rows.count else { throw EditionError.invalidRange }
        let book = outline.book
        var text: LocalBookService.TextBookSession?
        var epub: EPUBBook?
        if book.origin == "local" {
            guard let file = LocalBookService.resolveLocalFileURL(for: book.bookUrl) else { throw LocalBookError.missingFile }
            switch file.pathExtension.lowercased() {
            case "epub": epub = try EPUBBook(url: file)
            case "txt": text = try local.openTextSession(for: book)
            default: throw LocalBookError.unsupportedFormat
            }
        }
        let matchingSource = source?.id == book.origin ? source : nil
        let activeRules = options.activeRules(rules, book: book)
        var review = EditionReview(folder: try EditionDirectory(), book: book, options: options)
        var recurring = RecurringParagraphs()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try Data().write(to: review.journal)
        let journal = try FileHandle(forWritingTo: review.journal)
        defer { try? journal.close() }
        for number in numbers {
            try Task.checkCancellation()
            let row = outline.rows[number - 1]
            var chapter = row.chapter
            var body = ""
            if let text {
                guard chapter.start != nil, chapter.end != nil else { throw EditionError.invalidRange }
                body = try text.loadContent(chapter: chapter).content
            } else if let epub {
                body = try epub.content(chapter: chapter).content
            } else if let stored = try await cache.searchContent(bookURL: book.id, chapterURL: chapter.url),
                      stored.isReadable(from: book.origin, configuration: nil) {
                if let title = stored.title, !title.isEmpty { chapter.title = title }
                body = [stored.content, stored.supplementalContent].compactMap { $0 }.joined(separator: "\n")
            }

            let absent = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if options.clean, !absent {
                let cleaned = ContentSanitizer().process(book: book, chapter: chapter, content: body,
                    rules: activeRules, rulesPreFiltered: true, chineseConverterMode: options.conversion)
                if !cleaned.diagnostics.isEmpty { review.warnings += 1 }
                if !cleaned.title.isEmpty { chapter.title = cleaned.title }
                body = cleaned.content
            }
            var parts = try paragraphs(body, chapter: chapter, source: matchingSource, epub: epub, review: &review)
            if parts.isEmpty {
                let message = absent && book.origin != "local" ? "缺少缓存" : "正文为空"
                review.missing.append("第\(number)章 · \(chapter.title)（\(message)）")
                parts = [.notice("【\(message)】")]
            } else {
                recurring.record(parts, chapter: number)
                if review.sample.isEmpty {
                    review.sample = parts.prefix(5).compactMap {
                        if case let .line(value) = $0 { return String(value.prefix(160)) }
                        return nil
                    }.joined(separator: "\n")
                }
            }
            let data = try encoder.encode(parts)
            try journal.write(contentsOf: data)
            review.chapters.append(.init(number: number, title: chapter.title, volume: row.volume, bytes: data.count))
            progress(review.chapters.count, numbers.count)
        }
        try Task.checkCancellation()
        guard review.chapters.count > review.missing.count else { throw EditionError.noBody }
        review.suggestions = recurring.suggestions
        return review
    }

    private func paragraphs(_ body: String, chapter: BookChapter, source: BookSource?, epub: EPUBBook?,
                            review: inout EditionReview) throws -> [EditionParagraph] {
        var parts: [EditionParagraph] = []
        let wantsPictures = review.options.wantsPictures
        if review.book.origin == "local" {
            let pictures = wantsPictures && body.contains("【插图 ") ? (try? epub?.illustrations(chapter: chapter)) ?? [] : []
            for line in body.split(whereSeparator: \.isNewline).map(String.init) {
                if epub != nil, line.hasPrefix("【插图 "), line.hasSuffix("】"),
                   let number = Int(line.dropFirst(4).prefix(while: \.isNumber)) {
                    let picture = pictures.first { $0.id == number }
                    let alt = picture.flatMap { $0.caption.isEmpty ? nil : $0.caption } ?? "插图 \(number)"
                    parts.append(try figure(picture?.data, alt: alt, review: &review))
                } else { parts.append(.line(line)) }
            }
        } else {
            let base = URL(string: chapter.baseUrl.isEmpty ? chapter.url : chapter.baseUrl)
            let inline = ChapterInlineMedia(body, baseURL: base)
            let requests = Dictionary(uniqueKeysWithValues: inline.items.map { ($0.range.location, $0.request) })
            for block in ChapterImageParser().blocks(in: body, baseURL: base) {
                switch block.content {
                case let .text(value): parts.append(.line(value))
                case let .image(address):
                    let request = requests[block.range.location] ?? address
                    let data = wantsPictures ? image(request, book: review.book, chapter: chapter, source: source) : nil
                    parts.append(try figure(data, alt: "插图", review: &review))
                }
            }
        }
        return parts
    }

    private func image(_ request: String, book: Book, chapter: BookChapter, source: BookSource?) -> Data? {
        if request.prefix(11).lowercased() == "data:image/", let comma = request.firstIndex(of: ","),
           request[..<comma].lowercased().hasSuffix(";base64") {
            return Data(base64Encoded: String(request[request.index(after: comma)...]))
        }
        guard let source else { return nil }
        let file = images.imageFile(request, book: book, chapter: chapter, source: source)
        return try? Data(contentsOf: file, options: .mappedIfSafe)
    }

    private func figure(_ data: Data?, alt: String, review: inout EditionReview) throws -> EditionParagraph {
        guard review.options.wantsPictures else { return .notice("【\(alt)】") }
        guard let data, data.count <= 32 * 1_024 * 1_024,
              let image = CGImageSourceCreateWithData(data as CFData, nil),
              let kind = CGImageSourceGetType(image) as String?,
              let suffix = ["public.png": "png", "public.jpeg": "jpeg", "com.compuserve.gif": "gif", "org.webmproject.webp": "webp"][kind]
        else {
            review.missingPictures += 1
            return .notice("【\(alt)未收录】")
        }
        review.pictureCount += 1
        let name = "figure-\(review.pictureCount).\(suffix)"
        try data.write(to: review.folder.url.appendingPathComponent(name))
        return .picture(path: name, alt: alt)
    }
}
