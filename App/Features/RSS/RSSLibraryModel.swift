import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class RSSLibraryModel: ObservableObject {
    @Published private(set) var sources: [RssSource] = []
    @Published private(set) var articles: [RssArticle] = []
    @Published private(set) var stars: [RssStar] = []
    @Published private(set) var records: [RssReadRecord] = []
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?

    private var sourceRepository: SQLiteRssSourceRepository { get throws { .init(database: try database) } }
    private var articleRepository: SQLiteRssArticleRepository { get throws { .init(database: try database) } }
    private var starRepository: SQLiteRssStarRepository { get throws { .init(database: try database) } }
    private var recordRepository: SQLiteRssReadRecordRepository { get throws { .init(database: try database) } }
    private let service: RSSService
    private let importer = RSSSourceImporter()
    private let databaseResult: Result<LegadoDatabase, Error>
    private var database: LegadoDatabase { get throws { try databaseResult.get() } }
    private var nextURL: String?
    private var page = 1
    private var order: Int64 = 0
    private struct Feed: Equatable {
        let origin: String
        let sort: String
        let key: String?
    }
    private var activeFeed: Feed?
    private var articleRequestID = UUID()
    private var loadingMoreRequestID: UUID?
    private var activeOperations = 0
    private var activeWriteCount = 0
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []

    init(database: LegadoDatabase, service: RSSService = .init()) {
        databaseResult = .success(database)
        self.service = service
    }

    private init(databaseError: Error) {
        let error = LegadoDatabaseError.open("RSS 数据库无法打开：\(databaseError.localizedDescription)。请检查存储空间后重新启动应用。")
        databaseResult = .failure(error)
        service = .init()
        errorMessage = error.localizedDescription
    }

    static func live(databaseURL: URL = LegadoDatabase.defaultURL()) -> RSSLibraryModel {
        do { return .init(database: try LegadoDatabase.shared(url: databaseURL)) }
        catch { return .init(databaseError: error) }
    }

    func waitForLibraryWrites() async {
        guard activeWriteCount > 0 else { return }
        await withCheckedContinuation { continuation in
            writeWaiters.append(continuation)
        }
    }

    private func trackWrite<T>(_ operation: () async throws -> T) async rethrows -> T {
        activeWriteCount += 1
        defer {
            activeWriteCount -= 1
            if activeWriteCount == 0 {
                let waiters = writeWaiters
                writeWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        return try await operation()
    }

    func load() async {
        do {
            async let loadedSources = sourceRepository.all()
            async let loadedStars = starRepository.all()
            async let loadedRecords = recordRepository.all()
            (sources, stars, records) = try await (loadedSources, loadedStars, loadedRecords)
        } catch { errorMessage = error.localizedDescription }
    }

    func importFiles(_ urls: [URL]) async {
        await perform {
            var incoming: [RssSource] = []
            for url in urls {
                let data = try await Task.detached(priority: .userInitiated) {
                    try Self.readCoordinatedFile(at: url)
                }.value
                let payload = try self.importer.decode(data)
                incoming += payload.sources
                for remote in payload.subscriptionURLs { incoming += try await self.importRemote(remote) }
            }
            try await self.database.importRssSources(incoming)
            self.sources = try await self.sourceRepository.all()
        }
    }

    private nonisolated static func readCoordinatedFile(at url: URL) throws -> Data {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        if url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            throw BookSourceImportError.invalidDocument("所选项目是文件夹，请选择 RSS 源 JSON 文件。")
        }
        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            readResult = Result { try Data(contentsOf: readableURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let readResult else { throw CocoaError(.fileReadUnknown) }
        return try readResult.get()
    }

    @discardableResult
    func importText(_ text: String, reportError: Bool = true) async -> String? {
        await perform(reportError: reportError) {
            let input = try RuleImportInput.parse(text, kind: "rssSource")
            let payload = try self.importer.decode(await input.documentData())
            var incoming = payload.sources
            for remote in payload.subscriptionURLs { incoming += try await self.importRemote(remote) }
            try await self.database.importRssSources(incoming)
            self.sources = try await self.sourceRepository.all()
        }
    }

    func applySilentSubscription(_ data: Data) async throws {
        let incoming = try importer.decode(data).sources
        try await trackWrite {
            try await database.importRssSources(incoming, onlyNewer: true)
            sources = try await sourceRepository.all()
        }
    }

    func setEnabled(_ enabled: Bool, source: RssSource) async {
        do { try await trackWrite { try await sourceRepository.setEnabled(enabled, sourceURL: source.sourceUrl); sources = try await sourceRepository.all() } }
        catch { errorMessage = error.localizedDescription }
    }
    func remove(_ source: RssSource) async {
        do { try await trackWrite { try await sourceRepository.remove(sourceURL: source.sourceUrl); sources = try await sourceRepository.all() } }
        catch { errorMessage = error.localizedDescription }
    }

    func moveSources(from offsets: IndexSet, to destination: Int) async {
        guard !offsets.isEmpty, offsets.allSatisfy(sources.indices.contains), (0...sources.count).contains(destination) else { return }
        var values = sources
        values.move(fromOffsets: offsets, toOffset: destination)
        for index in values.indices { values[index].customOrder = index }
        do { try await trackWrite { try await sourceRepository.save(values); sources = try await sourceRepository.all() } }
        catch { errorMessage = error.localizedDescription }
    }

    func save(_ value: RssSource, replacing originalURL: String?) async -> Bool {
        let name = value.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = value.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !url.isEmpty else { errorMessage = "源名称和URL不能为空"; return false }
        do {
            return try await trackWrite {
                var source = value; source.sourceName = name; source.sourceUrl = url
                let original = originalURL.flatMap { key in sources.first { $0.sourceUrl == key } }
                let oldData = try LibrarySnapshot.encode(original)
                let newData = try LibrarySnapshot.encode(source)
                if oldData != newData { source.lastUpdateTime = Int64(Date().timeIntervalSince1970 * 1_000) }
                try await database.saveRssSource(source, replacing: originalURL)
                if let originalURL, originalURL != source.sourceUrl {
                    stars = try await starRepository.all()
                    records = try await recordRepository.all()
                }
                sources = try await sourceRepository.all()
                return true
            }
        } catch { errorMessage = error.localizedDescription; return false }
    }

    func refresh(_ source: RssSource, sortName: String? = nil, sortURL: String? = nil, key: String? = nil) async {
        let name = sortName ?? source.sourceName
        let url = sortURL ?? source.sortUrl?.nilIfBlank ?? source.sourceUrl
        let feed = Feed(origin: source.sourceUrl, sort: name, key: key)
        let requestID = UUID()
        articleRequestID = requestID
        loadingMoreRequestID = nil
        if activeFeed != feed {
            articles = []
            nextURL = nil
            page = 1
        }
        activeFeed = feed
        await perform(isCurrent: { self.articleRequestID == requestID }) {
            let report = try await self.service.articles(sortName: name, sortURL: url, source: source, page: 1, key: key)
            guard self.articleRequestID == requestID else { return }
            var nextOrder = Int64(Date().timeIntervalSince1970 * 1_000)
            var values = report.result.articles
            for index in values.indices { values[index].order = nextOrder; nextOrder -= 1 }
            let articles: [RssArticle]
            if key != nil {
                // Search results belong to this query, not the persistent feed.
                let records = try await self.recordRepository.all()
                let readLinks = Set(records.map(\.record))
                for index in values.indices { values[index].read = readLinks.contains(values[index].link) }
                articles = values
            } else {
                if source.ruleNextPage?.nilIfBlank != nil {
                    try await self.articleRepository.replace(values, origin: source.sourceUrl, sort: name)
                } else {
                    try await self.articleRepository.put(values)
                }
                articles = try await self.articleRepository.articles(origin: source.sourceUrl, sort: name)
            }
            guard self.articleRequestID == requestID else { return }
            self.page = 1
            self.order = nextOrder
            self.nextURL = report.result.nextURL
            self.articles = articles
        }
    }

    func loadMore(_ source: RssSource, sortName: String? = nil, key: String? = nil) async {
        let name = sortName ?? source.sourceName
        guard activeFeed == Feed(origin: source.sourceUrl, sort: name, key: key),
              loadingMoreRequestID == nil, let nextURL, !nextURL.isEmpty else { return }
        let requestID = articleRequestID
        loadingMoreRequestID = requestID
        defer { if loadingMoreRequestID == requestID { loadingMoreRequestID = nil } }
        let nextPage = page + 1
        await perform(isCurrent: { self.articleRequestID == requestID }) {
            let report = try await self.service.articles(sortName: name, sortURL: nextURL, source: source, page: nextPage, key: key)
            guard self.articleRequestID == requestID else { return }
            var nextOrder = self.order
            var values = report.result.articles
            for index in values.indices { values[index].order = nextOrder; nextOrder -= 1 }
            let articles: [RssArticle]
            if key != nil {
                let records = try await self.recordRepository.all()
                guard self.articleRequestID == requestID else { return }
                let readLinks = Set(records.map(\.record))
                for index in values.indices { values[index].read = readLinks.contains(values[index].link) }
                var seen = Set(self.articles.map(\.id))
                articles = self.articles + values.filter { seen.insert($0.id).inserted }
            } else {
                try await self.articleRepository.append(values)
                articles = try await self.articleRepository.articles(origin: source.sourceUrl, sort: name)
            }
            guard self.articleRequestID == requestID else { return }
            self.page = nextPage
            self.order = nextOrder
            self.nextURL = report.result.nextURL
            self.articles = articles
        }
    }

    func read(_ article: RssArticle) async {
        do {
            try await trackWrite {
                try await recordRepository.insertIgnoringExisting(article.record())
                records = try await recordRepository.all()
                if let index = articles.firstIndex(of: article) { articles[index].read = true }
            }
        }
        catch { errorMessage = error.localizedDescription }
    }
    func readingMode(for article: RssArticle, source: RssSource, forceRefresh: Bool = false) async -> RSSReadingMode {
        let policy = RSSReadingPolicy()
        if !forceRefresh, article.type == 0, article.description?.nilIfBlank != nil {
            return policy.mode(article: article, source: source)
        }
        guard let rule = source.ruleContent?.nilIfBlank else {
            return policy.mode(article: article, source: source)
        }
        do {
            let fetched = try await service.contentDetailed(article: article, rule: rule, source: source)
            let content = fetched.content
            var updated = fetched.article
            if article.type == 0 {
                updated.description = content
                // Scripts can adjust their working URL and source context, but
                // a content refresh updates the entry the user opened. It must
                // not move primary keys or overwrite another cached article.
                var persisted = updated
                persisted.origin = article.origin
                persisted.sort = article.sort
                persisted.link = article.link
                try await articleRepository.put([persisted])
                if var star = try await starRepository.star(origin: article.origin, link: article.link) {
                    star.description = content
                    star.variable = updated.variable
                    try await starRepository.save(star)
                    stars = try await starRepository.all()
                }
                if let index = articles.firstIndex(of: article) {
                    // Reading and clearing history can both happen while fetching the body.
                    persisted.read = articles[index].read
                    articles[index] = persisted
                }
                return .html(content: content, baseURL: source.loadWithBaseUrl ? fetched.finalURL : nil)
            }
            return policy.mode(article: updated, source: source, resolvedContent: content)
        } catch {
            errorMessage = error.localizedDescription
            if article.type == 0 { return .html(content: "加载正文失败\n\(error.localizedDescription)", baseURL: nil) }
            return policy.mode(article: article, source: source)
        }
    }
    func toggleStar(_ article: RssArticle) async {
        do {
            try await trackWrite {
                if try await starRepository.star(origin: article.origin, link: article.link) != nil {
                    try await starRepository.remove(origin: article.origin, link: article.link)
                } else {
                    let current = articles.first(where: { $0.id == article.id }) ?? article
                    try await starRepository.save(current.star())
                }
                stars = try await starRepository.all()
            }
        } catch { errorMessage = error.localizedDescription }
    }
    func isStarred(_ article: RssArticle) -> Bool { stars.contains { $0.origin == article.origin && $0.link == article.link } }

    func removeStar(_ value: RssStar) async {
        do { try await trackWrite { try await starRepository.remove(origin: value.origin, link: value.link); stars = try await starRepository.all() } }
        catch { errorMessage = error.localizedDescription }
    }

    func saveStar(_ value: RssStar) async {
        do { try await trackWrite { try await starRepository.save(value); stars = try await starRepository.all() } }
        catch { errorMessage = error.localizedDescription }
    }

    func clearStars() async {
        do { try await trackWrite { try await starRepository.clear(); stars = [] } }
        catch { errorMessage = error.localizedDescription }
    }

    func clearRecords() async {
        do {
            try await trackWrite {
                try await recordRepository.clear()
                records = []
                articles = articles.map { article in
                    var value = article
                    value.read = false
                    return value
                }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    private func importRemote(_ value: String) async throws -> [RssSource] {
        let input = try RuleImportInput.parse(value, kind: "rssSource")
        guard case .remote = input else { throw URLError(.badURL) }
        return try importer.decode(await input.documentData()).sources
    }
    @discardableResult
    private func perform(isCurrent: () -> Bool = { true }, reportError: Bool = true,
                         _ operation: () async throws -> Void) async -> String? {
        activeOperations += 1
        isWorking = true
        defer { activeOperations -= 1; isWorking = activeOperations > 0 }
        do {
            try await trackWrite(operation)
            return nil
        } catch {
            if reportError, isCurrent() { errorMessage = error.localizedDescription }
            return error.localizedDescription
        }
    }
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
