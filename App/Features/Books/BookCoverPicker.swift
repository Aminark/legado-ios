import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct BookCoverPicker: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sources: SourceLibraryModel
    let book: Book

    @State private var importsFile = false
    @State private var saving = false
    @State private var isActive = false
    @State private var saveTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var known: [SearchBook] = []
    @State private var results: [SearchBook] = []
    @State private var keyword: String
    @State private var searchID: UUID?
    @State private var searching = false

    init(book: Book) {
        self.book = book
        _keyword = State(initialValue: book.name)
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    HStack(spacing: 16) {
                        BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverURL,
                                         source: sources.source(id: book.origin), bookURL: book.bookUrl)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(book.name).font(.headline)
                            if !book.author.isEmpty { Text(book.author).foregroundStyle(.secondary) }
                            if saving { ProgressView("正在保存") }
                        }
                    }
                    ReadingPhotoPicker(onData: { save(.photo($0)) }, onError: { errorMessage = $0.localizedDescription }) {
                        Label("从相册选择", systemImage: "photo")
                    }
                    Button { importsFile = true } label: { Label("从文件选择", systemImage: "folder") }
                    if book.customCoverUrl != nil {
                        Button("恢复默认封面") { save(.original) }
                    }
                }
                Section("搜索书源") {
                    HStack {
                        TextField("书名或关键词", text: $keyword)
                            .submitLabel(.search)
                            .onSubmit { startSearch() }
                        Button("搜索", action: startSearch)
                            .buttonStyle(.borderless)
                            .disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if searching {
                        ProgressView("正在搜索已启用的书源")
                    } else if searchID != nil && results.isEmpty {
                        Text("未找到带封面的结果，请更换关键词或检查已启用的书源。").foregroundStyle(.secondary)
                    }
                    candidates(results)
                }
                Section("已有书源") {
                    if known.isEmpty {
                        Text("没有可用的书源封面").foregroundStyle(.secondary)
                    }
                    candidates(known)
                }
            }
            .disabled(saving)
            .navigationTitle("更换封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(saving)
                }
            }
            .task { await loadKnown() }
            .task(id: searchID) {
                guard searchID != nil else { return }
                await search()
            }
            .fileImporter(isPresented: $importsFile, allowedContentTypes: [.image]) { result in
                switch result {
                case .success(let url): save(.file(url))
                case .failure(let error): errorMessage = error.localizedDescription
                }
            }
            .alert("更换封面失败", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) { Button("好") {} } message: { Text(errorMessage ?? "") }
        }
        .interactiveDismissDisabled(saving)
        .onAppear { isActive = true }
        .onDisappear {
            isActive = false
            saveTask?.cancel()
        }
    }

    private func candidates(_ books: [SearchBook]) -> some View {
        ForEach(books, id: \.coverIdentity) { item in
            if let source = sources.source(id: item.origin), let address = item.coverURL {
                CoverChoiceRow(item: item, source: source, address: address) { save(.image($0)) }
            }
        }
    }

    private func loadKnown() async {
        var matches = ([book] + library.books).compactMap { other -> SearchBook? in
            guard other.name == book.name, other.author == book.author, other.origin != "local" else { return nil }
            var item = SearchBook(bookURL: other.bookUrl, origin: other.origin, originName: other.originName,
                                  type: other.type, name: other.name, author: other.author)
            item.coverURL = other.coverUrl
            return item
        }
        let repository = SearchBookRepositoryFactory.live()
        matches += (try? await repository.enabledWithCover(name: book.name, author: book.author)) ?? []
        var seen = Set<[String]>()
        known = matches.filter { sources.source(id: $0.origin) != nil && $0.hasCover && seen.insert($0.coverIdentity).inserted }
    }

    private func startSearch() {
        guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        results = []
        searching = true
        searchID = UUID()
    }

    private func search() async {
        // Keep separate editions from different sources, even for identical titles and authors.
        var seen = Set<[String]>()
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        for await outcome in BookSearchService().searchOutcomes(keyword: query, sources: sources.sources) {
            guard !Task.isCancelled else { return }
            let additions = outcome.books.filter { $0.hasCover && seen.insert($0.coverIdentity).inserted }
            if !additions.isEmpty { results += additions }
        }
        if !Task.isCancelled { searching = false }
    }

    private func save(_ input: BookCoverInput) {
        guard isActive, !saving else { return }
        saving = true
        saveTask = Task { @MainActor in
            defer { saving = false; saveTask = nil }
            do {
                try Task.checkCancellation()
                let processing = Task.detached(priority: .userInitiated) { try input.dataURL() }
                let dataURL = try await withTaskCancellationHandler { try await processing.value } onCancel: { processing.cancel() }
                try Task.checkCancellation()
                if await library.setCustomCover(dataURL, for: book) {
                    if !Task.isCancelled { dismiss() }
                } else if !Task.isCancelled {
                    errorMessage = library.errorMessage ?? "书籍已移除或已换源，请重新打开。"
                }
            } catch where Task.isCancelled {
                // A dismissed picker must not save a late image or show an alert.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private extension SearchBook {
    var hasCover: Bool { coverURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
    var coverIdentity: [String] { [origin, bookURL, coverURL ?? ""] }
}

private struct CoverChoiceRow: View {
    let item: SearchBook
    let source: BookSource
    let address: String
    let select: (UIImage) -> Void
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Button {
            if let image { select(image) }
        } label: {
            HStack(spacing: 16) {
                Group {
                    if let image { Image(uiImage: image).resizable().scaledToFill() }
                    else if failed { Image(systemName: "photo") }
                    else { ProgressView() }
                }
                .frame(width: 76, height: 108)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).font(.headline)
                    if !item.author.isEmpty { Text(item.author).font(.subheadline) }
                    Text(source.bookSourceName).font(.caption).foregroundStyle(.secondary)
                    if failed { Text("封面加载失败").font(.caption) }
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(image == nil)
        .task {
            guard image == nil else { return }
            let loaded = await BookCoverCache.load(remoteURL: address, source: source, bookURL: item.bookURL,
                                                   maxPixelSize: BookCoverInput.maxPixels)
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }
}

enum BookCoverInput: Sendable {
    case original, photo(Data), file(URL), image(UIImage)

    static let maxPixels = 720
    static let maximumImageBytes = 32 * 1_024 * 1_024

    func dataURL() throws -> String? {
        try Task.checkCancellation()
        let image: UIImage?
        switch self {
        case .original: return nil
        case .image(let selected): image = selected
        case .photo(let data):
            guard data.count <= Self.maximumImageBytes else { throw CocoaError(.fileReadTooLarge) }
            image = BookCoverCache.thumbnail(CGImageSourceCreateWithData(data as CFData, nil), maxPixelSize: Self.maxPixels)
        case .file(let url):
            let data = try SecurityScopedImportURL(url: url).readData(maximumSize: Self.maximumImageBytes)
            image = BookCoverCache.thumbnail(CGImageSourceCreateWithData(data as CFData, nil), maxPixelSize: Self.maxPixels)
        }
        try Task.checkCancellation()
        guard let data = image?.jpegData(compressionQuality: 0.82) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return "data:image/jpeg;base64,\(data.base64EncodedString())"
    }
}
