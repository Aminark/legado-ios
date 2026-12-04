import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit
#if SWIFT_PACKAGE
import LegadoCore
#endif

private enum BookCoverImageError: LocalizedError {
    case tooLarge
    case invalidImage
    case encodeFailed

    var errorDescription: String? {
        switch self {
        case .tooLarge: "图片文件过大，请选择 32 MB 以内的图片。"
        case .invalidImage: "无法读取该图片，请选择常见的照片格式。"
        case .encodeFailed: "图片处理失败，请重试。"
        }
    }
}

enum BookCoverImageStore {
    nonisolated static let maximumImageBytes = 32 * 1_024 * 1_024

    nonisolated static func inlineImageData(from address: String) throws -> Data? {
        guard address.hasPrefix("data:image/") else { return nil }
        guard let comma = address.firstIndex(of: ","),
              let data = Data(base64Encoded: String(address[address.index(after: comma)...]), options: .ignoreUnknownCharacters) else {
            throw BookCoverImageError.invalidImage
        }
        return data
    }

    nonisolated static func dataURL(from data: Data) throws -> String {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= maximumImageBytes else { throw BookCoverImageError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_400,
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else {
            throw BookCoverImageError.invalidImage
        }
        try Task.checkCancellation()
        let compressed = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(compressed, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw BookCoverImageError.encodeFailed
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination), compressed.length > 0 else { throw BookCoverImageError.encodeFailed }
        return "data:image/jpeg;base64,\((compressed as Data).base64EncodedString())"
    }
}

@MainActor
final class BookCoverSearchModel: ObservableObject {
    enum State { case idle, searching, finished, empty, unavailable }

    @Published private(set) var state: State = .idle
    @Published private(set) var books: [SearchBook] = []
    private let service = BookSearchService()
    private var task: Task<Void, Never>?
    private var generation = 0

    deinit { task?.cancel() }

    func search(keyword: String, sources: [BookSource]) {
        task?.cancel()
        generation &+= 1
        let current = generation
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        books = []
        guard !keyword.isEmpty, !sources.isEmpty else {
            state = sources.isEmpty ? .unavailable : .idle
            return
        }
        state = .searching
        task = Task { [service] in
            var outcomes: [SourceSearchOutcome] = []
            for await outcome in service.searchOutcomes(keyword: keyword, sources: sources, recordHistory: false) {
                guard !Task.isCancelled, current == generation else { return }
                outcomes.append(outcome)
                books = Self.coverChoices(from: outcomes)
            }
            guard !Task.isCancelled, current == generation else { return }
            state = books.isEmpty ? .empty : .finished
        }
    }

    static func coverChoices(from outcomes: [SourceSearchOutcome]) -> [SearchBook] {
        var seen = Set<[String]>()
        // Ordinary search merges editions by title/author. Cover selection must
        // retain each source's edition, including different covers of one book.
        return outcomes.flatMap(\.books).filter { book in
            guard book.coverURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return false }
            return seen.insert([book.origin, book.bookURL]).inserted
        }
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }
}

struct BookCoverPickerView: View {
    private enum SourceScope: String, CaseIterable {
        case bookSource, otherSources

        var title: String { self == .bookSource ? "本书书源" : "其他书源" }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @StateObject private var search = BookCoverSearchModel()
    @State private var keyword: String
    @State private var scope: SourceScope
    @State private var isSaving = false
    @State private var isActive = false
    @State private var selectionTask: Task<Void, Never>?
    @State private var errorMessage: String?
    let book: Book

    init(book: Book) {
        self.book = book
        _keyword = State(initialValue: book.name)
        _scope = State(initialValue: book.origin == "local" ? .otherSources : .bookSource)
    }

    private var originalSource: BookSource? { sourceLibrary.source(id: book.origin) }

    private var availableSources: [BookSource] {
        sourceLibrary.sources.filter { source in
            source.enabled && source.searchUrl?.isEmpty == false &&
                (scope == .bookSource ? source.id == book.origin : source.id != book.origin)
        }
    }

    var body: some View {
        Form {
            Section("当前封面") {
                HStack(spacing: 14) {
                    BookCoverArtwork(title: book.name, author: book.author,
                                     remoteURL: book.customCoverUrl ?? book.coverUrl,
                                     source: originalSource, bookURL: book.bookUrl, width: 54, height: 76)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(book.name).font(.headline).lineLimit(2)
                        Text(book.customCoverUrl == nil ? "正在使用书源封面" : "正在使用自定义封面")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isSaving { ProgressView() }
                }
                if book.customCoverUrl != nil {
                    Button("恢复书源封面", systemImage: "arrow.uturn.backward", role: .destructive) {
                        beginSelection { try await restoreSourceCover() }
                    }
                    .disabled(isSaving)
                }
            }

            Section("选择本地图片") {
                ReadingPhotoPicker { data in
                    beginSelection { try await persistImage(data) }
                } onError: { error in
                    errorMessage = error.localizedDescription
                } label: {
                    Label("从照片图库选择", systemImage: "photo")
                }
                .disabled(isSaving)

                Button {
                    pickImageFile()
                } label: {
                    Label("从文件选择", systemImage: "folder")
                }
                .disabled(isSaving)
            }

            Section {
                Picker("搜索范围", selection: $scope) {
                    Text("本书书源").tag(SourceScope.bookSource)
                        .disabled(originalSource == nil)
                    Text("其他书源").tag(SourceScope.otherSources)
                }
                .pickerStyle(.segmented)
                .onChange(of: scope) { _ in runSearch() }

                HStack {
                    TextField("搜索书名或作者", text: $keyword)
                        .submitLabel(.search)
                        .onSubmit(runSearch)
                        .accessibilityIdentifier("bookCover.searchField")
                    Button("搜索", action: runSearch)
                        .disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
                }
            } header: {
                Text("从书源选择封面")
            } footer: {
                Text("只搜索\(scope.title)。选择结果后会下载并保存封面副本，之后不依赖原书源图片地址。")
            }

            if search.state == .searching && search.books.isEmpty {
                Section { HStack { ProgressView(); Text("正在搜索…").foregroundStyle(.secondary) } }
            } else if search.state == .unavailable {
                Section { Text(scope == .bookSource ? "本书书源不可用或未配置搜索规则。" : "没有其他已启用且支持搜索的书源。")
                    .font(.footnote).foregroundStyle(.secondary) }
            } else if search.state == .empty {
                Section { Text("没有找到带封面的搜索结果，请换个书名或作者试试。")
                    .font(.footnote).foregroundStyle(.secondary) }
            }

            let choices = search.books.filter { !($0.coverURL ?? "").isEmpty }
            if !search.books.isEmpty, choices.isEmpty, search.state == .finished {
                Section { Text("搜索结果没有提供可用的封面地址。")
                    .font(.footnote).foregroundStyle(.secondary) }
            }
            if !choices.isEmpty {
                Section("搜索结果（\(choices.count)）") {
                    ForEach(choices, id: \.coverChoiceID) { result in
                        Button {
                            beginSelection { try await select(result) }
                        } label: {
                            HStack(spacing: 12) {
                                BookCoverArtwork(title: result.name, author: result.author, remoteURL: result.coverURL,
                                                 source: sourceLibrary.source(id: result.origin), bookURL: result.bookURL,
                                                 width: 44, height: 62)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(result.name).foregroundStyle(.primary).lineLimit(2)
                                    Text(result.author.isEmpty ? "未知作者" : result.author)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    Text(result.originName).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "checkmark.circle").foregroundStyle(ReadingTheme.accent)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving)
                        .accessibilityIdentifier("bookCover.result.\(result.id)")
                    }
                    if search.state == .searching {
                        HStack { ProgressView(); Text("仍在搜索其他结果…").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }

            if let errorMessage {
                Section { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle("更换封面")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }.disabled(isSaving)
            }
        }
        .task {
            if scope == .bookSource, originalSource == nil { scope = .otherSources }
            runSearch()
        }
        .onAppear { isActive = true }
        .onDisappear {
            isActive = false
            search.cancel()
            selectionTask?.cancel()
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func runSearch() {
        search.search(keyword: keyword, sources: availableSources)
    }

    private func beginSelection(_ operation: @escaping @MainActor () async throws -> Void) {
        guard isActive, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        selectionTask = Task { @MainActor in
            defer { isSaving = false; selectionTask = nil }
            do {
                try Task.checkCancellation()
                try await operation()
                try Task.checkCancellation()
                dismiss()
            } catch where Task.isCancelled {
                // Leaving the picker must not apply a late download or decode.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func pickImageFile() {
        ReadingDocumentPickerPresenter.present(contentTypes: [.image], allowsMultipleSelection: false) { files in
            guard let file = files.first else { return }
            beginSelection {
                let reading = Task.detached(priority: .utility) {
                    try file.readData(maximumSize: BookCoverImageStore.maximumImageBytes)
                }
                let data = try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
                try await persistImage(data)
            }
        }
    }

    private func select(_ result: SearchBook) async throws {
        guard let address = result.coverURL,
              let source = sourceLibrary.source(id: result.origin) else {
            throw LocalizedErrorMessage(message: "无法读取所选书源的封面地址。")
        }
        if address.hasPrefix("data:image/") {
            let decoding = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return try BookCoverImageStore.inlineImageData(from: address)
            }
            let data = try await withTaskCancellationHandler { try await decoding.value } onCancel: { decoding.cancel() }
            guard let data else { throw BookCoverImageError.invalidImage }
            try await persistImage(data)
            return
        }
        let request = try await LegadoURLBuilder().coverRequest(address, source: source, bookURL: result.bookURL)
        let response = try await URLSessionHTTPTransport.shared.data(for: request)
        guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        try await persistImage(response.data)
    }

    private func persistImage(_ data: Data) async throws {
        try Task.checkCancellation()
        let processing = Task.detached(priority: .utility) { try BookCoverImageStore.dataURL(from: data) }
        let reference = try await withTaskCancellationHandler { try await processing.value } onCancel: { processing.cancel() }
        try Task.checkCancellation()
        guard await library.updateCustomCover(for: book, url: reference) else {
            throw LocalizedErrorMessage(message: library.errorMessage ?? "书籍已不在书架，封面未保存。")
        }
    }

    private func restoreSourceCover() async throws {
        try Task.checkCancellation()
        guard await library.updateCustomCover(for: book, url: nil) else {
            throw LocalizedErrorMessage(message: library.errorMessage ?? "书籍已不在书架，无法恢复书源封面。")
        }
    }
}

private extension SearchBook {
    var coverChoiceID: [String] { [origin, bookURL] }
}

private struct LocalizedErrorMessage: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
