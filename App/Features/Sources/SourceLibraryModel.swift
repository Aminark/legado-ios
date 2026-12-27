#if SWIFT_PACKAGE
import LegadoCore
#endif
import Foundation
import SwiftUI

final class SourceImportFile: @unchecked Sendable {
    let url: URL
    private let hasSecurityScope: Bool

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }

    func read() throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Result {
                guard try readableURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else {
                    throw BookSourceImportError.invalidDocument("请选择书源 JSON 文件，而不是文件夹。")
                }
                return try Data(contentsOf: readableURL)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}

enum SourceSortKey: String, CaseIterable, Sendable {
    case manual
    case weight
    case name
    case url
    case update
    case respond
    case enabled

    init(storedValue: String) {
        self = SourceSortKey(rawValue: storedValue) ?? .manual
    }
}

/// Precomputed read-only projection of the source catalog so large lists
/// (thousands of book sources) filter, sort, group, and render without
/// scanning or diffing full `BookSource` rule payloads inside SwiftUI `body`.
struct SourceCatalogIndex: Sendable {
    struct Entry: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let url: String
        let subtitle: String
        let enabled: Bool
        let enabledExplore: Bool
        let hasExploreURL: Bool
        let hasSearchURL: Bool
        let bookSourceType: Int
        let groups: [String]
        let weight: Int
        let lastUpdateTime: Int64
        let respondTime: Int64
        let customOrder: Int
        fileprivate let foldedName: String
        fileprivate let foldedURL: String
        fileprivate let foldedGroups: [String]

        init(source: BookSource) {
            let parsedGroups = source.groups
            id = source.id
            name = source.bookSourceName
            url = source.bookSourceUrl
            subtitle = parsedGroups.isEmpty
                ? (URL(string: source.bookSourceUrl)?.host ?? source.bookSourceUrl)
                : parsedGroups.joined(separator: " · ")
            enabled = source.enabled
            enabledExplore = source.enabledExplore
            hasExploreURL = source.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            hasSearchURL = source.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            bookSourceType = source.bookSourceType
            groups = parsedGroups
            weight = source.weight
            lastUpdateTime = source.lastUpdateTime
            respondTime = source.respondTime
            customOrder = source.customOrder
            foldedName = Self.fold(source.bookSourceName)
            foldedURL = Self.fold(source.bookSourceUrl)
            foldedGroups = parsedGroups.map(Self.fold)
        }

        fileprivate static func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }

        fileprivate func matches(foldedQuery: String) -> Bool {
            foldedName.contains(foldedQuery)
                || foldedURL.contains(foldedQuery)
                || foldedGroups.contains(where: { $0.contains(foldedQuery) })
        }
    }

    private final class QueryMemo: @unchecked Sendable {
        struct Key: Hashable {
            let group: String?
            let query: String
            let sort: SourceSortKey
            let descending: Bool
        }

        private let lock = NSLock()
        private var cache: [Key: [Entry]] = [:]
        private var order: [Key] = []
        private let limit = 32

        func get(_ key: Key) -> [Entry]? {
            lock.lock()
            defer { lock.unlock() }
            return cache[key]
        }

        func set(_ value: [Entry], for key: Key) {
            lock.lock()
            defer { lock.unlock() }
            if cache[key] == nil {
                order.append(key)
                if order.count > limit {
                    let evicted = order.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
            }
            cache[key] = value
        }
    }

    let entries: [Entry]
    let exploreEntries: [Entry]
    let enabledCount: Int
    let groups: [String]
    let groupCounts: [String: Int]
    let ungroupedCount: Int
    let entriesByGroup: [String: [Entry]]
    let ungroupedEntries: [Entry]
    let sourcesByID: [String: BookSource]
    private let queryMemo = QueryMemo()

    init(sources: [BookSource] = []) {
        var projected: [Entry] = []
        projected.reserveCapacity(sources.count)
        var byID: [String: BookSource] = [:]
        byID.reserveCapacity(sources.count)
        var grouped: [String: [Entry]] = [:]
        var ungrouped: [Entry] = []
        var explore: [Entry] = []
        var counts: [String: Int] = [:]
        var active = 0

        for source in sources {
            let entry = Entry(source: source)
            projected.append(entry)
            byID[source.id] = source
            if source.enabled {
                active += 1
                if entry.enabledExplore && entry.hasExploreURL {
                    explore.append(entry)
                }
            }
            if entry.groups.isEmpty {
                ungrouped.append(entry)
            } else {
                for group in entry.groups {
                    counts[group, default: 0] += 1
                    grouped[group, default: []].append(entry)
                }
            }
        }

        explore.sort {
            if $0.customOrder != $1.customOrder { return $0.customOrder < $1.customOrder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

        self.entries = projected
        self.exploreEntries = explore
        self.enabledCount = active
        self.groupCounts = counts
        self.groups = counts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        self.ungroupedCount = ungrouped.count
        self.entriesByGroup = grouped
        self.ungroupedEntries = ungrouped
        self.sourcesByID = byID
    }

    func entries(inGroup group: String?) -> [Entry] {
        guard let group else { return entries }
        return group.isEmpty ? ungroupedEntries : (entriesByGroup[group] ?? [])
    }

    func query(
        group: String?,
        searchText: String,
        sort: SourceSortKey,
        descending: Bool
    ) -> [Entry] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let memoKey = QueryMemo.Key(group: group, query: trimmed, sort: sort, descending: descending)
        if let cached = queryMemo.get(memoKey) {
            return cached
        }
        let bucket = entries(inGroup: group)
        let matched: [Entry]
        if trimmed.isEmpty {
            matched = bucket
        } else {
            let folded = Entry.fold(trimmed)
            matched = bucket.filter { $0.matches(foldedQuery: folded) }
        }
        let result: [Entry]
        if sort == .manual {
            result = matched
        } else {
            result = matched.sorted { lhs, rhs in
                descending ? Self.isOrdered(rhs, before: lhs, by: sort) : Self.isOrdered(lhs, before: rhs, by: sort)
            }
        }
        queryMemo.set(result, for: memoKey)
        return result
    }

    private static func isOrdered(_ lhs: Entry, before rhs: Entry, by sort: SourceSortKey) -> Bool {
        switch sort {
        case .weight:
            lhs.weight == rhs.weight
                ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                : lhs.weight < rhs.weight
        case .name:
            lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        case .url:
            lhs.url.localizedStandardCompare(rhs.url) == .orderedAscending
        case .update:
            lhs.lastUpdateTime == rhs.lastUpdateTime ? lhs.name < rhs.name : lhs.lastUpdateTime > rhs.lastUpdateTime
        case .respond:
            lhs.respondTime == rhs.respondTime ? lhs.name < rhs.name : lhs.respondTime < rhs.respondTime
        case .enabled:
            lhs.enabled == rhs.enabled ? lhs.name < rhs.name : lhs.enabled && !rhs.enabled
        case .manual:
            lhs.customOrder < rhs.customOrder
        }
    }
}

@MainActor
final class SourceLibraryModel: ObservableObject {
    @Published private(set) var sources: [BookSource] = [] {
        didSet { rebuildCatalogIndex() }
    }
    @Published private(set) var isWorking = false
    @Published var notice: Notice?
    @Published var pendingImport: PendingImport?
    private(set) var catalogIndex = SourceCatalogIndex()
    private(set) var catalogRevision = 0

    struct PendingImport: Identifiable, Sendable {
        struct Item: Identifiable, Sendable {
            let source: BookSource
            let existing: BookSource?
            var id: String { source.id }

            var state: String {
                guard let existing else { return "新增" }
                return source.lastUpdateTime > existing.lastUpdateTime ? "更新" : "已有"
            }
        }

        struct InvalidItem: Identifiable, Sendable {
            let id = UUID()
            let source: BookSource
            let issues: [BookSourceIssue]
        }

        let id = UUID()
        let items: [Item]
        let invalidItems: [InvalidItem]

        var validCount: Int { items.count }
        var invalidCount: Int { invalidItems.count }
        var totalCount: Int { validCount + invalidCount }
    }

    struct Notice: Identifiable {
        enum Kind { case success, error }

        let id = UUID()
        let kind: Kind
        let title: String
        let detail: String
    }

    let inspections: SourceInspections
    private let repository: any BookSourceRepository
    private let importer = BookSourceImporter()
    private let importTransport: any HTTPTransport
    private var hasLoadedSources = false
    private var loadTask: Task<Void, Error>?
    private var saveTask: Task<Result<Void, Error>, Never>?
    private var saveGeneration = 0
    private var persistedSources: [BookSource] = []

    var groups: [String] { catalogIndex.groups }
    var groupCounts: [String: Int] { catalogIndex.groupCounts }
    var enabledCount: Int { catalogIndex.enabledCount }

    func source(id: String) -> BookSource? { catalogIndex.sourcesByID[id] }

    func entries(inGroup group: String) -> [SourceCatalogIndex.Entry] {
        catalogIndex.entries(inGroup: group)
    }

    private func rebuildCatalogIndex() {
        catalogIndex = SourceCatalogIndex(sources: sources)
        catalogRevision &+= 1
    }

    init(repository: any BookSourceRepository, importTransport: any HTTPTransport = URLSessionHTTPTransport.shared,
         inspectionDirectory: URL? = nil) {
        inspections = SourceInspections(directory: inspectionDirectory, transport: importTransport)
        self.repository = repository
        self.importTransport = importTransport
    }

    static func live() -> SourceLibraryModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        let legacy = base.appendingPathComponent("book-sources.json")
        let journal = base.appendingPathComponent("SourceChecks", isDirectory: true)
        guard let database = try? LegadoDatabase.shared(url: base.appendingPathComponent("legado.sqlite3")) else {
            return SourceLibraryModel(repository: FileBookSourceRepository(fileURL: legacy), inspectionDirectory: journal)
        }
        return SourceLibraryModel(repository: SQLiteBookSourceRepository(database: database, legacyFileURL: legacy), inspectionDirectory: journal)
    }

    static func demo(sources: [BookSource]) -> SourceLibraryModel {
        SourceLibraryModel(repository: InMemoryBookSourceRepository(sources: sources))
    }

    func waitForLibraryWrites() async {
        _ = await saveTask?.value
    }

    func load(force: Bool = false) async {
        guard force || !hasLoadedSources else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await loadSources(force: force)
        } catch {
            notice = .init(kind: .error, title: "无法读取书源", detail: error.localizedDescription)
        }
    }

    // Whole-catalog writes must start from a successful read, including when
    // startup, file import and subscription updates arrive at the same time.
    private func loadSources(force: Bool = false) async throws {
        guard force || !hasLoadedSources else { return }
        if let loadTask { return try await loadTask.value }
        let generation = saveGeneration
        let task = Task { @MainActor in
            defer { loadTask = nil }
            _ = await saveTask?.value
            do {
                let stored = try await repository.load()
                guard generation == saveGeneration else { return }
                sources = stored
                persistedSources = stored
                hasLoadedSources = true
                inspections.update(catalog: catalogIndex.sourcesByID)
            } catch {
                guard generation == saveGeneration else { return }
                hasLoadedSources = false
                throw error
            }
        }
        loadTask = task
        try await task.value
    }

    private func readyToEdit() async -> Bool {
        if !hasLoadedSources { await load() }
        return hasLoadedSources
    }

    func importFiles(_ urls: [URL]) async {
        isWorking = true
        defer { isWorking = false }
        var combined: [BookSource] = []
        var replaced = 0
        var warnings = 0
        do {
            for url in urls {
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                let result = try await Task.detached(priority: .userInitiated) { [importer, existing = combined] in
                    try importer.prepare(data: Data(contentsOf: url), existing: existing, duplicatePolicy: .replace)
                }.value
                combined = result.sources
                replaced += result.replaced
                warnings += result.warnings.count
            }
            try await saveImport(combined, replaced: replaced, warnings: warnings)
        } catch {
            notice = .init(kind: .error, title: "书源导入失败", detail: error.localizedDescription)
        }
    }

    func importText(_ text: String) async { await importRemoteURL(text) }

    func importRemoteURL(_ value: String) async {
        isWorking = true
        defer { isWorking = false }
        do {
            var budget = 100
            let batch = try await resolveImport(value, depth: 0, visited: [], budget: &budget)
            guard batch.invalidItems.isEmpty else {
                throw BookSourceImportError.invalidSources(batch.invalidItems.flatMap(\.issues))
            }
            let result = try await Task.detached(priority: .userInitiated) { [importer] in
                try importer.prepare(data: JSONEncoder().encode(batch.sources), existing: [])
            }.value
            try await saveImport(result.sources, replaced: result.replaced, warnings: result.warnings.count)
        } catch {
            notice = .init(kind: .error, title: "书源导入失败", detail: error.localizedDescription)
        }
    }

    func remove(at offsets: IndexSet) async {
        guard await readyToEdit(), offsets.allSatisfy(sources.indices.contains) else { return }
        var updated = sources
        updated.remove(atOffsets: offsets)
        await persist(updated, successTitle: "已删除书源")
    }

    func remove(sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty, await readyToEdit() else { return }
        await persist(sources.filter { !sourceIDs.contains($0.id) }, successTitle: "已删除 \(sourceIDs.count) 个书源")
    }

    func setEnabled(_ enabled: Bool, for sourceID: String) async {
        guard await readyToEdit() else { return }
        var updated = sources
        guard let index = updated.firstIndex(where: { $0.id == sourceID }) else { return }
        updated[index].enabled = enabled
        await persist(updated, singleUpdate: updated[index], successTitle: nil)
    }

    func pinToTop(sourceID: String) async {
        guard await readyToEdit() else { return }
        var updated = sources
        guard let index = updated.firstIndex(where: { $0.id == sourceID }) else { return }
        let minOrder = updated.map(\.customOrder).min() ?? 0
        updated[index].customOrder = minOrder - 1
        await persist(updated, singleUpdate: updated[index], successTitle: nil)
    }

    func applySilentSubscription(_ data: Data) async throws {
        let incoming = try await Task.detached(priority: .userInitiated) { [importer] in
            try importer.decode(data)
        }.value
        try await loadSources()
        var updated = sources
        for var source in incoming {
            if let index = updated.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
                guard updated[index].lastUpdateTime < source.lastUpdateTime else { continue }
                source.bookSourceGroup = updated[index].bookSourceGroup
                updated[index] = source
            } else { updated.append(source) }
        }
        try await saveSources(updated)
    }

    func previewFiles(_ urls: [URL]) async {
        await previewPickedFiles(urls.map { SourceImportFile(url: $0) })
    }

    func previewPickedFiles(_ files: [SourceImportFile]) async {
        isWorking = true
        defer { isWorking = false }
        do {
            var incoming: [String: BookSource] = [:]
            var invalidItems: [PendingImport.InvalidItem] = []
            for file in files {
                let data = try await Task.detached(priority: .userInitiated) { [importer] in
                    try importer.normalizedData(file.read())
                }.value
                var budget = 100
                let batch = try await resolveImport(String(decoding: data, as: UTF8.self), depth: 0, visited: [], budget: &budget)
                invalidItems.append(contentsOf: batch.invalidItems)
                for source in batch.sources {
                    incoming[source.id] = source
                }
            }
            try await loadSources()
            stage(Array(incoming.values), invalidItems: invalidItems)
        } catch {
            notice = .init(kind: .error, title: "书源导入失败", detail: error.localizedDescription)
        }
    }

    func previewText(_ text: String) async { await previewInput(text) }

    func previewRemoteURL(_ value: String) async { await previewInput(value) }

    func previewInput(_ value: String) async {
        isWorking = true
        defer { isWorking = false }
        do {
            var budget = 100
            let batch = try await resolveImport(value, depth: 0, visited: [], budget: &budget)
            try await loadSources()
            stage(batch.sources, invalidItems: batch.invalidItems)
        } catch {
            notice = .init(kind: .error, title: "书源导入失败", detail: error.localizedDescription)
        }
    }

    private nonisolated func resolveImport(_ value: String, depth: Int, visited: Set<String>, budget: inout Int) async throws -> (
        sources: [BookSource], invalidItems: [PendingImport.InvalidItem]
    ) {
        guard depth < 8 else { throw BookSourceImportError.invalidDocument("订阅清单嵌套过深") }
        let input = try RuleImportInput.parse(value)
        let data: Data
        var visited = visited
        switch input {
        case .json(let json): data = Data(json.utf8)
        case .remote(let url, _):
            guard budget > 0 else { throw BookSourceImportError.invalidDocument("订阅清单的总链接数超过 100") }
            budget -= 1
            guard visited.insert(url.absoluteString).inserted else {
                throw BookSourceImportError.invalidDocument("订阅清单出现循环链接")
            }
            let response = try await importTransport.data(for: input.request()!)
            guard (200...299).contains(response.statusCode) else {
                throw BookSourceImportError.invalidDocument("服务器返回 HTTP \(response.statusCode)")
            }
            data = response.data
        }
        let normalized = try importer.normalizedData(data)
        let document = try JSONValue.decode(data: normalized)
        if case .array(let urls) = document["sourceUrls"] {
            guard !urls.isEmpty, urls.count <= 100 else { throw BookSourceImportError.invalidDocument("订阅清单需包含 1–100 个链接") }
            var sources: [BookSource] = []
            var invalid: [PendingImport.InvalidItem] = []
            for item in urls {
                guard case .string(let url) = item else { throw BookSourceImportError.invalidDocument("sourceUrls 必须是链接数组") }
                let batch = try await resolveImport(url, depth: depth + 1, visited: visited, budget: &budget)
                sources += batch.sources
                invalid += batch.invalidItems
            }
            return (sources, invalid)
        }
        try validateBookSourceDocumentKind(document)
        return try validatedSources(from: normalized)
    }

    /// An automatic link may point to RSS, purification rules, or other Legado
    /// exports. Inspect every entry so a mixed collection is not partially
    /// misrepresented as broken book sources in the import review.
    private nonisolated func validateBookSourceDocumentKind(_ document: JSONValue) throws {
        let entries: [JSONValue]
        if case .array(let values) = document { entries = values }
        else { entries = [document] }
        var kinds: Set<String> = []
        for entry in entries {
            guard case .object = entry else { continue }
            if entry["bookSourceUrl"] != nil || entry["bookSourceName"] != nil { kinds.insert("书源") }
            else if entry["sourceUrl"] != nil { kinds.insert("RSS 订阅") }
            else if entry["pattern"] != nil { kinds.insert("净化规则") }
            else if entry["themeName"] != nil { kinds.insert("阅读主题") }
            else if entry["showRule"] != nil { kinds.insert("字典规则") }
            else if entry["name"] != nil, entry["rule"] != nil { kinds.insert("TXT 目录规则") }
            else if entry["name"] != nil, entry["url"] != nil { kinds.insert("朗读引擎") }
        }
        if kinds.count > 1 {
            throw BookSourceImportError.invalidDocument("导入内容混合了 \(kinds.sorted().joined(separator: "、"))，请分别从对应入口导入。")
        }
        if let kind = kinds.first, kind != "书源" {
            throw BookSourceImportError.invalidDocument("检测到\(kind)，当前入口仅支持书源，请从对应的规则管理入口导入。")
        }
    }

    func cancelPendingImport() { pendingImport = nil }

    func commitPendingImport(
        selectedIDs: Set<String>,
        keepOriginalName: Bool,
        keepOriginalGroup: Bool,
        keepOriginalEnabled: Bool,
        customGroup: String?,
        addCustomGroup: Bool
    ) async {
        guard await readyToEdit(), let pendingImport else { return }
        var updated = sources
        var inserted = 0
        var replaced = 0
        for item in pendingImport.items where selectedIDs.contains(item.id) {
            var source = item.source
            if let existing = self.source(id: item.id) {
                if keepOriginalName { source.bookSourceName = existing.bookSourceName }
                if keepOriginalGroup { source.bookSourceGroup = existing.bookSourceGroup }
                if keepOriginalEnabled {
                    source.enabled = existing.enabled
                    source.enabledExplore = existing.enabledExplore
                }
                source.customOrder = existing.customOrder
            }
            if let customGroup, !BookSource.parseGroups(customGroup).isEmpty {
                if addCustomGroup { source.addGroups(customGroup) }
                else { source.bookSourceGroup = BookSource.joinGroups(BookSource.parseGroups(customGroup)) }
            }
            if let index = updated.firstIndex(where: { $0.id == source.id }) {
                updated[index] = source
                replaced += 1
            } else {
                updated.append(source)
                inserted += 1
            }
        }
        do {
            try await saveSources(updated)
            self.pendingImport = nil
            notice = .init(
                kind: .success,
                title: "书源导入完成",
                detail: "新增 \(inserted) 个，更新 \(replaced) 个"
            )
        } catch {
            notice = .init(kind: .error, title: "保存失败", detail: error.localizedDescription)
            return
        }
    }

    func setExploreEnabled(_ enabled: Bool, for sourceID: String) async {
        guard await readyToEdit() else { return }
        var updated = sources
        guard let index = updated.firstIndex(where: { $0.id == sourceID }) else { return }
        updated[index].enabledExplore = enabled
        await persist(updated, singleUpdate: updated[index], successTitle: nil)
    }

    func saveSource(_ source: BookSource, replacing oldSourceID: String? = nil) async -> Bool {
        let errors = BookSourceValidator.validate(source).filter { $0.severity == .error }
        guard errors.isEmpty else {
            notice = .init(kind: .error, title: "书源无效", detail: errors.map(\.message).joined(separator: "；"))
            return false
        }
        guard await readyToEdit() else { return false }
        let oldSourceID = oldSourceID ?? source.id
        var updated = sources
        if updated.contains(where: { $0.id == oldSourceID }) {
            if source.id != oldSourceID, updated.contains(where: { $0.id == source.id }) {
                notice = .init(kind: .error, title: "地址冲突", detail: "该地址已有书源，请使用导入预览选择更新。")
                return false
            }
            guard let replacement = updated.firstIndex(where: { $0.id == oldSourceID }) else { return false }
            updated[replacement] = source
        } else if let index = updated.firstIndex(where: { $0.id == source.id }) {
            updated[index] = source
        } else {
            updated.append(source)
        }
        return await persist(updated, successTitle: "书源已保存")
    }

    func setEnabled(_ enabled: Bool, for sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty, await readyToEdit() else { return }
        var updated = sources
        for index in updated.indices where sourceIDs.contains(updated[index].id) {
            updated[index].enabled = enabled
        }
        await persist(updated, successTitle: enabled ? "已批量启用" : "已批量停用")
    }

    func addGroup(_ group: String, to sourceIDs: Set<String>) async {
        let values = BookSource.parseGroups(group)
        guard !values.isEmpty, !sourceIDs.isEmpty, await readyToEdit() else { return }
        var updated = sources
        for index in updated.indices where sourceIDs.contains(updated[index].id) {
            updated[index].addGroups(values.joined(separator: ","))
        }
        await persist(updated, successTitle: "已加入分组 \(values.joined(separator: "、"))")
    }

    func removeGroup(_ group: String, from sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty, await readyToEdit() else { return }
        var updated = sources
        for index in updated.indices where sourceIDs.contains(updated[index].id) {
            updated[index].removeGroups(group)
        }
        await persist(updated, successTitle: "已移出分组")
    }

    func renameGroup(_ oldValue: String, to newValue: String) async {
        guard !BookSource.parseGroups(newValue).isEmpty, await readyToEdit() else { return }
        var updated = sources
        for index in updated.indices where updated[index].hasGroup(oldValue) {
            updated[index].replaceGroup(oldValue, with: newValue)
        }
        await persist(updated, successTitle: "分组已重命名")
    }

    func deleteGroup(_ group: String) async {
        guard await readyToEdit() else { return }
        var updated = sources
        for index in updated.indices where updated[index].hasGroup(group) {
            updated[index].removeGroups(group)
        }
        await persist(updated, successTitle: "已删除分组 \(group)")
    }

    func handleDeepLink(_ url: URL) async {
        if url.isFileURL {
            await previewFiles([url])
            return
        }
        await previewInput(url.absoluteString)
    }

    @discardableResult
    private func persist(_ updated: [BookSource], singleUpdate: BookSource? = nil, successTitle: String?) async -> Bool {
        do {
            try await saveSources(updated, singleUpdate: singleUpdate)
            if let successTitle {
                notice = .init(kind: .success, title: successTitle, detail: "")
            }
            return true
        } catch {
            notice = .init(kind: .error, title: "保存失败", detail: error.localizedDescription)
            return false
        }
    }

    private func saveImport(_ incoming: [BookSource], replaced: Int, warnings: Int) async throws {
        // Merge only after the asynchronous parsing has finished, so a concurrent
        // edit of another source cannot be lost to a stale import snapshot.
        try await loadSources()
        var updated = sources
        let indices = Dictionary(updated.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        for source in incoming {
            if let index = indices[source.id] { updated[index] = source }
            else { updated.append(source) }
        }
        let inserted = updated.count - sources.count
        let overwritten = replaced + incoming.count - inserted
        try await saveSources(updated)
        notice = .init(
            kind: .success,
            title: "书源导入完成",
            detail: "新增 \(inserted) 个，覆盖 \(overwritten) 个，警告 \(warnings) 条"
        )
    }

    private func saveSources(_ updated: [BookSource], singleUpdate: BookSource? = nil) async throws {
        sources = updated
        saveGeneration &+= 1
        let generation = saveGeneration
        let previousSave = saveTask
        let task = Task { @MainActor [weak self, repository] () -> Result<Void, Error> in
            let previousResult = await previousSave?.value
            let previousSucceeded: Bool
            if case .failure = previousResult {
                previousSucceeded = false
            } else {
                previousSucceeded = true
            }
            do {
                if let singleUpdate, previousSucceeded {
                    try await repository.saveUpdate(singleUpdate, in: updated)
                } else {
                    try await repository.save(updated)
                }
                self?.persistedSources = updated
                if let self, saveGeneration == generation { inspections.update(catalog: catalogIndex.sourcesByID) }
                return .success(())
            } catch {
                if let self, saveGeneration == generation {
                    sources = persistedSources
                    inspections.update(catalog: catalogIndex.sourcesByID)
                }
                return .failure(error)
            }
        }
        saveTask = task
        let result = await task.value
        if saveGeneration == generation { saveTask = nil }
        try result.get()
    }

    private nonisolated func validatedSources(from data: Data) throws -> (
        sources: [BookSource],
        invalidItems: [PendingImport.InvalidItem]
    ) {
        let result = try importer.inspect(data)
        return (result.sources, result.rejected.map { .init(source: $0.source, issues: $0.issues) })
    }

    private func stage(
        _ incoming: [BookSource],
        invalidItems: [PendingImport.InvalidItem] = []
    ) {
        let existingByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unique = incoming.reduce(into: [String: BookSource]()) { $0[$1.id] = $1 }
        pendingImport = .init(items: Array(unique.values)
            .sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }
            .map { .init(source: $0, existing: existingByID[$0.id]) },
            invalidItems: invalidItems)
    }
}

/// Manages large-scale batch source checks off the SwiftUI view body with
/// bounded concurrency, safe deduplication, and throttled UI snapshots.
@MainActor
final class SourceBatchTestModel: ObservableObject {
    enum Status: Equatable, Sendable {
        case waiting
        case testing
        case passed(Int)
        case noMatch(String)
        case failed(String)
        case skipped(String)
    }

    struct Snapshot: Equatable, Sendable {
        var statuses: [String: Status] = [:]
        var completedCount = 0
        var totalCount = 0
        var failedCount = 0
        var skippedCount = 0
        var isTesting = false
        var selectedFailedIDs = Set<String>()
    }

    static let defaultPublishInterval: TimeInterval = 0.2
    static let maximumBatchConcurrency = 8
    static let maximumBatchComplexConcurrency = 1
    static let maximumBatchItemsPerSource = 20
    static let maximumBatchResponseBytes = 4 * 1_024 * 1_024

    @Published private(set) var snapshot = Snapshot()
    var snapshotDidChange: ((Snapshot) -> Void)?

    var statuses: [String: Status] { snapshot.statuses }
    var completedCount: Int { snapshot.completedCount }
    var totalCount: Int { snapshot.totalCount }
    var failedCount: Int { snapshot.failedCount }
    var skippedCount: Int { snapshot.skippedCount }
    var isTesting: Bool { snapshot.isTesting }
    var selectedFailedIDs: Set<String> { snapshot.selectedFailedIDs }

    private let service: BookSearchService
    private let publishInterval: TimeInterval
    private let configuredConcurrencyOverride: Int?
    private var task: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var working = Snapshot()
    private var hasUnpublishedChanges = false
    private var lastPublishedAt: TimeInterval = 0
    private var runGeneration = 0

    init(
        service: BookSearchService = .init(),
        publishInterval: TimeInterval = defaultPublishInterval,
        maximumConcurrentSources: Int? = nil
    ) {
        self.service = service
        self.publishInterval = max(publishInterval, 0)
        self.configuredConcurrencyOverride = maximumConcurrentSources
    }

    deinit {
        task?.cancel()
        flushTask?.cancel()
    }

    func start(sources: [BookSource], keyword: String) {
        stop()
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !sources.isEmpty else { return }

        var seen = Set<String>()
        var uniqueSources: [BookSource] = []
        uniqueSources.reserveCapacity(sources.count)
        for source in sources where seen.insert(source.id).inserted {
            uniqueSources.append(source)
        }

        var initialStatuses: [String: Status] = [:]
        initialStatuses.reserveCapacity(uniqueSources.count)
        var testable: [BookSource] = []
        testable.reserveCapacity(uniqueSources.count)
        var skipped = 0
        for source in uniqueSources {
            if source.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                initialStatuses[source.id] = .waiting
                testable.append(source)
            } else {
                initialStatuses[source.id] = .skipped("无搜索规则")
                skipped += 1
            }
        }

        runGeneration &+= 1
        let generation = runGeneration
        working = Snapshot(
            statuses: initialStatuses,
            completedCount: 0,
            totalCount: testable.count,
            failedCount: 0,
            skippedCount: skipped,
            isTesting: !testable.isEmpty,
            selectedFailedIDs: []
        )
        publishNow()

        guard !testable.isEmpty else { return }

        let requestedConcurrency = max(
            configuredConcurrencyOverride ?? ApplicationSettingsStore.shared.settings.concurrentSources,
            1
        )
        let batchConcurrency = min(requestedConcurrency, Self.maximumBatchConcurrency)

        let testWords = testable.reduce(into: [String: String](minimumCapacity: testable.count)) { table, source in
            table[source.id] = source.testKeyword(fallback: keyword)
        }
        task = Task { [service] in
            for await outcome in service.searchOutcomes(
                keyword: keyword,
                sources: testable,
                maximumConcurrentSources: batchConcurrency,
                includeDisabled: true,
                maximumConcurrentComplexSources: Self.maximumBatchComplexConcurrency,
                maximumItemsPerSource: Self.maximumBatchItemsPerSource,
                maximumResponseBytes: Self.maximumBatchResponseBytes,
                recordHistory: false,
                usesSourceTestKeywords: true,
                onSourceStarted: { [weak self] sourceID in
                    Task { @MainActor [weak self] in
                        self?.markStarted(sourceID, generation: generation)
                    }
                }
            ) {
                guard !Task.isCancelled, generation == runGeneration else { return }
                working.completedCount += 1
                if outcome.books.isEmpty, let message = outcome.diagnostics.first(where: { $0.severity == .error })?.message {
                    let clamped = message.count > 240 ? String(message.prefix(240)) + "…" : message
                    working.statuses[outcome.sourceID] = .failed(clamped)
                    working.failedCount += 1
                    working.selectedFailedIDs.insert(outcome.sourceID)
                } else if outcome.books.isEmpty {
                    working.statuses[outcome.sourceID] = .noMatch(testWords[outcome.sourceID] ?? keyword)
                } else {
                    working.statuses[outcome.sourceID] = .passed(outcome.books.count)
                }
                scheduleThrottledPublish(generation: generation)
            }
            guard !Task.isCancelled, generation == runGeneration else { return }
            working.isTesting = false
            task = nil
            flushTask?.cancel()
            flushTask = nil
            publishNow()
        }
    }

    func stop() {
        runGeneration &+= 1
        task?.cancel()
        task = nil
        flushTask?.cancel()
        flushTask = nil
        var changed = working.isTesting
        working.isTesting = false
        for (id, status) in working.statuses where status == .testing {
            working.statuses[id] = .waiting
            changed = true
        }
        if changed || hasUnpublishedChanges {
            publishNow()
        }
    }

    func toggleSelection(_ sourceID: String) {
        if !working.selectedFailedIDs.insert(sourceID).inserted {
            working.selectedFailedIDs.remove(sourceID)
        }
        publishNow()
    }

    func clearSelectedFailedIDs() {
        guard !working.selectedFailedIDs.isEmpty else { return }
        working.selectedFailedIDs.removeAll()
        publishNow()
    }

    func waitUntilFinished() async {
        await task?.value
    }

    private func markStarted(_ sourceID: String, generation: Int) {
        guard generation == runGeneration,
              working.isTesting,
              working.statuses[sourceID] == .waiting else { return }
        working.statuses[sourceID] = .testing
        scheduleThrottledPublish(generation: generation)
    }

    private func scheduleThrottledPublish(generation: Int) {
        hasUnpublishedChanges = true
        let now = ProcessInfo.processInfo.systemUptime
        if publishInterval <= 0 || now - lastPublishedAt >= publishInterval {
            flushTask?.cancel()
            flushTask = nil
            publishNow()
            return
        }
        guard flushTask == nil else { return }
        let remaining = max(publishInterval - (now - lastPublishedAt), 0.01)
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
            self.flushTask = nil
            if self.hasUnpublishedChanges {
                self.publishNow()
            }
        }
    }

    private func publishNow() {
        hasUnpublishedChanges = false
        lastPublishedAt = ProcessInfo.processInfo.systemUptime
        if snapshot != working {
            snapshot = working
            snapshotDidChange?(working)
        }
    }
}

@MainActor
enum IncomingURLHandler {
    static func handle(
        _ url: URL,
        bookLibrary: BookLibraryModel,
        sourceLibrary: SourceLibraryModel,
        replaceRuleLibrary: ReplaceRuleLibraryModel,
        rssLibrary: RSSLibraryModel? = nil,
        openDatabase: @escaping @Sendable () throws -> LegadoDatabase = { try .shared() },
        onBackup: (URL) -> Void
    ) async {
        if url.isFileURL && url.pathExtension.lowercased() == "legadobackup" {
            onBackup(url)
            return
        }
        let scopedFile = url.isFileURL ? LocalBookImportFile(url: url) : nil
        defer { withExtendedLifetime(scopedFile) {} }

        let route = await Task.detached(priority: .userInitiated) {
            IncomingURLRoute.classify(url)
        }.value

        switch route {
        case .libraryBackup:
            onBackup(url)
        case .localBook:
            let file = scopedFile ?? LocalBookImportFile(url: url)
            await bookLibrary.load()
            await bookLibrary.importPickedLocalFiles([file])
            let errorMessage = bookLibrary.errorMessage
            if errorMessage != nil { bookLibrary.clearError() }
            let ext = url.pathExtension.lowercased()
            let successTitle: String
            switch ext {
            case "epub": successTitle = "EPUB 已加入书架"
            case "cbz", "zip": successTitle = "漫画已加入书架"
            default: successTitle = "TXT 已加入书架"
            }
            sourceLibrary.notice = .init(
                kind: errorMessage == nil ? .success : .error,
                title: errorMessage == nil ? successTitle : "导入失败",
                detail: errorMessage ?? url.lastPathComponent
            )
        case .replaceRuleDeepLink:
            await sourceLibrary.load()
            await replaceRuleLibrary.load()
            await replaceRuleLibrary.importText(url.absoluteString)
            if let notice = replaceRuleLibrary.notice {
                sourceLibrary.notice = .init(
                    kind: notice.kind == .error ? .error : .success,
                    title: notice.title,
                    detail: notice.detail
                )
                replaceRuleLibrary.notice = nil
            }
        case .rssSourceDeepLink:
            await sourceLibrary.load()
            if let rssLibrary {
                await rssLibrary.load()
                let error = await rssLibrary.importText(url.absoluteString, reportError: false)
                sourceLibrary.notice = .init(
                    kind: error == nil ? .success : .error,
                    title: error == nil ? "RSS 源导入完成" : "RSS 源导入失败",
                    detail: error ?? "已添加到 RSS 订阅列表。"
                )
            } else {
                do {
                    let input = try RuleImportInput.parse(url.absoluteString, kind: "rssSource")
                    let data = try await input.documentData()
                    let payload = try RSSSourceImporter().decode(data)
                    let database = try openDatabase()
                    try await database.importRssSources(payload.sources)
                    sourceLibrary.notice = .init(
                        kind: .success,
                        title: "RSS 源导入完成",
                        detail: "已导入 \(payload.sources.count) 个 RSS 源。"
                    )
                } catch {
                    sourceLibrary.notice = .init(
                        kind: .error,
                        title: "RSS 源导入失败",
                        detail: error.localizedDescription
                    )
                }
            }
        case .httpTTSDeepLink:
            await sourceLibrary.load()
            do {
                let input = try RuleImportInput.parse(url.absoluteString, kind: "httpTTS")
                let data = try await input.documentData()
                let imported = try await Task.detached(priority: .userInitiated) {
                    try HttpTTSImporter.decode(data)
                }.value
                let database = try openDatabase()
                _ = try await database.importHttpTTS(imported)
                sourceLibrary.notice = .init(
                    kind: .success,
                    title: "在线朗读引擎导入完成",
                    detail: "已导入 \(imported.count) 个朗读引擎。"
                )
            } catch {
                sourceLibrary.notice = .init(
                    kind: .error,
                    title: "朗读引擎导入失败",
                    detail: error.localizedDescription
                )
            }
        case .txtTocRuleDeepLink:
            await sourceLibrary.load()
            do {
                let input = try RuleImportInput.parse(url.absoluteString, kind: "textTocRule")
                let data = try await input.documentData()
                let decoded: [TxtTocRule]
                if let list = try? JSONDecoder().decode([TxtTocRule].self, from: data) {
                    decoded = list
                } else {
                    decoded = [try JSONDecoder().decode(TxtTocRule.self, from: data)]
                }
                guard !decoded.isEmpty else {
                    throw BookSourceImportError.invalidDocument("目录规则内容为空")
                }
                for value in decoded {
                    guard !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !value.rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.id == -100 else {
                        throw BookSourceImportError.invalidDocument("目录规则名称和正则不能为空")
                    }
                    guard value.rule.isEmpty || (try? NSRegularExpression(pattern: value.rule, options: .anchorsMatchLines)) != nil else {
                        throw BookSourceImportError.invalidDocument("目录正则语法错误")
                    }
                }
                let repository = SQLiteConfigurationRepository(database: try openDatabase())
                var merged = try await repository.loadTxtTocRules(initialDefaults: TxtTocRuleDefaults.load())
                    .sorted { $0.serialNumber < $1.serialNumber }
                for value in decoded {
                    if let index = merged.firstIndex(where: { $0.id == value.id }) { merged[index] = value }
                    else { merged.append(value) }
                }
                for index in merged.indices { merged[index].serialNumber = index + 1 }
                try await repository.saveTxtTocRules(merged)
                sourceLibrary.notice = .init(
                    kind: .success,
                    title: "TXT 目录规则导入完成",
                    detail: "已导入 \(decoded.count) 条目录规则。"
                )
            } catch {
                sourceLibrary.notice = .init(
                    kind: .error,
                    title: "TXT 目录规则导入失败",
                    detail: error.localizedDescription
                )
            }
        case .bookSource:
            await sourceLibrary.load()
            await sourceLibrary.handleDeepLink(url)
        }
    }
}
