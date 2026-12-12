import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class ExploreSourceViewModel: ObservableObject {
    enum State: Equatable { case idle, loading, choosingKind, ready, empty, failed }

    struct KindSection {
        var heading: ExploreKind?
        var title: String? { heading?.title }
        var kinds: [ExploreKind] = []
    }

    let source: BookSource
    let pixivWebsite: PixivDiscoveryWebsite?
    @Published private(set) var sections: [KindSection] = []
    var kinds: [ExploreKind] { sections.flatMap(\.kinds) }
    var hasKindMenu: Bool {
        pixivWebsite != nil || sections.contains { $0.kinds.contains { $0.navigableURL == nil } }
            || (kinds.count > 1 && sections.contains { $0.title != nil })
    }
    @Published private(set) var infoMap: [String: String] = [:]
    @Published private(set) var isPerformingAction = false
    @Published var toastMessage: String?
    @Published private var viewNames: [ExploreKind: String] = [:]
    @Published private(set) var selectedKind: ExploreKind?
    @Published private(set) var books: [SearchBook] = []
    @Published private(set) var diagnostics: [RuleDiagnostic] = []
    @Published private(set) var state: State = .idle
    @Published private(set) var isLoadingMore = false
    @Published private(set) var paginationError: String?

    private let service: BookExploreService
    private let demoBooks: [SearchBook]?
    private var page = 1
    private var canLoadMore = false
    private var generation = UUID()
    private var paginationTask: Task<Void, Never>?

    init(source: BookSource, service: BookExploreService = .init(), demoBooks: [SearchBook]? = nil) {
        self.source = source
        pixivWebsite = PixivDiscoveryWebsite(source: source)
        self.service = service
        self.demoBooks = demoBooks
    }

    deinit { paginationTask?.cancel() }

    func load() async {
        guard state == .idle else { return }
        await reload()
    }

    func reload() async {
        guard !isPerformingAction else { return }
        await loadMenu()
    }

    private func loadMenu(currentValues: [String: String]? = nil) async {
        let requestID = beginRequest()
        selectedKind = nil
        sections = []
        books = []
        diagnostics = []
        page = 1
        canLoadMore = false
        state = .loading

        let report = await service.kinds(for: source, infoMap: currentValues)
        guard generation == requestID else { return }
        guard !Task.isCancelled else { state = .idle; return }
        let names = await evaluateNames(for: report.kinds, infoMap: report.infoMap)
        guard generation == requestID else { return }
        guard !Task.isCancelled else { state = .idle; return }
        infoMap = report.infoMap
        viewNames = names
        var groups = [KindSection()]
        for kind in report.kinds {
            if kind.controlKind != .groupHeader {
                groups[groups.count - 1].kinds.append(kind)
            } else if kind.type.lowercased() == "url", !kind.title.isEmpty || kind.viewName != nil {
                groups.append(KindSection(heading: kind))
            }
        }
        sections = groups.filter { !$0.kinds.isEmpty }
        diagnostics = report.diagnostics
        guard let first = kinds.first else {
            state = diagnostics.contains(where: { $0.severity == .error }) ? .failed : .empty
            return
        }
        if hasKindMenu {
            state = .choosingKind
        } else {
            await select(kind: first)
        }
    }

    // The source uses the original title as the map key even if its label changes.
    func displayName(for kind: ExploreKind) -> String { viewNames[kind] ?? kind.title }

    func submitText(for kind: ExploreKind, value: String) async {
        guard kind.controlKind == .text else { return }
        await performAction(for: kind, value: value)
    }

    func triggerButton(_ kind: ExploreKind) async {
        guard kind.controlKind == .button else { return }
        await performAction(for: kind)
    }

    func cycleToggle(_ kind: ExploreKind) async {
        let options = kind.options
        guard kind.controlKind == .toggle, !options.isEmpty else { return }
        let current = infoMap[kind.title].flatMap { options.firstIndex(of: $0) } ?? -1
        await performAction(for: kind, value: options[(current + 1) % options.count])
    }

    func selectOption(for kind: ExploreKind, value: String) async {
        guard kind.controlKind == .select, kind.options.contains(value) else { return }
        await performAction(for: kind, value: value)
    }

    private func performAction(for kind: ExploreKind, value: String? = nil) async {
        guard !isPerformingAction, state == .choosingKind, kinds.contains(kind) else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }
        toastMessage = nil
        let requestID = generation
        var map = infoMap
        if let value { map[kind.title] = value }
        let result = await service.executeAction(for: kind, source: source, infoMap: map)
        guard !Task.isCancelled, requestID == generation else { return }
        infoMap = result.infoMap
        diagnostics += result.diagnostics
        toastMessage = result.toastMessage ?? result.diagnostics.first(where: { $0.severity == .error })?.message
        if result.shouldRefreshExplore {
            // save(0, false) keeps a control value local to the open menu.
            await loadMenu(currentValues: result.infoMap)
        } else {
            let names = await evaluateNames(for: sections.compactMap(\.heading) + kinds, infoMap: result.infoMap)
            guard !Task.isCancelled, requestID == generation else { return }
            viewNames = names
        }
    }

    private func evaluateNames(for items: [ExploreKind], infoMap: [String: String]) async -> [ExploreKind: String] {
        var names: [ExploreKind: String] = [:]
        for kind in items where kind.viewName != nil {
            if Task.isCancelled { break }
            names[kind] = await service.evaluateViewName(for: kind, source: source, infoMap: infoMap)
        }
        return names
    }

    func showKindMenu() {
        _ = beginRequest()
        selectedKind = nil
        books = []
        state = .choosingKind
    }

    func select(kind: ExploreKind) async {
        guard kind.navigableURL != nil else { return }
        let requestID = beginRequest()
        selectedKind = kind
        books = []
        diagnostics = []
        page = 1
        canLoadMore = false
        state = .loading

        if let demoBooks {
            books = demoBooks
            state = .ready
            canLoadMore = true
            return
        }

        let outcome = await service.explore(source: source, kind: kind, page: page, infoMap: infoMap)
        guard generation == requestID else { return }
        guard !Task.isCancelled else { state = .idle; return }
        diagnostics = outcome.diagnostics
        books = outcome.books
        canLoadMore = !outcome.books.isEmpty
        state = books.isEmpty ? (outcome.diagnostics.isEmpty ? .empty : .failed) : .ready
    }

    func loadNextPageIfNeeded(current book: SearchBook) {
        guard state == .ready, book.id == books.last?.id,
              canLoadMore, !isLoadingMore, paginationError == nil,
              let kind = selectedKind else { return }
        isLoadingMore = true
        let nextPage = page + 1
        let requestID = generation
        paginationTask = Task { [service, source, infoMap] in
            defer {
                // A cancelled older page must not clear a newer page's state.
                if generation == requestID {
                    isLoadingMore = false
                    paginationTask = nil
                }
            }
            if demoBooks != nil {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled, generation == requestID else { return }
                canLoadMore = false
                return
            }
            let outcome = await service.explore(source: source, kind: kind, page: nextPage, infoMap: infoMap)
            guard !Task.isCancelled, generation == requestID else { return }
            diagnostics += outcome.diagnostics
            if let error = outcome.diagnostics.first(where: { $0.severity == .error }) {
                // Keep both the prior results and page number for an explicit
                // retry. A partial or failed page must never be skipped.
                paginationError = error.message
                return
            }
            var knownURLs = Set(books.map(\.bookURL))
            books.append(contentsOf: outcome.books.filter { knownURLs.insert($0.bookURL).inserted })
            page = nextPage
            canLoadMore = !outcome.books.isEmpty
        }
    }

    func retryNextPage() {
        guard paginationError != nil, let last = books.last else { return }
        paginationError = nil
        loadNextPageIfNeeded(current: last)
    }

    private func beginRequest() -> UUID {
        generation = UUID()
        paginationTask?.cancel()
        paginationTask = nil
        isLoadingMore = false
        paginationError = nil
        return generation
    }
}
