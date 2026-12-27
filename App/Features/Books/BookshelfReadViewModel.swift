import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class BookshelfReadViewModel: ObservableObject {
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var resolvedBook: Book?
    @Published private(set) var isLoading = false
    private(set) var savedDirectory: [BookChapter] = []
    @Published private(set) var errorMessage: String?
    private let localService: LocalBookService
    private let updateCoordinator: BookUpdateCoordinator

    init(
        localService: LocalBookService = .init(),
        updateCoordinator: BookUpdateCoordinator = .init(repository: AppBookChapterRepository.live())
    ) {
        self.localService = localService
        self.updateCoordinator = updateCoordinator
    }

    func load(book: Book, source: BookSource?, offlineOnly: Bool = false, commitUpdate: (@MainActor (BookUpdateReport) async -> Bool)? = nil) async {
        guard chapters.isEmpty, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if book.origin == "local" {
            do {
                let parsing = Task.detached { [localService] in
                    try localService.loadChapters(book: book)
                }
                let report = try await withTaskCancellationHandler { try await parsing.value } onCancel: { parsing.cancel() }
                guard !Task.isCancelled else { return }
                chapters = report.chapters
                var resolved = book
                if !report.chapters.isEmpty, resolved.totalChapterNum == 0 {
                    resolved.totalChapterNum = report.chapters.count
                    if resolved.latestChapterTitle?.isEmpty != false {
                        resolved.latestChapterTitle = report.chapters.last?.title
                    }
                }
                resolvedBook = resolved
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            return
        }
        let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
        guard !Task.isCancelled else { return }
        savedDirectory = stored
        if stored.isEmpty, book.type == 0 {
            savedDirectory = (try? await OfflineEditions.shared.savedTextDirectory(for: book)) ?? []
        }
        if offlineOnly {
            if !canOpenOffline(book: book, source: source) {
                errorMessage = "本机没有与这本书匹配的离线目录。"
            }
            return
        }
        if source?.enabled == false {
            errorMessage = "这本书的书源已停用。"
            return
        }
        if let restored = Self.restoredBook(book, chapters: stored) {
            chapters = stored
            resolvedBook = restored
            return
        }
        guard let source else {
            errorMessage = "目录与阅读进度不一致，且当前书籍的书源不存在。请先恢复或更换书源。"
            return
        }
        let report = await updateCoordinator.refresh(book: book, source: source, persistDirectory: commitUpdate == nil)
        guard !Task.isCancelled else { return }
        if report.refreshed, Self.matchesReadingProgress(report.book, chapters: report.chapters) {
            if let commitUpdate, !(await commitUpdate(report)) {
                errorMessage = "更新后的书籍保存失败，已保留原书籍和阅读位置。"
                return
            }
            chapters = report.chapters
            resolvedBook = report.book
        } else {
            errorMessage = report.diagnostics.first?.message ?? "目录刷新后仍与阅读进度不一致，请稍后重试。"
        }
    }

    func canOpenOffline(book: Book, source: BookSource?) -> Bool {
        OfflineTextCopy(book: book, source: source) != nil && savedDirectory.contains { !$0.isVolume && $0.bookUrl == book.id }
    }

    func offlineReader(book: Book, source: BookSource?, cache: ChapterContentCache = .live()) -> ReaderViewModel? {
        guard let copy = OfflineTextCopy(book: book, source: source),
              savedDirectory.contains(where: { !$0.isVolume && $0.bookUrl == book.id }) else { return nil }
        var opening = book
        if let aligned = Self.restoredBook(book, chapters: savedDirectory) {
            opening = aligned
        } else {
            // If the saved position belongs to another edition, never interpret
            // its character offset in a different chapter.
            opening.durChapterIndex = savedDirectory.firstIndex(where: { !$0.isVolume }) ?? 0
            opening.durChapterPos = 0
        }
        return ReaderViewModel(offline: copy, book: opening, chapters: savedDirectory, cache: cache)
    }

    static func restoredBook(_ book: Book, chapters: [BookChapter]) -> Book? {
        if matchesReadingProgress(book, chapters: chapters) {
            guard !chapters.isEmpty, book.totalChapterNum == 0 else { return book }
            var restored = book
            restored.totalChapterNum = chapters.count
            if restored.latestChapterTitle?.isEmpty != false {
                restored.latestChapterTitle = chapters.last?.title
            }
            return restored
        }
        guard let title = book.durChapterTitle, !title.isEmpty else { return nil }
        let matches = chapters.indices.filter { !chapters[$0].isVolume && chapters[$0].title == title }
        guard matches.count == 1, let index = matches.first else { return nil }
        var restored = book
        restored.durChapterIndex = index
        restored.totalChapterNum = chapters.count
        return restored
    }

    static func matchesReadingProgress(_ book: Book, chapters: [BookChapter]) -> Bool {
        guard chapters.indices.contains(book.durChapterIndex) else { return false }
        if let title = book.durChapterTitle, !title.isEmpty {
            return chapters[book.durChapterIndex].title == title
        }
        return book.totalChapterNum == 0 || book.totalChapterNum == chapters.count
    }
}
