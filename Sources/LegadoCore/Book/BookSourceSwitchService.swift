import Foundation

public protocol BookSourceSearching: Sendable {
    func search(keyword: String, page: Int, sources: [BookSource]) async -> BookSearchReport
    func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome>
}

extension BookSourceSearching {
    public func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> {
        AsyncStream { continuation in
            let task = Task {
                let report = await search(keyword: keyword, page: 1, sources: sources)
                for outcome in report.outcomes {
                    guard !Task.isCancelled else { break }
                    continuation.yield(outcome)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension BookSearchService: BookSourceSearching {
    public func searchStream(keyword: String, sources: [BookSource]) -> AsyncStream<SourceSearchOutcome> {
        searchOutcomes(keyword: keyword, sources: sources)
    }
}

public protocol BookDetailLoading: Sendable {
    func loadDetail(searchBook: SearchBook, source: BookSource) async -> BookDetailReport
}

extension NetworkBookService: BookDetailLoading {}

public struct BookSourceCandidate: Identifiable, Sendable, Equatable {
    public var book: SearchBook
    public var score: Int
    public var responseMilliseconds: Int?
    public var authorMatched: Bool
    public var id: String { book.origin + "|" + book.bookURL }

    public init(
        book: SearchBook,
        score: Int,
        responseMilliseconds: Int? = nil,
        authorMatched: Bool = false
    ) {
        self.book = book
        self.score = score
        self.responseMilliseconds = responseMilliseconds
        self.authorMatched = authorMatched
    }
}

public struct SourceSwitchScanSnapshot: Sendable, Equatable {
    public var candidates: [BookSourceCandidate]
    public var completedSources: Int
    public var totalSources: Int
    public var isFinished: Bool

    public init(
        candidates: [BookSourceCandidate],
        completedSources: Int,
        totalSources: Int,
        isFinished: Bool
    ) {
        self.candidates = candidates
        self.completedSources = completedSources
        self.totalSources = totalSources
        self.isFinished = isFinished
    }
}

public struct BookSourceSwitchReport: Sendable {
    public var book: Book
    public var chapters: [BookChapter]
    public var diagnostics: [RuleDiagnostic]
    public var exactChapterMatch: Bool
    public var verifiedContent: ChapterContentReport?
    public var verifiedConfiguration: String?

    public init(book: Book, chapters: [BookChapter], diagnostics: [RuleDiagnostic] = [], exactChapterMatch: Bool, verifiedContent: ChapterContentReport? = nil) {
        self.book = book
        self.chapters = chapters
        self.diagnostics = diagnostics
        self.exactChapterMatch = exactChapterMatch
        self.verifiedContent = verifiedContent
    }
}

public struct AvailableBookSource: Sendable {
    public var report: BookSourceSwitchReport
    public var source: BookSource

    public init(report: BookSourceSwitchReport, source: BookSource) {
        self.report = report
        self.source = source
    }
}

public enum SourcePreviewError: LocalizedError, Sendable {
    case differentBook
    case directory(String?)
    case unmatchedChapter
    case content(String?)
    case configurationChanged

    public var errorDescription: String? {
        switch self {
        case .differentBook: "候选书籍的书名或作者不一致。"
        case .directory(let reason): reason.map { "目录加载失败：\($0)" } ?? "候选书源没有可读目录。"
        case .unmatchedChapter: "未能在候选书源中确定当前章节。"
        case .content(let reason): reason.map { "正文加载失败：\($0)" } ?? "候选书源没有返回本章正文。"
        case .configurationChanged: "书源设置已变化，请重新预览。"
        }
    }
}

public struct BookSourceProgressMapper: Sendable {
    public init() {}

    public func migrate(current: Book, replacement: Book, chapters: [BookChapter], now: Int64) -> BookSourceSwitchReport {
        migrate(current: current, replacement: replacement, chapters: chapters, now: now,
                match: ChapterProgressMatcher.match(current: current, chapters: chapters))
    }

    fileprivate func migrate(current: Book, replacement: Book, chapters: [BookChapter], now: Int64,
                             match: (index: Int, matched: Bool)) -> BookSourceSwitchReport {
        var migrated = replacement
        migrated.customTag = current.customTag
        migrated.customCoverUrl = current.customCoverUrl
        migrated.customIntro = current.customIntro
        migrated.remark = current.remark
        migrated.group = current.group
        migrated.order = current.order
        migrated.canUpdate = current.canUpdate
        migrated.readConfig = current.readConfig
        migrated.syncTime = current.syncTime
        migrated.lastCheckCount = 0
        migrated.lastCheckTime = now
        migrated.latestChapterTime = now
        migrated.totalChapterNum = chapters.count
        migrated.latestChapterTitle = chapters.last(where: { !$0.isVolume })?.title ?? chapters.last?.title

        let resolvedIndex = match.index
        migrated.durChapterPos = match.matched ? max(current.durChapterPos, 0) : 0
        migrated.durChapterIndex = resolvedIndex
        migrated.durChapterTitle = chapters.indices.contains(resolvedIndex) ? chapters[resolvedIndex].title : nil
        migrated.durChapterTime = current.durChapterTime
        return .init(book: migrated, chapters: chapters, exactChapterMatch: match.matched)
    }
}

/// Android BookHelp.getDurChapter: compare names and chapter numbers near the old
/// position, then keep the old index. A ratio alone can skip unread chapters when
/// one source has more recent updates than another.
private enum ChapterProgressMatcher {
    private static let numerals = #"\d零〇一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟"#
    private static let numbered = try! NSRegularExpression(pattern: ".*?第([\(numerals)]+)[章节篇回集话]")
    private static let prefixed = try! NSRegularExpression(pattern: "^(?:[\(numerals)]+[,:、])*([\(numerals)]+)(?:[,:、]|\\.[^\\d])")

    /// Automatic suggestions must identify a single chapter. The manual picker can
    /// still offer its nearest match when a directory uses different headings.
    static func confirmedIndex(title: String, chapters: [BookChapter]) -> Int? {
        let key = normalized(title)
        guard !key.isEmpty else { return nil }
        let number = chapterNumber(title)
        let caption = chapterCaption(title)
        var match: Int?
        for index in chapters.indices where !chapters[index].isVolume {
            guard !Task.isCancelled else { return nil }
            let other = chapters[index].title
            if normalized(other) != key {
                guard let number, chapterNumber(other) == number else { continue }
                let otherCaption = chapterCaption(other)
                guard caption.isEmpty || otherCaption.isEmpty || caption == otherCaption else { continue }
            }
            guard match == nil else { return nil }
            match = index
        }
        return match
    }

    private static func chapterCaption(_ title: String) -> String {
        let text = folded(title)
        let range = NSRange(text.startIndex..., in: text)
        if let match = numbered.firstMatch(in: text, range: range),
           let number = Range(match.range(at: 1), in: text),
           let heading = Range(match.range, in: text) {
            // Keep any leading volume or part name when comparing chapter numbers.
            let start = text.index(before: number.lowerBound)
            return normalized(String(text[..<start]) + String(text[heading.upperBound...]))
        }
        guard let prefix = prefixed.firstMatch(in: text, range: range),
              let number = Range(prefix.range(at: 1), in: text) else { return normalized(title) }
        return normalized(String(text[..<number.lowerBound]) + String(text[number.upperBound...]))
    }

    static func match(current: Book, chapters: [BookChapter]) -> (index: Int, matched: Bool) {
        guard !chapters.isEmpty else { return (0, false) }
        let oldIndex = max(current.durChapterIndex, 0)
        let fallback = min(oldIndex, chapters.count - 1)
        let oldTitle = normalized(current.durChapterTitle ?? "")
        let readable = chapters.indices.filter { !chapters[$0].isVolume }
        // Retain the iOS exact-title match, choosing the closest occurrence for
        // repeated names such as 番外 instead of silently jumping to the first.
        let exact = readable.filter { !oldTitle.isEmpty && normalized(chapters[$0].title) == oldTitle }
        if let index = nearest(exact, to: fallback) { return (index, true) }
        guard oldIndex > 0 else { return (fallback, false) }

        // Use the original search window, with bounded arithmetic for imported
        // metadata; malformed chapter counts must not overflow or trap.
        let scaled = current.totalChapterNum > 0
            ? Double(oldIndex) * Double(current.totalChapterNum) / Double(chapters.count)
            : Double(oldIndex)
        let lower = Int(min(Double(chapters.count - 1), max(0, min(Double(oldIndex), scaled) - 10)))
        let upper = Int(min(Double(chapters.count - 1), max(Double(oldIndex), scaled) + 10))
        let candidates = readable.filter { $0 >= lower && $0 <= upper }
        let oldName = pureName(current.durChapterTitle ?? "")
        if !oldName.isEmpty {
            let matches = candidates.filter { similarity(oldName, pureName(chapters[$0].title)) > 0.96 }
            if let index = nearest(matches, to: fallback) { return (index, true) }
        }
        if let number = chapterNumber(current.durChapterTitle ?? ""), number > 0 {
            let matches = candidates.filter { chapterNumber(chapters[$0].title) == number }
            if let index = nearest(matches, to: fallback) { return (index, true) }
        }
        return (fallback, false)
    }

    private static func nearest(_ indices: [Int], to index: Int) -> Int? {
        indices.min { abs($0 - index) < abs($1 - index) }
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
            .replacingOccurrences(of: #"\s"#, with: "", options: .regularExpression)
    }

    private static func normalized(_ value: String) -> String {
        String(folded(value).unicodeScalars.filter { !CharacterSet.punctuationCharacters.contains($0) }).lowercased()
    }

    private static func pureName(_ value: String) -> String {
        folded(value)
            .replacingOccurrences(of: "^.*?第[\(numerals)]+[章节篇回集话](?!$)|^(?:[\(numerals)]+[,:、])*[\(numerals)]+(?:[,:、](?!$)|\\.(?=[^\\d]))", with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?!^)(?:[〖【《〔\[{(][^〖【《〔\[{()〕》】〗\]}]+)?[)〕》】〗\]}]$|^[〖【《〔\[{(](?:[^〖【《〔\[{()〕》】〗\]}]+[〕》】〗\]})])?(?!$)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[^A-Za-z0-9_\p{Han}]"#, with: "", options: .regularExpression)
    }

    private static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let a = Set(lhs.utf16), b = Set(rhs.utf16)
        let total = a.union(b).count
        return total == 0 ? 0 : Double(a.intersection(b).count) / Double(total)
    }

    private static func chapterNumber(_ title: String) -> Int? {
        let title = folded(title)
        let range = NSRange(title.startIndex..., in: title)
        guard let match = numbered.firstMatch(in: title, range: range) ?? prefixed.firstMatch(in: title, range: range),
              let captured = Range(match.range(at: 1), in: title) else { return nil }
        let value = String(title[captured])
        if let number = Int(value) { return number }
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "壹": 1, "二": 2, "两": 2, "贰": 2,
                                      "三": 3, "叁": 3, "四": 4, "肆": 4, "五": 5, "伍": 5, "六": 6,
                                      "陆": 6, "七": 7, "柒": 7, "八": 8, "捌": 8, "九": 9, "玖": 9]
        let units: [Character: Int] = ["十": 10, "拾": 10, "百": 100, "佰": 100, "千": 1000, "仟": 1000, "万": 10_000]
        var total = 0, pending = 0
        let characters = Array(value)
        for (index, character) in characters.enumerated() {
            if let digit = digits[character] ?? (units[character] == nil ? character.wholeNumberValue : nil) {
                if index >= 2, index == characters.count - 1, let previous = units[characters[index - 1]], previous > 10 {
                    pending = digit * (previous / 10)
                } else {
                    let (multiplied, overflow) = pending.multipliedReportingOverflow(by: 10)
                    let (sum, sumOverflow) = multiplied.addingReportingOverflow(digit)
                    guard !overflow, !sumOverflow else { return nil }
                    pending = sum
                }
            } else if let unit = units[character] {
                if unit == 10_000 {
                    let (sum, overflow) = total.addingReportingOverflow(pending)
                    let (product, productOverflow) = sum.multipliedReportingOverflow(by: unit)
                    guard !overflow, !productOverflow else { return nil }
                    total = product
                } else {
                    let (product, overflow) = max(pending, 1).multipliedReportingOverflow(by: unit)
                    let (sum, sumOverflow) = total.addingReportingOverflow(product)
                    guard !overflow, !sumOverflow else { return nil }
                    total = sum
                }
                pending = 0
            } else { return nil }
        }
        let (result, overflow) = total.addingReportingOverflow(pending)
        return overflow ? nil : result
    }
}

public actor BookSourceSwitchService {
    private let searcher: any BookSourceSearching
    private let detailLoader: any BookDetailLoading
    private let chapterLoader: any ChapterListLoading
    private let contentLoader: any ChapterContentLoading
    private let mapper: BookSourceProgressMapper

    public init(
        searcher: any BookSourceSearching = BookSearchService(),
        detailLoader: any BookDetailLoading = NetworkBookService(),
        chapterLoader: any ChapterListLoading = NetworkBookService(),
        contentLoader: any ChapterContentLoading = NetworkBookService(),
        mapper: BookSourceProgressMapper = .init()
    ) {
        self.searcher = searcher
        self.detailLoader = detailLoader
        self.chapterLoader = chapterLoader
        self.contentLoader = contentLoader
        self.mapper = mapper
    }

    public func candidates(for book: Book, sources: [BookSource]) async -> [BookSourceCandidate] {
        var result: [BookSourceCandidate] = []
        for await update in candidateUpdates(for: book, sources: sources) {
            guard !Task.isCancelled else { return result }
            result = update
        }
        return result
    }

    public func candidateUpdates(for book: Book, sources: [BookSource]) -> AsyncStream<[BookSourceCandidate]> {
        let stream = scanCandidates(for: book, sources: sources)
        return AsyncStream { continuation in
            let task = Task {
                for await snapshot in stream {
                    guard !Task.isCancelled else { break }
                    if !snapshot.isFinished, snapshot.completedSources > 0 {
                        continuation.yield(snapshot.candidates)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func scanCandidates(
        for book: Book,
        sources: [BookSource],
        group: String? = nil,
        strictAuthor: Bool = false
    ) -> AsyncStream<SourceSwitchScanSnapshot> {
        // Text offsets and audio milliseconds cannot be transferred between editions.
        let audio = book.type == 1 || sources.contains { $0.id == book.origin && $0.bookSourceType == 1 }
        let eligible = sources.enumerated()
            .filter { ($0.element.bookSourceType == 1) == audio }
            .filter { $0.element.enabled && $0.element.bookSourceUrl != book.origin && $0.element.searchUrl?.isEmpty == false }
            .filter { item in
                guard let group else { return true }
                if group.isEmpty { return item.element.groups.isEmpty }
                return item.element.groups.contains(group)
            }
            .sorted {
                if $0.element.customOrder != $1.element.customOrder { return $0.element.customOrder < $1.element.customOrder }
                return $0.offset < $1.offset
            }
            .map(\.element)
        guard !eligible.isEmpty else {
            return AsyncStream { continuation in
                continuation.yield(.init(candidates: [], completedSources: 0, totalSources: 0, isFinished: true))
                continuation.finish()
            }
        }
        let eligibleIDs = Set(eligible.map(\.id))
        let totalCount = eligible.count
        let searcher = self.searcher
        return AsyncStream { continuation in
            let task = Task {
                var found: [String: (book: SearchBook, latencyMs: Int?)] = [:]
                var completed = 0
                continuation.yield(.init(candidates: [], completedSources: 0, totalSources: totalCount, isFinished: false))
                for await outcome in searcher.searchStream(keyword: book.name, sources: eligible) {
                    guard !Task.isCancelled else { break }
                    completed += 1
                    for candidate in outcome.books where eligibleIDs.contains(candidate.origin) {
                        let key = candidate.origin + "|" + candidate.bookURL
                        found[key] = (candidate, outcome.elapsedMilliseconds)
                    }
                    let ranked = Self.ranked(Array(found.values), for: book, strictAuthor: strictAuthor)
                    continuation.yield(.init(
                        candidates: ranked,
                        completedSources: min(completed, totalCount),
                        totalSources: totalCount,
                        isFinished: false
                    ))
                }
                if !Task.isCancelled {
                    let finalRanked = Self.ranked(Array(found.values), for: book, strictAuthor: strictAuthor)
                    continuation.yield(.init(
                        candidates: finalRanked,
                        completedSources: totalCount,
                        totalSources: totalCount,
                        isFinished: true
                    ))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private nonisolated static func ranked(
        _ entries: [(book: SearchBook, latencyMs: Int?)],
        for book: Book,
        strictAuthor: Bool = false
    ) -> [BookSourceCandidate] {
        let normalizedName = normalize(book.name)
        let normalizedAuthor = normalizeAuthor(book.author)
        let expectedKnownAuthor = knownAuthor(book.author)
        return entries.compactMap { item in
            let candidate = item.book
            guard normalize(candidate.name) == normalizedName else { return nil }
            let author = normalizeAuthor(candidate.author)
            let isAuthorMatch = !normalizedAuthor.isEmpty && author == normalizedAuthor
            if strictAuthor, let expectedKnownAuthor {
                let candidateKnown = knownAuthor(candidate.author)
                if candidateKnown != expectedKnownAuthor { return nil }
            }
            var score = 100
            if isAuthorMatch { score += 80 }
            if candidate.latestChapterTitle?.isEmpty == false { score += 10 }
            score -= max(candidate.originOrder, 0)
            return BookSourceCandidate(
                book: candidate,
                score: score,
                responseMilliseconds: item.latencyMs,
                authorMatched: isAuthorMatch
            )
        }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.book.originName.localizedStandardCompare($1.book.originName) == .orderedAscending
        }
    }

    private nonisolated static func ranked(_ books: [SearchBook], for book: Book) -> [BookSourceCandidate] {
        ranked(books.map { ($0, nil) }, for: book, strictAuthor: false)
    }

    public func prepareSwitch(
        current: Book,
        candidate: SearchBook,
        source: BookSource,
        now: Int64? = nil
    ) async -> BookSourceSwitchReport? {
        try? await preview(current: current, candidate: candidate, source: source, now: now)
    }

    public func preview(
        current: Book,
        candidate: SearchBook,
        source: BookSource,
        now: Int64? = nil
    ) async throws -> BookSourceSwitchReport {
        try await preview(current: current, candidate: candidate, source: source, now: now,
                          expectedAuthor: nil, sameChapter: false)
    }

    private func preview(
        current: Book,
        candidate: SearchBook,
        source: BookSource,
        now: Int64?,
        expectedAuthor: String?,
        sameChapter: Bool
    ) async throws -> BookSourceSwitchReport {
        try Task.checkCancellation()
        let searchAuthor = Self.knownAuthor(candidate.author)
        if let expectedAuthor, let searchAuthor, searchAuthor != expectedAuthor { throw SourcePreviewError.differentBook }
        let detail = await detailLoader.loadDetail(searchBook: candidate, source: source)
        try Task.checkCancellation()
        let detailAuthor = Self.knownAuthor(detail.book.author)
        if let expectedAuthor, let detailAuthor, detailAuthor != expectedAuthor { throw SourcePreviewError.differentBook }
        if sameChapter {
            if let searchAuthor, let detailAuthor, searchAuthor != detailAuthor { throw SourcePreviewError.differentBook }
            guard Self.normalize(current.name) == Self.normalize(detail.book.name),
                  expectedAuthor == nil || searchAuthor == expectedAuthor || detailAuthor == expectedAuthor,
                  detail.book.origin == source.id else { throw SourcePreviewError.differentBook }
        }
        var replacement = detail.book
        replacement.readConfig = current.readConfig
        let toc = await chapterLoader.loadChapters(book: replacement, source: source, maxPages: 20)
        try Task.checkCancellation()
        if let failure = toc.diagnostics.first(where: { $0.severity == .error }) {
            throw SourcePreviewError.directory(String(failure.message.prefix(240)))
        }
        guard toc.chapters.contains(where: { !$0.isVolume }) else { throw SourcePreviewError.directory(nil) }
        let match: (index: Int, matched: Bool)
        if sameChapter {
            guard let index = ChapterProgressMatcher.confirmedIndex(title: current.durChapterTitle ?? "", chapters: toc.chapters)
            else { throw SourcePreviewError.unmatchedChapter }
            match = (index, true)
        } else {
            match = ChapterProgressMatcher.match(current: current, chapters: toc.chapters)
        }
        var result = mapper.migrate(
            current: current,
            replacement: replacement,
            chapters: toc.chapters,
            now: now ?? Int64(Date().timeIntervalSince1970 * 1_000),
            match: match
        )
        result.diagnostics = detail.diagnostics + toc.diagnostics
        let readableIndex = result.chapters.indices.dropFirst(result.book.durChapterIndex)
            .first(where: { !result.chapters[$0].isVolume })
            ?? result.chapters.indices.last(where: { !result.chapters[$0].isVolume })
        guard let readableIndex else { throw SourcePreviewError.directory(nil) }
        if readableIndex != result.book.durChapterIndex {
            result.book.durChapterIndex = readableIndex
            result.book.durChapterTitle = result.chapters[readableIndex].title
            result.book.durChapterPos = 0
        }
        let chapter = result.chapters[readableIndex]
        let nextURL = result.chapters.dropFirst(readableIndex + 1).first(where: { !$0.isVolume })?.url
        try Task.checkCancellation()
        let configuration = source.chapterConfiguration
        let content = await contentLoader.loadContent(
            book: result.book, chapter: chapter, source: source,
            nextChapterURL: nextURL, maxPages: 20
        )
        try Task.checkCancellation()
        if let failure = content.diagnostics.first(where: { $0.severity == .error }) {
            throw SourcePreviewError.content(String(failure.message.prefix(240)))
        }
        guard !content.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SourcePreviewError.content(nil)
        }
        if source.bookSourceType == 1,
           AudioBookSourceResolver().resolveStreams(rawContent: content.content, chapter: chapter, source: source).isEmpty {
            throw SourcePreviewError.content("未找到可播放的音频地址。")
        }
        guard configuration == source.chapterConfiguration else { throw SourcePreviewError.configurationChanged }
        result.verifiedConfiguration = configuration
        result.verifiedContent = content
        result.diagnostics += content.diagnostics
        // Preparation is read-only. The caller commits chapters and shelf state
        // together after selection, including when both sources share a URL.
        return result
    }

    public func firstAvailableSource(
        for book: Book,
        sources: [BookSource],
        now: Int64? = nil
    ) async -> AvailableBookSource? {
        // Only auto-suggest when the search result and details do not identify
        // another author. Keep all same-title candidates available for manual review.
        let expectedAuthor = Self.knownAuthor(book.author)
        var tried = Set<String>()
        for await update in candidateUpdates(for: book, sources: sources) {
            for candidate in update where tried.insert(candidate.id).inserted {
                guard !Task.isCancelled else { return nil }
                guard let source = sources.first(where: { $0.bookSourceUrl == candidate.book.origin }) else { continue }
                if let report = try? await preview(
                    current: book,
                    candidate: candidate.book,
                    source: source,
                    now: now,
                    expectedAuthor: expectedAuthor,
                    sameChapter: false
                ) {
                    return .init(report: report, source: source)
                }
            }
        }
        return nil
    }

    /// Background recovery never changes the shelf. Each worker owns one source
    /// from search through body validation, so a slow TOC cannot block the others.
    public func findReadableChapter(
        for book: Book,
        sourceType: Int,
        sources: [BookSource],
        shelfURLs: Set<String> = [],
        progress: @Sendable (_ checked: Int, _ total: Int) async -> Void
    ) async -> AvailableBookSource? {
        guard !Task.isCancelled, book.origin != "local", [0, 2].contains(sourceType),
              !Self.normalize(book.name).isEmpty, !Self.normalize(book.durChapterTitle ?? "").isEmpty else { return nil }
        var seen = Set<String>()
        let eligible = sources.filter {
            $0.enabled && $0.id != book.origin && $0.bookSourceType == sourceType &&
            $0.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && seen.insert($0.id).inserted
        }
        guard !eligible.isEmpty else { return nil }
        let ordered = await BookSearchHistory.shared.ordered(eligible, preferred: [])
        let occupied = shelfURLs.subtracting([book.bookUrl])
        let limit = min(4, max(1, ApplicationSettingsStore.shared.settings.concurrentSources), ordered.count)
        await progress(0, ordered.count)
        return await withTaskGroup(of: AvailableBookSource?.self) { group in
            var finished = 0
            var remaining = ordered.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let source = remaining.next() else { return }
                group.addTask { await self.checkChapter(for: book, source: source, occupied: occupied) }
            }
            for _ in 0..<limit { enqueue() }
            while let outcome = await group.next() {
                guard !Task.isCancelled else { break }
                finished += 1
                await progress(finished, ordered.count)
                if let available = outcome {
                    group.cancelAll()
                    return available
                }
                enqueue()
            }
            return nil
        }
    }

    /// Automatically locates a healthy replacement source when a shelf book's
    /// original source was deleted, disabled, or its directory became unreadable.
    /// Respects author identity and avoids colliding with existing shelf URLs.
    public func recoverUnavailableSource(
        for book: Book,
        sources: [BookSource],
        shelfURLs: Set<String> = [],
        progress: (@Sendable (_ checked: Int, _ total: Int) async -> Void)? = nil
    ) async -> AvailableBookSource? {
        guard !Task.isCancelled, book.origin != "local", [0, 2].contains(book.type),
              !Self.normalize(book.name).isEmpty else { return nil }
        var seen = Set<String>()
        let eligible = sources.filter {
            $0.enabled && $0.id != book.origin && $0.bookSourceType == book.type &&
            $0.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && seen.insert($0.id).inserted
        }
        guard !eligible.isEmpty else { return nil }
        let ordered = await BookSearchHistory.shared.ordered(eligible, preferred: [])
        let occupied = shelfURLs.subtracting([book.bookUrl])
        let limit = min(4, max(1, ApplicationSettingsStore.shared.settings.concurrentSources), ordered.count)
        let hasNamedChapter = !Self.normalize(book.durChapterTitle ?? "").isEmpty
        await progress?(0, ordered.count)
        return await withTaskGroup(of: AvailableBookSource?.self) { group in
            var finished = 0
            var remaining = ordered.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let source = remaining.next() else { return }
                group.addTask {
                    await self.probeRecoverySource(
                        for: book,
                        source: source,
                        occupied: occupied,
                        preferExactChapter: hasNamedChapter
                    )
                }
            }
            for _ in 0..<limit { enqueue() }
            while let outcome = await group.next() {
                guard !Task.isCancelled else { break }
                finished += 1
                await progress?(finished, ordered.count)
                if let available = outcome {
                    group.cancelAll()
                    return available
                }
                enqueue()
            }
            return nil
        }
    }

    private func probeRecoverySource(
        for book: Book,
        source: BookSource,
        occupied: Set<String>,
        preferExactChapter: Bool
    ) async -> AvailableBookSource? {
        guard !Task.isCancelled else { return nil }
        let search = await searcher.search(keyword: book.name, page: 1, sources: [source])
        guard !Task.isCancelled else { return nil }
        let hits = search.outcomes.filter { $0.sourceID == source.id }.flatMap(\.books)
        var seen = Set<String>()
        let expectedAuthor = Self.knownAuthor(book.author)
        for candidate in Self.ranked(hits, for: book)
        where candidate.book.origin == source.id && !occupied.contains(candidate.book.bookURL) && seen.insert(candidate.id).inserted {
            guard !Task.isCancelled else { return nil }
            if preferExactChapter,
               let exact = try? await preview(
                   current: book,
                   candidate: candidate.book,
                   source: source,
                   now: nil,
                   expectedAuthor: expectedAuthor,
                   sameChapter: true
               ),
               !occupied.contains(exact.book.bookUrl) {
                return .init(report: exact, source: source)
            }
            if let aligned = try? await preview(
                current: book,
                candidate: candidate.book,
                source: source,
                now: nil,
                expectedAuthor: expectedAuthor,
                sameChapter: false
            ),
            !occupied.contains(aligned.book.bookUrl) {
                return .init(report: aligned, source: source)
            }
        }
        return nil
    }

    private func checkChapter(for book: Book, source: BookSource, occupied: Set<String>) async -> AvailableBookSource? {
        guard !Task.isCancelled else { return nil }
        let search = await searcher.search(keyword: book.name, page: 1, sources: [source])
        guard !Task.isCancelled else { return nil }
        let hits = search.outcomes.filter { $0.sourceID == source.id }.flatMap(\.books)
        var seen = Set<String>()
        for candidate in Self.ranked(hits, for: book)
        where candidate.book.origin == source.id && !occupied.contains(candidate.book.bookURL) && seen.insert(candidate.id).inserted {
            guard !Task.isCancelled else { return nil }
            if let report = try? await preview(current: book, candidate: candidate.book, source: source, now: nil,
                                               expectedAuthor: Self.knownAuthor(book.author), sameChapter: true),
               !occupied.contains(report.book.bookUrl) {
                return .init(report: report, source: source)
            }
        }
        return nil
    }

    private nonisolated static func normalize(_ value: String) -> String {
        String(value.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
        }).lowercased()
    }

    private nonisolated static func normalizeAuthor(_ value: String) -> String {
        normalize(value.replacingOccurrences(of: "作者", with: "").replacingOccurrences(of: "著", with: ""))
    }

    private nonisolated static func knownAuthor(_ value: String) -> String? {
        let author = normalize(BookSearchService.normalizedAuthor(value))
        switch author {
        case "", "未知", "未知作者", "不详", "佚名", "unknown": return nil
        default: return author
        }
    }
}
