import SwiftUI
import UIKit
// Readium 3.11 predates full Swift 6 Sendable annotations; ownership stays in this
// main-actor model and publication operations are awaited before presentation.
@preconcurrency import ReadiumShared
@preconcurrency import ReadiumStreamer
@preconcurrency import ReadiumNavigator

enum EPUBReadingMode: String, CaseIterable {
    case original, text
    static let preferenceKey = "defaultEPUBReadingMode"

    var title: String {
        switch self {
        case .original: "EPUB 原书排版"
        case .text: "文字阅读与朗读"
        }
    }
}

/// EPUB keeps its XHTML, CSS, SVG, images and navigation in Readium. The text
/// reader remains available for the app's existing speech and text tools.
@MainActor
final class EPUBReaderModel: ObservableObject, EPUBNavigatorDelegate {
    struct TOCEntry: Identifiable {
        let id: Int
        let link: ReadiumShared.Link
        let depth: Int
    }

    func visibleTableOfContents(collapsing collapsed: Set<Int>) -> [TOCEntry] {
        guard !collapsed.isEmpty else { return tableOfContents }
        var collapsedDepth: Int?
        return tableOfContents.filter { entry in
            if let depth = collapsedDepth, entry.depth > depth { return false }
            collapsedDepth = collapsed.contains(entry.id) ? entry.depth : nil
            return true
        }
    }

    @Published private(set) var navigator: EPUBNavigatorViewController?
    @Published private(set) var location: Locator?
    @Published private(set) var returnLocation: Locator?
    private var isJumping = false
    @Published private(set) var currentChapter: BookChapter? {
        willSet {
            // Readium can resolve a new section within the same spine resource
            // after the initial location callback.
            if let currentChapter, currentChapter.index != newValue?.index {
                onChapterWillChange?(currentChapter)
            }
        }
    }
    var onChapterWillChange: ((BookChapter) -> Void)?
    private var visibleChapterTask: Task<Void, Never>?
    @Published private(set) var tableOfContents: [TOCEntry] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false
    @Published var showsControls = true
    var clickActions: [Int] = ReaderTapZone.defaultActions
    var animatedPageTurn = true
    var onTapAction: ((Int) -> Void)?
    var onLocationChanged: ((Locator, BookChapter) -> Void)?
    let book: Book
    let chapters: [BookChapter]
    let initialIndex: Int
    private let restoresSavedLocation: Bool
    private var returnAnchor: EPUBTextAnchor?
    private let httpClient = DefaultHTTPClient()
    private var tapObserverToken: InputObservableToken?

    init(book: Book, chapters: [BookChapter], initialIndex: Int, restoresSavedLocation: Bool = true,
         returnAnchor: EPUBTextAnchor? = nil) {
        self.book = book
        self.chapters = chapters
        self.initialIndex = initialIndex
        self.restoresSavedLocation = restoresSavedLocation
        self.returnAnchor = returnAnchor
        currentChapter = chapters.first { $0.index == initialIndex } ?? chapters.first
    }

    var progress: Double { location?.locations.totalProgression ?? 0 }

    /// Restrict both directions to the same TOC slice, including books
    /// which put several chapters in one spine item. IDs are JSON data.
    private func script(for chapter: BookChapter, body: String) -> String {
        let ids = (try? JSONEncoder().encode([chapter.startFragmentId, chapter.endFragmentId])) ?? Data("[]".utf8)
        return """
        (([from, until]) => {
            const element = id => id && (document.getElementById(id) || document.getElementsByName(id)[0]);
            const start = element(from), end = element(until);
            const section = document.createRange();
            section.selectNodeContents(document.body);
            if (start) section.setStartBefore(start);
            if (end) section.setEndBefore(end);
            const nodes = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
                acceptNode(node) {
                    return section.intersectsNode(node) && !node.parentElement.closest("script,style,rt,rp,[hidden]")
                        ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
                }
            });
            \(body)
        })(\(String(decoding: ids, as: UTF8.self)))
        """
    }

    func textReaderPosition() async -> (index: Int, progression: Double?, anchor: EPUBTextAnchor?) {
        await visibleChapterTask?.value
        guard let chapter = currentChapter else { return (initialIndex, nil, nil) }
        let isSplit = chapters.contains { $0.index != chapter.index && $0.resourceUrl == chapter.resourceUrl }
        let fallback = isSplit ? 0 : location?.locations.progression
        guard let navigator else { return (chapter.index, fallback, nil) }
        // A large paragraph can straddle multiple columns. Find its first
        // visible character by bisecting ranges instead of using its start.
        let capture = script(for: chapter, body: """
            const visible = range => Array.from(range.getClientRects()).some(r =>
                r.width > 0 && r.height > 0 && r.bottom > 1 && r.top < innerHeight - 1 &&
                r.right > 1 && r.left < innerWidth - 1);
            let node, offset = -1, text = "";
            const probe = document.createRange();
            while ((node = nodes.nextNode())) {
                if (offset < 0 && node.data.trim()) {
                    probe.selectNodeContents(node);
                    if (visible(probe)) {
                        let lo = 0, hi = node.length;
                        while (lo + 1 < hi) {
                            const mid = (lo + hi) >>> 1;
                            probe.setStart(node, lo);
                            probe.setEnd(node, mid);
                            if (visible(probe)) hi = mid;
                            else lo = mid;
                        }
                        offset = text.length + lo;
                    }
                }
                text += node.data;
            }
            if (offset < 0 || !text.length) return null;
            return {prefix: text.slice(Math.max(0, offset - 80), offset), suffix: text.slice(offset, offset + 80),
                    progress: text.slice(0, offset).trim().length / text.length};
            """)
        guard let data = try? await navigator.evaluateJavaScript(capture).get() as? [String: Any],
              let before = data["prefix"] as? String, let after = data["suffix"] as? String,
              let fraction = data["progress"] as? Double else { return (chapter.index, fallback, nil) }
        return (chapter.index, fraction, EPUBTextAnchor(before: before, after: after, progression: fraction))
    }

    private func restoreTextPosition(_ anchor: EPUBTextAnchor, chapter: BookChapter) async {
        guard let navigator else { return }
        let collect = script(for: chapter, body: """
            let text = "", node;
            while ((node = nodes.nextNode())) text += node.data;
            return text;
            """)
        guard let text = try? await navigator.evaluateJavaScript(collect).get() as? String, !text.isEmpty else { return }
        let offset = await Task.detached(priority: .userInitiated) { anchor.resolve(in: text) }.value
        guard !Task.isCancelled, currentChapter?.resourceUrl == chapter.resourceUrl else { return }
        // Scope Readium's text-quote lookup to the exact containing element.
        // Repeated paragraphs in the same document can otherwise jump to page one.
        let scroll = script(for: chapter, body: """
            let point = \(offset), node;
            while ((node = nodes.nextNode())) {
                if (point >= node.length) { point -= node.length; continue; }
                const root = node.parentElement;
                const path = [];
                for (let el = root; el && el !== document.body; el = el.parentElement) {
                    const slot = Array.prototype.indexOf.call(el.parentElement.children, el) + 1;
                    path.unshift("*:nth-child(" + slot + ")");
                }
                const prefix = document.createRange();
                prefix.selectNodeContents(root);
                prefix.setEnd(node, point);
                const index = prefix.toString().length;
                const full = root.textContent;
                return readium.scrollToLocator({
                    locations: {cssSelector: ["body", ...path].join(" > ")},
                    text: {before: full.slice(Math.max(index - 32, 0), index),
                           highlight: full.slice(index, index + 8), after: full.slice(index + 8, index + 40)}
                }, false);
            }
            return false;
            """)
        _ = try? await navigator.evaluateJavaScript(scroll).get()
    }

    func open(preferences: EPUBPreferences) async {
        guard navigator == nil, !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            guard let url = LocalBookService.resolveLocalFileURL(for: book.bookUrl),
                  let file = FileURL(url: url) else { throw LocalBookError.missingFile }
            let retriever = AssetRetriever(httpClient: httpClient)
            let opener = PublicationOpener(parser: DefaultPublicationParser(
                httpClient: httpClient, assetRetriever: retriever, pdfFactory: DefaultPDFDocumentFactory()
            ))
            let asset = try await retriever.retrieve(url: file).get()
            let publication = try await opener.open(asset: asset, allowUserInteraction: false).get()
            try Task.checkCancellation()
            var initialLocation: Locator?
            if returnAnchor == nil, restoresSavedLocation, initialIndex == book.durChapterIndex, let saved = book.readConfig?.epubLocation {
                initialLocation = try? Locator(jsonString: saved)
            }
            if initialLocation == nil, (initialIndex > 0 || !restoresSavedLocation),
               let chapter = chapters.first(where: { $0.index == initialIndex }), let link = link(for: chapter) {
                initialLocation = await publication.locate(link)
            }
            let controller = try EPUBNavigatorViewController(
                publication: publication, initialLocation: initialLocation,
                config: .init(preferences: preferences)
            )
            controller.delegate = self
            controller.view.accessibilityIdentifier = "reader.epub"
            // Route taps through the shared 3x3 tap-zone policy instead of
            // Readium's legacy didTapAt delegate callback, which runs ahead of
            // directional edge handling and toggled chrome on every edge tap.
            tapObserverToken = controller.addObserver(.activate { [weak self, weak controller] event in
                guard let self, let controller else { return false }
                return await self.handleTap(at: event.location, in: controller)
            })
            var entries: [TOCEntry] = []
            func append(_ links: [ReadiumShared.Link], depth: Int) {
                for link in links {
                    entries.append(.init(id: entries.count, link: link, depth: depth))
                    append(link.children, depth: depth + 1)
                }
            }
            let toc = (try? await publication.tableOfContents().get()) ?? []
            append(toc.isEmpty ? publication.readingOrder : toc, depth: 0)
            tableOfContents = entries
            navigator = controller
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func apply(_ preferences: EPUBPreferences) { navigator?.submitPreferences(preferences) }

    func go(to link: ReadiumShared.Link) async {
        guard let navigator else { return }
        guard let target = await navigator.publication.locate(link) else {
            errorMessage = "无法跳转到这段内容"
            return
        }
        await jump(to: target)
    }

    private func jump(to target: Locator, restoring: Bool = false) async {
        guard let navigator, !isJumping else { return }
        isJumping = true
        defer { isJumping = false }
        var origin: Locator?
        if !restoring, returnLocation == nil { origin = await navigator.firstVisibleElementLocator() ?? location }
        let changesResource = location?.href != target.href
        guard await navigator.go(to: target, options: .init(animated: changesResource)) else {
            errorMessage = "无法跳转到这段内容"
            return
        }
        if restoring { returnLocation = nil }
        else if let origin, returnLocation == nil { returnLocation = origin }
        // A cross-resource jump queues the spread load. Address the fragment again
        // on the now-current spread, where Readium waits for the actual navigation.
        if changesResource, !target.locations.fragments.isEmpty {
            _ = await navigator.go(to: target)
        }
    }

    func restoreReadingLocation() async {
        guard let returnLocation else { return }
        await jump(to: returnLocation, restoring: true)
    }

    func dismissReturnLocation() { returnLocation = nil }

    func go(to bookmark: Bookmark) async {
        if let json = bookmark.epubLocation, let locator = try? Locator(jsonString: json) {
            await jump(to: locator)
        } else if let index = bookmark.resolvedChapterIndex(in: chapters), let link = link(for: chapters[index]) {
            await go(to: link)
        }
    }

    func go(toProgress progress: Double) async {
        guard let navigator, let locator = await navigator.publication.locate(progression: progress) else { return }
        await jump(to: locator)
    }

    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        updateLocation(locator)
    }

    func navigator(_ navigator: Navigator, didJumpTo locator: Locator) {
        // A same-page TOC jump may never trigger locationDidChange.
        updateLocation(locator)
    }

    private func updateLocation(_ locator: Locator) {
        visibleChapterTask?.cancel()
        let path = Self.path(locator.href.string)
        let matches = chapters.filter { $0.resourceUrl == path }
        let exact = matches.first { chapter in
            chapter.startFragmentId.map(locator.locations.fragments.contains) == true
        }
        let previous = currentChapter.flatMap { $0.resourceUrl == path ? $0 : nil }
        let chapter = exact ?? previous ?? matches.first { $0.title == locator.title } ?? matches.first
        location = locator
        guard let chapter else { return }
        currentChapter = chapter
        onLocationChanged?(locator, chapter)
        if let anchor = returnAnchor, let requested = matches.first(where: { $0.index == initialIndex }) {
            returnAnchor = nil
            Task { [weak self] in await self?.restoreTextPosition(anchor, chapter: requested) }
        }

        // Readium's regular page updates carry the spine resource and progression.
        // Multiple text chapters can share that resource. Resolve the visible section
        // in the laid-out document, keeping an explicitly selected anchor on its page.
        guard exact == nil, matches.count > 1, let navigator else { return }
        visibleChapterTask = Task {
            guard let visible = await navigator.firstVisibleElementLocator(),
                  Self.path(visible.href.string) == path, let selector = visible.locations.cssSelector,
                  !Task.isCancelled else { return }
            let arguments = [matches.map(\.startFragmentId), [selector, chapter.startFragmentId]]
            guard let json = try? JSONEncoder().encode(arguments) else { return }
            let script = """
            (([ids, [selector, preferred]]) => {
                const first = document.querySelector(selector);
                if (!first) return -1;
                const anchor = id => id && (document.getElementById(id) || document.getElementsByName(id)[0]);
                const rect = anchor(preferred)?.getClientRects()[0];
                if (rect && rect.top >= -1 && rect.top < innerHeight && rect.left < innerWidth && rect.right > 0)
                    return ids.indexOf(preferred);
                for (let i = ids.length - 1; i >= 0; i--) {
                    const node = anchor(ids[i]);
                    if (node && (node === first || (node.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING)))
                        return i;
                }
                return 0;
            })(\(String(decoding: json, as: UTF8.self)))
            """
            guard let index = try? await navigator.evaluateJavaScript(script).get() as? Int,
                  !Task.isCancelled, matches.indices.contains(index), matches[index].index != chapter.index else { return }
            currentChapter = matches[index]
            onLocationChanged?(locator, matches[index])
        }
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        errorMessage = error.localizedDescription
    }

    @discardableResult
    func handleTap(at point: CGPoint, in navigator: EPUBNavigatorViewController) async -> Bool {
        if showsControls {
            showsControls = false
            return true
        }
        let action = ReaderTapZone.action(at: point, in: navigator.view.bounds, clickActions: clickActions)
        switch action {
        case 0:
            showsControls = true
            return true
        case 1:
            guard !navigator.presentation.scroll else { return false }
            _ = await goForward()
            return true
        case 2:
            guard !navigator.presentation.scroll else { return false }
            _ = await goBackward()
            return true
        case 3:
            return await goToAdjacentChapter(1)
        case 4:
            return await goToAdjacentChapter(-1)
        case 7, 10:
            onTapAction?(action)
            return true
        default:
            return false
        }
    }

    @discardableResult
    func goForward() async -> Bool {
        guard let navigator else { return false }
        return await navigator.goForward(options: .init(animated: animatedPageTurn))
    }

    @discardableResult
    func goBackward() async -> Bool {
        guard let navigator else { return false }
        return await navigator.goBackward(options: .init(animated: animatedPageTurn))
    }

    @discardableResult
    func goToAdjacentChapter(_ delta: Int) async -> Bool {
        guard let navigator else { return false }
        if let current = currentChapter,
           let position = chapters.firstIndex(where: { $0.index == current.index }) {
            let targetIndex = position + delta
            if chapters.indices.contains(targetIndex), let targetLink = link(for: chapters[targetIndex]) {
                await go(to: targetLink)
                return true
            }
        }
        let spine = navigator.publication.readingOrder
        if let currentHref = location?.href.string,
           let spineIndex = spine.firstIndex(where: { Self.path($0.href) == Self.path(currentHref) }) {
            let targetIndex = spineIndex + delta
            if spine.indices.contains(targetIndex) {
                await go(to: spine[targetIndex])
                return true
            }
        }
        return false
    }

    func clearError() { errorMessage = nil }

    private func link(for chapter: BookChapter) -> ReadiumShared.Link? {
        guard let path = chapter.resourceUrl else { return nil }
        var parts = URLComponents()
        parts.path = path
        parts.fragment = chapter.startFragmentId
        guard let href = parts.string, let url = AnyURL(string: href) else { return nil }
        return ReadiumShared.Link(href: url.string, mediaType: .xhtml, title: chapter.title)
    }

    static func path(_ href: String) -> String {
        (URLComponents(string: href)?.path ?? href).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

struct EPUBReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @StateObject private var model: EPUBReaderModel
    @StateObject private var hardwareInput = ReaderPageInput()
    @ObservedObject private var speech = ListeningSessionManager.shared.speech
    @AppStorage("readerHardwarePaging") private var hardwarePaging = true
    @AppStorage("readerVolumePaging") private var volumePaging = false
    @State private var readerVisible = false
    private var readingPalette = ReadingPalettePreference()
    @State private var showsTOC = false
    @State private var showsSettings = false
    @State private var showsBookmarks = false
    let onReadText: (Int, EPUBTextAnchor?, Bool) -> Void
    @State private var switchingToText = false
    @State private var textPositionTask: Task<Void, Never>?
    @State private var collapsedTOCEntries: Set<Int> = []
    @State private var sliderProgress = 0.0
    @State private var previewProgress: Double?
    @State private var saveTask: Task<Void, Never>?
    @AppStorage("enableReadRecord") private var enableReadRecord = true
    @AppStorage("epubFontScale") private var fontScale = 1.0
    @AppStorage("epubScroll") private var scroll = false
    @AppStorage("epubPublisherStyles") private var publisherStyles = true
    @AppStorage("epubTheme") private var theme = "reader"
    @AppStorage("epubAnimatedPageTurn") private var animatedPageTurn = true
    @AppStorage("epubPageMargins") private var pageMargins = 1.0
    @AppStorage("epubLineHeight") private var lineHeight = 1.5
    @AppStorage(EPUBReadingMode.preferenceKey) private var defaultEPUBMode = EPUBReadingMode.original.rawValue
    @AppStorage("clickActionTopLeft") private var clickActionTL = 2
    @AppStorage("clickActionTopCenter") private var clickActionTC = 2
    @AppStorage("clickActionTopRight") private var clickActionTR = 1
    @AppStorage("clickActionMiddleLeft") private var clickActionML = 2
    @AppStorage("clickActionMiddleRight") private var clickActionMR = 1
    @AppStorage("clickActionBottomLeft") private var clickActionBL = 2
    @AppStorage("clickActionBottomCenter") private var clickActionBC = 1
    @AppStorage("clickActionBottomRight") private var clickActionBR = 1

    private var clickActions: [Int] {
        [clickActionTL, clickActionTC, clickActionTR, clickActionML, 0, clickActionMR, clickActionBL, clickActionBC, clickActionBR]
            .map(ReaderTapZone.normalized)
    }

    init(book: Book, chapters: [BookChapter], initialIndex: Int, restoresSavedLocation: Bool,
         returnAnchor: EPUBTextAnchor? = nil, onReadText: @escaping (Int, EPUBTextAnchor?, Bool) -> Void) {
        self.onReadText = onReadText
        _model = StateObject(wrappedValue: EPUBReaderModel(book: book, chapters: chapters, initialIndex: initialIndex,
                                                         restoresSavedLocation: restoresSavedLocation, returnAnchor: returnAnchor))
    }

    private var resolvedReadiumTheme: ReadiumNavigator.Theme {
        switch theme {
        case "reader":
            let style = readingPalette.resolved.base
            if style.id == "night" { return .dark }
            if style.id == "preset2" { return .sepia }
            return .light
        case "sepia":
            return .sepia
        case "dark":
            return .dark
        case "light":
            return .light
        default:
            return colorScheme == .dark ? .dark : .light
        }
    }

    private var isDarkChrome: Bool {
        resolvedReadiumTheme == .dark
    }

    private var preferredChromeScheme: ColorScheme? {
        if theme == "system" || (theme == "reader" && readingPalette.linked) { return nil }
        return isDarkChrome ? .dark : .light
    }

    private var pageCanvasBackground: SwiftUI.Color {
        if theme == "reader", !publisherStyles {
            return SwiftUI.Color(uiColor: readingPalette.resolved.base.background)
        }
        switch resolvedReadiumTheme {
        case .dark:
            return SwiftUI.Color(uiColor: ReaderStylePreset.resolve("night").background)
        case .sepia:
            return SwiftUI.Color(red: 0.96, green: 0.93, blue: 0.86)
        default:
            return SwiftUI.Color(uiColor: theme == "reader" ? readingPalette.resolved.base.background : .systemBackground)
        }
    }

    private var preferences: EPUBPreferences {
        let activeTheme = resolvedReadiumTheme
        if theme == "reader", !publisherStyles {
            let preset = readingPalette.resolved
            return EPUBPreferences(
                backgroundColor: ReadiumNavigator.Color(uiColor: preset.base.background),
                fontSize: fontScale,
                lineHeight: lineHeight,
                pageMargins: pageMargins,
                publisherStyles: publisherStyles,
                scroll: scroll,
                textColor: ReadiumNavigator.Color(uiColor: preset.foreground),
                theme: activeTheme
            )
        }
        return EPUBPreferences(
            fontSize: fontScale,
            lineHeight: publisherStyles ? nil : lineHeight,
            pageMargins: pageMargins,
            publisherStyles: publisherStyles,
            scroll: scroll,
            theme: activeTheme
        )
    }

    private var acceptsPageInput: Bool {
        readerVisible && scenePhase == .active &&
            !showsTOC && !showsSettings && !showsBookmarks && model.errorMessage == nil &&
            !switchingToText && textPositionTask == nil && previewProgress == nil
    }

    private var hardwarePagingActive: Bool {
        hardwarePaging && acceptsPageInput
    }

    private func hardwareControls(for navigator: EPUBNavigatorViewController) -> some View {
        ZStack {
            ReaderHardwareInputView(
                input: hardwareInput, isActive: hardwarePagingActive,
                reversedHorizontal: navigator.presentation.readingProgression == .rtl
            )
            .frame(width: 1, height: 1)
            if volumePaging && acceptsPageInput && !speech.hasActivePlayback && !speech.awaitsContinuation {
                ReaderVolumeInput(input: hardwareInput)
                    .frame(width: 1, height: 1)
            }
        }
        .onAppear {
            hardwareInput.turn = { [weak model] direction in
                Task { @MainActor [weak model] in
                    guard let model else { return }
                    if direction > 0 { await model.goForward() }
                    else { await model.goBackward() }
                }
            }
            readerVisible = true
        }
        .onDisappear {
            readerVisible = false
            hardwareInput.turn = nil
        }
    }

    var body: some View {
        ZStack {
            pageCanvasBackground.ignoresSafeArea()
            Group {
                if let navigator = model.navigator {
                    // Keep the Readium viewport invariant whether overlay bars
                    // are shown or hidden so toggling chrome never repaginates
                    // or clips bottom lines.
                    EPUBNavigatorHost(navigator: navigator)
                        .ignoresSafeArea(edges: .horizontal)
                        .background { hardwareControls(for: navigator) }
                } else if let error = model.errorMessage {
                    VStack(spacing: 16) {
                        Text("无法打开 EPUB").font(.headline)
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Button("重试") { Task { await model.open(preferences: preferences) } }
                        Button("返回书架") { dismiss() }
                    }.padding()
                } else {
                    ProgressView("正在打开 EPUB…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.showsControls {
                Color.black
                    .opacity(isDarkChrome ? 0.08 : 0.03)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { model.showsControls = false }
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .top) {
            if model.showsControls {
                topBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .bottom) {
            VStack(alignment: .trailing, spacing: 4) {
                if model.returnLocation != nil {
                    HStack {
                        Button("回到跳转前的位置") { Task { await model.restoreReadingLocation() } }
                        Button { model.dismissReturnLocation() } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("关闭返回提示")
                    }.font(.footnote).padding(10).background(.regularMaterial, in: Capsule()).padding(.horizontal)
                }
                if model.showsControls, model.navigator != nil {
                    bottomBar.transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.showsControls)
        .preferredColorScheme(preferredChromeScheme)
        .navigationBarHidden(true)
        .readingTabBarHidden()
        .task {
            model.clickActions = clickActions
            model.animatedPageTurn = animatedPageTurn
            model.onTapAction = handleTapAction
            model.onLocationChanged = { locator, chapter in
                if let progress = locator.locations.totalProgression { sliderProgress = progress }
                saveTask?.cancel()
                saveTask = Task {
                    do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                    await library.updateProgress(for: model.book, chapter: chapter, epubLocation: try? locator.jsonString())
                }
            }
            updateReadingActivity(active: scenePhase == .active)
            if model.navigator == nil { await model.open(preferences: preferences) }
        }
        .onChange(of: preferences) { model.apply($0) }
        .onChange(of: clickActions) { model.clickActions = $0 }
        .onChange(of: animatedPageTurn) { model.animatedPageTurn = $0 }
        .onChange(of: enableReadRecord) { _ in updateReadingActivity(active: scenePhase == .active) }
        .onChange(of: scenePhase) { phase in
            if phase != .active { saveProgress() }
            updateReadingActivity(active: phase == .active)
        }
        .onDisappear {
            textPositionTask?.cancel()
            textPositionTask = nil
            guard !showsTOC else { return }
            model.onLocationChanged = nil
            if !switchingToText {
                saveProgress()
                updateReadingActivity(active: false)
            }
        }
        .fullScreenCover(isPresented: $showsTOC) { tocSheet }
        .sheet(isPresented: $showsSettings) { settingsSheet }
        .sheet(isPresented: $showsBookmarks) { bookmarksSheet }
        .alert("EPUB 阅读", isPresented: Binding(get: { model.navigator != nil && model.errorMessage != nil }, set: { if !$0 { model.clearError() } })) {
            Button("好") { model.clearError() }
        } message: { Text(model.errorMessage ?? "") }
    }

    private func updateReadingActivity(active: Bool) {
        model.onChapterWillChange = nil
        if !enableReadRecord {
            activity.cancelReading(model.book)
        } else if active {
            activity.beginReading(model.book)
            model.onChapterWillChange = { [activity, book = model.book] chapter in
                Task { [now = Date()] in
                    await activity.checkpoint(book, chapterIndex: chapter.index, chapterTitle: chapter.title, now: now)
                }
            }
        } else {
            Task { [activity, book = model.book, chapter = model.currentChapter, now = Date()] in
                await activity.endReading(book, chapterIndex: chapter?.index, chapterTitle: chapter?.title, now: now)
            }
        }
    }

    private func addCurrentBookmark() {
        guard let locator = model.location, let chapter = model.currentChapter else { return }
        Task {
            await activity.addBookmark(book: model.book, chapter: chapter, position: 0,
                                       content: locator.text.highlight ?? chapter.title, epubLocation: try? locator.jsonString())
        }
    }

    private func handleTapAction(_ action: Int) {
        switch action {
        case 7:
            addCurrentBookmark()
        case 10:
            model.showsControls = false
            showsTOC = true
        default:
            break
        }
    }

    private func switchToTextMode(autoStartSpeech: Bool) {
        guard !switchingToText, textPositionTask == nil else { return }
        textPositionTask = Task {
            let position = await model.textReaderPosition()
            guard !Task.isCancelled else { return }
            switchingToText = true
            if let chapter = model.currentChapter { model.onChapterWillChange?(chapter) }
            model.onChapterWillChange = nil
            model.onLocationChanged = nil
            saveTask?.cancel()
            onReadText(position.index, position.anchor ?? position.progression.map { EPUBTextAnchor(progression: $0) }, autoStartSpeech)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            ReaderChromeCircleButton(
                icon: "chevron.backward",
                label: "返回书架",
                isNight: isDarkChrome,
                isEInk: false
            ) {
                saveProgress()
                dismiss()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.book.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(model.currentChapter?.title ?? model.location?.title ?? "EPUB")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                Button("添加书签", systemImage: "bookmark") {
                    addCurrentBookmark()
                }
                Button("我的书签", systemImage: "bookmark.fill") { showsBookmarks = true }
                Button(EPUBReadingMode.text.title, systemImage: "doc.plaintext") {
                    switchToTextMode(autoStartSpeech: false)
                }
                Button("从当前位置听书", systemImage: "headphones") {
                    switchToTextMode(autoStartSpeech: true)
                }
            } label: {
                ReaderChromeCircleIcon(
                    systemName: "ellipsis",
                    isNight: isDarkChrome,
                    isEInk: false,
                    iconSize: 15
                )
            }
            .buttonStyle(ReaderTactileButtonStyle())
            .accessibilityLabel("EPUB 更多")
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .background {
            ReaderFrostedChromeBackground(isNight: isDarkChrome, isEInk: false)
                .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(ReaderChromePalette.hairline).frame(height: 0.5)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(model.currentChapter?.title ?? "阅读进度")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(Int(((previewProgress ?? sliderProgress) * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(isDarkChrome ? 0.10 : 0.06), in: Capsule())
                }
                .padding(.horizontal, 2)

                HStack(spacing: 8) {
                    ReaderChromeCircleButton(
                        icon: "chevron.left",
                        label: "上一页",
                        isNight: isDarkChrome,
                        isEInk: false,
                        diameter: 34,
                        iconSize: 13
                    ) {
                        Task { await model.goBackward() }
                    }
                    ReaderSeekSlider(value: sliderProgress, range: 0...1, preview: $previewProgress, label: "阅读进度") { target in
                        sliderProgress = target
                        Task { await model.go(toProgress: target) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
                    ReaderChromeCircleButton(
                        icon: "chevron.right",
                        label: "下一页",
                        isNight: isDarkChrome,
                        isEInk: false,
                        diameter: 34,
                        iconSize: 13
                    ) {
                        Task { await model.goForward() }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            ReaderStyleDivider(inset: 16)

            HStack(spacing: 0) {
                epubToolbarButton("list.bullet", "目录") { showsTOC = true }
                epubToolbarButton("headphones", "听书") { switchToTextMode(autoStartSpeech: true) }
                epubToolbarButton("textformat.size", "排版") { showsSettings = true }
                epubToolbarButton("bookmark", "书签") { showsBookmarks = true }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: 560)
        .background {
            ReaderFrostedChromeBackground(isNight: isDarkChrome, isEInk: false, cornerRadius: 26)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    private func epubToolbarButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.9))
                    .frame(height: 28)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(ReaderTactileButtonStyle())
        .accessibilityLabel(title)
    }

    private var tocSheet: some View {
        ReadingNavigationStack {
            List(model.visibleTableOfContents(collapsing: collapsedTOCEntries)) { entry in
                let title = entry.link.title ?? "未命名章节"
                let collapsed = collapsedTOCEntries.contains(entry.id)
                let hasChildren = !entry.link.children.isEmpty
                HStack(spacing: 4) {
                    Button {
                        let href = entry.link.href.trimmingCharacters(in: .whitespacesAndNewlines)
                        if hasChildren && (href.isEmpty || href == "#") {
                            toggleTOCEntry(entry.id)
                        } else {
                            showsTOC = false
                            Task { await model.go(to: entry.link) }
                        }
                    } label: {
                        Text(title)
                            .fontWeight(hasChildren ? .semibold : .regular)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    if hasChildren {
                        Button {
                            toggleTOCEntry(entry.id)
                        } label: {
                            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("\(collapsed ? "展开" : "折叠")\(title)")
                    }
                }
                .buttonStyle(.borderless)
                .padding(.leading, CGFloat(min(entry.depth, 8)) * 16)
            }
            .navigationTitle("目录").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showsTOC = false } } }
        }
    }

    private func toggleTOCEntry(_ id: Int) {
        if !collapsedTOCEntries.insert(id).inserted { collapsedTOCEntries.remove(id) }
    }

    private var settingsSheet: some View {
        ReadingNavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    ReaderStyleCard(title: "字号与间距", detail: "\(Int((fontScale * 100).rounded()))%") {
                        ReaderStyleValueSlider(title: "缩放比例", value: $fontScale, range: 0.7...2.0, step: 0.1) {
                            "\(Int(($0 * 100).rounded()))%"
                        }

                        ReaderStyleDivider()

                        ReaderStyleValueSlider(title: "页边距", value: $pageMargins, range: 0.5...2.0, step: 0.1) {
                            String(format: "%.1fx", $0)
                        }

                        if !publisherStyles {
                            ReaderStyleDivider()

                            ReaderStyleValueSlider(title: "行距", value: $lineHeight, range: 1.0...2.2, step: 0.1) {
                                String(format: "%.1f", $0)
                            }
                        }
                    }

                    ReaderStyleCard(title: "背景主题") {
                        HStack {
                            Spacer(minLength: 0)
                            ReaderStyleSegmentedPill(
                                options: [
                                    .init(value: "reader", title: "跟随阅读"),
                                    .init(value: "system", title: "系统"),
                                    .init(value: "light", title: "白色"),
                                    .init(value: "sepia", title: "纸色"),
                                    .init(value: "dark", title: "夜间")
                                ],
                                selectedValue: theme
                            ) { theme = $0 }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                    }

                    ReaderStyleCard(title: "翻页与点击") {
                        HStack(spacing: 12) {
                            ReaderStyleIconBadge(systemName: "arrow.up.and.down")
                            Text("滚动阅读").font(.system(size: 14, weight: .medium))
                            Spacer(minLength: 8)
                            Toggle("滚动阅读", isOn: $scroll).labelsHidden()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)

                        if !scroll {
                            ReaderStyleDivider()

                            HStack(spacing: 12) {
                                ReaderStyleIconBadge(systemName: {
                                    if #available(iOS 17.0, *) { return "book.pages" }
                                    return "book"
                                }())
                                Text("翻页动画").font(.system(size: 14, weight: .medium))
                                Spacer(minLength: 8)
                                Toggle("翻页动画", isOn: $animatedPageTurn).labelsHidden()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                        }

                        ReaderStyleDivider()

                        NavigationLink {
                            ReaderClickActionsGrid(choices: ReaderTapZone.epubChoices)
                                .navigationTitle("点击区域设置")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            HStack(spacing: 12) {
                                ReaderStyleIconBadge(systemName: "square.grid.3x3")
                                Text("点击区域设置")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        ReaderStyleDivider()

                        HStack(spacing: 12) {
                            ReaderStyleIconBadge(systemName: "keyboard")
                            Text("外设翻页").font(.system(size: 14, weight: .medium))
                            Spacer(minLength: 8)
                            Toggle("外设翻页", isOn: $hardwarePaging).labelsHidden()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)

                        ReaderStyleDivider()

                        HStack(spacing: 12) {
                            ReaderStyleIconBadge(systemName: "speaker.wave.2")
                            Text("音量键翻页").font(.system(size: 14, weight: .medium))
                            Spacer(minLength: 8)
                            Toggle("音量键翻页", isOn: $volumePaging).labelsHidden()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }

                    ReaderStyleCard(title: "阅读方式") {
                        HStack(spacing: 12) {
                            ReaderStyleIconBadge(systemName: "doc.richtext")
                            Text("使用原书排版").font(.system(size: 14, weight: .medium))
                            Spacer(minLength: 8)
                            Toggle("使用原书排版", isOn: $publisherStyles).labelsHidden()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)

                        ReaderStyleDivider()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("EPUB 默认打开方式")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                            HStack {
                                Spacer(minLength: 0)
                                ReaderStyleSegmentedPill(
                                    options: EPUBReadingMode.allCases.map { .init(value: $0.rawValue, title: $0.title) },
                                    selectedValue: defaultEPUBMode
                                ) { defaultEPUBMode = $0 }
                                Spacer(minLength: 0)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        ReaderStyleDivider()

                        Button {
                            showsSettings = false
                            switchToTextMode(autoStartSpeech: false)
                        } label: {
                            HStack(spacing: 12) {
                                ReaderStyleIconBadge(systemName: "doc.plaintext")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("切换到文字阅读模式")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.primary)
                                    Text("可使用覆盖、滑动、仿真等全部翻页与排版选项")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(ReaderChromePalette.sheetBackground(isEInk: false).ignoresSafeArea())
            .navigationTitle("EPUB 排版")
            .navigationBarTitleDisplayMode(.inline)
            .readerStyleNavigationBar(isEInk: false)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        showsSettings = false
                    } label: {
                        Text("完成").font(.system(size: 15, weight: .semibold))
                    }
                }
            }
        }
        .readingPresentationDetents([.medium, .large])
        .readingPresentationDragIndicator()
        .readerSheetAllowsInlineScrolling()
    }

    private var bookmarksSheet: some View {
        ReadingNavigationStack {
            List {
                if activity.bookmarks(for: model.book).isEmpty { Text("还没有书签").foregroundStyle(.secondary) }
                ForEach(activity.bookmarks(for: model.book)) { bookmark in
                    Button {
                        showsBookmarks = false
                        Task { await model.go(to: bookmark) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bookmark.chapterName)
                            Text(bookmark.bookText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .swipeActions { Button("删除", role: .destructive) { Task { await activity.removeBookmark(bookmark) } } }
                }
            }
            .navigationTitle("书签").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showsBookmarks = false } } }
        }
    }

    private func saveProgress() {
        saveTask?.cancel()
        guard let locator = model.location, let chapter = model.currentChapter else { return }
        Task { await library.updateProgress(for: model.book, chapter: chapter, epubLocation: try? locator.jsonString()) }
    }
}

private struct EPUBNavigatorHost: UIViewControllerRepresentable {
    let navigator: EPUBNavigatorViewController
    func makeUIViewController(context: Context) -> EPUBNavigatorViewController { navigator }
    func updateUIViewController(_ controller: EPUBNavigatorViewController, context: Context) {}
}
