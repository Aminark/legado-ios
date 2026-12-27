import CryptoKit
import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// One owner per catalog, independent of navigation and of any particular window.
@MainActor
final class SourceInspections {
    let quick: SourceInspection
    let deep: SourceInspection
    let comparison: SourceInspection

    init(directory: URL?, transport: any HTTPTransport) {
        quick = SourceInspection(mode: .quick, directory: directory, transport: transport)
        deep = SourceInspection(mode: .deep, directory: directory, transport: transport)
        comparison = SourceInspection(mode: .comparison, directory: directory, transport: transport)
    }

    func update(catalog: [String: BookSource]) {
        for job in [quick, deep, comparison] { job.updateCatalog(catalog) }
    }

    func flush() async {
        for job in [quick, deep, comparison] { await job.flush() }
    }

    func expireIfNeeded() {
        for job in [quick, deep, comparison] { job.expireIfNeeded() }
    }
}

enum InspectionMode: String, Codable, Sendable {
    case quick, deep, comparison
}

enum InspectionGroup: String, Codable, CaseIterable, Sendable {
    case waiting = "待测"
    case passed = "通过"
    case failed = "失败"
    case missed = "未命中"
    case skipped = "跳过"
    case review = "待复核"
    case duplicate = "同文"
    case expired = "已过期"
}

struct InspectionResult: Codable, Equatable, Sendable {
    let group: InspectionGroup
    let summary: String
    var comparison: ChapterComparison?

    init(_ group: InspectionGroup, _ summary: String) {
        self.group = group
        self.summary = summary
    }

    init(report: BookSourceDebugReport) {
        if let lookup = report.steps.first(where: { $0.stage == .search }),
           lookup.status == .warning && report.sampleBookName == nil {
            self.init(.missed, lookup.summary)
        } else if report.passed {
            self.init(.passed, [report.sampleBookName, report.sampleChapterTitle].compactMap { $0 }.joined(separator: " · "))
        } else if let step = report.steps.first(where: { $0.status == .failed }) {
            self.init(.failed, "\(step.stage.title) · \(step.summary)")
        } else {
            self.init(.skipped, "没有可检测的样本")
        }
    }

    init(comparison: ChapterComparison) {
        let group: InspectionGroup = switch comparison.finding {
        case .consistent: .passed
        case .failed: .failed
        case .noMatch: .missed
        case .skipped: .skipped
        case .incomplete, .different, .uncertain: .review
        }
        self.init(group, comparison.message)
        self.comparison = comparison
    }
}

struct InspectionJournal: Codable, Sendable {
    enum Phase: String, Codable { case empty, running, stopped, complete, expired }
    var phase: Phase = .empty
    var keyword = ""
    var reference: ChapterReference?
    var created = Date()
    var order: [String] = []
    var revisions: [String: String] = [:]
    var results: [String: InspectionResult] = [:]

    var hasPending: Bool { results.count < order.count }
    var isStale: Bool { Date().timeIntervalSince(created) >= 86_400 }

    /// The same chapter is not evidence that two whole sites are duplicates.
    /// Mark every member for review, regardless of arrival order.
    var identicalTexts: [String: [String]] {
        let hashes = results.compactMapValues { $0.comparison?.fingerprint }
        var groups: [String: [String]] = [:]
        for id in order {
            if let hash = hashes[id] { groups[hash, default: []].append(id) }
        }
        return groups.filter { $0.value.count > 1 }
    }
}

/// Encode from one serial queue to preserve the order of stop, restart and clear.
/// A checkpoint contains no source definitions, headers, cookies or debug traces.
private struct InspectionFile: Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "org.legado.source-inspection", qos: .utility)

    func read() async -> InspectionJournal? {
        await withCheckedContinuation { continuation in
            queue.async {
                let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(InspectionJournal.self, from: $0) }
                continuation.resume(returning: saved)
            }
        }
    }

    func store(_ record: InspectionJournal, onFailure: @Sendable @escaping () -> Void) {
        queue.async {
            do {
                if record.phase == .empty {
                    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                    return
                }
                let directory = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var secureDirectory = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? secureDirectory.setResourceValues(values)
                var options: Data.WritingOptions = [.atomic]
                #if os(iOS)
                options.insert(.completeFileProtectionUntilFirstUserAuthentication)
                #endif
                // Error descriptions from arbitrary rules may include credentials or
                // request parameters. Keep them in the current process only.
                var safe = record
                for (id, result) in record.results where result.group == .failed {
                    safe.results[id] = .init(.failed, "上次检测失败，重测可查看详情")
                }
                try JSONEncoder().encode(safe).write(to: url, options: options)
            } catch { onFailure() }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}

@MainActor
final class SourceInspection: ObservableObject {
    let mode: InspectionMode
    @Published private(set) var journal = InspectionJournal()
    @Published private(set) var active = Set<String>()
    @Published private(set) var saveFailed = false
    @Published private(set) var isPreparing = false
    private(set) var reports: [String: BookSourceDebugReport] = [:]
    private var duplicates: [String: [String]] = [:]

    var running: Bool { isPreparing || journal.phase == .running }
    private let file: InspectionFile?
    private let quick: SourceBatchTestModel
    private let debugger: BookSourceDebugger
    private let comparison: ChapterComparisonService
    private var job: Task<Void, Never>?
    private var checkpoint: Task<Void, Never>?
    private var generation = 0
    private var didRestore = false
    private var currentSources: [String: BookSource] = [:]

    init(mode: InspectionMode, directory: URL?, transport: any HTTPTransport = URLSessionHTTPTransport.shared) {
        self.mode = mode
        file = directory.map { InspectionFile(url: $0.appendingPathComponent("\(mode.rawValue)-v1.json")) }
        quick = SourceBatchTestModel(service: .init(transport: transport))
        debugger = BookSourceDebugger(transport: transport)
        comparison = ChapterComparisonService(transport: transport)
    }

    deinit {
        job?.cancel()
        checkpoint?.cancel()
    }

    func group(for id: String) -> InspectionGroup {
        if let hash = journal.results[id]?.comparison?.fingerprint, duplicates[hash] != nil { return .duplicate }
        return journal.results[id]?.group ?? .waiting
    }

    func otherIDs(for id: String) -> [String] {
        guard let hash = journal.results[id]?.comparison?.fingerprint else { return [] }
        return duplicates[hash]?.filter { $0 != id } ?? []
    }

    /// Compare the actual rules, even if a manual JSON edit did not change lastUpdateTime.
    private nonisolated static func revision(_ source: BookSource) -> String {
        var source = source
        source.respondTime = 0
        source.weight = 0
        source.customOrder = 0
        source.bookSourceGroup = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(source) else { return UUID().uuidString }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    func updateCatalog(_ catalog: [String: BookSource]) {
        let wasLoaded = didRestore
        didRestore = true
        let prior = currentSources
        currentSources = catalog
        if !wasLoaded, let file {
            let version = generation
            job = Task { [weak self] in
                guard let previous = await file.read(), let self, version == generation else { return }
                restore(previous)
            }
        } else if wasLoaded, !journal.order.isEmpty {
            let changed = journal.order.filter { prior[$0] != currentSources[$0] }
            if !changed.isEmpty { invalidate(changed) }
        }
    }

    private func restore(_ previous: InspectionJournal) {
        guard !previous.order.isEmpty, previous.phase != .empty,
              Set(previous.results.keys).isSubset(of: previous.order),
              Set(previous.order).count == previous.order.count,
              (mode == .comparison ? previous.reference?.isValid == true : previous.reference == nil && !previous.keyword.isEmpty)
        else {
            journal = InspectionJournal(phase: .expired)
            saveNow()
            return
        }
        journal = previous
        if previous.isStale {
            expireIfNeeded()
            if !journal.hasPending { return }
        }
        let catalog = previous.order.compactMap { currentSources[$0] }
        prepare(catalog, restoring: true)
    }

    private func invalidate(_ ids: [String]) {
        var updated = journal
        for id in ids {
            if let source = currentSources[id], Self.revision(source) == updated.revisions[id] { continue }
            reports[id] = nil
            updated.results[id] = .init(.expired, "书源已更改，请重新测试")
        }
        journal = updated
        if mode == .comparison { duplicates = updated.identicalTexts }
        saveNow()
    }

    func start(_ sources: [BookSource], keyword: String, reference: ChapterReference? = nil, retest: Bool = false) {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sources.isEmpty, mode == .comparison ? reference?.isValid == true : reference == nil && !word.isEmpty else { return }
        cancelWork()
        didRestore = true
        saveFailed = false
        var seen = Set<String>()
        let targets = sources.filter { seen.insert($0.id).inserted }
        for source in targets { currentSources[source.id] = source }
        let same = retest && !journal.isStale && journal.keyword == word && journal.reference == reference
        var record = same ? journal : InspectionJournal(keyword: word, reference: reference)
        if !same { reports.removeAll() }
        // Retrying a selection after a stop must never restart other pending sources.
        if same {
            record.order.removeAll { id in
                guard record.results[id] == nil && !seen.contains(id) else { return false }
                record.revisions[id] = nil
                return true
            }
        }
        let previousIDs = Set(record.order)
        for target in targets {
            if !previousIDs.contains(target.id) { record.order.append(target.id) }
            record.results[target.id] = nil
            reports[target.id] = nil
        }
        record.phase = .running
        journal = record
        duplicates = record.identicalTexts
        prepare(targets, restoring: false)
    }

    private func prepare(_ targets: [BookSource], restoring: Bool) {
        let version = generation
        isPreparing = true
        job = Task { [weak self] in
            let signatures = await Task.detached(priority: .utility) {
                targets.reduce(into: [String: String]()) { result, source in
                    result[source.id] = Self.revision(source)
                }
            }.value
            guard let self, generation == version else { return }
            isPreparing = false
            var record = journal
            if !restoring { record.revisions.merge(signatures, uniquingKeysWith: { _, latest in latest }) }
            for id in record.order where signatures[id] != nil || restoring {
                if record.phase == .stopped, record.revisions[id] == nil, let revision = signatures[id] {
                    // A stop was persisted before the initial digest pass finished.
                    // The user must explicitly resume from this state.
                    record.revisions[id] = revision
                } else if signatures[id] == nil || record.revisions[id] != signatures[id] {
                    record.results[id] = .init(.expired, "书源已移除或规则有变，请重新测试")
                }
            }
            if !record.hasPending && record.phase == .running { record.phase = .complete }
            journal = record
            duplicates = record.identicalTexts
            saveNow()
            if record.phase == .running { execute() }
        }
    }

    func resume() {
        guard journal.phase == .stopped || journal.phase == .expired, !isPreparing, journal.hasPending else { return }
        if journal.isStale && journal.phase != .expired { expireIfNeeded(); return }
        if journal.phase == .expired { journal.created = Date() }
        journal.phase = .running
        saveNow()
        execute()
    }

    func stop() {
        guard running else { return }
        // Finish computing the revisions before writing the stopped state. No network
        // work begins in this path. A quick stop must not invalidate an entire run.
        if isPreparing {
            journal.phase = .stopped
            saveNow()
            return
        }
        if mode == .quick { quick.stop() }
        cancelWork()
        journal.phase = journal.hasPending ? .stopped : .complete
        saveNow()
    }

    func clear() {
        cancelWork()
        journal = InspectionJournal()
        reports = [:]
        duplicates = [:]
        saveFailed = false
        saveNow()
    }

    func expireIfNeeded() {
        guard journal.phase != .empty, journal.phase != .expired, journal.isStale else { return }
        cancelWork()
        reports = [:]
        duplicates = [:]
        if journal.hasPending {
            // Keep the input for a deliberate retry, but purge every old extract.
            // Completed sources are not contacted again on a manual continuation.
            var old = journal
            old.phase = .expired
            old.results = old.results.mapValues { _ in .init(.expired, "上次检测已过期") }
            journal = old
        } else {
            journal = InspectionJournal(phase: .expired)
        }
        saveNow()
    }

    private func cancelWork() {
        generation &+= 1
        job?.cancel()
        job = nil
        checkpoint?.cancel()
        checkpoint = nil
        quick.snapshotDidChange = nil
        quick.stop()
        isPreparing = false
        active = []
    }

    private func execute() {
        let version = generation
        let sources = journal.order.compactMap { journal.results[$0] == nil ? currentSources[$0] : nil }
        if sources.isEmpty { finish(); return }
        if mode == .quick {
            quick.snapshotDidChange = { [weak self] snapshot in
                guard let self, generation == version else { return }
                absorb(snapshot)
            }
            quick.start(sources: sources, keyword: journal.keyword)
            return
        }
        // A full probe can create multiple JS contexts and follow several pages.
        // Run these probes one at a time, letting the search-only engine bound its own concurrency.
        let reference = journal.reference, keyword = journal.keyword
        job = Task { [weak self, debugger, comparison] in
            for source in sources {
                guard !Task.isCancelled, self?.generation == version else { return }
                let id = source.id
                guard self?.journal.results[id] == nil else { continue }
                self?.active = [id]
                let result: InspectionResult
                var report: BookSourceDebugReport?
                if let reference {
                    do {
                        result = try await InspectionResult(comparison: comparison.inspect(source, against: reference))
                    } catch is CancellationError { return }
                    catch { result = .init(.failed, "本次比对未完成，请重试") }
                } else if source.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    result = .init(.skipped, "无搜索规则")
                } else {
                    let trace = await debugger.run(source: source, keyword: source.testKeyword(fallback: keyword))
                    report = trace
                    result = .init(report: trace)
                }
                guard !Task.isCancelled, let self, generation == version else { return }
                guard journal.results[id] == nil else { continue }
                reports[id] = report
                journal.results[id] = result
                if mode == .comparison, let hash = result.comparison?.fingerprint {
                    let matches = journal.results.compactMap { $0.value.comparison?.fingerprint == hash ? $0.key : nil }
                    if matches.count > 1 { duplicates[hash] = matches.sorted() }
                }
                saveSoon()
            }
            if self?.generation == version { self?.finish() }
        }
    }

    private func absorb(_ snapshot: SourceBatchTestModel.Snapshot) {
        var record = journal
        var checking = Set<String>()
        for (id, status) in snapshot.statuses where record.results[id] == nil {
            switch status {
            case .waiting: break
            case .testing: checking.insert(id)
            case .passed(let count): record.results[id] = .init(.passed, "搜索到 \(count) 条结果")
            case .failed(let message): record.results[id] = .init(.failed, message)
            case .noMatch(let keyword): record.results[id] = .init(.missed, "未命中「\(keyword)」")
            case .skipped(let reason): record.results[id] = .init(.skipped, reason)
            }
        }
        active = checking
        journal = record
        if snapshot.isTesting { saveSoon() } else { finish() }
    }

    private func finish() {
        active = []
        journal.phase = journal.hasPending ? .stopped : .complete
        saveNow()
    }

    private func saveSoon() {
        guard file != nil, checkpoint == nil else { return }
        checkpoint = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            self?.saveNow()
        }
    }

    private func saveNow() {
        checkpoint?.cancel()
        checkpoint = nil
        file?.store(journal) { [weak self] in Task { @MainActor in self?.saveFailed = true } }
    }

    func flush() async {
        if checkpoint != nil { saveNow() }
        await file?.flush()
    }

    func waitForCompletion() async {
        // Restoration, signature generation and execution can each install a new task.
        for _ in 0..<3 { await job?.value }
        await quick.waitUntilFinished()
        await flush()
    }
}
