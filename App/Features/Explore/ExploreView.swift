import SwiftUI

struct ExploreView: View {
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var presentedExploreSource: BookSource?

    private var exploreEntries: [SourceCatalogIndex.Entry] {
        sourceLibrary.catalogIndex.exploreEntries
    }

    var body: some View {
        let entries = exploreEntries
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                VStack(spacing: 0) {
                    introduction(isEmpty: entries.isEmpty)
                    sectionHeading(count: entries.count)
                        .padding(.top, 24)
                        .padding(.bottom, entries.isEmpty ? 0 : 10)
                    if entries.isEmpty {
                        emptyState
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                Button {
                                    presentedExploreSource = sourceLibrary.source(id: entry.id)
                                } label: {
                                    ExploreSourceRow(entry: entry, position: index)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, entries.isEmpty ? 24 : 20)
                .padding(.bottom, 28)
            }
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("explore.scroll")
        .background {
            ReadingTheme.canvas.ignoresSafeArea()
                .overlay(alignment: .top) {
                    if !entries.isEmpty {
                        ExploreHeaderWave()
                            .fill(ReadingTheme.groupedCanvas.opacity(0.6))
                            .frame(height: 160)
                            .padding(.top, 46)
                            .accessibilityHidden(true)
                    }
                }
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { presentedExploreSource != nil },
            set: { if !$0 { presentedExploreSource = nil } }
        )) {
            if let source = presentedExploreSource {
                ExploreSourceView(source: source)
            }
        }
        .navigationBarHidden(true)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("发现")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                NavigationLink { SearchView() } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22, weight: .regular))
                        .frame(width: 44, height: 44)
                        .background {
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(ReadingTheme.groupedCanvas.opacity(0.75))
                                .shadow(color: .black.opacity(0.06), radius: 4, y: 3)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索")
                .accessibilityIdentifier("explore.search")
            }
            Text("下一本好书，在这里遇见")
                .font(.subheadline)
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
        }
        .padding(.horizontal, 26)
        .padding(.top, 18)
        .padding(.bottom, 26)
    }

    private func introduction(isEmpty: Bool) -> some View {
        NavigationLink { SourceManagementView() } label: {
            HStack(spacing: 11) {
                Image(systemName: "safari")
                    .font(.system(size: 27, weight: .light))
                    .frame(width: 46, height: 46)
                    .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .shadow(color: .black.opacity(0.07), radius: 8, y: 5)
                    .accessibilityHidden(true)
                Rectangle()
                    .fill(ReadingTheme.ink.opacity(0.28))
                    .frame(width: 0.5, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("从喜欢的书源开始")
                        .font(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("浏览分类与榜单，发现更多故事")
                        .font(.caption)
                        .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 28, height: 28)
                    .background(ReadingTheme.surface.opacity(isEmpty ? 0 : 0.9), in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, isEmpty ? 20 : 23)
            .background(alignment: .trailing) {
                Image("ExploreBookStack")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 112, height: 86)
                    .opacity(colorScheme == .dark ? 0.16 : 0.55)
                    .padding(.trailing, 10)
                    .accessibilityHidden(true)
            }
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(LinearGradient(
                        colors: [ReadingTheme.groupedCanvas.opacity(0.8), ReadingTheme.groupedCanvas],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
            }
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .accessibilityHint("添加与管理书源")
        .accessibilityIdentifier("explore.manageSources")
    }

    private func sectionHeading(count: Int) -> some View {
        let isEmpty = count == 0
        return HStack(spacing: 10) {
            if !isEmpty {
                Capsule()
                    .fill(ReadingTheme.ink)
                    .frame(width: 4, height: 18)
                    .accessibilityHidden(true)
            }
            Text("分类与榜单")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            NavigationLink { SourceManagementView() } label: {
                HStack(spacing: 5) {
                    Text("\(count)个书源")
                        .font(.footnote)
                    if !isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("explore.sourceCount")
        }
        .padding(.horizontal, isEmpty ? 0 : 3)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Image("ExploreEmptyBook")
                .resizable()
                .scaledToFit()
                .frame(width: 150, height: 100)
                .opacity(colorScheme == .dark ? 0.75 : 1)
                .accessibilityHidden(true)
            Text("暂无发现书源")
                .font(.title3.bold())
                .padding(.top, 12)
            Text("添加带有发现分类的书源，即可在这里浏览书籍")
                .font(.subheadline)
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
            NavigationLink { SourceManagementView() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                    Text("添加书源").font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(ReadingTheme.onAccent)
                .frame(width: 166, height: 40)
                .background {
                    Capsule().fill(LinearGradient(
                        colors: [ReadingTheme.accentFill, ReadingTheme.emphasisSurface],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                }
                .padding(.vertical, 2)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("explore.addSource")
            .padding(.top, 28)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 54)
    }
}

private struct ExploreSourceRow: View {
    let entry: SourceCatalogIndex.Entry
    let position: Int
    @ScaledMetric(relativeTo: .body) private var nameSize: CGFloat = 16

    var body: some View {
        HStack(spacing: 16) {
            ExploreSourceIcon(bookSourceType: entry.bookSourceType, position: position)
                .frame(width: 26, height: 26)
                .frame(width: 44, height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LinearGradient(colors: [ReadingTheme.groupedCanvas.opacity(0.65), ReadingTheme.groupedCanvas.opacity(0.9)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name)
                    .font(.system(size: nameSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(entry.subtitle)
                    .font(.caption)
                    .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(ReadingTheme.ink.opacity(0.55))
                .padding(.trailing, 4)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(ReadingTheme.surface)
                .shadow(color: .black.opacity(0.035), radius: 12, y: 6)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18))
    }
}

private struct ExploreSourceIcon: View {
    let bookSourceType: Int
    let position: Int

    var body: some View {
        Group {
            if bookSourceType == 1 {
                Image(systemName: "headphones")
            } else {
                switch position % 7 {
                case 0: Image(systemName: "cloud")
                case 1, 4: ExploreGem().stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                case 3: Image(systemName: "sparkles")
                case 6: ExploreStackIcon().stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                default: Image(systemName: "book")
                }
            }
        }
        .font(.system(size: 25, weight: .light))
        .foregroundStyle(ReadingTheme.ink)
    }
}

private struct ExploreGem: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }
        var path = Path()
        path.move(to: point(0.04, 0.32))
        [point(0.23, 0.08), point(0.77, 0.08), point(0.96, 0.32), point(0.5, 0.94)].forEach { path.addLine(to: $0) }
        path.closeSubpath()
        path.move(to: point(0.04, 0.32)); path.addLine(to: point(0.96, 0.32))
        path.move(to: point(0.37, 0.08)); path.addLine(to: point(0.29, 0.32)); path.addLine(to: point(0.5, 0.94))
        path.move(to: point(0.63, 0.08)); path.addLine(to: point(0.71, 0.32)); path.addLine(to: point(0.5, 0.94))
        return path
    }
}

private struct ExploreStackIcon: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for row in 0..<3 {
            let y = rect.minY + rect.height * (0.12 + CGFloat(row) * 0.25)
            let spine = CGRect(x: rect.minX + rect.width * 0.1, y: y,
                               width: rect.width * 0.78, height: rect.height * 0.23)
            path.addRoundedRect(in: spine, cornerSize: CGSize(width: rect.width * 0.1, height: rect.height * 0.1))
            path.move(to: CGPoint(x: spine.maxX - rect.width * 0.14, y: spine.minY))
            path.addQuadCurve(to: CGPoint(x: spine.maxX - rect.width * 0.14, y: spine.maxY),
                              control: CGPoint(x: spine.maxX, y: spine.midY))
        }
        return path
    }
}

private struct ExploreHeaderWave: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.width * 0.23, y: rect.height))
        path.addCurve(to: CGPoint(x: rect.width, y: rect.height * 0.65),
                      control1: CGPoint(x: rect.width * 0.73, y: -rect.height * 0.35),
                      control2: CGPoint(x: rect.width * 0.72, y: rect.height * 0.17))
        path.addLine(to: CGPoint(x: rect.width, y: rect.height))
        path.closeSubpath()
        return path
    }
}

private struct ExploreSourceView: View {
    @StateObject private var model: ExploreSourceViewModel
    @ScaledMetric(relativeTo: .subheadline) private var controlWidth: CGFloat = 132
    @State private var showsSourceLogin = false
    @State private var websitePage: WebsitePage?
    @State private var lastPixivPage: URL?

    init(source: BookSource) {
        _model = StateObject(wrappedValue: ExploreSourceViewModel(
            source: source,
            demoBooks: ProcessInfo.processInfo.arguments.contains("-uiDemo") ? DemoContent.exploreBooks : nil
        ))
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if model.hasKindMenu {
                    if let selected = model.selectedKind {
                        Button { model.showKindMenu() } label: {
                            Label(model.displayName(for: selected), systemImage: "square.grid.2x2")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .accessibilityHint("选择其他发现分类")
                    }
                } else if model.kinds.count > 1 { kindPicker }
                content
                if model.isLoadingMore { ProgressView("继续加载…").padding(.vertical, 12) }
                if let error = model.paginationError {
                    VStack(spacing: 8) {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("重试加载下一页") { model.retryNextPage() }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ReadingTheme.canvas)
        .overlay(alignment: .bottom) {
            if let message = model.toastMessage {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .foregroundStyle(ReadingTheme.onAccent)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(ReadingTheme.emphasisSurface, in: RoundedRectangle(cornerRadius: 18))
                    .padding(20)
                    .allowsHitTesting(false)
                    .task(id: message) {
                        UIAccessibility.post(notification: .announcement, argument: message)
                        do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
                        model.toastMessage = nil
                    }
            }
        }
        .navigationTitle(model.source.bookSourceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if model.isPerformingAction {
                    ProgressView().accessibilityLabel("正在执行发现操作")
                } else {
                    Button { Task { await model.reload() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                    .disabled(model.state == .loading)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let pixiv = model.pixivWebsite {
                    Menu {
                        Button("常规排行榜") { openWebsite(pixiv.publicRanking) }
                        Button("登录 Pixiv") { websitePage = WebsitePage(url: pixiv.login(returningTo: lastPixivPage)) }
                    } label: {
                        Label("Pixiv 账户与榜单", systemImage: "ellipsis.circle")
                    }
                    .accessibilityLabel("Pixiv 账户与榜单")
                } else if model.source.offersLogin {
                    Button { showsSourceLogin = true } label: {
                        Label("书源登录", systemImage: "person.crop.circle")
                    }
                }
            }
        }
        .readingNavigationDestination(isPresented: $showsSourceLogin) {
            SourceLoginView(source: model.source)
        }
        .sheet(item: $websitePage) { page in
            ReadingWebBrowser(url: page.url, close: { websitePage = nil }).ignoresSafeArea()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sourceLoginUpdated)) { event in
            if event.object as? String == model.source.id { Task { await model.reload() } }
        }
        .task { await model.load() }
        .refreshable { await model.reload() }
    }

    private var kindPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(indexed(model.kinds), id: \.id) { _, kind in
                    Button(model.displayName(for: kind)) { Task { await model.select(kind: kind) } }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .foregroundStyle(model.selectedKind?.id == kind.id ? Color.primary : .secondary)
                        .overlay(alignment: .bottom) {
                            if model.selectedKind?.id == kind.id {
                                Rectangle().fill(Color.primary).frame(height: 2)
                            }
                        }
                        .accessibilityAddTraits(model.selectedKind?.id == kind.id ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .choosingKind:
            ForEach(Array(model.sections.enumerated()), id: \.offset) { _, section in
                menuSection(section)
            }
        case .idle, .loading:
            ProgressView("正在加载小说…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
        case .empty:
            ReadingUnavailableView(
                "暂无小说",
                systemImage: "books.vertical",
                description: Text("当前书源或分类暂时没有内容，可以点按刷新按钮重试。")
            )
            .padding(.vertical, 40)
        case .failed where model.books.isEmpty:
            ReadingUnavailableView(
                "加载失败",
                systemImage: "exclamationmark.triangle",
                description: Text(model.diagnostics.first?.message ?? "书源发现规则解析失败。")
            )
            .padding(.vertical, 40)
        default:
            ForEach(model.books) { book in
                NavigationLink {
                    BookDetailView(searchBook: book, source: model.source)
                } label: {
                    ExploreBookRow(book: book, source: model.source)
                }
                .buttonStyle(.plain)
                .onAppear { model.loadNextPageIfNeeded(current: book) }
            }
        }
    }

    private func indexed(_ kinds: [ExploreKind]) -> [(id: String, kind: ExploreKind)] {
        kinds.enumerated().map { ("\($0.offset):\($0.element.id)", $0.element) }
    }

    private func menuSection(_ section: ExploreSourceViewModel.KindSection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let heading = section.heading {
                Text(model.displayName(for: heading)).font(.headline).accessibilityAddTraits(.isHeader)
            }
            ForEach(Array(section.rows.enumerated()), id: \.offset) { index, row in
                switch row {
                case .input(let kind):
                    ExploreTextInput(model: model, kind: kind).id("\(index):\(kind.id)")
                case .grid(let kinds):
                    let width = kinds.allSatisfy { $0.controlKind == .url } ? 104 : controlWidth
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: width), alignment: .leading)], alignment: .leading) {
                        ForEach(indexed(kinds), id: \.id) { _, kind in
                            menuControl(for: kind)
                        }
                    }
                }
            }
        }
        .padding(.bottom, 12)
        .disabled(model.isPerformingAction)
    }

    @ViewBuilder
    private func menuControl(for kind: ExploreKind) -> some View {
        let name = model.displayName(for: kind)
        let value = model.infoMap[kind.title] ?? ""
        switch kind.controlKind {
        case .url:
            Button(name) {
                if let url = model.pixivWebsite?.destination(for: kind) {
                    openWebsite(url)
                } else {
                    Task { await model.select(kind: kind) }
                }
            }
            .frame(minHeight: 44)
        case .button:
            Button { Task { await model.triggerButton(kind) } } label: {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ReadingTheme.onAccent)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(ReadingTheme.accentFill, in: Capsule())
            }
            .buttonStyle(.plain)
        case .toggle:
            Button { Task { await model.cycleToggle(kind) } } label: {
                HStack(spacing: 6) {
                    Text(value).fontWeight(.semibold)
                    Text(name)
                }
                .font(.subheadline)
                .foregroundStyle(ReadingTheme.ink)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(ReadingTheme.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(kind.options.isEmpty)
            .accessibilityLabel(name)
            .accessibilityValue(value)
            .accessibilityHint("切换到下一项")
        case .select:
            Menu {
                ForEach(Array(kind.options.enumerated()), id: \.offset) { _, option in
                    Button { Task { await model.selectOption(for: kind, value: option) } } label: {
                        if option == value { Label(option, systemImage: "checkmark") }
                        else { Text(option) }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.caption).foregroundStyle(.secondary)
                        Text(value).font(.subheadline.weight(.medium))
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.medium))
                }
                .foregroundStyle(ReadingTheme.ink)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(minHeight: 44)
                .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(kind.options.isEmpty)
        case .groupHeader, .text:
            EmptyView()
        }
    }

    private struct WebsitePage: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private func openWebsite(_ url: URL) {
        lastPixivPage = url
        websitePage = WebsitePage(url: url)
    }
}

private extension ExploreSourceViewModel.KindSection {
    enum Row {
        case input(ExploreKind)
        case grid([ExploreKind])
    }

    // Text inputs need the full row on iOS 15, where grid cells cannot span columns.
    var rows: [Row] {
        var rows: [Row] = []
        var grid: [ExploreKind] = []
        for kind in kinds {
            if kind.controlKind == .text {
                if !grid.isEmpty { rows.append(.grid(grid)); grid = [] }
                rows.append(.input(kind))
            } else {
                grid.append(kind)
            }
        }
        if !grid.isEmpty { rows.append(.grid(grid)) }
        return rows
    }
}

private struct ExploreTextInput: View {
    @ObservedObject var model: ExploreSourceViewModel
    let kind: ExploreKind
    @State private var draft: String?
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 10) {
            TextField(model.displayName(for: kind), text: Binding(
                get: { draft ?? model.infoMap[kind.title] ?? "" },
                set: { draft = $0 }
            ))
            .focused($editing)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .submitLabel(.done)
            .onSubmit(confirm)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(ReadingTheme.groupedCanvas, in: RoundedRectangle(cornerRadius: 12))
            Button("确认", action: confirm)
                .readingProminentButtonStyle()
                .buttonBorderShape(.capsule)
                .fixedSize()
                .frame(minHeight: 44)
        }
        .padding(.vertical, 4)
    }

    private func confirm() {
        editing = false
        let value = draft ?? model.infoMap[kind.title] ?? ""
        Task {
            await model.submitText(for: kind, value: value)
            draft = nil
        }
    }
}

private struct ExploreBookRow: View {
    let book: SearchBook
    let source: BookSource

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.coverURL, source: source, bookURL: book.bookURL, width: 52, height: 74)
            VStack(alignment: .leading, spacing: 6) {
                Text(book.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(2)
                Text(book.author.isEmpty ? "未知作者" : book.author)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let kind = book.kind, !kind.isEmpty {
                    Text(kind)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let intro = BookIntroContent.summary(book.intro) {
                    Text(intro)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ReadingTheme.separator).frame(height: 0.5)
                .padding(.leading, 65)
        }
    }
}
