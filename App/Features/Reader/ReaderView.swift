@preconcurrency import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ReaderView: View {
    @AppStorage(EPUBReadingMode.preferenceKey) private var defaultEPUBMode = EPUBReadingMode.original
    @AppStorage(ChineseConverterMode.preferenceKey) private var chineseConverterType = ChineseConverterMode.off
    @State private var sessionEPUBMode: EPUBReadingMode?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var library: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @EnvironmentObject private var activity: ReadingActivityModel
    @StateObject private var model: ReaderViewModel
    private var onFinish: (@MainActor (ReaderViewModel) -> Void)?
    private var book: Book { model.book }
    private final class SourceSwitchRequest: Identifiable {
        let id = UUID()
        let book: Book
        let generation: Int
        let suggestion: AvailableBookSource?

        init(book: Book, generation: Int, suggestion: AvailableBookSource?) {
            self.book = book
            self.generation = generation
            self.suggestion = suggestion
        }
    }
    @State private var sourceSwitchBook: SourceSwitchRequest?
    @AppStorage("readerFindReadableChapter") private var findsReadableChapter = true
    @AppStorage("readerAutoRecoverSource") private var autoRecoverSource = true
    @ObservedObject private var speech = ListeningSessionManager.shared.speech
    @ObservedObject private var listeningManager = ListeningSessionManager.shared
    @State private var followTracker = ListeningFollowTracker()
    @StateObject private var cast = ReaderCast()

    private var isListeningCurrentBook: Bool {
        speech.hasActivePlayback && listeningManager.isTracking(bookURL: book.bookUrl)
    }
    @State private var castLoad: Task<Void, Never>?
    @State private var castEdit: (offset: Int, resume: Bool, generation: Int)?
    private enum ReaderSheet: String, Identifiable {
        case cast
        case bookmarks, autoRead, appearance, search, settings, clickActions, editor, purification, aiPurify, cloudProgress
        var id: Self { self }
    }

    private enum PendingSheetTransition {
        case sheet(ReaderSheet)
        case tableOfContents
        case readerMenu
    }

    @State private var activeSheet: ReaderSheet?
    private struct SelectionSheet: Identifiable {
        enum Kind { case note, purify, quote, dictionary, search }
        let id: Kind
        let selection: ReaderTextSelection
    }
    @AppStorage("readerTextSelection") private var readerTextSelection = true
    @State private var textSelection: ReaderTextSelection?
    @State private var selectionSheet: SelectionSheet?
    @State private var selectionNotice: String?
    @State private var pendingSheetTransition: PendingSheetTransition?
    @State private var showsTableOfContents = false
    @State private var readerSessionActive = false
    private var palette = ReadingPalettePreference()
    @AppStorage("readerVolumePaging") private var volumePaging = false
    @AppStorage("readerHardwarePaging") private var hardwarePaging = true
    @AppStorage(ComicReadingMode.preferenceKey) private var comicModePreference = ComicReadingMode.vertical.rawValue
    @AppStorage("comicAutoScrollSpeed") private var comicAutoScrollSpeed = 8.0
    @State private var comicAutoPaging = false
    private var comicMode: ComicReadingMode { ComicReadingMode(rawPreference: comicModePreference) }
    @StateObject private var hardwareInput = ReaderPageInput()
    @StateObject private var inlineImages = ReaderMediaLibrary()
    @StateObject private var interaction = SourceInteractionSession()
    @State private var cardAction: Task<Void, Never>?
    @State private var chapterCommentsTarget: ReaderChapterCommentsTarget?
    @State private var illustrationChapter: BookChapter?
    @State private var isAutoReading = false
    @State private var showsReaderMenu = false
    @State private var followsSystemBrightness = true
    @State private var readerBrightness = 0.5
    @State private var brightnessBeforeReading = 0.5
    @State private var tocDescending = false
    @State private var collapsedEPUBEntries: Set<Int> = []
    @State private var editedChapter: BookChapter?
    @State private var editedContent = ""
    @State private var contentEditError: String?
    @State private var isSavingContent = false
    @State private var readerSettingSaveError: String?
    @State private var backgroundError: String?
    @State private var showsBackgroundPicker = false
    @State private var backgroundPickerTarget: ReaderBackgroundTarget?
    @State private var isInstallingFont = false
    @State private var fontError: String?
    @State private var readerJumpPosition: Int?
    @State private var pendingHighlightJump: Bookmark?
    @AppStorage("webdavReadingProgress") private var syncReadingProgress = false
    @StateObject private var cloud = ReaderProgressSync()
    @State private var cloudLifecycle = ReaderProgressSyncLifecycle()
    @State private var checkedCloudBook: String?
    @State private var returnPoint: (chapter: BookChapter, position: Int)?
    @State private var contentSearchQuery = ""
    @State private var readerPosition = 0
    @State private var readerPageRanges: [NSRange] = []
    @AppStorage("readerPageLayoutMode") private var pageLayoutMode = ReaderPageLayoutMode.automatic
    @State private var readerViewport = ReaderViewport(size: .zero, gap: nil)
    @State private var speechPageRanges: [NSRange] = []
    @State private var speechPageIndex = 0
    @State private var pendingPageSpeechPosition: Int?
    @State private var currentPage = 1
    @State private var totalPages = 1
    @State private var readerRenderRevision = 0
    @State private var isWaitingForNextChapter = false
    @State private var isWaitingForPreviousChapter = false
    @State private var httpTTSEngines: [HttpTTS] = []
    @State private var hasLoadedSpeechEngines = false
    @ObservedObject private var voiceBanks = VoiceBankLibrary.shared
    @State private var offlineInstallation = OfflineSpeechSynthesizer.InstallationState.checking
    @State private var startsSpeechFromEPUB = false
    @State private var speechChapterLoad: (generation: Int, task: Task<Void, Never>)?
    @State private var pendingEPUBAnchor: EPUBTextAnchor?
    @State private var originalLayoutAnchor: EPUBTextAnchor?
    @State private var progressSaveTask: Task<Void, Never>?
    @State private var progressSaveGeneration = 0
    @State private var speechStartGeneration = 0
    @State private var speechStartPoint: (segment: Int, position: Int)?
    @State private var speechChaptersRemaining = 0
    @State private var attachedSpeechEngineKind: ListeningSessionManager.BackgroundContinuationConfig.EngineKind?
    @State private var isSavingBookmark = false
    @State private var bookmarksToRemove: [Bookmark]?
    @State private var expandsTitleStyle = false
    @State private var expandsPageMargins = false
    @State private var expandsHeaderFooter = false
    @ScaledMetric(relativeTo: .body) private var toolbarIconSize = 21
    @AppStorage("textSize") private var fontSize = 20.0
    @AppStorage("letterSpacing") private var letterSpacing = 0.1
    @AppStorage("lineSpacingExtra") private var lineSpacing = 12.0
    @AppStorage("paragraphSpacing") private var paragraphSpacing = 2.0
    @AppStorage("paragraphIndent") private var paragraphIndent = "　　"
    @AppStorage("paddingLeft") private var paddingLeft = 16.0
    @AppStorage("paddingRight") private var paddingRight = 16.0
    @AppStorage("paddingTop") private var paddingTop = 6.0
    @AppStorage("paddingBottom") private var paddingBottom = 6.0
    @AppStorage("textBold") private var fontWeight = 0
    @AppStorage("textFont") private var fontPath = ""
    @AppStorage("readerFontRevision") private var fontRevision = 0
    @AppStorage("titleMode") private var titleMode = 0
    @AppStorage("titleSize") private var titleSize = 0.0
    @AppStorage("titleTopSpacing") private var titleTopSpacing = 0.0
    @AppStorage("titleBottomSpacing") private var titleBottomSpacing = ReaderTypography.defaultTitleBottomSpacing
    @AppStorage("underlineMode") private var underlineMode = 0
    @AppStorage("headerPaddingBottom") private var headerPaddingBottom = 0.0
    @AppStorage("headerPaddingLeft") private var headerPaddingLeft = 16.0
    @AppStorage("headerPaddingRight") private var headerPaddingRight = 16.0
    @AppStorage("headerPaddingTop") private var headerPaddingTop = 0.0
    @AppStorage("footerPaddingBottom") private var footerPaddingBottom = 6.0
    @AppStorage("footerPaddingLeft") private var footerPaddingLeft = 16.0
    @AppStorage("footerPaddingRight") private var footerPaddingRight = 16.0
    @AppStorage("footerPaddingTop") private var footerPaddingTop = 6.0
    @AppStorage("showHeaderLine") private var showHeaderLine = false
    @AppStorage("showFooterLine") private var showFooterLine = true
    @AppStorage("tipHeaderLeft") private var tipHeaderLeft = 2
    @AppStorage("tipHeaderMiddle") private var tipHeaderMiddle = 0
    @AppStorage("tipHeaderRight") private var tipHeaderRight = 3
    @AppStorage("tipFooterLeft") private var tipFooterLeft = 1
    @AppStorage("tipFooterMiddle") private var tipFooterMiddle = 0
    @AppStorage("tipFooterRight") private var tipFooterRight = 6
    @AppStorage("headerMode") private var headerMode = 0
    @AppStorage("footerMode") private var footerMode = 0
    @AppStorage("autoReadSpeed") private var autoReadSpeed = 10
    @AppStorage("ttsFollowSys") private var ttsFollowSystem = true
    @AppStorage("ttsSpeechRate") private var ttsSpeechRate = 5
    @AppStorage("appTtsEngine") private var appTTSEngine = ""
    @AppStorage("edgeTtsVoice") private var edgeSpeechVoice = EdgeSpeechVoice.xiaoxiao
    @AppStorage("systemTtsVoice") private var systemTTSVoice = ""
    @AppStorage("readAloudByPage") private var readAloudByPage = false
    @AppStorage("streamReadAloudAudio") private var streamReadAloudAudio = true
    @AppStorage("readAloudWakeLock") private var readAloudWakeLock = false
    @AppStorage("ignoreAudioFocus") private var ignoreAudioFocus = false
    @AppStorage("pauseReadAloudWhilePhoneCalls") private var pauseReadAloudWhilePhoneCalls = false
    @AppStorage("ttsResumeAfterInterruption") private var ttsResumeAfterInterruption = true
    @AppStorage("mediaButtonPerNext") private var mediaButtonPerNext = false
    @AppStorage("ttsTimer") private var ttsTimer = 0
    @AppStorage("ttsChapterTimer") private var ttsChapterTimer = 0
    @AppStorage("readerFullJustify") private var fullJustify = true
    @AppStorage("readerKeepScreenOn") private var keepScreenOn = false
    @AppStorage("readerHideHomeIndicator") private var hideHomeIndicator = false
    @AppStorage("readerHideStatusBar") private var hideStatusBar = false
    @AppStorage("readerShowBrightness") private var showBrightness = true
    @AppStorage("readerBrightness") private var storedReaderBrightness = 0.0
    @AppStorage("themeMode") private var themeMode = "0"
    @AppStorage("enableReadRecord") private var enableReadRecord = true
    @State private var pageAnimation: Int
    @AppStorage("screenOrientation") private var screenOrientation = "0"
    @AppStorage("clickActionTopLeft") private var clickActionTL = 2
    @AppStorage("clickActionTopCenter") private var clickActionTC = 2
    @AppStorage("clickActionTopRight") private var clickActionTR = 1
    @AppStorage("clickActionMiddleLeft") private var clickActionML = 2
    @AppStorage("clickActionMiddleRight") private var clickActionMR = 1
    @AppStorage("clickActionBottomLeft") private var clickActionBL = 2
    @AppStorage("clickActionBottomCenter") private var clickActionBC = 1
    @AppStorage("clickActionBottomRight") private var clickActionBR = 1


    init(prepared model: ReaderViewModel, onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        self.onFinish = onFinish
        _pageAnimation = State(initialValue: model.book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        _readerPosition = State(initialValue: min(model.requestedPosition, max(0, model.content.utf16.count - 1)))
        _model = StateObject(wrappedValue: model)
    }

    init(book: Book, chapters: [BookChapter], initialIndex: Int, source: BookSource,
         onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        self.onFinish = onFinish
        _pageAnimation = State(initialValue: book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        _model = StateObject(wrappedValue: ReaderViewModel(
            book: book,
            chapters: chapters,
            initialIndex: initialIndex,
            source: source
        ))
    }

    init(textSearchBook book: Book, chapters: [BookChapter]) {
        self.init(book: book, chapters: chapters, initialIndex: book.durChapterIndex)
        _sessionEPUBMode = State(initialValue: .text)
    }

    init(highlight: Bookmark, book: Book, chapters: [BookChapter], source: BookSource?) {
        if let source, book.origin != "local" {
            self.init(book: book, chapters: chapters, initialIndex: book.durChapterIndex, source: source)
        } else {
            self.init(textSearchBook: book, chapters: chapters)
        }
        _pendingHighlightJump = State(initialValue: highlight)
    }

    init(book: Book, chapters: [BookChapter], initialIndex: Int) {
        _pageAnimation = State(initialValue: book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        _model = StateObject(wrappedValue: ReaderViewModel(
            book: book,
            chapters: chapters,
            initialIndex: initialIndex
        ))
    }

    init(demoBook book: Book, chapters: [BookChapter], initialIndex: Int, content: String,
         onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        self.onFinish = onFinish
        var readerChapters = chapters
        var readerInitialIndex = initialIndex
        var readerContent = content
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uiScrollRegression") {
            readerChapters = (0..<80).map {
                BookChapter(url: "demo://scroll/\($0)", title: "第\($0 + 1)章 · 连续阅读", bookUrl: book.bookUrl, index: $0)
            }
            readerInitialIndex = 20
            if arguments.contains("-uiLayoutRegression") { readerContent = String(repeating: content + "\n", count: 12) }
            if arguments.contains("-uiShortChapters") {
                readerContent = ProcessInfo.processInfo.environment["LEGADO_TEST_CHAPTER"] ?? "短章正文，继续向下可以自然读到下一章。"
            }
        }
        #endif
        _pageAnimation = State(initialValue: book.readConfig?.pageAnim.flatMap { $0 >= 0 ? $0 : nil }
            ?? Self.globalPageAnimation())
        #if DEBUG
        if arguments.contains("-uiComicRegression") {
            let base = ProcessInfo.processInfo.environment["COMIC_TEST_BASE_URL"] ?? "http://127.0.0.1:18089"
            var source = BookSource(bookSourceUrl: base, bookSourceName: "漫画回归测试")
            source.bookSourceType = 2
            source.header = "{\"X-Comic-Test\":\"fixture\"}"
            var rules = ContentRule()
            rules.content = ".page@html"
            rules.imageStyle = "FULL"
            source.ruleContent = rules
            let session = UUID().uuidString
            let chapters = (0..<3).map {
                BookChapter(url: "\(base)/chapter/\($0)?session=\(session)", title: "第\($0 + 1)话 · 漫画测试", bookUrl: book.bookUrl, index: $0)
            }
            _model = StateObject(wrappedValue: ReaderViewModel(book: book, chapters: chapters,
                initialIndex: 0, source: source, cache: ChapterContentCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(session))))
            return
        }
        if arguments.contains("-uiReaderFailure") {
            _model = StateObject(wrappedValue: ReaderViewModel(
                book: book, chapters: readerChapters, initialIndex: readerInitialIndex,
                source: BookSource(bookSourceUrl: "https://reader-failure.invalid", bookSourceName: "正文失败测试源"),
                service: ReaderFailureTestLoader()
            ))
            return
        }
        #endif
        _model = StateObject(wrappedValue: ReaderViewModel(
            demoBook: book,
            chapters: readerChapters,
            initialIndex: readerInitialIndex,
            content: readerContent
        ))
    }


    private var isLocalEPUB: Bool {
        book.origin == "local" && URL(string: book.bookUrl)?.pathExtension.lowercased() == "epub"
    }

    var body: some View {
        if model.isAudioBook {
            ReaderAudioView(model: model, library: library, activity: activity, onFinish: onFinish)
        } else if isLocalEPUB, (sessionEPUBMode ?? defaultEPUBMode) == .original {
            EPUBReaderView(book: book, chapters: model.chapters, initialIndex: model.currentIndex,
                           restoresSavedLocation: sessionEPUBMode == nil, returnAnchor: originalLayoutAnchor) { chapterIndex, anchor, autoStartSpeech in
                originalLayoutAnchor = nil
                pendingEPUBAnchor = anchor
                startsSpeechFromEPUB = autoStartSpeech
                if autoStartSpeech { speechChaptersRemaining = ttsChapterTimer }
                model.select(index: chapterIndex)
                sessionEPUBMode = .text
            }
        } else {
            textReaderBody
        }
    }

    private var textReaderBody: some View {
        readerStagedModals
            .overlay(alignment: .bottomTrailing) {
                if let point = returnPoint, !showsReaderMenu, textSelection == nil {
                    HStack(spacing: 6) {
                        Button {
                            let urlMatch = model.chapters.firstIndex { $0.url == point.chapter.url && !$0.isVolume }
                            var original = BookProgress(book: book)
                            original.durChapterIndex = point.chapter.index
                            original.durChapterTitle = point.chapter.title
                            let index = urlMatch ?? original.destination(in: model.chapters)?.index
                            returnPoint = nil
                            if let index { navigate(to: index, position: point.position, remembering: false) }
                            else { readerSettingSaveError = "目录已变化，找不到跳转前的章节。" }
                        } label: {
                            let title = ChineseScriptConverter().convert(point.chapter.title, mode: chineseConverterType)
                            Label("回到\(title)", systemImage: "arrow.uturn.backward").lineLimit(1)
                        }
                        .accessibilityIdentifier("reader.returnToPosition")
                        Button { returnPoint = nil } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("关闭返回提示")
                    }
                    .font(.footnote).padding(10).background(.regularMaterial, in: Capsule()).padding()
                }
            }
            .overlay(alignment: .top) {
                if usesCloudProgress, cloud.conflict != nil, activeSheet == nil, !showsReaderMenu, textSelection == nil {
                    Button("查看云端阅读位置") { activeSheet = .cloudProgress }
                        .font(.footnote).padding(10).background(.regularMaterial, in: Capsule())
                }
            }
            .background { readerLoadingTasks.readerStageBoundary() }
            .background { readerObservers.readerStageBoundary() }
            .background { readerHardwareOverlay }
            .sourceInteraction(interaction, source: model.imageSource)
            .task(id: MediaWindow(source: model.imageSource.id, book: book.id, chapters: mediaChapters)) {
                guard !model.isOfflineCopy else { return }
                await inlineImages.prepare(mediaChapters, directory: model.chapters, book: model.book, source: model.imageSource)
            }
            .onDisappear { cardAction?.cancel() }
            .readerStageBoundary()
    }

    private var readerStagedCanvas: some View {
        readerCanvas
            .readerStageBoundary()
            .modifier(ReaderSystemChromeStage(
                colorScheme: palette.linked ? nil : (isNightChrome ? .dark : .light),
                hidesStatusBar: hideStatusBar,
                hidesHomeIndicator: hideHomeIndicator
            ))
    }

    private var readerStagedChrome: some View {
        readerStagedCanvas
            .onAppear(perform: beginReaderSessionIfNeeded)
            .onDisappear(perform: endReaderSessionIfNeeded)
            .readerStageBoundary()
    }

    private var readerStagedModals: some View {
        readerStagedChrome
            .sheet(item: $activeSheet, onDismiss: performPendingSheetTransition) { sheet in
                readerSheetContent(for: sheet)
            }
            .sheet(item: $selectionSheet, content: selectionSheetContent)
            .fullScreenCover(isPresented: $showsTableOfContents) { tableOfContents }
            .sheet(item: $chapterCommentsTarget) { target in
                ReaderChapterCommentsView(target: target)
                    .id(target.id)
            }
            .sheet(item: $illustrationChapter) { chapter in
                EPUBIllustrationsView(book: book, chapter: chapter)
            }
            .sheet(item: $sourceSwitchBook) { currentBook in
                readerSourceSwitchSheet(for: currentBook)
            }
            .readerStageBoundary()
            .alert("移除本页的 \(bookmarksToRemove?.count ?? 0) 个书签？", isPresented: Binding(
                get: { bookmarksToRemove != nil },
                set: { if !$0 { bookmarksToRemove = nil } }
            ), presenting: bookmarksToRemove) { bookmarks in
                Button("移除这些书签", role: .destructive) { removeBookmarks(bookmarks) }
                Button("取消", role: .cancel) {}
            }
            .alert("朗读失败", isPresented: Binding(
                get: {
                    speech.errorMessage != nil && activeSheet == nil && selectionSheet == nil && !showsTableOfContents &&
                        chapterCommentsTarget == nil && illustrationChapter == nil && sourceSwitchBook == nil &&
                        bookmarksToRemove == nil
                },
                set: { if !$0 { speech.clearError() } }
            ), presenting: speech.errorMessage) { _ in
                Button("好", role: .cancel) {}
            } message: { error in
                Text(error)
            }
    }

    @ViewBuilder
    private func readerSheetContent(for sheet: ReaderSheet) -> some View {
        switch sheet {
        case .bookmarks: bookmarksSheet
        case .autoRead: autoReadControls
        case .appearance: styleControls
        case .cloudProgress: cloudProgressSheet
        case .purification: purificationSheet
        case .aiPurify: aiPurifySheet
        case .search: contentSearchSheet
        case .settings: readerSettings
        case .cast:
            ReaderCastSettings(
                cast: cast, book: model.book.name, chapter: castChapter, content: model.content,
                currentOffset: castEdit?.offset,
                engines: httpTTSEngines, offlineInstalled: offlineInstallation.isInstalled,
                rate: ttsSpeechRate, followSystem: ttsFollowSystem, onClose: { closeCastSettings(changed: $0) }
            )
        case .clickActions: clickActionSettings
        case .editor: contentEditor
        }
    }

    private func readerSourceSwitchSheet(for request: SourceSwitchRequest) -> some View {
        ReadingNavigationStack {
            SourceSwitchView(book: request.book, sources: sourceLibrary.sources, suggestion: request.suggestion) { report, source in
                await progressSaveTask?.value
                guard sourceSwitchBook?.id == request.id, !Task.isCancelled,
                      request.generation == model.chapterLoadGeneration, request.book.durChapterIndex == model.currentIndex,
                      request.book.bookUrl == book.bookUrl, request.book.origin == book.origin,
                      let liveSource = sourceLibrary.source(id: source.id), liveSource.enabled,
                      liveSource.chapterConfiguration == report.verifiedConfiguration else { return false }
                if library.contains(book) {
                    guard await library.commitSourceSwitch(oldBookURL: book.bookUrl, report: report) else { return false }
                }
                if enableReadRecord {
                    let chapter = model.currentChapter
                    await activity.endReading(book, chapterIndex: chapter?.index, chapterTitle: chapter?.title)
                } else {
                    activity.cancelReading(book)
                }
                returnPoint = nil
                checkedCloudBook = nil
                cloud.reset()
                ReaderCast.transfer(from: request.book.bookUrl, to: report.book.bookUrl)
                cast.open(report.book)
                model.applySourceSwitch(report, source: source)
                readerPosition = report.book.durChapterPos
                readerJumpPosition = nil
                readerPageRanges = []
                readerRenderRevision &+= 1
                if enableReadRecord, readerSessionActive, scenePhase == .active { activity.beginReading(report.book) }
                return true
            }
        }
    }

    private var acceptsPageInput: Bool {
        readerSessionActive && scenePhase == .active && !pausesAutoReading && !waitingForChapter &&
            sourceSwitchBook == nil && !interaction.isPresenting && pendingSheetTransition == nil &&
            bookmarksToRemove == nil && readerSettingSaveError == nil && speech.errorMessage == nil &&
            !showsBackgroundPicker && !isInstallingFont
    }

    @ViewBuilder private var readerHardwareOverlay: some View {
        ReaderHardwareInputView(input: hardwareInput, isActive: hardwarePaging && acceptsPageInput,
                                reversedHorizontal: model.hasImageContent && comicMode == .rightToLeft)
            .frame(width: 1, height: 1)
        if volumePaging && acceptsPageInput && !speech.isSpeaking && !speech.isPaused && !model.hasImageContent {
            ReaderVolumeInput(input: hardwareInput).frame(width: 1, height: 1)
        }
    }

    private func beginReaderSessionIfNeeded() {
        guard !readerSessionActive else { return }
        readerSessionActive = true
        // Preferences can change while the original EPUB layout is open.
        model.updateChineseConverterMode(chineseConverterType, position: model.requestedPosition)
        cast.open(model.book)
        if enableReadRecord, scenePhase == .active { activity.beginReading(book) }
        if let attached = listeningManager.attachReader(bookURL: book.bookUrl) {
            if let remaining = attached.remainingChapters {
                speechChaptersRemaining = remaining
            }
            attachedSpeechEngineKind = attached.engineKind
            installForegroundSpeechHandlers()
            if model.chapters.indices.contains(attached.session.chapterIndex),
               attached.session.chapterIndex != model.currentIndex
                   || (!model.hasLoadedCurrentChapter && attached.session.spokenOffset != model.requestedPosition) {
                model.select(index: attached.session.chapterIndex, position: attached.session.spokenOffset)
            } else if attached.session.chapterIndex == model.currentIndex, model.hasLoadedCurrentChapter {
                readerPosition = pageAnimation == 3
                    ? continuousPosition(attached.session.spokenOffset, content: model.content)
                    : min(attached.session.spokenOffset, max(model.content.utf16.count - 1, 0))
            }
            followTracker.beginSession(chapterIndex: attached.session.chapterIndex, offset: attached.session.spokenOffset)
        } else if !speech.hasActivePlayback {
            installForegroundSpeechHandlers()
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        brightnessBeforeReading = Double(UIScreen.main.brightness)
        if storedReaderBrightness >= 0.05 {
            followsSystemBrightness = false
            readerBrightness = storedReaderBrightness
            UIScreen.main.brightness = CGFloat(storedReaderBrightness)
        } else {
            readerBrightness = brightnessBeforeReading
        }
        ReaderScreenOrientation.apply(screenOrientation)
        if ProcessInfo.processInfo.arguments.contains("-uiDemoBookmarks") {
            activeSheet = .bookmarks
        }
        if ProcessInfo.processInfo.arguments.contains("-uiDemoReaderMenu") {
            showsReaderMenu = true
        }
        if ProcessInfo.processInfo.arguments.contains("-uiDemoAutoReadingActive") {
            isAutoReading = true
        }
        if ProcessInfo.processInfo.arguments.contains("-uiDemoReaderStyle") {
            DispatchQueue.main.async { activeSheet = .appearance }
        }
        if ProcessInfo.processInfo.arguments.contains("-uiDemoAutoRead") {
            DispatchQueue.main.async { activeSheet = .autoRead }
        }
    }

    private func endReaderSessionIfNeeded() {
        guard !showsTableOfContents else { return }
        textSelection = nil
        checkCloudOnExit()
        readerSessionActive = false
        let keepBackgroundListening = (isListeningCurrentBook
            || (speech.awaitsContinuation && listeningManager.isTracking(bookURL: book.bookUrl)))
            && !model.hasImageContent
        if keepBackgroundListening {
            let resumeOffset: Int
            if let pendingPageSpeechPosition {
                resumeOffset = pendingPageSpeechPosition
            } else if speech.awaitsContinuation, followTracker.spokenChapterIndex != model.currentIndex {
                resumeOffset = model.requestedPosition
            } else {
                resumeOffset = followTracker.spokenOffset
            }
            listeningManager.updateSpokenOffset(
                resumeOffset,
                chapterIndex: model.currentIndex,
                chapterTitle: model.title
            )
            listeningManager.detachReader(config: makeBackgroundContinuationConfig())
        } else if isListeningCurrentBook || (!speech.hasActivePlayback && listeningManager.isTracking(bookURL: book.bookUrl)) {
            stopSpeechIfNeeded()
        }
        castLoad?.cancel()
        castLoad = nil
        speechChapterLoad?.task.cancel()
        speechChapterLoad = nil
        model.stopBackgroundReading()
        isAutoReading = false
        comicAutoPaging = false
        UIApplication.shared.isIdleTimerDisabled = false
        saveProgress(immediate: true)
        if let onFinish {
            let save = progressSaveTask
            Task { [model] in
                await save?.value
                onFinish(model)
            }
        }
        ReaderScreenOrientation.restoreApplicationDefault()
        if sessionEPUBMode != .original { finishReadingActivity() }
        UIDevice.current.isBatteryMonitoringEnabled = false
        if !followsSystemBrightness {
            UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
        }
        if !keepBackgroundListening && !listeningManager.showsFloatingDock {
            speech.onNextChapter = nil
            speech.onPreviousChapter = nil
            speech.onRemoteStop = nil
            speech.onSleepTimerExpired = nil
        }
    }

    private func finishReadingActivity() {
        if enableReadRecord {
            Task { [activity, book, chapter = model.currentChapter, now = Date()] in
                await activity.endReading(book, chapterIndex: chapter?.index, chapterTitle: chapter?.title, now: now)
            }
        } else {
            activity.cancelReading(book)
        }
    }

    private var readerLoadingTasks: some View {
        let generation = model.chapterLoadGeneration
        let imageFile = palette.resolved.imageFile
        let lookup = findsReadableChapter && readerSessionActive && sourceSwitchBook == nil && !sourceLibrary.sources.isEmpty
            ? model.failedChapterRequest : nil
        return Color.clear
        .onChange(of: replaceRules.rules) { rules in
            // The quick editor publishes a draft before persistence finishes.
            // Its success callback refreshes the chapter after a committed save.
            guard selectionSheet?.id != .purify else { return }
            model.replaceReadingRules(rules, at: readerPosition)
        }
        .onChange(of: chineseConverterType) { mode in
            if speech.hasActivePlayback || pendingPageSpeechPosition != nil || startsSpeechFromEPUB {
                stopSpeechForContentChange()
            }
            readerJumpPosition = nil
            let position = model.hasLoadedCurrentChapter && model.currentChapterError == nil ? readerPosition : model.requestedPosition
            // Changing the generation restarts the chapter and continuous reading tasks below.
            model.updateChineseConverterMode(mode, position: position)
            if model.hasLoadedCurrentChapter, model.currentChapterError == nil {
                readerPosition = min(position, max(model.content.utf16.count - 1, 0))
            }
        }
        .onChange(of: findsReadableChapter) { enabled in
            if !enabled { model.resetChapterLookup() }
        }
        .onChange(of: sourceLibrary.catalogRevision) { _ in
            switch model.chapterLookup {
            case .idle, .cancelled: break
            default: model.resetChapterLookup()
            }
        }
        .task(id: lookup) {
            guard let lookup, case .idle = model.chapterLookup else { return }
            // Let a quick scroll past a failed chapter or an immediate retry win.
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard !Task.isCancelled, readerSessionActive, sourceSwitchBook == nil else { return }
            model.startChapterLookup(request: lookup, sources: sourceLibrary.sources, shelfURLs: Set(library.books.map(\.bookUrl)))
        }
        .task(id: generation) {
            // A playing reader starts its own load even when SwiftUI is offscreen.
            guard generation == model.chapterLoadGeneration, !Task.isCancelled else { return }
            if let previous = speechChapterLoad {
                guard previous.generation != generation else { return }
                previous.task.cancel()
                speechChapterLoad = nil
                if speech.awaitsContinuation { stopSpeechIfNeeded() }
            }
            await loadReaderChapter(generation: generation)
        }
        .task(id: "\(model.chapterLoadGeneration):\(model.currentIndex):\(model.hasLoadedCurrentChapter)") {
            model.checkForNewChapters(using: library) { readerPosition }
        }
        .task(id: "\(model.chapterLoadGeneration):\(pageAnimation == 3):\(model.hasLoadedCurrentChapter):\(model.scrollRevision):\(model.chapters.count)") {
            guard pageAnimation == 3 else { return }
            await model.prepareContinuousReading(rules: model.usesReplaceRules ? replaceRules.rules : [])
        }
        .task { await loadHTTPEngines() }
        .task(id: "\(model.book.bookUrl):\(model.chineseConverterMode.rawValue)") {
            cast.open(model.book)
            if isLocalEPUB { await model.prepareEPUBHierarchy() }
        }
        .task {
            for await state in await OfflineSpeechSynthesizer.shared.installationUpdates() {
                offlineInstallation = state
            }
        }
        .task(id: imageFile) { await palette.loadBackground(imageFile) }
    }

    private func loadReaderChapter(generation: Int, continuingSpeech: Bool = false) async {
        guard !Task.isCancelled, generation == model.chapterLoadGeneration else {
            if continuingSpeech, !Task.isCancelled { stopStaleSpeechContinuationIfNeeded() }
            return
        }
        isWaitingForNextChapter = false
        isWaitingForPreviousChapter = false
        let needsInitialPosition = !model.hasLoadedCurrentChapter
        let pending = progressSaveTask
        let pendingGeneration = progressSaveGeneration
        readerJumpPosition = nil
        readerPageRanges = []
        if needsInitialPosition { readerPosition = model.requestedPosition }
        await model.load(rules: model.usesReplaceRules ? replaceRules.rules : [])
        guard !Task.isCancelled, generation == model.chapterLoadGeneration else {
            if continuingSpeech, !Task.isCancelled { stopStaleSpeechContinuationIfNeeded() }
            return
        }
        var preciseSpeechStart: Int?
        if let anchor = pendingEPUBAnchor {
            let content = model.content
            let mapped = await Task.detached(priority: .userInitiated) { anchor.resolve(in: content) }.value
            guard !Task.isCancelled, generation == model.chapterLoadGeneration else { return }
            pendingEPUBAnchor = nil
            preciseSpeechStart = mapped
            readerPosition = pageAnimation == 3
                ? continuousPosition(mapped, content: model.content)
                : min(mapped, max(model.content.utf16.count - 1, 0))
            readerJumpPosition = readerPosition
        } else if needsInitialPosition {
            readerPosition = pageAnimation == 3
                ? continuousPosition(model.requestedPosition, content: model.content)
                : min(model.requestedPosition, max(model.content.utf16.count - 1, 0))
        }
        if let mark = pendingHighlightJump {
            pendingHighlightJump = nil
            if mark.resolvedChapterIndex(in: model.chapters) == model.currentIndex,
               let range = HighlightRangeResolver.resolve(mark, in: model.content) {
                readerPosition = range.location
                readerJumpPosition = range.location
            }
        }
        if usesCloudProgress, checkedCloudBook != book.id, let progress = currentCloudPosition {
            checkedCloudBook = book.id
            cloud.check(progress)
        }
        await syncSpeechAfterChapterLoad(
            generation: generation,
            continuingSpeech: continuingSpeech,
            preciseSpeechStart: preciseSpeechStart
        )
        // Keep progress writes ordered without holding up playback.
        await pending?.value
        guard !Task.isCancelled, generation == model.chapterLoadGeneration else { return }
        if progressSaveGeneration == pendingGeneration { progressSaveTask = nil }
        if let chapter = model.chapterForProgress {
            await library.updateProgress(for: book, chapter: chapter, position: readerPosition)
        }
    }

    private func stopStaleSpeechContinuationIfNeeded() {
        if readerSessionActive, speech.awaitsContinuation,
           speechChapterLoad?.generation != model.chapterLoadGeneration {
            stopSpeechIfNeeded()
        }
    }

    private func syncSpeechAfterChapterLoad(
        generation: Int,
        continuingSpeech: Bool,
        preciseSpeechStart: Int?
    ) async {
        let resumesContinuation = continuingSpeech
            || (isListeningCurrentBook && speech.awaitsContinuation && castLoad == nil && pendingPageSpeechPosition == nil)
        if resumesContinuation {
            if !hasLoadedSpeechEngines { await loadHTTPEngines() }
            guard !Task.isCancelled else { return }
            guard generation == model.chapterLoadGeneration else {
                stopStaleSpeechContinuationIfNeeded()
                return
            }
            let startOffset = continuingSpeech
                ? model.requestedPosition
                : (listeningManager.session?.spokenOffset ?? model.requestedPosition)
            speech.continueWhenReady {
                guard generation == model.chapterLoadGeneration else {
                    if readerSessionActive, speech.awaitsContinuation { stopSpeechIfNeeded() }
                    return
                }
                configureSpeech()
                startConfiguredSpeech(from: startOffset)
            }
        } else if startsSpeechFromEPUB {
            if !hasLoadedSpeechEngines { await loadHTTPEngines() }
            guard !Task.isCancelled, generation == model.chapterLoadGeneration, startsSpeechFromEPUB else { return }
            startsSpeechFromEPUB = false
            configureSpeech()
            startSpeechTimers()
            startConfiguredSpeech(from: preciseSpeechStart)
        } else if isListeningCurrentBook, speech.hasActivePlayback, !speech.awaitsContinuation, speech.isReadingByPage {
            _ = ensureSpeechPageStateIfNeeded()
        }
    }

    private var readerObservers: some View {
        ZStack {
            readerRuntimeObservers.readerStageBoundary()
            readerSpeechObservers.readerStageBoundary()
            Color.clear
                .onChange(of: comicAutoPaging) { _ in updateIdleTimer() }
                .onChange(of: model.hasLoadedCurrentChapter && !model.hasImageContent) { isText in
                    if isText { comicAutoPaging = false }
                }
                .onChange(of: model.hasImageContent) { isComic in
                    if isComic { isAutoReading = false }
                }
                .onChange(of: model.chapterLoadGeneration) { _ in textSelection = nil }
                .onChange(of: readerViewport) { _ in textSelection = nil }
                .onChange(of: readerTextSelection) { _ in textSelection = nil }
                .onChange(of: pageAnimation) { _ in textSelection = nil }
        }
    }

    private var readerRuntimeObservers: some View {
        Color.clear
            .onAppear { updateIdleTimer() }
            .onChange(of: keepScreenOn) { _ in updateIdleTimer() }
            .onChange(of: isAutoReading) { _ in updateIdleTimer() }
            .onChange(of: book.bookUrl) { [oldURL = book.bookUrl] newURL in
                // A background directory refresh can rotate the URL mid-chapter.
                listeningManager.rotateBook(from: oldURL, to: model.book, chapters: model.chapters)
                guard enableReadRecord, readerSessionActive else { return }
                activity.moveReadingSession(from: oldURL, to: newURL)
            }
            .onChange(of: enableReadRecord) { enabled in
                guard readerSessionActive else { return }
                if !enabled { activity.cancelReading(book) }
                else if scenePhase == .active { activity.beginReading(book) }
            }
            .onChange(of: adjacentReadiness) { _ in
                if model.isContinuationWindowReady, isWaitingForNextChapter {
                    isWaitingForNextChapter = false
                    readerRenderRevision &+= 1
                }
                if model.isPreviousWindowReady, isWaitingForPreviousChapter {
                    advanceToPreparedPreviousChapter()
                }
            }
            .onChange(of: scenePhase) { phase in
                if cloudLifecycle.shouldCheck(on: phase, hasConflict: cloud.conflict != nil, isBusy: cloud.busy),
                   usesCloudProgress, let local = currentCloudPosition {
                    cloud.check(local)
                }
                if phase == .active {
                    if !followsSystemBrightness {
                        UIScreen.main.brightness = CGFloat(readerBrightness)
                    }
                    if enableReadRecord, readerSessionActive { activity.beginReading(book) }
                    speech.refreshSleepTimer()
                } else {
                    isAutoReading = false
                    comicAutoPaging = false
                    if !followsSystemBrightness {
                        UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
                    }
                    saveProgress(immediate: true)
                    finishReadingActivity()
                }
            }
            .onChange(of: screenOrientation) { value in
                ReaderScreenOrientation.apply(value)
            }
            .onChange(of: themeMode) { _ in
                isAutoReading = false
                readerJumpPosition = nil
                if !model.hasImageContent {
                    currentPage = 1
                    totalPages = 1
                }
            }
            .onChange(of: pageAnimation) { value in
                isAutoReading = false
                saveProgress(immediate: true)
                if !model.hasImageContent {
                    readerJumpPosition = readerPosition
                    currentPage = 1
                    totalPages = 1
                }
                UserDefaults.standard.set(value, forKey: "pageAnim")
                let updatedBook = model.useGlobalPageAnimation()
                saveReaderSetting(updatedBook) { $0.pageAnim = -1 }
            }
    }

    private var readerSpeechObservers: some View {
        Color.clear
            .onChange(of: speech.isSpeaking) { _ in updateIdleTimer() }
            .onChange(of: readAloudWakeLock) { _ in updateIdleTimer() }
            .onChange(of: readerViewport) { _ in resumePageSpeechAfterLayout() }
            .onChange(of: readerPosition) { newPos in
                guard isListeningCurrentBook, !readAloudByPage else { return }
                let pageRange: NSRange? = pageAnimation == 3
                    ? nil
                    : (readerPageRanges.indices.contains(currentPage - 1) ? readerPageRanges[currentPage - 1] : nil)
                followTracker.viewportDidMove(
                    chapterIndex: model.currentIndex,
                    offset: newPos,
                    visiblePageRange: pageRange,
                    now: ProcessInfo.processInfo.systemUptime
                )
            }
            .onChange(of: speech.castPosition) { offset in
                guard let offset, !readAloudByPage, isListeningCurrentBook else { return }
                followTracker.updateSpokenLocation(chapterIndex: model.currentIndex, offset: offset)
                listeningManager.updateSpokenOffset(offset, chapterIndex: model.currentIndex, chapterTitle: model.title)
                guard followTracker.isFollowing else { return }
                let chapter = model.chapterLoadGeneration
                followTracker.recordProgrammaticJump(chapterIndex: model.currentIndex, offset: offset, now: ProcessInfo.processInfo.systemUptime)
                readerJumpPosition = nil
                DispatchQueue.main.async {
                    guard chapter == model.chapterLoadGeneration, speech.castPosition == offset, followTracker.isFollowing else { return }
                    readerJumpPosition = offset
                }
            }
            .onChange(of: speech.currentSegmentIndex) { index in
                guard isListeningCurrentBook, speech.castPosition == nil, model.paragraphs.indices.contains(index), !readAloudByPage else { return }
                let generation = speechStartGeneration
                let chapter = model.currentIndex
                let position = speechStartPoint.flatMap { $0.segment == index ? $0.position : nil } ?? model.paragraphs[index].id
                followTracker.updateSpokenLocation(chapterIndex: chapter, offset: position)
                listeningManager.updateSpokenOffset(position, chapterIndex: chapter, chapterTitle: model.title)
                guard followTracker.isFollowing else { return }
                followTracker.recordProgrammaticJump(chapterIndex: chapter, offset: position, now: ProcessInfo.processInfo.systemUptime)
                readerJumpPosition = nil
                DispatchQueue.main.async {
                    guard isListeningCurrentBook, speech.castPosition == nil, generation == speechStartGeneration,
                          chapter == model.currentIndex, index == speech.currentSegmentIndex, followTracker.isFollowing else { return }
                    readerJumpPosition = position
                }
            }
            .onChange(of: readAloudByPage) { _ in
                restartSpeechAfterReaderLayoutChange()
            }
            .onChange(of: ttsTimer) { minutes in
                guard isListeningCurrentBook || pendingPageSpeechPosition != nil else { return }
                speech.setSleepTimer(minutes: minutes)
            }
            .onChange(of: ttsChapterTimer) { chapters in
                guard isListeningCurrentBook || pendingPageSpeechPosition != nil else { return }
                speechChaptersRemaining = chapters
            }
    }


    private var readerCanvas: some View {
        GeometryReader { proxy in
            let hinge = proxy.readerHinge
            let layout = ReaderWindowLayout(
                size: proxy.size, hinge: hinge?.frame, hingeActive: hinge?.active == true, mode: pageLayoutMode,
                allowsSpread: pageAnimation != 3 && !model.hasImageContent,
                minimumPageWidth: max(250, CGFloat(paddingLeft + paddingRight + 8 + 9 * fontSize))
            )
            // Keep the same UIKit reader alive while the window moves between displays.
            ZStack {
                selectionDismissArea
                readerContent(spreadGap: layout.spreadGap, confinesTurn: hinge?.active == true)
                    .frame(width: layout.reading.width, height: layout.reading.height)
                    .position(x: layout.reading.midX, y: layout.reading.midY)
                readerMenuDismissOverlay
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .modifier(ReaderOverlayChromeStage(
                showsMenu: showsReaderMenu,
                hasLowerPanel: layout.lowerPanel != nil,
                settingErrorPresented: readerSettingErrorPresented(inSettings: false),
                settingErrorMessage: readerSettingSaveError ?? "",
                clearSettingError: { readerSettingSaveError = nil },
                topChrome: {
                    readerTopChrome
                        .frame(width: layout.controls.width)
                        .offset(x: layout.controls.midX - proxy.size.width / 2)
                },
                bottomChrome: {
                    readerBottomPanel(layout)
                        .frame(width: layout.controls.width)
                        .offset(x: layout.controls.midX - proxy.size.width / 2)
                }
            ))
        }
        .background {
            ReaderPaperBackground(color: palette.resolved.base.background, image: palette.backgroundImage)
                .ignoresSafeArea()
        }
    }

    private var waitingForChapter: Bool {
        model.content.isEmpty && !model.hasLoadedCurrentChapter
    }

    @ViewBuilder private func readerBottomPanel(_ layout: ReaderWindowLayout) -> some View {
        if let panel = layout.lowerPanel {
            ScrollView(showsIndicators: false) {
                readerBottomChrome.frame(minHeight: panel.height, alignment: .center)
            }
            .frame(height: panel.height)
        } else {
            readerBottomChrome
        }
    }

    @ViewBuilder private func readerContent(spreadGap: CGFloat?, confinesTurn: Bool) -> some View {
        if pageAnimation != 3, model.content.isEmpty && model.hasLoadedCurrentChapter {
            VStack(spacing: 18) {
                Image(systemName: "doc.text").font(.largeTitle)
                Text(model.currentChapterError == nil ? "正文为空" : "本章加载失败").font(.title3.weight(.semibold))
                Text(model.currentChapterError ?? "本章暂无正文。")
                    .font(.subheadline).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                readerRecoveryActions
                Button("打开阅读菜单") { showsReaderMenu = true }
                    .accessibilityIdentifier("reader.failureMenu")
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(foregroundColor)
        } else {
            VStack(spacing: 0) {
                if headerVisible {
                    readerTipBar(isHeader: true)
                        .opacity(showsReaderMenu ? 0 : 1)
                        .overlay { selectionDismissArea }
                }
                readerSurface(spreadGap: spreadGap, confinesTurn: confinesTurn)
                    .overlay { selectionOverlay }
                    .background {
                        GeometryReader { geometry in
                            Color.clear
                                .task(id: ReaderViewport(size: geometry.size, gap: spreadGap)) {
                                    guard geometry.size.width > 0, geometry.size.height > 0 else { return }
                                    readerViewport = ReaderViewport(size: geometry.size, gap: spreadGap)
                                }
                        }
                    }
                    .transaction { $0.animation = nil }
                    .allowsHitTesting(!waitingForChapter)
                    .accessibilityHidden(waitingForChapter)
                readerFooter
                    .opacity(showsReaderMenu ? 0 : 1)
                    .overlay { selectionDismissArea }
            }
            .frame(maxWidth: .infinity)
            .overlay {
                if waitingForChapter, model.isWaitingForSource || model.onlineSourceID == nil {
                    ReaderChapterLoadingOverlay(title: model.title, foreground: foregroundColor, background: backgroundColor)
                        .id(model.chapterLoadGeneration)
                        .onTapGesture { showsReaderMenu.toggle() }
                }
            }
            .overlay(alignment: .top) {
                if let notice = model.autoSwitchNotice, !showsReaderMenu {
                    HStack(spacing: 8) {
                        Image(systemName: model.isOfflineCopy ? "externaldrive" : "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isEInkChrome ? foregroundColor : ReadingTheme.accent)
                        Text(notice)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(foregroundColor)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if model.canEditContent {
                            Button("另选") {
                                model.autoSwitchNotice = nil
                                openSourceSwitch()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isEInkChrome ? foregroundColor : ReadingTheme.accent)
                        }
                        Button {
                            model.autoSwitchNotice = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(foregroundColor.opacity(0.65))
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(isEInkChrome ? Color.white : (isNightChrome ? Color(white: 0.16) : ReadingTheme.surface).opacity(0.96))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(foregroundColor.opacity(isEInkChrome ? 0.35 : 0.12), lineWidth: 0.75)
                            )
                            .shadow(color: isEInkChrome ? .clear : .black.opacity(0.12), radius: 8, y: 3)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .task(id: notice) {
                        do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
                        if model.autoSwitchNotice == notice { model.autoSwitchNotice = nil }
                    }
                    .accessibilityIdentifier("reader.autoSwitchBanner")
                }
            }
            .overlay(alignment: .bottom) {
                if let error = model.currentChapterError, !showsReaderMenu {
                    VStack(spacing: 10) {
                        Text(model.content.isEmpty ? "本章加载失败" : "本章加载不完整").font(.subheadline.weight(.semibold))
                        Text(error).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                        readerRecoveryActions
                        Button("打开阅读菜单") { showsReaderMenu = true }
                            .accessibilityIdentifier("reader.failureMenu")
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(foregroundColor)
                    .background(backgroundColor)
                } else if isListeningCurrentBook, !readAloudByPage, !followTracker.isFollowing,
                          !showsReaderMenu, textSelection == nil {
                    FloatingSpeechFollowBar(
                        direction: followTracker.anchorDirection(fromChapter: model.currentIndex, offset: readerPosition),
                        isNight: isNightChrome,
                        isEInk: isEInkChrome,
                        onReturnToSpeech: {
                            let target = followTracker.snapBackToSpeech(now: ProcessInfo.processInfo.systemUptime)
                            if target.chapterIndex != model.currentIndex, model.chapters.indices.contains(target.chapterIndex) {
                                model.select(index: target.chapterIndex, position: target.offset)
                            }
                            readerJumpPosition = nil
                            DispatchQueue.main.async {
                                readerJumpPosition = target.offset
                            }
                        },
                        onResumeFromHere: {
                            let position = readerPosition
                            followTracker.resumeSpeechAtViewport(chapterIndex: model.currentIndex, offset: position)
                            speechStartGeneration &+= 1
                            speech.restartWhenReady {
                                configureSpeech()
                                startConfiguredSpeech(from: position)
                            }
                        }
                    )
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }

    private var readerRecoveryActions: some View {
        VStack(spacing: 10) {
            if findsReadableChapter { chapterLookupStatus }
            readerRecoveryButtons
        }
    }

    @ViewBuilder private var chapterLookupStatus: some View {
        switch model.chapterLookup {
        case .idle:
            EmptyView()
        case let .checking(completed, total):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(total > 0 ? "正在查找本章 · \(completed)/\(total)" : "正在查找本章…")
                    .font(.footnote).monospacedDigit()
                Button("停止", action: model.cancelChapterLookup)
                    .accessibilityIdentifier("reader.stopChapterLookup")
            }
        case .suggested(let choice):
            Button { presentSourceSwitch(suggestion: choice) } label: {
                Label("在「\(choice.source.bookSourceName)」预览本章", systemImage: "doc.text.magnifyingglass")
                    .lineLimit(2)
            }
            .readingSecondaryButtonStyle()
            .accessibilityIdentifier("reader.previewChapterSource")
        case .notFound:
            Text("未找到能确认是本章的正文，可手动换源。").font(.footnote)
        case .timedOut, .cancelled:
            Button("重新查找本章", action: model.resetChapterLookup)
                .accessibilityIdentifier("reader.restartChapterLookup")
        }
    }

    private var readerRecoveryButtons: some View {
        HStack(spacing: 16) {
            Button {
                Task {
                    if pageAnimation == 3, model.scrollChapters.contains(where: { $0.id == model.currentIndex }) {
                        let index = model.currentIndex
                        let generation = model.chapterLoadGeneration
                        await model.retryContinuousChapter(index: index, rules: model.usesReplaceRules ? replaceRules.rules : [])
                        guard generation == model.chapterLoadGeneration, index == model.currentIndex,
                              model.chapterForProgress != nil, model.requestedPosition > 0 else { return }
                        // The error message occupied the viewport while the text was unavailable.
                        readerPosition = continuousPosition(model.requestedPosition, content: model.content)
                        readerJumpPosition = readerPosition
                    } else {
                        await model.load(rules: model.usesReplaceRules ? replaceRules.rules : [], forceRefresh: true)
                    }
                }
            } label: {
                Label(model.scrollRetries.contains(model.currentIndex) ? "重试中…" : "重试本章", systemImage: "arrow.clockwise")
            }
            .disabled(model.isLoading || model.scrollRetries.contains(model.currentIndex))
            .accessibilityIdentifier("reader.retryChapter")
            if model.isOfflineCopy {
                Button("选择其他章节") { showsTableOfContents = true }
            } else if model.canEditContent {
                Button(action: openSourceSwitch) {
                    Label("换源", systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("reader.failureChangeSource")
            }
        }
        .readingSecondaryButtonStyle()
    }

    private func openSourceSwitch() {
        presentSourceSwitch(suggestion: nil)
    }

    private func presentSourceSwitch(suggestion: AvailableBookSource?) {
        model.cancelChapterLookup()
        stopSpeechIfNeeded()
        isAutoReading = false
        comicAutoPaging = false
        saveProgress(immediate: true)
        showsReaderMenu = false
        let position = model.currentChapterError == nil ? readerPosition : model.requestedPosition
        sourceSwitchBook = SourceSwitchRequest(book: model.bookForSourceSwitch(position: position),
                                               generation: model.chapterLoadGeneration, suggestion: suggestion)
    }

    private func openChapterComments(at index: Int) {
        guard let target = model.commentsTarget(at: index) else { return }
        showsReaderMenu = false
        chapterCommentsTarget = target
    }

    @ViewBuilder private var readerFooter: some View {
        if pageAnimation != 3, model.commentsTarget(at: model.currentIndex) != nil {
            // A changing footer height would repaginate the text precisely when the last page appears.
            HStack(spacing: 0) {
                if footerVisible {
                    readerTipBar(isHeader: false)
                } else {
                    Spacer(minLength: 0)
                }
                if !readerPageRanges.isEmpty, currentPage == totalPages {
                    Button {
                        openChapterComments(at: model.currentIndex)
                    } label: {
                        Label("本章评论", systemImage: "text.bubble")
                            .font(.subheadline)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                    }
                    .foregroundStyle(foregroundColor)
                    .accessibilityIdentifier("reader.chapterEndComments")
                }
            }
            .frame(minHeight: 44)
        } else if footerVisible {
            readerTipBar(isHeader: false)
        }
    }

    @ViewBuilder private func readerSurface(spreadGap: CGFloat?, confinesTurn: Bool) -> some View {
        if model.hasImageContent, let chapter = model.currentChapter {
            VStack(spacing: 0) {
                ReaderComicView(blocks: model.imageBlocks, source: model.imageSource, book: model.book, chapter: chapter,
                    background: readerSurfaceColor,
                    foreground: palette.resolved.foreground, fontSize: CGFloat(fontSize),
                    requestedPosition: model.requestedPosition, jumpPosition: readerJumpPosition,
                    onPosition: { position, page, count in
                        guard model.currentChapter == chapter else { return }
                        let pageChanged = currentPage != page
                        readerPosition = position
                        readerJumpPosition = nil
                        currentPage = page
                        totalPages = count
                        if readerPageRanges.count != count {
                            readerPageRanges = model.imageBlocks.compactMap { block in
                                if case .image = block.content { return block.range }; return nil
                            }
                        }
                        if pageChanged { pageDidChange() }
                    }, onTap: { showsReaderMenu.toggle() },
                    mode: comicMode, hardwareInput: hardwareInput,
                    autoPaging: comicAutoPaging && acceptsPageInput,
                    secondsPerScreen: comicAutoScrollSpeed,
                    onToggleAutoPaging: toggleComicAutoPaging,
                    onPauseAutoPaging: { setComicAutoPaging(false) },
                    onChapter: { direction in
                        guard model.currentChapter == chapter else { return }
                        guard direction > 0 ? model.canGoNext : model.canGoPrevious else {
                            if direction > 0 { setComicAutoPaging(false) }
                            return
                        }
                        moveChapter(direction, fromPageEdge: true)
                    })
                comicToolbar
            }
        } else if pageAnimation == 3 {
            let scrollRevision = model.scrollRevision
            ReaderScrollView(
                configuration: readerTextConfiguration(spreadGap: nil),
                chapters: model.visibleScrollChapters,
                resetID: scrollRevision,
                activeIndex: model.currentIndex,
                loadingAhead: model.isLoadingScrollAhead,
                loadingBehind: model.isLoadingScrollBehind,
                onNeedChapters: { direction in
                    Task { await model.extendContinuousReading(direction: direction, rules: model.usesReplaceRules ? replaceRules.rules : []) }
                },
                onPositionChanged: { index, position in
                    let ignoresTransitionReport = isListeningCurrentBook && speech.awaitsContinuation && !speech.isPaused
                    guard scrollRevision == model.scrollRevision, !ignoresTransitionReport else { return }
                    if index != model.currentIndex {
                        saveChapterBoundary()
                        guard model.updateContinuousPosition(chapter: index) else { return }
                        stopSpeechIfNeeded()
                        readerJumpPosition = nil
                    }
                    let resolved = min(max(position, 0), model.content.utf16.count)
                    if readerPosition != resolved { readerPosition = resolved }
                },
                onRetainChapters: { model.retainContinuousChapters($0) },
                onOpenComments: openChapterComments
            )
        } else {
            readerTextConfiguration(spreadGap: spreadGap, confinesTurn: confinesTurn)
        }
    }

    private var comicModePicker: some View {
        Picker("漫画阅读模式", selection: Binding(get: { comicMode }, set: { comicModePreference = $0.rawValue })) {
            ForEach(ComicReadingMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .accessibilityIdentifier("reader.comic.mode")
    }

    private var comicSpeedPicker: some View {
        Picker("自动翻页速度", selection: $comicAutoScrollSpeed) {
            ForEach([2, 4, 6, 8, 10, 15, 20, 30, 45, 60], id: \.self) { seconds in
                Text(comicMode == .vertical ? "每屏 \(seconds) 秒" : "每页 \(seconds) 秒").tag(Double(seconds))
            }
        }
        .accessibilityIdentifier("reader.comic.speed")
    }

    private var comicToolbar: some View {
        HStack(spacing: 4) {
            Button("上一章") { moveChapter(-1) }.disabled(!model.canGoPrevious)
            Spacer(minLength: 0)
            Button(action: toggleComicAutoPaging) {
                Image(systemName: comicAutoPaging ? "pause.fill" : "play.fill")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(comicAutoPaging ? "暂停自动翻页" : "自动翻页")
            .accessibilityIdentifier("reader.comic.auto")
            Text("\(currentPage) / \(totalPages)")
                .font(.caption.monospacedDigit())
                .accessibilityIdentifier("reader.comic.progress")
            Menu {
                comicModePicker
                comicSpeedPicker
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("漫画模式与翻页速度")
            .accessibilityValue(comicMode.title)
            Spacer(minLength: 0)
            Button("下一章") { moveChapter(1) }.disabled(!model.canGoNext)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 16)
        .foregroundStyle(foregroundColor)
    }

    private func toggleComicAutoPaging() {
        showsReaderMenu = false
        setComicAutoPaging(!comicAutoPaging)
    }

    private func setComicAutoPaging(_ enabled: Bool) {
        guard comicAutoPaging != enabled else { return }
        comicAutoPaging = enabled
        selectionNotice = enabled ? "已开启自动翻页" : "已暂停自动翻页"
    }

    private struct MediaWindow: Equatable {
        let source: String
        let book: Book.ID
        let chapters: [ReaderScrollChapter]
    }

    private var mediaChapters: [ReaderScrollChapter] {
        guard !model.hasImageContent else { return [] }
        let chapters = pageAnimation == 3 ? model.visibleScrollChapters :
            [ReaderScrollChapter(id: model.currentIndex, title: model.title, content: model.content)]
        return chapters.filter { $0.content.contains("<") }
    }

    private var visibleHighlights: [ReaderHighlightSpan] {
        let bookHighlights = activity.highlights(for: book)
        guard !bookHighlights.isEmpty else { return [] }
        let indices = Set(
            pageAnimation == 3 ? model.visibleScrollChapters.map(\.id) :
                [model.navigationIndex(direction: -1), model.currentIndex, model.navigationIndex(direction: 1)].compactMap { $0 }
        )
        // Resolve by chapterName first (matching bookmark navigation) so highlights
        // remain visible after TOC index shifts, source switches, or TXT re-splitting.
        return bookHighlights.compactMap { bookmark in
            guard let resolved = bookmark.resolvedChapterIndex(in: model.chapters),
                  indices.contains(resolved) else { return nil }
            return ReaderHighlightSpan(chapterIndex: resolved, bookmark: bookmark)
        }
    }

    @ViewBuilder private var selectionDismissArea: some View {
        if textSelection != nil {
            Color.clear.contentShape(Rectangle()).onTapGesture { textSelection = nil }
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var selectionOverlay: some View {
        if let selection = textSelection, !selection.isDragging {
            ReaderSelectionToolbar(selection: selection) { action in
                performSelectionAction(action, on: selection)
            }
        }
        if let selectionNotice {
            Text(selectionNotice)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ReadingTheme.ink)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(ReadingTheme.surface, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .padding(.bottom, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)
                .task(id: selectionNotice) {
                    UIAccessibility.post(notification: .announcement, argument: selectionNotice)
                    do { try await Task.sleep(nanoseconds: 1_800_000_000) } catch { return }
                    self.selectionNotice = nil
                }
        }
    }

    private func updateSelection(_ selection: ReaderTextSelection?) {
        if selection != nil, textSelection == nil {
            selectionNotice = nil
            if speech.isSpeaking { speech.togglePlaybackPause() }
        }
        textSelection = selection
    }

    private func performSelectionAction(_ action: ReaderSelectionAction, on selection: ReaderTextSelection) {
        textSelection = nil
        switch action {
        case .color(let color):
            saveHighlight(selection, color: color, note: selection.existingBookmark?.content ?? "")
        case .delete:
            deleteHighlight(selection)
        case .copy:
            UIPasteboard.general.string = selection.text
            selectionNotice = "已复制"
        case .note: selectionSheet = .init(id: .note, selection: selection)
        case .purify: selectionSheet = .init(id: .purify, selection: selection)
        case .quote: selectionSheet = .init(id: .quote, selection: selection)
        case .search: selectionSheet = .init(id: .search, selection: selection)
        case .dictionary:
            if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: selection.text) {
                selectionSheet = .init(id: .dictionary, selection: selection)
            } else {
                selectionNotice = "系统词典里暂时没有这个词条"
            }
        case .speak:
            stopSpeechForContentChange()
            let position = selection.range.location
            if selection.chapterIndex != model.currentIndex {
                saveChapterBoundary()
                guard model.updateContinuousPosition(chapter: selection.chapterIndex) else { return }
                readerPosition = position
                readerJumpPosition = position
            }
            configureSpeech()
            startSpeechTimers()
            startConfiguredSpeech(from: position)
        }
    }

    @ViewBuilder private func selectionSheetContent(_ sheet: SelectionSheet) -> some View {
        let selection = sheet.selection
        switch sheet.id {
        case .note:
            ReaderHighlightNoteSheet(selection: selection) { color, note in
                saveHighlight(selection, color: color, note: note)
            } onDelete: {
                deleteHighlight(selection)
            }
        case .purify:
            let targetChapter = model.chapters.indices.contains(selection.chapterIndex)
                ? model.chapters[selection.chapterIndex]
                : model.currentChapter
            let canRewrite = targetChapter?.id == model.currentChapter?.id && model.canAIRefineContent
            ReaderQuickPurifySheet(
                selectedText: selection.text,
                book: book,
                chapter: targetChapter,
                chapterContent: canRewrite ? model.content : "",
                selectionRange: canRewrite ? selection.range : nil,
                onSaved: {
                    stopSpeechForContentChange()
                    let enabling = !model.usesReplaceRules
                    model.replaceReadingRules(replaceRules.rules, at: readerPosition, enableForBook: true)
                    if enabling { saveReaderSetting(model.book) { $0.useReplaceRule = true } }
                    selectionNotice = "净化规则已保存"
                },
                onRewriteApplied: canRewrite ? { rewritten in
                    guard let chapter = targetChapter else { return }
                    stopSpeechForContentChange()
                    try await model.saveAIRewrittenContent(rewritten, for: chapter)
                    readerPosition = min(readerPosition, model.content.utf16.count)
                    selectionNotice = "已应用 AI 改写"
                } : nil
            )
        case .quote:
            let chapter = model.visibleScrollChapters.first { $0.id == selection.chapterIndex }
            ReaderQuoteCardSheet(selection: selection, book: book, chapterName: chapter?.title ?? model.title)
        case .dictionary:
            ReaderDictionaryView(term: selection.text)
        case .search:
            ReadingNavigationStack {
                bookSearch(query: selection.text)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { selectionSheet = nil } }
                    }
            }
        }
    }

    private func saveHighlight(_ selection: ReaderTextSelection, color: BookmarkHighlightColor, note: String) {
        guard model.chapters.indices.contains(selection.chapterIndex) else { return }
        let chapter = model.chapters[selection.chapterIndex]
        let range = selection.range
        Task { [book] in
            if var bookmark = selection.existingBookmark {
                bookmark.chapterPosition = range.location
                bookmark.selectionLength = range.length
                bookmark.bookText = selection.text
                bookmark.highlightColor = color
                bookmark.content = note
                await activity.updateBookmark(bookmark)
                if !activity.bookmarks.contains(bookmark) { selectionNotice = "划线未保存，请重试" }
            } else if await activity.addHighlight(book: book, chapter: chapter, position: range.location,
                                                  length: range.length, quote: selection.text, color: color, note: note) == nil {
                selectionNotice = "划线未保存，请重试"
            }
        }
    }

    private func deleteHighlight(_ selection: ReaderTextSelection) {
        guard let bookmark = selection.existingBookmark else { return }
        Task {
            await activity.removeBookmark(bookmark)
            if activity.bookmarks.contains(where: { $0.id == bookmark.id }) { selectionNotice = "划线未删除，请重试" }
        }
    }

    private func activateCard(chapter index: Int, item: ChapterInlineMedia.Item) {
        guard model.chapters.indices.contains(index), let action = item.action, cardAction == nil else { return }
        let chapter = model.chapters[index], book = model.book, source = model.imageSource
        cardAction = Task { @MainActor in
            defer { cardAction = nil }
            do {
                let decoder = JSONDecoder()
                func variables(_ raw: String?) -> [String: String] {
                    raw.flatMap { try? decoder.decode([String: String].self, from: Data($0.utf8)) } ?? [:]
                }
                let scope = variables(book.variable).merging(variables(chapter.variable)) { _, value in value }
                _ = try await interaction.evaluator.evaluateAsync(script: action, result: .string(item.request),
                    executionContext: .init(variables: scope, baseURL: chapter.baseUrl.isEmpty ? chapter.url : chapter.baseUrl,
                                            source: source, book: book, chapter: chapter))
            } catch where !Task.isCancelled { interaction.message = error.localizedDescription }
            catch {}
        }
    }

    private func readerTextConfiguration(spreadGap: CGFloat?, confinesTurn: Bool = false) -> ReaderTextView {
        ReaderTextView(
            text: readerDisplayText,
            title: model.title,
            previousTitle: pageAnimation == 3 ? model.previousTitle : nil,
            previousText: pageAnimation == 3 ? model.previousContent : "",
            isPreviousReady: pageAnimation == 3 && model.isPreviousWindowReady,
            continuationTitle: pageAnimation == 3 ? model.continuationTitle : nil,
            continuationText: pageAnimation == 3 ? model.continuationContent : "",
            isContinuationReady: pageAnimation == 3 && model.isContinuationWindowReady,
            isVolume: model.currentChapter?.isVolume == true,
            fontSize: fontSize,
            fontPath: fontPath,
            fontRevision: fontRevision,
            letterSpacing: letterSpacing,
            lineSpacing: lineSpacing,
            paragraphSpacing: paragraphSpacing,
            paragraphIndent: paragraphIndent,
            paddingLeft: paddingLeft,
            paddingRight: paddingRight,
            paddingTop: paddingTop,
            paddingBottom: paddingBottom,
            headerInset: 0,
            footerInset: 0,
            fontWeight: fontWeight,
            titleMode: titleMode,
            titleSize: titleSize,
            titleTopSpacing: titleTopSpacing,
            titleBottomSpacing: titleBottomSpacing,
            underlineMode: underlineMode,
            isSelectable: readerTextSelection && (pageAnimation == 3 || !model.content.isEmpty),
            fullJustify: fullJustify,
            pageAnimation: pageAnimation,
            isEInkMode: themeMode == "3",
            clickActions: clickActions,
            backgroundColor: readerSurfaceColor,
            foregroundColor: palette.resolved.foreground,
            requestedPosition: pageAnimation == 3 ? readerPosition : model.requestedPosition,
            jumpPosition: readerJumpPosition,
            renderRevision: readerRenderRevision,
            readerPosition: $readerPosition,
            pageRanges: $readerPageRanges,
            currentPage: $currentPage,
            totalPages: $totalPages,
            isAutoReading: isAutoReading,
            isAutoReadPaused: pausesAutoReading,
            isLoadingNextChapter: isWaitingForNextChapter,
            secondsPerScreen: Double(autoReadSpeed),
            onReachedEnd: { boundaryPosition in
                if pageAnimation == 3 {
                    requestNextChapter()
                    return
                }
                if model.canGoNext {
                    stopSpeechIfNeeded()
                    showsReaderMenu = false
                    saveChapterBoundary(at: boundaryPosition)
                    readerJumpPosition = nil
                    // Keep every chapter in its own TextKit document. Appending
                    // text here makes the absolute UTF-16 offset belong to the
                    // previous chapter while progress is saved under the next.
                    model.goNext()
                    readerPosition = model.requestedPosition
                } else {
                    isAutoReading = false
                }
            },
            onReachedStart: { boundaryPosition in
                if pageAnimation == 3 {
                    requestPreviousChapter()
                    return
                }
                guard model.canGoPrevious else { return }
                stopSpeechIfNeeded()
                showsReaderMenu = false
                saveChapterBoundary(at: boundaryPosition)
                readerJumpPosition = nil
                model.goPrevious(position: Int.max)
                if model.hasLoadedCurrentChapter { readerPosition = max(0, model.content.utf16.count - 1) }
            },
            onEnteredPrevious: { position in
                guard pageAnimation == 3, model.canGoPrevious, model.hasPreviousWindow else { return }
                saveChapterBoundary()
                readerPosition = continuousPosition(position, content: model.previousContent)
                readerJumpPosition = nil
                model.promotePrevious(position: readerPosition)
            },
            onEnteredContinuation: { position in
                guard pageAnimation == 3, model.canGoNext, model.hasContinuationWindow else { return }
                saveChapterBoundary()
                readerPosition = continuousPosition(position, content: model.continuationContent)
                readerJumpPosition = nil
                model.promoteContinuation(position: readerPosition)
            },
            onDeferredRender: { readerRenderRevision &+= 1 },
            onCancelNextLoading: { isWaitingForNextChapter = false },
            onPageChanged: pageDidChange,
            onTapAction: handleTapAction,
            holdsDisplayedPage: waitingForChapter,
            chapterGeneration: model.displayedChapterGeneration,
            spreadGap: spreadGap,
            confinesTurnToReader: confinesTurn,
            media: inlineImages.presentation(activate: activateCard), chapterIndex: model.currentIndex, hardwareInput: hardwareInput,
            paperColor: palette.resolved.base.background, paperImage: palette.backgroundImage, adjacentChapterIndex: model.navigationIndex,
            chapterPreview: model.pageTurnPreview,
            highlights: visibleHighlights,
            selection: textSelection,
            onSelectionChange: updateSelection
        )
    }

    @ViewBuilder private var readerMenuDismissOverlay: some View {
        if showsReaderMenu {
            Color.black
                .opacity(isNightChrome ? 0.08 : 0.03)
                .ignoresSafeArea()
                .contentShape(ReaderMenuDismissShape())
                .onTapGesture { showsReaderMenu = false }
                .accessibilityHidden(true)
        }
    }

    private struct ReaderViewport: Equatable {
        let size: CGSize
        let gap: CGFloat?
    }

    private var adjacentReadiness: Int {
        (model.isPreviousWindowReady ? 1 : 0) | (model.isContinuationWindowReady ? 2 : 0)
    }

    private var readerDisplayText: String {
        if !model.content.isEmpty { return model.content }
        if pageAnimation == 3 {
            return String(repeating: "\n", count: 80)
        }
        if model.isLoading || !model.hasLoadedCurrentChapter {
            return "正文正在后台加载…\n\n你可以继续向下滚动，下一章已经提前生成。"
        }
        let reason = model.diagnostics.first?.message ?? "当前书源没有返回正文。"
        return "本章加载失败\n\n\(reason)\n\n本章位置会保留，请继续向下进入下一章。"
    }

    private func continuousPosition(_ position: Int, content: String) -> Int {
        let length = content.isEmpty ? 80 : content.utf16.count
        return min(max(position, 0), max(length - 1, 0))
    }

    private var readerSurfaceColor: UIColor {
        palette.backgroundImage == nil ? palette.resolved.base.background : .clear
    }

    private var backgroundColor: Color {
        Color(uiColor: palette.resolved.base.background)
    }

    private var foregroundColor: Color {
        Color(uiColor: palette.resolved.foreground)
    }

    private var headerVisible: Bool {
        switch headerMode {
        case 1: true
        case 2: false
        default: hideStatusBar
        }
    }

    private var footerVisible: Bool { footerMode == 0 }

    private var pausesAutoReading: Bool {
        isWaitingForNextChapter
            || isWaitingForPreviousChapter
            || showsReaderMenu
            || showsTableOfContents
            || activeSheet != nil
            || textSelection != nil
            || selectionSheet != nil
            || chapterCommentsTarget != nil
            || illustrationChapter != nil
    }


    private func readerTipBar(isHeader: Bool) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            readerTipRow(
                isHeader ? [tipHeaderLeft, tipHeaderMiddle, tipHeaderRight] : [tipFooterLeft, tipFooterMiddle, tipFooterRight],
                date: context.date,
                isHeader: isHeader
            )
            .padding(.top, isHeader ? headerPaddingTop : footerPaddingTop)
            .padding(.bottom, isHeader ? headerPaddingBottom : footerPaddingBottom)
            .overlay(alignment: isHeader ? .bottom : .top) {
                if isHeader ? showHeaderLine : showFooterLine {
                    Divider().overlay(foregroundColor.opacity(0.35))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func readerTipRow(_ values: [Int], date: Date, isHeader: Bool) -> some View {
        let left = Text(readerTipText(values[0], date: date))
        let middle = readerTipText(values[1], date: date)
        let right = Text(readerTipText(values[2], date: date))
        return HStack(spacing: 8) {
            if middle.isEmpty {
                left
                Spacer(minLength: 8)
                right.layoutPriority(1)
            } else {
                left.frame(maxWidth: .infinity, alignment: .leading)
                Text(middle).frame(maxWidth: .infinity, alignment: .center)
                right.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(foregroundColor)
        .lineLimit(1)
        .padding(.leading, isHeader ? headerPaddingLeft : footerPaddingLeft)
        .padding(.trailing, isHeader ? headerPaddingRight : footerPaddingRight)
    }

    private func readerTipText(_ value: Int, date: Date) -> String {
        var time: String { date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        var battery: Int {
            let level = UIDevice.current.batteryLevel
            return level >= 0 ? Int((level * 100).rounded()) : 100
        }
        var progressText: String { String(format: "%.1f%%", chapterProgress * 100) }
        switch value {
        case 1: return model.title
        case 2: return time
        case 3: return batteryGlyph(for: battery)
        case 4: return "\(currentPage)/\(totalPages)"
        case 5: return progressText
        case 6: return "\(currentPage)/\(totalPages)  \(progressText)"
        case 7: return book.name
        case 8: return "\(time) \(batteryGlyph(for: battery))"
        case 9: return "\(time) \(battery)%"
        case 10: return "\(battery)%"
        case 11: return "\(model.currentChapterNumber)/\(model.directory.readableIndices.count)"
        default: return ""
        }
    }

    private func batteryGlyph(for percentage: Int) -> String {
        switch percentage {
        case 85...: "▰▰▰▰"
        case 60..<85: "▰▰▰▱"
        case 35..<60: "▰▰▱▱"
        case 15..<35: "▰▱▱▱"
        default: "▱▱▱▱"
        }
    }

    private func performPendingSheetTransition() {
        guard let pending = pendingSheetTransition else { return }
        pendingSheetTransition = nil
        switch pending {
        case .sheet(let sheet): activeSheet = sheet
        case .tableOfContents: showsTableOfContents = true
        case .readerMenu: showsReaderMenu = true
        }
    }

    private var readerChromeTint: Color {
        .primary
    }

    private var isNightChrome: Bool {
        palette.resolved.base.id == "night"
    }

    private var isEInkChrome: Bool {
        themeMode == "3"
    }

    private var chapterProgress: Double {
        let count = model.directory.readableIndices.count
        guard count > 0, model.currentChapterNumber > 0 else { return 0 }
        return (Double(model.currentChapterNumber - 1) + chapterPageFraction) / Double(count)
    }

    private var chapterPageFraction: Double {
        guard model.hasLoadedCurrentChapter, !model.content.isEmpty else { return 0 }
        guard totalPages > 1 else { return 1 }
        return min(max(Double(max(currentPage - 1, 0)) / Double(totalPages - 1), 0), 1)
    }


    private var readerTopChrome: some View {
        HStack(spacing: 10) {
            ReaderChromeCircleButton(
                icon: "chevron.backward",
                label: "返回",
                isNight: isNightChrome,
                isEInk: isEInkChrome
            ) {
                dismiss()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(book.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    if model.isOfflineCopy {
                        Text("离线副本").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(model.title)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if model.loadedFromCache {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("已缓存")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            HStack(spacing: 2) {
                let bookmarks = currentBookmarks
                let bookmarkSaved = !bookmarks.isEmpty
                ReaderChromeCircleButton(
                    icon: bookmarkSaved ? "bookmark.fill" : "bookmark",
                    label: "书签",
                    isNight: isNightChrome,
                    isEInk: isEInkChrome,
                    isAccent: bookmarkSaved,
                    iconSize: 14
                ) {
                    switch bookmarks.count {
                    case 0: addBookmark()
                    case 1: removeBookmarks(bookmarks)
                    default: bookmarksToRemove = bookmarks
                    }
                }
                .accessibilityValue(bookmarkSaved ? "已添加" : "添加当前位置")
                .accessibilityHint(bookmarkSaved ? "移除当前位置的书签" : "保存当前位置")
                .disabled(isSavingBookmark || !model.hasLoadedCurrentChapter)

                readerMoreMenu
            }
        }
        .foregroundStyle(readerChromeTint)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background {
            ReaderFrostedChromeBackground(isNight: isNightChrome, isEInk: isEInkChrome)
                .ignoresSafeArea(edges: .top)
                .shadow(
                    color: isEInkChrome ? .clear : Color.black.opacity(isNightChrome ? 0.34 : 0.05),
                    radius: 12,
                    x: 0,
                    y: 4
                )
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(isEInkChrome ? Color.primary.opacity(0.2) : ReaderChromePalette.hairline)
                .frame(height: 0.5)
        }
    }

    private var readerMoreMenu: some View {
        Menu {
            if model.commentsTarget(at: model.currentIndex) != nil {
                Button("本章评论", systemImage: "text.bubble") {
                    openChapterComments(at: model.currentIndex)
                }
                .accessibilityIdentifier("reader.chapterComments")
            }
            if usesCloudProgress {
                Button("跨设备续读", systemImage: "icloud") {
                    showsReaderMenu = false
                    activeSheet = .cloudProgress
                    if let local = currentCloudPosition { cloud.check(local) }
                }
            }
            Button("本章净化", systemImage: "wand.and.stars") {
                showsReaderMenu = false
                activeSheet = .purification
            }
            if !model.hasImageContent {
                Button("AI 净化与改写", systemImage: "sparkles") {
                    showsReaderMenu = false
                    activeSheet = .aiPurify
                }
                .disabled(!model.canAIRefineContent)
            }
            Button("搜索正文", systemImage: "magnifyingglass") {
                showsReaderMenu = false
                activeSheet = .search
            }
            if isLocalEPUB {
                Button(EPUBReadingMode.original.title, systemImage: "book") {
                    showsReaderMenu = false
                    checkpointReadingActivity()
                    let point = isListeningCurrentBook ? followTracker.spokenOffset : readerPosition
                    originalLayoutAnchor = EPUBTextAnchor(text: model.content, offset: point)
                    sessionEPUBMode = .original
                }
                Button("本章插图", systemImage: "photo.on.rectangle") {
                    showsReaderMenu = false
                    illustrationChapter = model.currentChapter
                }
            }
            Button("书签列表", systemImage: "bookmark") {
                showsReaderMenu = false
                activeSheet = .bookmarks
            }
            if model.hasImageContent {
                comicModePicker
                comicSpeedPicker
                Button(comicAutoPaging ? "暂停自动翻页" : "自动翻页",
                       systemImage: comicAutoPaging ? "pause" : "play", action: toggleComicAutoPaging)
            } else if isAutoReading {
                Button("自动阅读调速", systemImage: "speedometer") {
                    showsReaderMenu = false
                    activeSheet = .autoRead
                }
                Button("停止自动阅读", systemImage: "stop", role: .destructive) {
                    isAutoReading = false
                }
            } else {
                Button("自动阅读", systemImage: "play") {
                    showsReaderMenu = false
                    activeSheet = .autoRead
                }
            }
            Divider()
            Button(isNightChrome ? "切换为日间" : "切换为夜间", systemImage: isNightChrome ? "sun.max" : "moon") {
                palette.toggleNight()
            }
            .disabled(themeMode == "3")
        } label: {
            ReaderChromeCircleIcon(
                systemName: "ellipsis",
                isNight: isNightChrome,
                isEInk: isEInkChrome,
                iconSize: 15
            )
        }
        .buttonStyle(ReaderTactileButtonStyle())
        .accessibilityLabel("更多")
    }

    private var speakingRole: DialogueScript.Role {
        guard let name = speech.speaker else { return .narration }
        if name == DialogueScript.Role.narration.label { return .narration }
        if name == DialogueScript.Role.dialogue.label { return .dialogue }
        return .named(name)
    }

    private var hasActiveSpeechSleepTimer: Bool {
        speech.sleepTimerRemainingSeconds > 0 || speechChaptersRemaining > 0
    }

    private var speechSleepTimerLabel: String {
        var parts: [String] = []
        if speech.sleepTimerRemainingSeconds > 0 {
            let clock = ReaderSpeechController.formattedSleepTimerClock(seconds: speech.sleepTimerRemainingSeconds)
            parts.append(speech.isPaused ? "\(clock)（已暂停）" : clock)
        }
        if speechChaptersRemaining > 0 {
            parts.append("剩 \(speechChaptersRemaining) 章")
        }
        if parts.isEmpty { return "定时停止" }
        return "定时 " + parts.joined(separator: " · ")
    }

    private var speechSleepTimerMenu: some View {
        let active = hasActiveSpeechSleepTimer
        return Menu {
            if active {
                Button("关闭定时", role: .destructive) {
                    ttsTimer = 0
                    ttsChapterTimer = 0
                    speechChaptersRemaining = 0
                    speech.setSleepTimer(minutes: 0)
                }
                Divider()
            }
            Section("按时间定时") {
                ForEach([15, 20, 30, 45, 60], id: \.self) { minutes in
                    Button {
                        ttsTimer = minutes
                        speech.setSleepTimer(minutes: minutes)
                    } label: {
                        if speech.sleepTimerRemainingSeconds > 0 && ttsTimer == minutes {
                            Label("\(minutes) 分钟", systemImage: "checkmark")
                        } else {
                            Text("\(minutes) 分钟")
                        }
                    }
                }
            }
            Section("按章节定时") {
                ForEach([(1, "读完本章停止"), (2, "读完 2 章停止"), (3, "读完 3 章停止")], id: \.0) { count, title in
                    Button {
                        ttsChapterTimer = count
                        speechChaptersRemaining = count
                    } label: {
                        if speechChaptersRemaining > 0 && ttsChapterTimer == count {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: active ? "moon.fill" : "timer")
                    .font(.system(size: 11, weight: .semibold))
                Text(speechSleepTimerLabel)
                    .font(.system(size: 12, weight: active ? .semibold : .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(active ? (isEInkChrome ? Color.primary : ReadingTheme.coral) : Color.secondary)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(
                active
                    ? (isEInkChrome ? Color.primary.opacity(0.08) : ReadingTheme.coral.opacity(isNightChrome ? 0.22 : 0.14))
                    : Color.primary.opacity(isNightChrome ? 0.10 : 0.06),
                in: Capsule()
            )
            .overlay {
                if active && isEInkChrome {
                    Capsule().strokeBorder(Color.primary.opacity(0.28), lineWidth: 0.75)
                }
            }
        }
        .accessibilityIdentifier("reader.speech.sleepTimer")
        .accessibilityLabel(speechSleepTimerLabel)
    }

    private var speechControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 2) {
                Button(action: openCastSettings) {
                    HStack(spacing: 10) {
                        if speech.speaker != nil && !isEInkChrome {
                            CastAvatar(role: speakingRole, size: 36)
                        } else {
                            Image(systemName: "waveform").font(.headline).frame(width: 34, height: 36)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(speech.speaker ?? "单人朗读").font(.subheadline.weight(.semibold)).lineLimit(1)
                                Image(systemName: "chevron.right").font(.caption2.bold())
                            }
                            Text(speech.playbackNotice ?? (speech.speaker == nil ? "设置多人朗读" : "调整角色与音色"))
                                .font(.caption).opacity(0.72).lineLimit(2)
                        }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("多人朗读设置")
                .accessibilityValue(speech.speaker ?? "单人朗读")
                .disabled(castLoad != nil || speech.awaitsContinuation)
                Spacer(minLength: 2)
                speechStep(-1)
                Button(action: speech.togglePlaybackPause) {
                    Image(systemName: speech.isPaused ? "play.fill" : "pause.fill")
                        .font(.body.weight(.bold)).frame(width: 38, height: 38)
                        .background(readerChromeTint.opacity(0.10), in: Circle())
                        .frame(width: 44, height: 44)
                }.accessibilityLabel(speech.isPaused ? "继续朗读" : "暂停朗读")
                speechStep(1)
            }
            HStack(spacing: 8) {
                speechSleepTimerMenu
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 8)
    }

    private func speechStep(_ direction: Int) -> some View {
        let forward = direction > 0
        let effectiveRanges = speechPageRanges.isEmpty ? readerPageRanges : speechPageRanges
        let currentPageIndex = speechPageRanges.isEmpty
            ? (effectiveRanges.firstIndex { followTracker.spokenOffset < NSMaxRange($0) } ?? 0)
            : speechPageIndex
        let page = currentPageIndex + direction
        let hasPage = effectiveRanges.indices.contains(page)
        let pageLabel = hasPage ? (forward ? "下一页" : "上一页") : (forward ? "下一章" : "上一章")
        return Button {
            if !readAloudByPage {
                if forward { speech.nextSegment() } else { speech.previousSegment() }
            } else if hasPage {
                if speechPageRanges.isEmpty { speechPageRanges = effectiveRanges }
                let offset = effectiveRanges[page].location
                speechStartGeneration &+= 1
                speechPageIndex = page
                followTracker.updateSpokenLocation(chapterIndex: model.currentIndex, offset: offset)
                listeningManager.updateSpokenOffset(offset, chapterIndex: model.currentIndex, chapterTitle: model.title)
                readerPosition = offset
                readerJumpPosition = offset
                speech.restartWhenReady { speakPage(at: page) }
            } else {
                moveSpeechToChapter(direction: direction)
            }
        } label: {
            Image(systemName: forward ? "forward.fill" : "backward.fill")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(speech.awaitsContinuation || (readAloudByPage && !hasPage && model.navigationIndex(direction: direction) == nil))
        .accessibilityLabel(readAloudByPage ? pageLabel : (forward ? "下一段" : "上一段"))
    }

    private var readerBottomChrome: some View {
        VStack(spacing: 0) {
            if isListeningCurrentBook {
                speechControls
                ReaderStyleDivider(isEInk: isEInkChrome, inset: 16)
            }
            if isAutoReading {
                readerAutoReadBanner
                ReaderStyleDivider(isEInk: isEInkChrome, inset: 16)
            }

            ReaderChapterSlider(
                directory: model.directory,
                currentNumber: model.currentChapterNumber,
                progress: chapterProgress,
                canGoPrevious: model.canGoPrevious,
                canGoNext: model.canGoNext,
                isNight: isNightChrome,
                isEInk: isEInkChrome,
                onStepChapter: { direction in moveChapter(direction) }
            ) { index in
                if index != model.currentIndex { navigate(to: index) }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            ReaderStyleDivider(isEInk: isEInkChrome, inset: 16)

            LazyVGrid(columns: readerToolbarColumns, spacing: 6) {
                readerChromeAction("list.bullet", "目录") {
                    showsReaderMenu = false
                    showsTableOfContents = true
                }
                if model.canEditContent {
                    readerChromeAction("arrow.triangle.2.circlepath", "换源", action: openSourceSwitch)
                        .accessibilityIdentifier("reader.changeSource")
                        .accessibilityValue(book.originName)
                }
                if model.hasImageContent {
                    readerChromeAction(comicAutoPaging ? "pause.fill" : "play.fill",
                                       comicAutoPaging ? "暂停翻页" : "自动翻页",
                                       isActive: comicAutoPaging, action: toggleComicAutoPaging)
                } else {
                    readerChromeAction(
                        isListeningCurrentBook ? "stop.fill" : "headphones",
                        isListeningCurrentBook ? "停止" : "朗读",
                        isActive: isListeningCurrentBook,
                        action: isListeningCurrentBook ? stopSpeechIfNeeded : toggleSpeech
                    )
                }
                readerChromeAction("textformat.size", "外观") {
                    showsReaderMenu = false
                    activeSheet = .appearance
                }
                readerChromeAction("gearshape", "设置") {
                    showsReaderMenu = false
                    activeSheet = .settings
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
        .foregroundStyle(readerChromeTint)
        .frame(maxWidth: 560)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background {
            ReaderFrostedChromeBackground(
                isNight: isNightChrome,
                isEInk: isEInkChrome,
                cornerRadius: 26
            )
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    private var readerToolbarColumns: [GridItem] {
        let actions = model.canEditContent ? 5 : 4
        let count = dynamicTypeSize.isAccessibilitySize ? (actions + 1) / 2 : actions
        return Array(repeating: GridItem(.flexible(), spacing: 0), count: count)
    }

    private func readerChromeAction(_ icon: String, _ title: String, isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: min(toolbarIconSize - 2, 23), weight: .medium))
                    .foregroundStyle(isActive ? ReadingTheme.coral : Color.primary.opacity(0.9))
                    .frame(width: 44, height: 28)
                    .background {
                        if isActive {
                            Capsule().fill(ReadingTheme.coral.opacity(isNightChrome ? 0.22 : 0.14))
                        }
                    }
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? ReadingTheme.coral : Color.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(ReaderTactileButtonStyle())
        .accessibilityLabel(title)
    }

    private var readerBrightnessBinding: Binding<Double> {
        Binding(
            get: { readerBrightness },
            set: { value in
                followsSystemBrightness = false
                readerBrightness = value
                storedReaderBrightness = value
                UIScreen.main.brightness = CGFloat(value)
            }
        )
    }

    private func moveChapter(_ direction: Int, fromPageEdge: Bool = false) {
        stopSpeechIfNeeded()
        showsReaderMenu = false
        saveChapterBoundary()
        readerJumpPosition = nil
        if direction < 0 { model.goPrevious(position: fromPageEdge ? Int.max : 0) } else { model.goNext() }
        readerPosition = model.requestedPosition
    }

    private func requestNextChapter() {
        if pageAnimation == 3 {
            guard model.canGoNext else { isAutoReading = false; return }
            Task { await model.extendContinuousReading(direction: 1, rules: model.usesReplaceRules ? replaceRules.rules : []) }
            return
        }
        guard model.canGoNext, model.hasContinuationWindow else {
            isAutoReading = false
            return
        }
        if model.isContinuationWindowReady {
            isWaitingForNextChapter = false
            readerRenderRevision &+= 1
        } else {
            isWaitingForNextChapter = true
        }
    }

    private func requestPreviousChapter() {
        guard model.canGoPrevious, model.hasPreviousWindow else { return }
        if model.isPreviousWindowReady {
            advanceToPreparedPreviousChapter()
        } else {
            isWaitingForPreviousChapter = true
        }
    }

    private func advanceToPreparedPreviousChapter() {
        guard model.canGoPrevious, model.hasPreviousWindow, model.isPreviousWindowReady else { return }
        isWaitingForPreviousChapter = false
        saveChapterBoundary()
        readerJumpPosition = nil
        let position = max(model.previousContent.utf16.count - 1, 0)
        readerPosition = position
        model.promotePrevious(position: position)
    }

    private func startAutoReading() {
        stopSpeechIfNeeded()
        showsReaderMenu = false
        isAutoReading = true
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenOn || isAutoReading || comicAutoPaging
            || (readAloudWakeLock && speech.isSpeaking)
    }

    private func pageDidChange() {
        saveProgress()
        checkpointReadingActivity()
    }

    private func saveChapterBoundary(at position: Int? = nil) {
        saveProgress(immediate: true, at: position)
        checkpointReadingActivity()
    }

    private func checkpointReadingActivity() {
        guard enableReadRecord, readerSessionActive, scenePhase == .active else { return }
        // Navigation can replace the chapter synchronously before this task starts.
        Task { [activity, book, chapter = model.currentChapter, now = Date()] in
            await activity.checkpoint(book, chapterIndex: chapter?.index, chapterTitle: chapter?.title, now: now)
        }
    }


    private var readerAutoReadBanner: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isEInkChrome ? Color.primary : ReadingTheme.coral)
                Text("自动阅读中")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("\(autoReadSpeed)s/屏")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Color.primary.opacity(isNightChrome ? 0.10 : 0.06),
                        in: Capsule()
                    )
            }
            Spacer(minLength: 6)
            Button {
                showsReaderMenu = false
                activeSheet = .autoRead
            } label: {
                Text("调速")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 28)
                    .background(
                        Color.primary.opacity(isNightChrome ? 0.11 : 0.065),
                        in: Capsule()
                    )
            }
            .buttonStyle(ReaderTactileButtonStyle())
            .accessibilityLabel("调整自动阅读速度")

            Button {
                isAutoReading = false
            } label: {
                Text("停止")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isEInkChrome ? Color.primary : Color.red)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 28)
                    .background(
                        isEInkChrome
                            ? Color.primary.opacity(0.08)
                            : Color.red.opacity(isNightChrome ? 0.20 : 0.11),
                        in: Capsule()
                    )
            }
            .buttonStyle(ReaderTactileButtonStyle())
            .accessibilityLabel("停止自动阅读")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var autoReadControls: some View {
        ReadingNavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    autoReadSpeedCard
                    autoReadPrimaryActions
                    autoReadShortcutCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
            .background(ReaderChromePalette.sheetBackground(isEInk: isEInkChrome).ignoresSafeArea())
            .navigationTitle("自动阅读")
            .navigationBarTitleDisplayMode(.inline)
            .readerStyleNavigationBar(isEInk: isEInkChrome)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        activeSheet = nil
                    } label: {
                        Text("继续阅读")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
            }
        }
        .readerStageBoundary()
        .readingPresentationDetents([.medium])
        .readingPresentationDragIndicator()
        .readerSheetAllowsInlineScrolling()
    }

    private var autoReadSpeedCard: some View {
        ReaderStyleCard(
            title: "自动翻页速度",
            detail: autoReadPaceDescription,
            isEInk: isEInkChrome
        ) {
            VStack(spacing: 11) {
                HStack(spacing: 0) {
                    Button {
                        autoReadSpeed = max(1, autoReadSpeed - 1)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(autoReadSpeed <= 1 ? Color.secondary.opacity(0.4) : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ReaderTactileButtonStyle())
                    .disabled(autoReadSpeed <= 1)
                    .accessibilityLabel("加快翻页速度")

                    Rectangle()
                        .fill(Color.primary.opacity(isEInkChrome ? 0.2 : 0.11))
                        .frame(width: 0.5, height: 18)

                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(autoReadSpeed)")
                            .font(.system(size: 20, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .readingNumericTransition()
                        Text("秒 / 屏")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 108)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("每屏 \(autoReadSpeed) 秒")

                    Rectangle()
                        .fill(Color.primary.opacity(isEInkChrome ? 0.2 : 0.11))
                        .frame(width: 0.5, height: 18)

                    Button {
                        autoReadSpeed = min(120, autoReadSpeed + 1)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(autoReadSpeed >= 120 ? Color.secondary.opacity(0.4) : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(ReaderTactileButtonStyle())
                    .disabled(autoReadSpeed >= 120)
                    .accessibilityLabel("减慢翻页速度")
                }
                .background(
                    ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )

                HStack(spacing: 8) {
                    ForEach(Self.autoReadSpeedPresets, id: \.seconds) { preset in
                        let isSelected = autoReadSpeed == preset.seconds
                        Button {
                            autoReadSpeed = preset.seconds
                        } label: {
                            VStack(spacing: 1) {
                                Text("\(preset.seconds)s")
                                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                Text(preset.label)
                                    .font(.system(size: 10, weight: .medium))
                                    .opacity(isSelected ? 0.85 : 0.72)
                            }
                            .foregroundStyle(isSelected ? ReadingTheme.onAccent : Color.primary.opacity(0.86))
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(
                                isSelected
                                    ? ReadingTheme.accentFill
                                    : ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(isSelected ? ReadingTheme.selectionBorder : .clear, lineWidth: 0.75)
                            }
                        }
                        .buttonStyle(ReaderTactileButtonStyle())
                        .accessibilityLabel("\(preset.label)，\(preset.seconds) 秒")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }

                HStack(spacing: 10) {
                    Image(systemName: "hare")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Slider(
                        value: Binding(
                            get: { Double(autoReadSpeed) },
                            set: { autoReadSpeed = max(1, min(Int($0.rounded()), 120)) }
                        ),
                        in: 1...120,
                        step: 1
                    )
                    .tint(ReadingTheme.accent)
                    .accessibilityLabel("自动翻页速度")
                    .accessibilityValue("\(autoReadSpeed) 秒每屏")

                    Image(systemName: "tortoise")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                Text("数值越小翻页越快，表示自动阅读一屏所用的秒数（1–120 秒）。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    private var autoReadPrimaryActions: some View {
        HStack(spacing: 10) {
            if isAutoReading {
                Button {
                    activeSheet = nil
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("继续自动阅读")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(ReadingTheme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                        ReadingTheme.accentFill,
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(ReadingTheme.selectionBorder, lineWidth: 0.75)
                    }
                }
                .buttonStyle(ReaderTactileButtonStyle())

                Button(role: .destructive) {
                    isAutoReading = false
                    activeSheet = nil
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("停止自动阅读")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(isEInkChrome ? Color.primary : Color.red)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                        isEInkChrome
                            ? ReaderChromePalette.cardBackground(isEInk: true)
                            : Color.red.opacity(isNightChrome ? 0.18 : 0.10),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(
                                isEInkChrome ? Color.primary.opacity(0.28) : Color.red.opacity(0.26),
                                lineWidth: 0.75
                            )
                    }
                }
                .buttonStyle(ReaderTactileButtonStyle())
            } else {
                Button {
                    activeSheet = nil
                    startAutoReading()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("开始自动阅读")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(ReadingTheme.onAccent)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(
                        ReadingTheme.accentFill,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(ReadingTheme.selectionBorder, lineWidth: 0.75)
                    }
                }
                .buttonStyle(ReaderTactileButtonStyle())
            }
        }
    }

    private var autoReadShortcutCard: some View {
        HStack(spacing: 8) {
            autoReadShortcutButton("list.bullet", "目录") {
                pendingSheetTransition = .tableOfContents
                activeSheet = nil
            }
            autoReadShortcutButton("menubar.rectangle", "主菜单") {
                pendingSheetTransition = .readerMenu
                activeSheet = nil
            }
            autoReadShortcutButton("textformat.size", "外观") {
                pendingSheetTransition = .sheet(.appearance)
                activeSheet = nil
            }
            autoReadShortcutButton("gearshape", "设置") {
                pendingSheetTransition = .sheet(.settings)
                activeSheet = nil
            }
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(ReaderChromePalette.cardBackground(isEInk: isEInkChrome))
                .shadow(
                    color: isEInkChrome ? .clear : Color.black.opacity(0.03),
                    radius: 8,
                    x: 0,
                    y: 2
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    isEInkChrome ? Color.primary.opacity(0.22) : ReaderChromePalette.hairline,
                    lineWidth: isEInkChrome ? 0.75 : 0.5
                )
        }
    }

    private func autoReadShortcutButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(ReaderTactileButtonStyle())
        .accessibilityLabel(title)
    }

    private static let autoReadSpeedPresets: [(seconds: Int, label: String)] = [
        (5, "极快"),
        (10, "适中"),
        (18, "舒适"),
        (30, "慢读")
    ]

    private var autoReadPaceDescription: String {
        switch autoReadSpeed {
        case ...6: "快速 · \(autoReadSpeed)s/屏"
        case 7...15: "适中 · \(autoReadSpeed)s/屏"
        case 16...35: "舒适 · \(autoReadSpeed)s/屏"
        default: "舒缓 · \(autoReadSpeed)s/屏"
        }
    }


    private var styleControls: some View {
        ReadingNavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    styleQuickLayoutCard
                    if !model.hasImageContent {
                        ReaderStyleCard(title: "阅读布局", isEInk: isEInkChrome) {
                            Picker("阅读布局", selection: $pageLayoutMode) {
                                ForEach(ReaderPageLayoutMode.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("reader.pageLayoutMode")
                            .padding(12)
                            Text(pageAnimation == 3 ? "滚动阅读使用单页，切换到翻页模式后生效。" : "自动模式在宽屏并排显示两页。空间不足时会切回单页。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 12)
                        }
                    }
                    styleBackgroundCard
                    if showBrightness && !isEInkChrome {
                        styleBrightnessCard
                    }
                    stylePageAnimationCard
                    styleTypographyCard
                    styleAdvancedLayoutSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .background(ReaderChromePalette.sheetBackground(isEInk: isEInkChrome).ignoresSafeArea())
            .readingScrollDismissesKeyboard()
            .navigationTitle("阅读样式")
            .navigationBarTitleDisplayMode(.inline)
            .readerStyleNavigationBar(isEInk: isEInkChrome)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        activeSheet = nil
                    } label: {
                        Text("完成")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
            }
        }
        .readingPhotoPicker(isPresented: $showsBackgroundPicker) { data in
            guard let target = backgroundPickerTarget else { return }
            backgroundPickerTarget = nil
            Task {
                do { try await palette.backgrounds.saveImage(data, for: target) }
                catch is CancellationError { }
                catch { backgroundError = error.localizedDescription }
            }
        } onError: { error in
            backgroundPickerTarget = nil
            backgroundError = error.localizedDescription
        }
        .readerStageBoundary()
        .readingPresentationDetents([.medium, .large])
        .readingPresentationDragIndicator()
        .readerSheetAllowsInlineScrolling()
    }

    private var styleQuickLayoutCard: some View {
        ReaderStyleCard(
            title: "快速排版",
            detail: "\(Int(fontSize)) pt · \(lineSpacingPresetTitle)",
            isEInk: isEInkChrome
        ) {
            HStack(spacing: 0) {
                Button {
                    fontSize = max(5, fontSize - 1)
                } label: {
                    Image(systemName: "textformat.size.smaller")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(fontSize <= 5 ? Color.secondary.opacity(0.4) : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ReaderTactileButtonStyle())
                .disabled(fontSize <= 5)
                .accessibilityLabel("减小字号")

                Rectangle()
                    .fill(Color.primary.opacity(isEInkChrome ? 0.2 : 0.11))
                    .frame(width: 0.5, height: 18)

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(Int(fontSize))")
                        .font(.system(size: 16, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .readingNumericTransition()
                    Text("字号")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 76)
                .accessibilityElement(children: .combine)

                Rectangle()
                    .fill(Color.primary.opacity(isEInkChrome ? 0.2 : 0.11))
                    .frame(width: 0.5, height: 18)

                Button {
                    fontSize = min(50, fontSize + 1)
                } label: {
                    Image(systemName: "textformat.size.larger")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(fontSize >= 50 ? Color.secondary.opacity(0.4) : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ReaderTactileButtonStyle())
                .disabled(fontSize >= 50)
                .accessibilityLabel("增大字号")
            }
            .background(
                ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 9)

            ReaderStyleDivider(isEInk: isEInkChrome)

            HStack(spacing: 10) {
                Text("行距")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                ReaderStyleSegmentedPill(
                    options: [
                        .init(value: 0, title: "紧凑"),
                        .init(value: 1, title: "标准"),
                        .init(value: 2, title: "宽松")
                    ],
                    selectedValue: lineSpacingPresetIndex,
                    isEInk: isEInkChrome
                ) { preset in
                    switch preset {
                    case 0: lineSpacing = 6
                    case 1: lineSpacing = 12
                    default: lineSpacing = 22
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)

            ReaderStyleDivider(isEInk: isEInkChrome)

            HStack(spacing: 10) {
                ReaderStyleIconBadge(systemName: "text.alignleft", isEInk: isEInkChrome)
                Text("两端对齐")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Toggle("两端对齐", isOn: $fullJustify)
                    .labelsHidden()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
    }

    private var styleBackgroundCard: some View {
        let appearance = palette.resolved
        let preset = appearance.preset
        let status = isEInkChrome ? "E-Ink 黑白" : "\(appearance.slot.title) · \(palette.linked ? "已联动" : "未联动")"
        let enabled = Binding(
            get: { palette.backgrounds.isEnabled(for: preset) },
            set: { palette.backgrounds.setEnabled($0, for: preset) }
        )
        return ReaderStyleCard(title: "阅读背景", detail: "\(preset.name) · \(status)", isEInk: isEInkChrome) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(ReaderStylePreset.legadoDefaults) { swatch in
                            ReaderStylePresetSwatch(
                                preset: swatch,
                                isSelected: preset.id == swatch.id,
                                hasImages: palette.backgrounds.hasImages(for: swatch),
                                isEInk: isEInkChrome
                            ) {
                                backgroundError = nil
                                palette.choose(swatch.id)
                            }
                            .id(swatch.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                }
                .onAppear { proxy.scrollTo(preset.id, anchor: .center) }
                .onChange(of: preset.id) { proxy.scrollTo($0, anchor: .center) }
            }

            ReaderStyleDivider(isEInk: isEInkChrome)
            HStack(spacing: 12) {
                Button { enabled.wrappedValue.toggle() } label: {
                    HStack(spacing: 12) {
                        ReaderStyleIconBadge(systemName: "photo.fill", isEInk: isEInkChrome)
                        Text("使用自定义背景").font(.system(size: 14, weight: .medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ReaderTactileButtonStyle())
                .accessibilityHidden(true)

                Toggle("使用自定义背景", isOn: enabled)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("使用背景图片")
            }
            .padding(.horizontal, 14)

            ForEach(ReaderBackgroundSlot.allCases, id: \.self) { slot in
                ReaderStyleDivider(isEInk: isEInkChrome)
                backgroundImageRow(for: preset, slot: slot)
                ReaderStyleDivider(isEInk: isEInkChrome)
                backgroundTextColorRow(for: preset, slot: slot)
            }

            if let backgroundError {
                ReaderStyleDivider(isEInk: isEInkChrome)
                Text(backgroundError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
    }

    private func backgroundImageRow(for preset: ReaderStylePreset, slot: ReaderBackgroundSlot) -> some View {
        let target = ReaderBackgroundTarget(preset, slot)
        let configured = palette.backgrounds.file(for: target) != nil
        return HStack(spacing: 12) {
            Button {
                backgroundError = nil
                backgroundPickerTarget = target
                showsBackgroundPicker = true
            } label: {
                HStack(spacing: 12) {
                    ReaderStyleIconBadge(systemName: "photo", isEInk: isEInkChrome)
                    Text("\(slot.title)背景图片").font(.system(size: 14, weight: .medium))
                    Spacer(minLength: 0)
                    Text(configured ? "已设置" : "选择").font(.subheadline).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(ReaderTactileButtonStyle())
            .accessibilityLabel("\(configured ? "更换" : "选择")\(slot.title)背景图片")
            .accessibilityIdentifier(slot == .day ? "选择背景图片" : "选择夜间背景图片")

            if configured {
                Button(role: .destructive) {
                    do {
                        try palette.backgrounds.removeImage(for: target)
                        backgroundError = nil
                    } catch { backgroundError = error.localizedDescription }
                } label: {
                    Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("删除\(slot.title)背景图片")
                .accessibilityIdentifier(slot == .day ? "删除背景图片" : "删除夜间背景图片")
            }
        }
        .padding(.horizontal, 14)
    }

    private func backgroundTextColorRow(for preset: ReaderStylePreset, slot: ReaderBackgroundSlot) -> some View {
        let target = ReaderBackgroundTarget(preset, slot)
        let backgrounds = palette.backgrounds
        let defaultColor = slot.defaultStyle(for: palette.defaultDayPreset).foreground
        return HStack(spacing: 12) {
            ReaderStyleIconBadge(systemName: "textformat", isEInk: isEInkChrome)
            ColorPicker("\(slot.title)文字颜色", selection: Binding(
                get: { Color(uiColor: backgrounds.textColor(for: target) ?? defaultColor) },
                set: { backgrounds.setTextColor(UIColor($0), for: target) }
            ), supportsOpacity: false)
            .font(.system(size: 14, weight: .medium))

            if backgrounds.textColor(for: target) != nil {
                Button("重置") { backgrounds.setTextColor(nil, for: target) }
                    .font(.subheadline)
                    .accessibilityLabel("重置\(slot.title)文字颜色")
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 14)
    }

    private var styleBrightnessCard: some View {
        ReaderStyleCard(
            title: "屏幕亮度",
            detail: followsSystemBrightness ? "跟随系统" : "\(Int((readerBrightness * 100).rounded()))%",
            isEInk: isEInkChrome
        ) {
            HStack(spacing: 10) {
                Image(systemName: "sun.min")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Slider(value: readerBrightnessBinding, in: 0.05...1.0)
                    .tint(ReadingTheme.accent)
                    .accessibilityLabel("阅读亮度")

                Image(systemName: "sun.max")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
                    .accessibilityHidden(true)

                Button {
                    followsSystemBrightness = true
                    storedReaderBrightness = 0
                    UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
                    readerBrightness = brightnessBeforeReading
                } label: {
                    Text("自动")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(followsSystemBrightness ? ReadingTheme.onAccent : Color.primary.opacity(0.85))
                        .padding(.horizontal, 11)
                        .frame(minHeight: 30)
                        .background(
                            followsSystemBrightness
                                ? ReadingTheme.accentFill
                                : ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                            in: Capsule()
                        )
                        .overlay {
                            if followsSystemBrightness {
                                Capsule().strokeBorder(ReadingTheme.selectionBorder, lineWidth: 0.75)
                            }
                        }
                }
                .buttonStyle(ReaderTactileButtonStyle())
                .accessibilityLabel("跟随系统亮度")
                .accessibilityAddTraits(followsSystemBrightness ? .isSelected : [])
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var stylePageAnimationCard: some View {
        ReaderStyleCard(
            title: "翻页动画",
            detail: Self.pageAnimationChoices.first(where: { $0.value == pageAnimation })?.title,
            isEInk: isEInkChrome
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if dynamicTypeSize.isAccessibilitySize {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.pageAnimationChoices, id: \.0) { choice in
                                pageAnimationOptionButton(choice, fixedWidth: 72)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        ForEach(Self.pageAnimationChoices, id: \.0) { choice in
                            pageAnimationOptionButton(choice, fixedWidth: nil)
                        }
                    }
                }

                Text(pageAnimation == 3
                     ? "滚动模式连续滚动；左右滑动或点击左右三分之一区域翻页，点击中间区域打开菜单。"
                     : "当前模式按整屏翻页；左右滑动或点击左右三分之一区域翻页，点击中间区域打开菜单。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
    }

    private func pageAnimationOptionButton(
        _ choice: (value: Int, title: String, icon: String),
        fixedWidth: CGFloat?
    ) -> some View {
        let isSelected = pageAnimation == choice.value
        return Button {
            pageAnimation = choice.value
        } label: {
            VStack(spacing: 6) {
                Image(systemName: choice.icon)
                    .font(.system(size: 16, weight: .medium))
                Text(choice.title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(isSelected ? ReadingTheme.onAccent : Color.primary.opacity(0.88))
            .frame(maxWidth: fixedWidth == nil ? .infinity : nil)
            .frame(width: fixedWidth, height: 58)
            .background(
                isSelected ? ReadingTheme.accentFill : ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isSelected ? ReadingTheme.selectionBorder : .clear, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(ReaderTactileButtonStyle())
        .accessibilityLabel(choice.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var styleTypographyCard: some View {
        ReaderStyleCard(
            title: "文字与字体",
            detail: fontPath.isEmpty ? "系统默认" : URL(fileURLWithPath: fontPath).lastPathComponent,
            isEInk: isEInkChrome
        ) {
            Button {
                presentFontPicker()
            } label: {
                HStack(spacing: 12) {
                    ReaderStyleIconBadge(systemName: "textformat", isEInk: isEInkChrome)
                    Text(fontPath.isEmpty ? "选择字体文件" : "更换字体文件")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(ReaderTactileButtonStyle())
            .disabled(isInstallingFont)
            .accessibilityLabel(fontPath.isEmpty ? "选择字体文件" : "更换字体文件")

            if isInstallingFont {
                ReaderStyleDivider(isEInk: isEInkChrome)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在导入字体…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            if !fontPath.isEmpty {
                ReaderStyleDivider(isEInk: isEInkChrome)
                HStack(spacing: 10) {
                    Text("当前字体")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(URL(fileURLWithPath: fontPath).lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(ReaderChromePalette.controlWellColor(isEInk: isEInkChrome), in: Capsule())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                ReaderStyleDivider(isEInk: isEInkChrome)
                Button(role: .destructive) {
                    fontPath = ""
                } label: {
                    HStack(spacing: 12) {
                        ReaderStyleIconBadge(systemName: "arrow.uturn.backward", isDestructive: true, isEInk: isEInkChrome)
                        Text("恢复默认字体")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.red)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ReaderTactileButtonStyle())
                .accessibilityLabel("恢复默认字体")
            }

            if let fontError {
                ReaderStyleDivider(isEInk: isEInkChrome)
                Text(fontError)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }

            ReaderStyleDivider(isEInk: isEInkChrome)

            HStack(spacing: 10) {
                Text("字重")
                    .font(.system(size: 14, weight: .medium))
                Spacer(minLength: 8)
                ReaderStyleSegmentedPill(
                    options: [
                        .init(value: 0, title: "正常"),
                        .init(value: 1, title: "粗体"),
                        .init(value: 2, title: "细体")
                    ],
                    selectedValue: fontWeight,
                    isEInk: isEInkChrome
                ) { fontWeight = $0 }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ReaderStyleDivider(isEInk: isEInkChrome)

            HStack(spacing: 10) {
                Text("下划线")
                    .font(.system(size: 14, weight: .medium))
                Spacer(minLength: 8)
                ReaderStyleSegmentedPill(
                    options: [
                        .init(value: 0, title: "关闭"),
                        .init(value: 1, title: "实线"),
                        .init(value: 2, title: "虚线")
                    ],
                    selectedValue: underlineMode,
                    isEInk: isEInkChrome
                ) { underlineMode = $0 }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ReaderStyleDivider(isEInk: isEInkChrome)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("段落缩进")
                        .font(.system(size: 14, weight: .medium))
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        indentQuickChip("无", value: "")
                        indentQuickChip("两格", value: "　　")
                        indentQuickChip("四格", value: "　　　　")
                    }
                }
                TextField("请输入缩进字符", text: $paragraphIndent)
                    .font(.system(size: 14))
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .accessibilityLabel("段落缩进字符")
                Text("控制每段开头的缩进，默认两个全角空格；清空后不缩进。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            ReaderStyleDivider(isEInk: isEInkChrome)
            ReaderStyleValueSlider(title: "字号", value: $fontSize, range: 5...50, isEInk: isEInkChrome) { "\(Int($0))" }
            ReaderStyleDivider(isEInk: isEInkChrome)
            ReaderStyleValueSlider(title: "字间距", value: $letterSpacing, range: -0.5...0.5, step: 0.01, isEInk: isEInkChrome) { String(format: "%.2f", $0) }
            ReaderStyleDivider(isEInk: isEInkChrome)
            ReaderStyleValueSlider(title: "行间距", value: $lineSpacing, range: 0...50, isEInk: isEInkChrome) { "\(Int($0))" }
            ReaderStyleDivider(isEInk: isEInkChrome)
            ReaderStyleValueSlider(title: "段距", value: $paragraphSpacing, range: 0...50, isEInk: isEInkChrome) { String(format: "%.1f", $0) }
        }
    }

    private func indentQuickChip(_ title: String, value: String) -> some View {
        let isSelected = paragraphIndent == value
        return Button {
            paragraphIndent = value
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? ReadingTheme.onAccent : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    isSelected
                        ? ReadingTheme.accentFill
                        : ReaderChromePalette.controlWellColor(isEInk: isEInkChrome),
                    in: Capsule()
                )
        }
        .buttonStyle(ReaderTactileButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var styleAdvancedLayoutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("高级版式")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .accessibilityAddTraits(.isHeader)

            ReaderStyleCollapsibleCard(
                title: "章节标题",
                icon: "textformat.abc",
                summary: titleModeSummary,
                isEInk: isEInkChrome,
                isExpanded: $expandsTitleStyle
            ) {
                HStack(spacing: 10) {
                    Text("标题模式")
                        .font(.system(size: 14, weight: .medium))
                    Spacer(minLength: 8)
                    ReaderStyleSegmentedPill(
                        options: [
                            .init(value: 0, title: "左对齐"),
                            .init(value: 1, title: "居中"),
                            .init(value: 2, title: "隐藏")
                        ],
                        selectedValue: titleMode,
                        isEInk: isEInkChrome
                    ) { titleMode = $0 }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "标题字号增量", value: $titleSize, range: -10...30, isEInk: isEInkChrome) { String(format: "%+.0f", $0) }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "标题上间距", value: $titleTopSpacing, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "标题下间距", value: $titleBottomSpacing, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
            }

            ReaderStyleCollapsibleCard(
                title: "正文边距",
                icon: "arrow.up.left.and.arrow.down.right",
                summary: "\(Int(paddingLeft)) · \(Int(paddingRight)) · \(Int(paddingTop)) · \(Int(paddingBottom))",
                isEInk: isEInkChrome,
                isExpanded: $expandsPageMargins
            ) {
                ReaderStyleValueSlider(title: "左边距", value: $paddingLeft, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "右边距", value: $paddingRight, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "上边距", value: $paddingTop, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "下边距", value: $paddingBottom, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
            }

            ReaderStyleCollapsibleCard(
                title: "页眉与页脚",
                icon: "rectangle.split.1x2",
                summary: headerFooterSummary,
                isEInk: isEInkChrome,
                isExpanded: $expandsHeaderFooter
            ) {
                stylePickerRow("页眉显示", selection: $headerMode) {
                    Text("状态栏显示时隐藏").tag(0)
                    Text("显示").tag(1)
                    Text("隐藏").tag(2)
                }
                ReaderStyleDivider(isEInk: isEInkChrome)
                stylePickerRow("页脚显示", selection: $footerMode) {
                    Text("显示").tag(0)
                    Text("隐藏").tag(1)
                }
                ReaderStyleDivider(isEInk: isEInkChrome)
                tipPickerRow("页眉左", selection: $tipHeaderLeft)
                ReaderStyleDivider(isEInk: isEInkChrome)
                tipPickerRow("页眉中", selection: $tipHeaderMiddle)
                ReaderStyleDivider(isEInk: isEInkChrome)
                tipPickerRow("页眉右", selection: $tipHeaderRight)
                ReaderStyleDivider(isEInk: isEInkChrome)
                tipPickerRow("页脚左", selection: $tipFooterLeft)
                ReaderStyleDivider(isEInk: isEInkChrome)
                tipPickerRow("页脚中", selection: $tipFooterMiddle)
                ReaderStyleDivider(isEInk: isEInkChrome)
                tipPickerRow("页脚右", selection: $tipFooterRight)
                ReaderStyleDivider(isEInk: isEInkChrome)
                styleToggleRow("页眉分隔线", isOn: $showHeaderLine)
                ReaderStyleDivider(isEInk: isEInkChrome)
                styleToggleRow("页脚分隔线", isOn: $showFooterLine)
                ReaderStyleDivider(isEInk: isEInkChrome)

                styleSubgroupLabel("页眉边距")
                ReaderStyleValueSlider(title: "左边距", value: $headerPaddingLeft, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "右边距", value: $headerPaddingRight, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "上边距", value: $headerPaddingTop, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "下边距", value: $headerPaddingBottom, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)

                styleSubgroupLabel("页脚边距")
                ReaderStyleValueSlider(title: "左边距", value: $footerPaddingLeft, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "右边距", value: $footerPaddingRight, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "上边距", value: $footerPaddingTop, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
                ReaderStyleDivider(isEInk: isEInkChrome)
                ReaderStyleValueSlider(title: "下边距", value: $footerPaddingBottom, range: 0...100, isEInk: isEInkChrome) { "\(Int($0))" }
            }
        }
    }

    private var lineSpacingPresetIndex: Int {
        if lineSpacing <= 7 { return 0 }
        if lineSpacing < 18 { return 1 }
        return 2
    }

    private var lineSpacingPresetTitle: String {
        switch lineSpacingPresetIndex {
        case 0: "紧凑"
        case 1: "标准"
        default: "宽松"
        }
    }

    private var titleModeSummary: String {
        switch titleMode {
        case 1: "居中"
        case 2: "隐藏"
        default: "左对齐"
        }
    }

    private var headerFooterSummary: String {
        let header = headerMode == 1 ? "页眉开" : (headerMode == 2 ? "页眉关" : "页眉自动")
        let footer = footerMode == 0 ? "页脚开" : "页脚关"
        return "\(header) · \(footer)"
    }

    private func styleSubgroupLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 2)
    }

    private func styleToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .labelsHidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func stylePickerRow<SelectionValue: Hashable, Content: View>(
        _ title: String,
        selection: Binding<SelectionValue>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Picker(title, selection: selection, content: content)
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(ReadingTheme.accent)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func tipPickerRow(_ title: String, selection: Binding<Int>) -> some View {
        stylePickerRow(title, selection: selection) {
            ForEach(Self.readerTipChoices, id: \.0) { value, name in
                Text(name).tag(value)
            }
        }
    }

    private func presentFontPicker() {
        guard !isInstallingFont else { return }
        fontError = nil
        // Present UIDocumentPickerViewController directly via UIKit using `.item`
        // and multi-selection so Files enables all font files regardless of
        // third-party UTI overrides and always offers an explicit "Open" action.
        ReadingDocumentPickerPresenter.present(
            contentTypes: [.item],
            allowsMultipleSelection: true
        ) { files in
            installPickedFonts(files)
        }
    }

    private func installPickedFonts(_ files: [SecurityScopedImportURL]) {
        guard !files.isEmpty else { return }
        isInstallingFont = true
        fontError = nil
        Task {
            let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                var installedName: String?
                var lastError: Error?
                for file in files {
                    do {
                        guard !file.isDirectory else { throw ReaderFontError.invalidFontFile }
                        let data = try file.readData()
                        let name = try ReaderFontStore.install(
                            data: data,
                            filename: file.url.lastPathComponent,
                            sourceURL: file.url
                        )
                        if installedName == nil { installedName = name }
                    } catch {
                        lastError = error
                    }
                }
                if let installedName { return .success(installedName) }
                return .failure(lastError ?? ReaderFontError.invalidFontFile)
            }.value
            isInstallingFont = false
            switch result {
            case .success(let installed):
                fontPath = installed
                fontRevision &+= 1
                fontError = nil
            case .failure(let error):
                fontError = error.localizedDescription
            }
        }
    }

    private static let pageAnimationChoices: [(value: Int, title: String, icon: String)] = [
        (0, "覆盖", "rectangle.on.rectangle"),
        (1, "滑动", "rectangle.portrait.and.arrow.right"),
        (2, "仿真", "book.closed"),
        (3, "滚动", "arrow.up.and.down"),
        (4, "无动画", "rectangle")
    ]

    private static let readerTipChoices: [(Int, String)] = [
        (0, "无"), (7, "书名"), (1, "标题"), (2, "时间"), (3, "电量"),
        (10, "电量%"), (4, "页数"), (5, "进度(%)"), (11, "进度(xx/yyy)"),
        (6, "页数及进度"), (8, "时间及电量"), (9, "时间及电量%")
    ]


    private var clickActions: [Int] {
        [clickActionTL, clickActionTC, clickActionTR, clickActionML, 0, clickActionMR, clickActionBL, clickActionBC, clickActionBR]
            .map(ReaderTapZone.normalized)
    }

    private var clickActionSettings: some View {
        ReaderClickActionsSheet { activeSheet = nil }
    }

    private func handleTapAction(_ action: Int) {
        guard textSelection == nil else { textSelection = nil; return }
        switch action {
        case 0: showsReaderMenu.toggle()
        case 3: if model.canGoNext { moveChapter(1) }
        case 4: if model.canGoPrevious { moveChapter(-1) }
        case 5: speech.previousSegment()
        case 6: speech.nextSegment()
        case 7: addBookmark()
        case 8: openContentEditor()
        case 9:
            showsReaderMenu = false
            stopSpeechForContentChange()
            let updatedBook = model.toggleReplaceRules(position: readerPosition)
            saveReaderSetting(updatedBook) { $0.useReplaceRule = updatedBook.readConfig?.useReplaceRule }
        case 10:
            showsReaderMenu = false
            showsTableOfContents = true
        case 11:
            showsReaderMenu = false
            activeSheet = .search
        case 13:
            if speech.isSpeaking || speech.isPaused {
                speech.togglePlaybackPause()
            } else {
                toggleSpeech()
            }
        default: break
        }
    }


    private var readerSettings: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    Toggle("两端对齐", isOn: $fullJustify)
                    Toggle("长按选字与划线", isOn: $readerTextSelection)
                        .accessibilityIdentifier("reader.textSelection")
                    Toggle("重新分段", isOn: Binding(
                        get: { model.usesParagraphResegmentation },
                        set: { value in
                            guard value != model.usesParagraphResegmentation else { return }
                            stopSpeechForContentChange()
                            let updatedBook = model.toggleParagraphResegmentation(position: readerPosition)
                            saveReaderSetting(updatedBook) { $0.reSegment = value }
                        }
                    ))
                    .accessibilityIdentifier("readerResegmentToggle")
                    Picker("简繁转换", selection: $chineseConverterType) {
                        ForEach(ChineseConverterMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .accessibilityIdentifier("readerChineseConverterPicker")
                    Button("编辑本章正文", action: openContentEditor)
                    .disabled(!model.canEditContent || model.content.isEmpty)
                    Button("重新获取本章") {
                        activeSheet = nil
                        refreshCurrentChapter()
                    }
                    .disabled(model.isLoading || !model.canEditContent)
                    if model.canEditContent {
                        Toggle("本章加载失败时自动查找其他书源", isOn: $findsReadableChapter)
                            .accessibilityIdentifier("reader.automaticChapterLookup")
                        Toggle("书源失效时自动切换可用源", isOn: $autoRecoverSource)
                            .accessibilityIdentifier("reader.autoRecoverSource")
                    }
                } header: {
                    Text("正文")
                } footer: {
                    if model.isOfflineCopy {
                        Text("离线副本只读本机保存的文字。书架和云端的阅读位置保持不变。")
                    } else if !model.canEditContent {
                        Text("本地 TXT / EPUB 直接读取原文件。本章编辑与网络刷新仅对网络书籍开放。")
                    } else if findsReadableChapter {
                        Text("加载失败时会用书名搜索已启用的同类书源。找到本章后可先预览，确认后才换源。")
                    }
                }

                Section("翻页与外观") {
                    Toggle("外设翻页（键盘 / 翻页器 / 手柄）", isOn: $hardwarePaging)
                    Toggle("音量键翻页", isOn: $volumePaging)
                    Toggle("阅读配色与应用联动", isOn: palette.$linked)
                }
                Section("屏幕") {
                    Picker("屏幕方向", selection: $screenOrientation) {
                        Text("跟随系统").tag("0")
                        Text("竖向").tag("1")
                        Text("横向").tag("2")
                        Text("跟随传感器").tag("3")
                        Text("反向竖屏").tag("4")
                        Text("反向横屏").tag("5")
                    }
                    Toggle("阅读时不自动锁屏", isOn: $keepScreenOn)
                    if #available(iOS 16.0, *) {
                        Toggle("阅读时隐藏小横条", isOn: $hideHomeIndicator)
                    }
                    Toggle("隐藏状态栏", isOn: $hideStatusBar)
                    Toggle("显示亮度调节", isOn: $showBrightness)
                    Button("跟随系统亮度") {
                        followsSystemBrightness = true
                        storedReaderBrightness = 0
                        UIScreen.main.brightness = CGFloat(brightnessBeforeReading)
                        readerBrightness = brightnessBeforeReading
                    }
                }

                Section("朗读") {
                    Button(action: openCastSettings) {
                        HStack {
                            Label("多人朗读", systemImage: "person.2.fill")
                            Spacer()
                            Text(cast.profile.enabled ? "已开启" : "未开启").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("reader.cast")
                    .disabled(castLoad != nil || speech.awaitsContinuation)
                    Picker("全局朗读引擎", selection: globalTTSEngineBinding) {
                        Text("系统 TTS").tag("")
                        Text(EdgeSpeechSynthesizer.engineName).tag(EdgeSpeechSynthesizer.engineTag)
                        if offlineInstallation.isInstalled {
                            Text(OfflineSpeechSynthesizer.engineName).tag(OfflineSpeechSynthesizer.engineTag)
                        }
                        ForEach(voiceBanks.installed) { bank in
                            Text(bank.preferred.name).tag(bank.tag)
                        }
                        ForEach(httpTTSEngines) { engine in
                            Text(engine.name).tag(String(engine.id))
                        }
                    }
                    Picker("本书朗读引擎", selection: bookTTSEngineBinding) {
                        Text("跟随全局").tag("__global__")
                        Text("系统 TTS").tag("")
                        Text(EdgeSpeechSynthesizer.engineName).tag(EdgeSpeechSynthesizer.engineTag)
                        if offlineInstallation.isInstalled {
                            Text(OfflineSpeechSynthesizer.engineName).tag(OfflineSpeechSynthesizer.engineTag)
                        }
                        ForEach(voiceBanks.installed) { bank in
                            Text(bank.preferred.name).tag(bank.tag)
                        }
                        ForEach(httpTTSEngines) { engine in
                            Text(engine.name).tag(String(engine.id))
                        }
                    }
                    if activeTTSEngineTag == EdgeSpeechSynthesizer.engineTag {
                        EdgeSpeechVoicePicker(selection: $edgeSpeechVoice)
                    }
                    if !offlineInstallation.isInstalled {
                        OfflineSpeechModelControls(installation: offlineInstallation)
                    }
                    DisclosureGroup("离线多音色语音包") {
                        VoiceBankControls()
                    }
                    Picker("系统声音", selection: $systemTTSVoice) {
                        Text("系统默认中文声音").tag("")
                        ForEach(systemTTSVoices, id: \.identifier) { voice in
                            Text("\(voice.name)（\(voice.language)）").tag(voice.identifier)
                        }
                    }
                    Toggle("跟随系统语速", isOn: $ttsFollowSystem)
                    Stepper("朗读语速：\(ttsSpeechRate)", value: $ttsSpeechRate, in: 0...45)
                        .disabled(ttsFollowSystem)
                    Toggle("按页朗读", isOn: $readAloudByPage)
                    Toggle("流式播放在线音频", isOn: $streamReadAloudAudio)
                    Toggle("朗读时保持亮屏", isOn: $readAloudWakeLock)
                    Toggle("导航/提示中断后自动续播", isOn: $ttsResumeAfterInterruption)
                    Toggle("忽略音频焦点", isOn: $ignoreAudioFocus)
                    Toggle("忽略焦点时仍在来电时暂停", isOn: $pauseReadAloudWhilePhoneCalls)
                        .disabled(!ignoreAudioFocus)
                    Toggle("媒体上一首/下一首切换章节", isOn: $mediaButtonPerNext)
                    Stepper("按时间定时：\(ttsTimer) 分钟", value: $ttsTimer, in: 0...180)
                    Picker("按章节定时停止", selection: $ttsChapterTimer) {
                        Text("关闭").tag(0)
                        Text("读完本章停止").tag(1)
                        Text("读完 2 章停止").tag(2)
                        Text("读完 3 章停止").tag(3)
                        Text("读完 5 章停止").tag(5)
                        Text("读完 10 章停止").tag(10)
                    }
                    if speech.sleepTimerRemainingSeconds > 0 {
                        let caption = ReaderSpeechController.formattedSleepTimerCaption(seconds: speech.sleepTimerRemainingSeconds)
                        Text("本次朗读还剩 \(caption)\(speech.isPaused ? "（已暂停）" : "")")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if ttsTimer > 0 && !speech.hasActivePlayback {
                        Text("开始朗读后将在 \(ttsTimer) 分钟后自动停止")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if speechChaptersRemaining > 0 {
                        Text("将在读完剩余 \(speechChaptersRemaining) 章后自动停止")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let error = speech.errorMessage {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section("操作") {
                    if model.hasImageContent {
                        comicModePicker
                        Toggle("自动翻页", isOn: $comicAutoPaging)
                        comicSpeedPicker
                        Text("双指或双击缩放，长按开启或暂停自动翻页。拖动或缩放时会自动暂停。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Button("自动阅读设置") {
                            pendingSheetTransition = .sheet(.autoRead)
                            activeSheet = nil
                        }
                        Button("点击区域设置") {
                            pendingSheetTransition = .sheet(.clickActions)
                            activeSheet = nil
                        }
                    }
                }
            }
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .alert("阅读设置未保存", isPresented: readerSettingErrorPresented(inSettings: true)) {
                Button("好", role: .cancel) { readerSettingSaveError = nil }
            } message: { Text(readerSettingSaveError ?? "") }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { activeSheet = nil }
                }
            }
        }
        .readingPresentationDetents([.medium, .large])
        .readingPresentationDragIndicator()
        .readerSheetAllowsInlineScrolling()
    }


    private func openContentEditor() {
        guard model.canEditContent, let chapter = model.currentChapter else { return }
        stopSpeechForContentChange()
        showsReaderMenu = false
        editedChapter = chapter
        editedContent = model.editableContent
        contentEditError = nil
        if activeSheet == .settings {
            pendingSheetTransition = .sheet(.editor)
            activeSheet = nil
        } else {
            activeSheet = .editor
        }
    }

    private var contentEditor: some View {
        ReadingNavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $editedContent)
                    .font(.body.monospaced())
                    .disabled(model.isLoading || isSavingContent)
                    .padding(8)
                if let contentEditError {
                    Text(contentEditError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle(editedChapter?.title ?? model.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { activeSheet = nil }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("重置") { refreshEditorFromSource() }
                        .disabled(model.isLoading || isSavingContent)
                    Button("保存") { saveEditedContent() }
                        .disabled(model.isLoading || isSavingContent || editedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func refreshCurrentChapter() {
        stopSpeechIfNeeded()
        Task {
            await model.load(rules: replaceRules.rules, forceRefresh: true)
            readerPosition = min(readerPosition, model.content.utf16.count)
        }
    }

    private func refreshEditorFromSource() {
        guard let chapter = editedChapter, chapter.id == model.currentChapter?.id else {
            contentEditError = ReaderViewModel.ChapterEditError.chapterChanged.localizedDescription
            return
        }
        contentEditError = nil
        Task {
            guard chapter.id == model.currentChapter?.id else { return }
            await model.load(rules: replaceRules.rules, forceRefresh: true)
            guard activeSheet == .editor, chapter.id == editedChapter?.id, chapter.id == model.currentChapter?.id else { return }
            if let error = model.currentChapterError {
                contentEditError = error
            } else {
                editedContent = model.editableContent
            }
        }
    }

    private func saveEditedContent() {
        guard let chapter = editedChapter, !isSavingContent else { return }
        isSavingContent = true
        contentEditError = nil
        Task { [editedContent] in
            defer { isSavingContent = false }
            do {
                try await model.saveEditedContent(editedContent, for: chapter)
                if model.currentChapter?.id == chapter.id {
                    readerPosition = min(readerPosition, model.content.utf16.count)
                }
                if activeSheet == .editor, editedChapter?.id == chapter.id { activeSheet = nil }
            } catch {
                contentEditError = error.localizedDescription
            }
        }
    }


    private var tableOfContents: some View {
        ReaderTableOfContents(
            directory: model.directory, hierarchy: model.epubHierarchy, currentIndex: model.currentIndex, bookTitle: book.name,
            bookURL: model.book.bookUrl, sourceID: model.offlineCopy?.origin ?? model.onlineSourceID, configuration: model.chapterConfiguration,
            cache: model.chapterCache, descending: $tocDescending, collapsed: $collapsedEPUBEntries
        ) { index in
            if index != model.currentIndex { navigate(to: index) }
            showsTableOfContents = false
        }
    }

    private var usesCloudProgress: Bool {
        syncReadingProgress && model.onlineSourceID != nil && model.imageSource.bookSourceType == 0 && library.contains(book)
    }

    private var currentCloudPosition: BookProgress? {
        guard let chapter = model.chapterForProgress else { return nil }
        let stored = library.books.first { $0.id == book.id } ?? book
        var value = BookProgress(book: stored)
        if value.durChapterIndex != model.currentIndex || value.durChapterPos != readerPosition || value.durChapterTime == 0 {
            value.durChapterTime = Int64(Date().timeIntervalSince1970 * 1000)
        }
        value.durChapterIndex = model.currentIndex
        value.durChapterTitle = chapter.title
        value.durChapterPos = max(0, readerPosition)
        value.epubLocation = nil
        return value
    }

    private func checkCloudOnExit() {
        if usesCloudProgress, cloud.conflict == nil, let local = currentCloudPosition { cloud.check(local) }
    }

    private func progressLabel(_ value: BookProgress) -> String {
        let date = Date(timeIntervalSince1970: Double(value.durChapterTime) / 1000)
        return (value.durChapterTitle ?? "章节序号 \(value.durChapterIndex)") + " · 章内位置 \(value.durChapterPos)\n" + date.formatted(date: .abbreviated, time: .standard)
    }

    private var cloudProgressSheet: some View {
        ReadingNavigationStack {
            List {
                if cloud.busy { ProgressView("正在同步") }
                if !cloud.status.isEmpty { Text(cloud.status) }
                if let choice = cloud.conflict, let local = currentCloudPosition {
                    Section("本机") {
                        Text(progressLabel(local))
                        Button("保留本机位置并上传") { cloud.keepLocal(local) }.disabled(cloud.busy)
                    }
                    Section("云端") {
                        Text(progressLabel(choice.remote.progress))
                        if let target = choice.remote.progress.destination(in: model.chapters) {
                            Button("从云端位置继续") {
                                var accepted = choice.remote.progress
                                accepted.durChapterIndex = target.index
                                accepted.durChapterTitle = model.chapters[target.index].title
                                guard cloud.accept(accepted) else { cloud.check(local); return }
                                navigate(to: target.index, position: target.position, remembering: false)
                                returnPoint = nil
                                activeSheet = nil
                            }.disabled(cloud.busy)
                        } else { Text("本机目录没有对应章节，请先更新目录或检查书源。") }
                    }
                }
                Button("重新检查") { if let local = currentCloudPosition { cloud.check(local) } }.disabled(cloud.busy)
            }
            .navigationTitle("跨设备续读")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { activeSheet = nil } } }
        }
    }

    @ViewBuilder
    private var aiPurifySheet: some View {
        if let chapter = model.currentChapter {
            ReaderAIPurifySheet(
                book: book,
                chapter: chapter,
                chapterContent: model.editableContent,
                hasAIModifiedContent: model.hasAIModifiedContent,
                onRuleSaved: {
                    stopSpeechForContentChange()
                    let enabling = !model.usesReplaceRules
                    model.replaceReadingRules(replaceRules.rules, at: readerPosition, enableForBook: true)
                    if enabling { saveReaderSetting(model.book) { $0.useReplaceRule = true } }
                },
                onApplyRewrite: { rewritten in
                    stopSpeechForContentChange()
                    try await model.saveAIRewrittenContent(rewritten, for: chapter)
                    readerPosition = min(readerPosition, model.content.utf16.count)
                    selectionNotice = "已应用 AI 改写"
                },
                onRestoreOriginal: {
                    stopSpeechForContentChange()
                    try await model.restoreOriginalChapterContent(for: chapter, rules: replaceRules.rules)
                    readerPosition = min(readerPosition, model.content.utf16.count)
                    selectionNotice = "已恢复本章原文"
                }
            )
        }
    }

    private var purificationSheet: some View {
        ReadingNavigationStack {
            List {
                if model.canAIRefineContent {
                    Section("AI 净化与改写") {
                        Button {
                            pendingSheetTransition = .sheet(.aiPurify)
                            activeSheet = nil
                        } label: {
                            Label("打开 AI 净化与改写", systemImage: "sparkles")
                        }
                        if model.hasAIModifiedContent, let chapter = model.currentChapter {
                            Button("恢复本章原文", role: .destructive) {
                                stopSpeechForContentChange()
                                Task {
                                    try? await model.restoreOriginalChapterContent(for: chapter, rules: replaceRules.rules)
                                    readerPosition = min(readerPosition, model.content.utf16.count)
                                    selectionNotice = "已恢复本章原文"
                                    activeSheet = nil
                                }
                            }
                        }
                    }
                }
                let changePreviews = model.changePreviews
                if !model.hasLoadedCurrentChapter { ProgressView("正在读取章节") }
                else if changePreviews.isEmpty { Text(model.usesReplaceRules ? "本章没有规则改动文字" : "本书尚未开启净化") }
                ForEach(replaceRules.rules.filter { rule in changePreviews.contains { $0.ruleID == rule.id } }) { rule in
                    DisclosureGroup(rule.name) {
                        ForEach(Array(changePreviews.filter { $0.ruleID == rule.id }.enumerated()), id: \.offset) { _, sample in
                            Text(sample.isTitle ? "标题" : "正文").font(.caption)
                            Text("原文　" + sample.before)
                            Text("替换后　" + (sample.after.isEmpty ? "（空）" : sample.after))
                        }
                        Button("仅在本书停用") { changeBookRule(rule.id, disabled: true) }
                    }
                }
                if !library.contains(book) {
                    Text("本书尚未加入书架，规则开关仅在本次阅读生效。").font(.footnote)
                }
                let disabled = replaceRules.rules.filter { book.readConfig?.disabledReplaceRuleIDs?.contains($0.id) == true }
                if !disabled.isEmpty {
                    Section("本书已停用") {
                        ForEach(disabled) { rule in Button("恢复「\(rule.name)」") { changeBookRule(rule.id, disabled: false) } }
                    }
                }
            }
            .navigationTitle("本章净化")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { activeSheet = nil } } }
        }
    }

    private func changeBookRule(_ id: Int64, disabled: Bool) {
        stopSpeechForContentChange()
        let updated = model.setRule(id, disabled: disabled, position: readerPosition)
        saveReaderSetting(updated) { config in
            var ids = config.disabledReplaceRuleIDs ?? []
            if disabled { ids.insert(id) } else { ids.remove(id) }
            config.disabledReplaceRuleIDs = ids.isEmpty ? nil : ids
        }
    }

    private func bookSearch(query: String) -> some View {
        var displayed = [model.currentIndex: model.content]
        if pageAnimation == 3 {
            for chapter in model.visibleScrollChapters where chapter.error == nil {
                displayed[chapter.id] = chapter.content
            }
        }
        let target = LibraryPassageView.Target(book: book, chapters: model.chapters,
                                               displayed: displayed, converterMode: model.chineseConverterMode,
                                               offlineCopy: model.offlineCopy)
        return LibraryPassageView(current: target, initialQuery: query) { index, position in
            navigate(to: index, position: position)
            selectionSheet = nil
            activeSheet = nil
        }
    }

    private var contentSearchSheet: some View {
        ReadingNavigationStack {
            Group {
                if contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ReadingUnavailableView("搜索正文", systemImage: "magnifyingglass", description: Text("输入本章正文关键字"))
                } else if contentSearchResults.isEmpty {
                    ReadingUnavailableView.search(text: contentSearchQuery)
                } else {
                    List(contentSearchResults) { paragraph in
                        Button {
                            navigate(to: model.currentIndex, position: paragraph.id)
                            activeSheet = nil
                        } label: {
                            Text(paragraph.text)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink("全书") {
                        bookSearch(query: contentSearchQuery)
                    }
                }
            }
            .navigationTitle("正文搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $contentSearchQuery, prompt: "搜索本章")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { activeSheet = nil }
                }
            }
        }
    }

    private var contentSearchResults: [ReaderParagraph] {
        let query = contentSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return model.paragraphs.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var bookmarksSheet: some View {
        ReadingNavigationStack {
            Group {
                let bookmarks = activity.bookmarks(for: book)
                if bookmarks.isEmpty {
                    ReadingUnavailableView(
                        "本书还没有书签",
                        systemImage: "bookmark",
                        description: Text("阅读时点击顶部书签按钮即可记录当前位置。")
                    )
                } else {
                    List(bookmarks) { bookmark in
                        Button {
                            jump(to: bookmark)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(bookmark.chapterName).font(.headline).foregroundStyle(.primary)
                                if !bookmark.bookText.isEmpty {
                                    Text(bookmark.bookText).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                }
                                if !bookmark.content.isEmpty {
                                    Text(bookmark.content).font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                                }
                                Text("位置 \(bookmark.chapterPosition)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .bookmarkHighlightBar(bookmark)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { Task { await activity.removeBookmark(bookmark) } }
                        }
                    }
                }
            }
            .navigationTitle("书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { activeSheet = nil } } }
        }
    }

    private var currentBookmarks: [Bookmark] {
        let page = currentPage - 1
        let range = pageAnimation != 3 && readerPageRanges.indices.contains(page) ? readerPageRanges[page] : nil
        return model.bookmarks(at: readerPosition, in: activity.bookmarks, pageRange: range)
    }

    private func addBookmark() {
        guard currentBookmarks.isEmpty, model.hasLoadedCurrentChapter, let chapter = model.currentChapter else { return }
        let currentBook = book
        let position = readerPosition
        let content = model.content
        saveBookmarkChange {
            await activity.addBookmark(book: currentBook, chapter: chapter, position: position, content: content)
        }
    }

    private func removeBookmarks(_ bookmarks: [Bookmark]) {
        saveBookmarkChange { await activity.removeBookmarks(bookmarks) }
    }

    private func saveBookmarkChange(_ change: @escaping @MainActor () async -> Void) {
        guard !isSavingBookmark else { return }
        isSavingBookmark = true
        Task {
            defer { isSavingBookmark = false }
            await change()
        }
    }

    private func jump(to bookmark: Bookmark) {
        guard let index = bookmark.resolvedChapterIndex(in: model.chapters) else { return }
        var position = bookmark.chapterPosition
        if bookmark.isHighlight {
            if model.currentIndex == index, model.hasLoadedCurrentChapter {
                position = HighlightRangeResolver.resolve(bookmark, in: model.content)?.location ?? position
            } else {
                pendingHighlightJump = bookmark
            }
        }
        navigate(to: index, position: position)
        activeSheet = nil
    }


    private func navigate(to index: Int, position: Int = 0, remembering: Bool = true) {
        guard model.chapters.indices.contains(index), !model.chapters[index].isVolume else { return }
        let target = max(0, position)
        let currentPosition = model.hasLoadedCurrentChapter ? readerPosition : model.requestedPosition
        guard index != model.currentIndex || target != currentPosition else { return }
        if remembering, returnPoint == nil, let chapter = model.currentChapter { returnPoint = (chapter, currentPosition) }
        stopSpeechForContentChange()
        saveChapterBoundary()
        readerJumpPosition = nil
        readerPosition = target
        if index != model.currentIndex || !model.hasLoadedCurrentChapter {
            model.select(index: index, position: target)
        } else {
            let generation = model.chapterLoadGeneration
            DispatchQueue.main.async {
                if model.chapterLoadGeneration == generation { readerJumpPosition = target }
            }
        }
    }

    private func saveProgress(immediate: Bool = false, at boundary: Int? = nil) {
        guard let chapter = model.chapterForProgress else { return }
        let position = boundary ?? readerPosition
        let currentBook = book
        progressSaveGeneration &+= 1
        progressSaveTask?.cancel()
        progressSaveTask = Task { @MainActor [weak library] in
            if !immediate { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard !Task.isCancelled, let library else { return }
            await library.updateProgress(for: currentBook, chapter: chapter, position: position)
        }
    }


    private var castChapter: String { model.currentChapter?.id ?? String(model.currentIndex) }

    private func openCastSettings() {
        if speech.hasActivePlayback {
            castEdit = (speech.castPosition ?? readerPosition, speech.isSpeaking, model.chapterLoadGeneration)
            if speech.isSpeaking { speech.togglePlaybackPause() }
        }
        if activeSheet == .settings {
            pendingSheetTransition = .sheet(.cast)
            activeSheet = nil
        } else {
            activeSheet = .cast
        }
    }

    private func closeCastSettings(changed: Bool) {
        guard let edit = castEdit else { return }
        castEdit = nil
        guard readerSessionActive, speech.hasActivePlayback else { return }
        if changed && model.hasLoadedCurrentChapter && edit.generation == model.chapterLoadGeneration {
            speechStartGeneration &+= 1
            speech.restartWhenReady {
                configureSpeech()
                startConfiguredSpeech(from: edit.offset)
            }
        }
        if edit.resume && speech.isPaused { speech.togglePlaybackPause() }
    }

    private func installForegroundSpeechHandlers() {
        speech.onPlaybackUnitFinished = {
            guard isListeningCurrentBook else {
                stopSpeechIfNeeded()
                return
            }
            if speech.isReadingByPage { continueSpeechToNextPage() }
            else { continueSpeechToNextChapter() }
        }
        speech.onNextChapter = { moveSpeechToChapter(direction: 1) }
        speech.onPreviousChapter = { moveSpeechToChapter(direction: -1) }
        speech.onRemoteStop = stopSpeechIfNeeded
        speech.onSleepTimerExpired = stopSpeechIfNeeded
    }

    private func makeBackgroundContinuationConfig() -> ListeningSessionManager.BackgroundContinuationConfig {
        let engineKind: ListeningSessionManager.BackgroundContinuationConfig.EngineKind
        if let synth = selectedSynthesisEngine {
            switch synth {
            case .offline: engineKind = .offline
            case .bank(let voice): engineKind = .bank(voice)
            case .edge(let voice): engineKind = .edge(voice)
            }
        } else if let http = selectedHTTPEngine {
            engineKind = .http(http)
        } else if !hasLoadedSpeechEngines, let attachedSpeechEngineKind {
            engineKind = attachedSpeechEngineKind
        } else {
            engineKind = .system
        }
        let pendingPageEndOffset: Int?
        if speech.isReadingByPage && !speech.awaitsContinuation {
            let pages = speechPageRanges.isEmpty ? readerPageRanges : speechPageRanges
            let pageIndex = speechPageRanges.isEmpty
                ? (pages.firstIndex { followTracker.spokenOffset < NSMaxRange($0) } ?? -1)
                : speechPageIndex
            if pages.indices.contains(pageIndex) {
                let end = NSMaxRange(pages[pageIndex])
                pendingPageEndOffset = end < model.content.utf16.count ? end : nil
            } else {
                pendingPageEndOffset = nil
            }
        } else {
            pendingPageEndOffset = nil
        }
        return .init(
            engineKind: engineKind,
            replaceRules: replaceRules.rules,
            usesReplaceRules: model.usesReplaceRules,
            chineseConverterMode: model.chineseConverterMode,
            followsSystemRate: ttsFollowSystem,
            speechRate: ttsSpeechRate,
            streamsHTTPAudio: streamReadAloudAudio,
            voiceIdentifier: systemTTSVoice,
            ignoresAudioFocus: ignoreAudioFocus,
            pausesForPhoneCalls: pauseReadAloudWhilePhoneCalls,
            resumeTransientInterruptions: ttsResumeAfterInterruption,
            mediaButtonPerNext: mediaButtonPerNext,
            remainingChapters: speechChaptersRemaining,
            pendingPageEndOffset: pendingPageEndOffset,
            library: library
        )
    }

    private var activeSpeechEngineDisplayLabel: String {
        if cast.profile.enabled { return "多人朗读" }
        if let synth = selectedSynthesisEngine { return synth.name }
        if let http = selectedHTTPEngine { return http.name }
        return "系统语音"
    }

    private func stopSpeechIfNeeded() {
        castLoad?.cancel()
        castLoad = nil
        castEdit = nil
        speechStartGeneration &+= 1
        speechStartPoint = nil
        startsSpeechFromEPUB = false
        pendingPageSpeechPosition = nil
        followTracker.reset()
        if isListeningCurrentBook || !speech.hasActivePlayback {
            speech.onPlaybackUnitFinished = nil
            speech.stop()
            if listeningManager.isTracking(bookURL: book.bookUrl) {
                listeningManager.clearSession()
            }
        }
        speechChaptersRemaining = 0
        attachedSpeechEngineKind = nil
    }

    private func stopSpeechForContentChange() {
        stopSpeechIfNeeded()
        isAutoReading = false
    }

    private func restartSpeechAfterReaderLayoutChange() {
        readerPageRanges = []
        guard model.hasLoadedCurrentChapter, isListeningCurrentBook || pendingPageSpeechPosition != nil else { return }
        speechStartGeneration &+= 1
        speech.restartWhenReady {
            configureSpeech()
            startConfiguredSpeech()
        }
    }

    private func toggleSpeech() {
        isAutoReading = false
        if isListeningCurrentBook {
            if speech.isPaused {
                speech.togglePlaybackPause()
                return
            }
            if speech.isSpeaking || pendingPageSpeechPosition != nil {
                stopSpeechIfNeeded()
                return
            }
        } else if speech.hasActivePlayback {
            // Handing off from a different book's background listening session.
            listeningManager.stopSession()
        }
        installForegroundSpeechHandlers()
        configureSpeech()
        startSpeechTimers()
        startConfiguredSpeech()
    }

    private func resumePageSpeechAfterLayout() {
        guard let position = pendingPageSpeechPosition else { return }
        if speech.isSpeaking || speech.isPaused {
            speech.continueWhenReady { startConfiguredSpeech(from: position) }
        } else {
            startConfiguredSpeech(from: position)
        }
    }

    private func startConfiguredSpeech(from position: Int? = nil) {
        guard !model.hasImageContent, !model.content.isEmpty else {
            stopSpeechIfNeeded()
            return
        }
        let startPosition = position ?? readerPosition
        pendingPageSpeechPosition = nil
        attachedSpeechEngineKind = nil
        let generation = model.chapterLoadGeneration
        let chapter = model.currentIndex
        let byPage = readAloudByPage
        let content = model.content
        installForegroundSpeechHandlers()
        followTracker.beginSession(chapterIndex: chapter, offset: startPosition)
        listeningManager.updateForegroundSession(
            book: model.book,
            source: model.onlineSourceID.flatMap { sourceLibrary.source(id: $0) },
            chapters: model.chapters,
            chapterIndex: chapter,
            chapterTitle: model.title,
            spokenOffset: startPosition,
            engineLabel: activeSpeechEngineDisplayLabel
        )
        cast.open(model.book)
        if cast.profile.enabled && !cast.isPrepared(content: content, chapter: castChapter) {
            speech.beginContinuation()
            castLoad?.cancel()
            let identifier = castChapter
            castLoad = Task { @MainActor in
                let ready = await cast.prepare(content: content, chapter: identifier)
                guard !Task.isCancelled else { return }
                castLoad = nil
                guard speech.awaitsContinuation else { return }
                guard ready, generation == model.chapterLoadGeneration, content == model.content else {
                    stopSpeechIfNeeded()
                    return
                }
                speech.continueWhenReady { startConfiguredSpeech(from: startPosition) }
            }
            return
        }
        speech.onPlaybackUnitFinished = {
            guard generation == model.chapterLoadGeneration, chapter == model.currentIndex, content == model.content else {
                stopSpeechIfNeeded()
                return
            }
            if byPage { continueSpeechToNextPage() }
            else { continueSpeechToNextChapter() }
        }
        if byPage {
            // The next chapter can start before UIKit has laid out its pages.
            speechPageRanges = position == nil && !readerPageRanges.isEmpty
                ? readerPageRanges : readerTextConfiguration(spreadGap: readerViewport.gap).speechPageRanges(viewport: readerViewport.size)
            guard !speechPageRanges.isEmpty else {
                pendingPageSpeechPosition = startPosition
                return
            }
            let pageIndex = speechPageRanges.firstIndex { startPosition < NSMaxRange($0) }
                ?? max(speechPageRanges.count - 1, 0)
            speechPageIndex = pageIndex
            speakPage(at: pageIndex, from: startPosition)
            return
        }
        if cast.profile.enabled {
            speech.speakCast(cast.parts(range: nil, engines: httpTTSEngines, startAt: startPosition), from: startPosition)
            return
        }
        let offset = position ?? model.paragraphID(at: startPosition) ?? 0
        let (text, start) = model.speechText(from: offset)
        speechStartPoint = (start, offset)
        if let engine = selectedSynthesisEngine {
            speech.speakSynthesized(
                engine,
                text: text,
                continuesAcrossChapters: true,
                startSegment: start
            )
        } else if let engine = selectedHTTPEngine {
            speech.speakHTTP(
                engine: engine,
                text: text,
                continuesAcrossChapters: true,
                startSegment: start
            )
            prefetchNextChapterSpeech(engine: engine)
        } else {
            speech.speak(text, continuesAcrossChapters: true, startSegment: start)
        }
    }

    private func speakPage(at index: Int, from position: Int? = nil) {
        guard speechPageRanges.indices.contains(index) else {
            continueSpeechToNextChapter()
            return
        }
        let range = speechPageRanges[index]
        guard NSMaxRange(range) <= model.content.utf16.count else {
            stopSpeechIfNeeded()
            return
        }
        let start = min(max(position ?? range.location, range.location), NSMaxRange(range))
        let pageRange = NSRange(location: start, length: max(NSMaxRange(range) - start, 0))
        guard pageRange.length > 0 else {
            continueSpeechToNextPage()
            return
        }
        followTracker.updateSpokenLocation(chapterIndex: model.currentIndex, offset: start)
        if cast.profile.enabled {
            let parts = cast.parts(range: pageRange, engines: httpTTSEngines)
            if parts.isEmpty { continueSpeechToNextPage(); return }
            speech.speakCast(parts, from: start)
            return
        }
        let pageText = ChapterInlineMedia(model.content).textForReading(model.content as NSString, range: pageRange)
        if pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continueSpeechToNextPage(); return }
        if let engine = selectedSynthesisEngine {
            speech.speakSynthesized(
                engine,
                text: pageText,
                continuesAcrossChapters: true
            )
        } else if let engine = selectedHTTPEngine {
            speech.speakHTTP(
                engine: engine,
                text: pageText,
                continuesAcrossChapters: true
            )
        } else {
            speech.speak(pageText, continuesAcrossChapters: true)
        }
    }

    @discardableResult
    private func ensureSpeechPageStateIfNeeded() -> Bool {
        if speechPageRanges.isEmpty {
            speechPageRanges = !readerPageRanges.isEmpty
                ? readerPageRanges
                : readerTextConfiguration(spreadGap: readerViewport.gap).speechPageRanges(viewport: readerViewport.size)
            if !speechPageRanges.isEmpty {
                let offset = followTracker.spokenOffset
                speechPageIndex = speechPageRanges.firstIndex { offset < NSMaxRange($0) }
                    ?? max(speechPageRanges.count - 1, 0)
            }
        }
        return speechPageRanges.indices.contains(speechPageIndex)
    }

    private func continueSpeechToNextPage() {
        guard readAloudByPage || speech.isReadingByPage, ensureSpeechPageStateIfNeeded() else {
            continueSpeechToNextChapter()
            return
        }
        // Finish the current utterance before moving to the reflowed ranges.
        // Reading from the new page start would repeat text after unfolding.
        let nextPosition = NSMaxRange(speechPageRanges[speechPageIndex])
        readerPosition = nextPosition
        if !readAloudByPage {
            guard nextPosition < model.content.utf16.count else {
                continueSpeechToNextChapter()
                return
            }
            configureSpeech()
            startConfiguredSpeech(from: nextPosition)
            return
        }
        if !readerPageRanges.isEmpty, readerPageRanges.last.map(NSMaxRange) == model.content.utf16.count {
            speechPageRanges = readerPageRanges
        }
        guard let nextPage = speechPageRanges.firstIndex(where: { NSMaxRange($0) > nextPosition }) else {
            continueSpeechToNextChapter()
            return
        }
        speechPageIndex = nextPage
        let chapterGeneration = model.chapterLoadGeneration
        let speechGeneration = speechStartGeneration
        readerJumpPosition = nil
        DispatchQueue.main.async {
            guard chapterGeneration == model.chapterLoadGeneration, speechGeneration == speechStartGeneration,
                  readAloudByPage, speech.hasActivePlayback, speechPageIndex == nextPage else { return }
            readerJumpPosition = nextPosition
        }
        speakPage(at: nextPage, from: nextPosition)
    }

    private func prefetchNextChapterSpeech(engine: HttpTTS) {
        let generation = model.chapterLoadGeneration
        let speechGeneration = speechStartGeneration
        let bookURL = model.book.bookUrl
        let chapterIndex = model.currentIndex
        Task {
            guard let content = await model.nextSpeechContent(
                rules: model.usesReplaceRules ? replaceRules.rules : []
            ), selectedHTTPEngine?.id == engine.id,
               generation == model.chapterLoadGeneration,
               speechGeneration == speechStartGeneration,
               bookURL == model.book.bookUrl, chapterIndex == model.currentIndex else { return }
            let body = content as NSString
            let prose = ChapterInlineMedia(content).textForReading(body, range: NSRange(location: 0, length: body.length))
            guard speech.isSpeaking, !cast.profile.enabled else { return }
            speech.prefetchHTTP(engine: engine, text: prose, limit: 1)
        }
    }

    private func continueSpeechToNextChapter() {
        if speechChaptersRemaining > 0 {
            speechChaptersRemaining -= 1
            if speechChaptersRemaining == 0 {
                stopSpeechIfNeeded()
                return
            }
        }
        guard model.canGoNext else {
            stopSpeechIfNeeded()
            return
        }
        moveSpeechToChapter(direction: 1)
    }

    private func moveSpeechToChapter(direction: Int) {
        guard let next = model.navigationIndex(direction: direction) else { return }
        castLoad?.cancel()
        castLoad = nil
        speech.beginContinuation()
        speechChapterLoad?.task.cancel()
        pendingPageSpeechPosition = nil
        saveChapterBoundary()
        readerJumpPosition = nil
        model.select(index: next)
        readerPosition = model.requestedPosition
        let generation = model.chapterLoadGeneration
        speechChapterLoad = (generation, Task { @MainActor in
            await loadReaderChapter(generation: generation, continuingSpeech: true)
        })
    }

    private func startSpeechTimers() {
        speechChaptersRemaining = ttsChapterTimer
        speech.setSleepTimer(minutes: ttsTimer)
    }

    private func configureSpeech() {
        speech.configure(
            followsSystemRate: ttsFollowSystem,
            speechRate: ttsSpeechRate,
            readByPage: readAloudByPage,
            streamsHTTPAudio: streamReadAloudAudio,
            voiceIdentifier: systemTTSVoice,
            ignoresAudioFocus: ignoreAudioFocus,
            pausesForPhoneCalls: pauseReadAloudWhilePhoneCalls,
            resumeTransientInterruptions: ttsResumeAfterInterruption,
            mediaButtonPerNext: mediaButtonPerNext,
            bookName: model.book.name,
            chapterTitle: model.title,
            author: model.book.author
        )
    }

    private static func globalPageAnimation() -> Int {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "pageAnim") == nil,
           let legacy = defaults.object(forKey: "readerPageAnimation") as? NSNumber {
            defaults.set(legacy.intValue, forKey: "pageAnim")
        }
        return defaults.integer(forKey: "pageAnim")
    }

    private var activeTTSEngineTag: String {
        bookTTSEngineTag ?? globalTTSEngineTag
    }

    private var globalTTSEngineTag: String {
        supportsTTSEngine(appTTSEngine) ? appTTSEngine : ""
    }

    private var globalTTSEngineBinding: Binding<String> {
        Binding(get: { globalTTSEngineTag }, set: { value in
            if supportsTTSEngine(value) { appTTSEngine = value }
        })
    }

    private var selectedSynthesisEngine: ReaderSpeechController.SynthesisEngine? {
        switch activeTTSEngineTag {
        case EdgeSpeechSynthesizer.engineTag: .edge(edgeSpeechVoice)
        case OfflineSpeechSynthesizer.engineTag: .offline
        default: VoiceBank.named(activeTTSEngineTag).map { .bank($0.preferred) }
        }
    }

    private var bookTTSEngineTag: String? {
        guard let tag = model.book.readConfig?.ttsEngine else { return nil }
        // An unavailable offline voice must not hand a book's text to a
        // network engine selected as the global default.
        if VoiceBank.named(tag) != nil, !supportsTTSEngine(tag) { return "" }
        return supportsTTSEngine(tag) ? tag : nil
    }

    private func supportsTTSEngine(_ tag: String) -> Bool {
        if tag == OfflineSpeechSynthesizer.engineTag { return offlineInstallation.isInstalled }
        if let bank = VoiceBank.named(tag) { return voiceBanks.installed.contains(bank) }
        return tag.isEmpty || tag == EdgeSpeechSynthesizer.engineTag
            || httpTTSEngines.contains { String($0.id) == tag }
    }

    private var selectedHTTPEngine: HttpTTS? {
        guard let id = Int64(activeTTSEngineTag) else { return nil }
        return httpTTSEngines.first { $0.id == id }
    }

    private var systemTTSVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var bookTTSEngineBinding: Binding<String> {
        Binding(
            get: { bookTTSEngineTag ?? "__global__" },
            set: { value in
                guard value == "__global__" || supportsTTSEngine(value) else { return }
                let updated = model.setTTSEngine(value == "__global__" ? nil : value)
                saveReaderSetting(updated) { $0.ttsEngine = updated.readConfig?.ttsEngine }
            }
        )
    }

    private func readerSettingErrorPresented(inSettings: Bool) -> Binding<Bool> {
        Binding(get: { readerSettingSaveError != nil && (activeSheet == .settings) == inSettings },
                set: { if !$0 { readerSettingSaveError = nil } })
    }

    private func saveReaderSetting(_ updated: Book, change: @escaping (inout BookReadConfig) -> Void) {
        guard library.contains(updated) else { return }
        Task {
            if !(await library.updateReadConfig(for: updated, change)) {
                readerSettingSaveError = "本次设置仅在当前阅读中生效。" + (library.errorMessage ?? "书架记录已变化，请重新打开书籍后再试。")
            }
        }
    }

    private func loadHTTPEngines() async {
        if offlineInstallation == .checking {
            let snapshot = await OfflineSpeechSynthesizer.shared.currentInstallationState()
            if !Task.isCancelled, offlineInstallation == .checking { offlineInstallation = snapshot }
        }
        await voiceBanks.refresh()
        let values = try? await HttpTTSLibraryModel.loadStoredEngines()
        guard !Task.isCancelled, let values else { return }
        httpTTSEngines = values
        hasLoadedSpeechEngines = true
        if appTTSEngine != OfflineSpeechSynthesizer.engineTag, VoiceBank.named(appTTSEngine) == nil, !supportsTTSEngine(appTTSEngine) {
            appTTSEngine = ""
        }
    }
}

#if DEBUG
private struct ReaderFailureTestLoader: ChapterContentLoading {
    func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?, maxPages: Int) async -> ChapterContentReport {
        .init(content: ProcessInfo.processInfo.arguments.contains("-uiReaderPartialFailure") ? "本章只加载了第一页正文。" : "",
              diagnostics: [.init(severity: .error, code: "content.request", message: "测试书源正文请求失败", rule: chapter.url)])
    }
}
#endif
