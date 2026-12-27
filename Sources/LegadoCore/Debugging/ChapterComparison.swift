import CryptoKit
import Foundation

/// The reference stays local. Search receives only the book title.
public struct ChapterReference: Codable, Sendable, Equatable {
    public var title: String
    public var author: String
    public var chapter: String
    public var text: String

    public init(title: String = "", author: String = "", chapter: String = "", text: String = "") {
        self.title = title
        self.author = author
        self.chapter = chapter
        self.text = text
    }

    public var isValid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !chapter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        text.utf8.count <= 256 * 1024 && text.unicodeScalars.lazy.filter(CharacterSet.alphanumerics.contains).prefix(32).count == 32
    }
}

public struct ChapterComparison: Codable, Sendable, Equatable {
    public enum Finding: String, Codable, Sendable {
        case consistent, different, incomplete, uncertain, noMatch, failed, skipped
    }

    public let finding: Finding
    public let message: String
    public var sample: String = ""
    public var fingerprint: String?
    public var matchedTitle: String?
    public var coverage: Int?

    public init(_ finding: Finding, _ message: String) {
        self.finding = finding
        self.message = message
    }
}

public struct ChapterComparisonService: Sendable {
    private let search: BookSearchService
    private let network: NetworkBookService

    public init(transport: any HTTPTransport = URLSessionHTTPTransport.shared) {
        search = BookSearchService(transport: transport)
        network = NetworkBookService(transport: transport)
    }

    public func inspect(_ source: BookSource, against reference: ChapterReference) async throws -> ChapterComparison {
        guard reference.isValid else { return .init(.skipped, "请填写书名、章名及足够长的正文") }
        guard source.bookSourceType == 0 else { return .init(.skipped, "仅比对文字书源") }
        guard source.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return .init(.skipped, "未设置搜索地址")
        }
        let title = reference.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = await search.search(keyword: title, page: 1, source: source)
        try Task.checkCancellation()
        let name = BookSearchService.normalizedIdentityText(title)
        let author = BookSearchService.normalizedAuthor(reference.author)
        let matches = query.books.filter {
            BookSearchService.normalizedIdentityText($0.name) == name &&
            (author.isEmpty || $0.author.isEmpty || BookSearchService.normalizedAuthor($0.author) == author)
        }
        guard let hit = matches.first else {
            if query.diagnostics.contains(where: { $0.severity == .error }) {
                return .init(.failed, "搜索出错，请检查连接或登录状态")
            }
            return .init(.noMatch, "搜索首页未找到书名和作者相符的书")
        }
        guard Set(matches.map(\.bookURL)).count == 1 else { return .init(.uncertain, "多本同名书，无法唯一定位") }
        let detail = await network.loadDetail(searchBook: hit, source: source)
        try Task.checkCancellation()
        guard BookSearchService.normalizedIdentityText(detail.book.name) == name,
              author.isEmpty || BookSearchService.normalizedAuthor(detail.book.author) == author else {
            return .init(.uncertain, "详情页无法确认书名或作者")
        }
        let toc = await network.loadChapters(book: detail.book, source: source, maxPages: 10)
        try Task.checkCancellation()
        guard !toc.chapters.isEmpty else { return .init(.failed, "未读取到目录") }
        let indices: [Int]
        switch Self.locate(reference.chapter, in: toc.chapters) {
        case .matches(let positions): indices = positions
        case .review(let finding): return finding
        }

        var text = "", budget = 10
        for index in indices {
            try Task.checkCancellation()
            let chapter = toc.chapters[index]
            let next = toc.chapters.dropFirst(index + 1).first(where: { !$0.isVolume })
            let page = await network.loadContent(book: detail.book, chapter: chapter, source: source,
                                                 nextChapterURL: next?.url, maxPages: budget)
            try Task.checkCancellation()
            guard !page.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .init(.failed, "未读取到本章正文")
            }
            budget -= max(1, page.pagesVisited)
            guard !page.diagnostics.contains(where: { $0.severity == .error }), budget > 0 else {
                return .init(.uncertain, "正文请求异常或达到分页上限，完整性未知")
            }
            guard page.content.utf8.count + text.utf8.count <= 256 * 1024 else {
                return .init(.uncertain, "正文超过 256 KB，请手动对照")
            }
            text += page.content
        }
        var result = Self.compare(reference: reference.text, candidate: text)
        let headings = indices.map { toc.chapters[$0].title }.joined(separator: "、")
        result.matchedTitle = "\(detail.book.name) · \(detail.book.author) · \(headings)"
        return result
    }

    enum Location {
        case matches([Int])
        case review(ChapterComparison)
    }

    // A heading may appear as a single item on one site and as a sequence
    // on another. Only reassemble sequences with an explicit end and no gaps.
    private static let partSuffix = try! NSRegularExpression(
        pattern: #"\s*[\(（【\[]\s*(?:(上|中|下)|([0-9]+)\s*[/／]\s*([0-9]+))\s*[\)）】\]]\s*$"#
    )

    static func locate(_ title: String, in chapters: [BookChapter]) -> Location {
        let key = chapterKey(title)
        guard !key.isEmpty else { return .review(.init(.uncertain, "请核对章节标题")) }
        var whole = [Int]()
        var parts = [String: Int]()
        var expected: [String]?
        for (index, chapter) in chapters.enumerated() where !chapter.isVolume {
            let heading = chapter.title
            if chapterKey(heading) == key {
                whole.append(index)
                continue
            }
            guard let match = partSuffix.firstMatch(in: heading, range: NSRange(heading.startIndex..., in: heading)),
                  let suffix = Range(match.range, in: heading),
                  chapterKey(String(heading[..<suffix.lowerBound])) == key else { continue }
            let label: String
            let order: [String]
            if let marker = Range(match.range(at: 1), in: heading) {
                label = String(heading[marker])
                order = ["上", "中", "下"]
            } else if let part = Range(match.range(at: 2), in: heading),
                      let total = Range(match.range(at: 3), in: heading),
                      let count = Int(heading[total]), (1...8).contains(count) {
                order = (1...count).map { String($0) }
                label = String(heading[part])
            } else {
                return .review(.init(.uncertain, "章节分节超过限制或编号不明"))
            }
            guard (expected == nil || expected == order), order.contains(label), parts[label] == nil else {
                return .review(.init(.uncertain, "分节序号重复或总数不一致"))
            }
            expected = order
            parts[label] = index
        }
        if whole.count == 1, parts.isEmpty { return .matches(whole) }
        guard whole.isEmpty else { return .review(.init(.uncertain, "同名章节不止一处，请核对分卷")) }
        guard var expected else {
            return .review(.init(.uncertain, "目录前 10 页未识别该章，可能缺章或标题不同"))
        }
        if expected.first == "上", parts["中"] == nil { expected = ["上", "下"] }
        let found = expected.compactMap { parts[$0] }
        guard found.count == expected.count else {
            return .review(.init(.incomplete, "目录疑似缺节，已找到 \(found.count)/\(expected.count) 节"))
        }
        return .matches(found)
    }

    private static func chapterKey(_ text: String) -> String {
        let folded = text.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
        // Retain part and volume numbers. A partial chapter must not pass as the whole.
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func letters(_ text: String) -> [UInt32] {
        let plain = ChapterImageMarkup.mapText(in: text, separator: "") { value, _ in value }
        let normalized = ChineseScriptConverter().convert(plain, mode: .simplified).lowercased()
        return normalized.unicodeScalars.compactMap { CharacterSet.alphanumerics.contains($0) ? $0.value : nil }
    }

    /// Count occurrences instead of unique words so repeated boilerplate cannot
    /// compensate for an omitted section. Treat all disagreements as review hints.
    static func compare(reference: String, candidate: String) -> ChapterComparison {
        guard max(reference.utf8.count, candidate.utf8.count) <= 256 * 1024 else {
            return .init(.uncertain, "正文超过 256 KB，请手动对照")
        }
        let base = letters(reference), sample = letters(candidate)
        guard base.count >= 32, sample.count >= 12 else { return .init(.uncertain, "可比较的文字太少") }
        var counts = [ArraySlice<UInt32>: Int]()
        for offset in 0...(base.count - 5) { counts[base[offset..<(offset + 5)], default: 0] += 1 }
        var shared = 0
        for offset in 0...(sample.count - 5) {
            let window = sample[offset..<(offset + 5)]
            if let available = counts[window], available > 0 {
                counts[window] = available - 1
                shared += 1
            }
        }
        let recall = shared * 100 / (base.count - 4)
        let precision = shared * 100 / (sample.count - 4)
        var result: ChapterComparison
        if recall >= 85 && precision >= 80 {
            result = .init(.consistent, "与基准接近")
        } else if precision >= 65 && sample.count * 100 < base.count * 80 {
            result = .init(.incomplete, "片段相符但篇幅偏短，疑似缺节")
        } else if recall < 25 && precision < 25 {
            result = .init(.different, "内容差异较大，请排查错章或占位正文")
        } else {
            result = .init(.uncertain, "正文有差异，可能是排版、版本或分页不同")
        }
        result.coverage = recall
        result.sample = String(candidate.prefix(240))
        result.fingerprint = SHA256.hash(data: sample.withUnsafeBytes { Data($0) }).map { String(format: "%02x", $0) }.joined()
        return result
    }
}
