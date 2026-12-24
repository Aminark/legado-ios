import SwiftUI

private struct AudioChapter: Sendable {
    let title: String
    let streams: [AudioStreamRequest]
    let lyrics: [LRCLyricLine]
    let supplement: String

    // Header rules may execute JavaScript. Resolve them off the UI actor.
    static func prepare(_ report: ChapterContentReport, chapter: BookChapter, source: BookSource) async -> Self {
        let requests = await AudioBookSourceResolver().playbackStreams(rawContent: report.content, chapter: chapter, source: source)
        var lyrics: [LRCLyricLine] = []
        var paragraphs: [String] = []
        for value in [report.lyric ?? chapter.audioLyric, report.supplementalContent].compactMap({ $0 }) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let lines = LRCLyricParser().parse(text)
            if lines.isEmpty {
                if !paragraphs.contains(text) { paragraphs.append(text) }
            } else if lyrics.isEmpty {
                lyrics = lines
            }
        }
        return Self(title: report.title ?? chapter.title, streams: requests,
                    lyrics: lyrics, supplement: paragraphs.joined(separator: "\n\n"))
    }
}

/// Own the chapter transition independent of SwiftUI redraws. Remote commands
/// and end-of-item callbacks must also advance while the screen is locked.
@MainActor
private final class ReaderAudioSession: ObservableObject {
    let reader: ReaderViewModel
    let player = ReaderAudioController()
    private let library: BookLibraryModel
    private let activity: ReadingActivityModel
    @Published private(set) var chapter: AudioChapter?
    @Published private(set) var config: BookReadConfig
    @Published var saveError: String?
    private var loading: Task<Void, Never>?
    private var pendingWrite: Task<Void, Never>?
    private var active = false
    private var switching = false
    private var position: Int
    private var savedPosition: Int?
    private var lastSave = Date.distantPast
    private var listeningSince: Date?
    var recordsActivity = true

    init(reader: ReaderViewModel, library: BookLibraryModel, activity: ReadingActivityModel) {
        self.reader = reader
        self.library = library
        self.activity = activity
        position = reader.requestedPosition
        config = library.audioConfig(for: reader.book)
    }

    var mode: AudioPlayMode { AudioPlayMode(rawPreference: config.playMode) }
    var playableIndices: [Int] { AudioPlayMode.playableChapterIndices(in: reader.chapters) }
    var canGoPrevious: Bool { playableIndices.contains { $0 < reader.currentIndex } }
    var canGoNext: Bool { playableIndices.contains { $0 > reader.currentIndex } }

    func start() {
        guard !active else { return }
        active = true
        player.onNextChapter = { [weak self] in self?.move(1) }
        player.onPreviousChapter = { [weak self] in self?.move(-1) }
        player.onRetry = { [weak self] in self?.reload() }
        player.onChapterFinished = { [weak self] in
            guard let self, let index = mode.nextChapterIndex(
                current: reader.currentIndex, readableIndices: playableIndices
            ) else { return }
            select(index)
        }
        player.onProgress = { [weak self] time, playing in self?.progress(time, playing: playing) }
        player.setSpeed(config.playSpeed)
        player.setCredits(open: config.openCredits, close: config.closeCredits)
        if let current = reader.currentChapter, current.isVolume || current.isStandaloneAudioSubtitle,
           let nextPlayable = playableIndices.first(where: { $0 >= reader.currentIndex }) ?? playableIndices.first {
            reader.select(index: nextPlayable)
            position = 0
            savedPosition = nil
        }
        player.beginLoading()
        load()
    }

    func stop(onFinish: (@MainActor (ReaderViewModel) -> Void)?) {
        guard active else { return }
        loading?.cancel()
        player.stop()
        checkpoint(continuing: false)
        active = false
        reader.stopBackgroundReading()
        if let onFinish {
            Task { [pendingWrite, reader] in
                await pendingWrite?.value
                onFinish(reader)
            }
        }
    }

    func move(_ direction: Int) {
        let indices = playableIndices
        let target = direction > 0
            ? indices.first(where: { $0 > reader.currentIndex })
            : indices.last(where: { $0 < reader.currentIndex })
        if let target { select(target) }
    }

    func select(_ index: Int) {
        guard active, !switching, reader.chapters.indices.contains(index),
              !reader.chapters[index].isVolume, !reader.chapters[index].isStandaloneAudioSubtitle else { return }
        player.beginLoading()
        reader.select(index: index)
        position = 0
        savedPosition = nil
        load()
    }

    func reload(clearCache: Bool = false) {
        guard active, !switching else { return }
        player.beginLoading()
        load(forceRefresh: true, clearCache: clearCache)
    }

    private func load(forceRefresh: Bool = false, clearCache: Bool = false) {
        loading?.cancel()
        chapter = nil
        lastSave = .distantPast
        guard let current = reader.currentChapter, !current.isVolume, !current.isStandaloneAudioSubtitle else {
            player.fail("目录中没有可播放的音频章节。")
            return
        }
        loading = Task { [weak self, reader, source = reader.imageSource] in
            do {
                let report = try await reader.loadAudioChapter(forceRefresh: forceRefresh, clearCache: clearCache)
                try Task.checkCancellation()
                if let failure = report.diagnostics.first(where: { $0.severity == .error }) {
                    self?.player.fail(failure.message)
                    return
                }
                guard !report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self?.player.fail(report.diagnostics.first?.message ?? "书源未返回音频地址。")
                    return
                }
                let chapter = await AudioChapter.prepare(report, chapter: current, source: source)
                guard let self, !Task.isCancelled, active else { return }
                self.chapter = chapter
                player.load(streams: chapter.streams, book: reader.book, source: source,
                            chapterTitle: chapter.title, savedMilliseconds: position)
            } catch {
                if !Task.isCancelled { self?.player.fail(error.localizedDescription) }
            }
        }
    }

    func updateSettings(_ change: (inout BookReadConfig) -> Void) {
        change(&config)
        player.setSpeed(config.playSpeed)
        player.setCredits(open: config.openCredits, close: config.closeCredits)
        enqueue { [weak self, library, config, book = reader.book] in
            if !(await library.saveAudioConfig(config, for: book)) {
                self?.saveError = library.errorMessage ?? "无法保存听书设置。"
            }
        }
    }

    func switchPreview() -> Book {
        player.pause()
        var book = reader.bookForSourceSwitch(position: position)
        book.readConfig = config
        book.type = 1
        return book
    }

    func switchSource(from original: Book, to report: BookSourceSwitchReport, source: BookSource) async -> Bool {
        guard active, !switching, original.bookUrl == reader.book.bookUrl, original.origin == reader.book.origin,
              original.durChapterIndex == reader.currentIndex, source.bookSourceType == 1, source.enabled,
              source.chapterConfiguration == report.verifiedConfiguration else { return false }
        switching = true
        defer { switching = false }
        player.pause()
        await pendingWrite?.value
        guard active, !Task.isCancelled else { return false }
        if library.contains(original) {
            guard await library.commitSourceSwitch(oldBookURL: original.bookUrl, report: report) else { return false }
        } else {
            await library.saveAudioConfig(config, for: report.book)
        }
        guard active else { return true }
        player.beginLoading()
        reader.applySourceSwitch(report, source: source)
        position = reader.requestedPosition
        savedPosition = nil
        load()
        return true
    }

    // Write elapsed wall time, never the change in media position. Seeking and
    // higher rates must not inflate listening statistics.
    private func progress(_ time: Double, playing: Bool) {
        guard active, time.isFinite, time >= 0, time < Double(Int.max) / 1_000 else { return }
        let now = Date()
        position = Int((time * 1_000).rounded())
        if !playing || now.timeIntervalSince(lastSave) >= 5 { savePosition(at: now) }
        if !recordsActivity {
            listeningSince = nil
        } else if !playing || listeningSince.map({ now.timeIntervalSince($0) >= 30 }) == true {
            record(until: now, continuing: playing)
        } else if listeningSince == nil {
            listeningSince = now
        }
    }

    func checkpoint(continuing: Bool = true) {
        let now = Date()
        if savedPosition != nil { savePosition(at: now) }
        record(until: now, continuing: continuing)
    }

    private func record(until now: Date, continuing: Bool) {
        guard let start = listeningSince, let current = reader.currentChapter else { return }
        listeningSince = continuing && recordsActivity ? now : nil
        guard recordsActivity else { return }
        enqueue { [activity, book = reader.book] in
            await activity.recordListening(to: book, chapter: current, from: start, to: now)
        }
    }

    private func savePosition(at now: Date) {
        guard let chapter = reader.currentChapter, position != savedPosition else { return }
        savedPosition = position
        lastSave = now
        enqueue { [library, book = reader.book, position] in
            await library.updateProgress(for: book, chapter: chapter, position: position)
        }
    }

    private func enqueue(_ write: @escaping @MainActor () async -> Void) {
        pendingWrite = Task { [previous = pendingWrite] in
            await previous?.value
            await write()
        }
    }
}

struct ReaderAudioView: View {
    @StateObject private var session: ReaderAudioSession
    @AppStorage("enableReadRecord") private var recordsActivity = true
    @Environment(\.scenePhase) private var phase
    private let onFinish: (@MainActor (ReaderViewModel) -> Void)?

    init(model: ReaderViewModel, library: BookLibraryModel, activity: ReadingActivityModel,
         onFinish: (@MainActor (ReaderViewModel) -> Void)? = nil) {
        _session = StateObject(wrappedValue: ReaderAudioSession(reader: model, library: library, activity: activity))
        self.onFinish = onFinish
    }

    var body: some View {
        AudioPlayerPage(session: session, reader: session.reader, player: session.player)
            .modifier(ReaderSystemChromeStage(colorScheme: nil, hidesStatusBar: false, hidesHomeIndicator: false))
            .onAppear {
                session.recordsActivity = recordsActivity
                session.start()
            }
            .onChange(of: recordsActivity) { session.recordsActivity = $0 }
            .onChange(of: phase) { if $0 == .background { session.checkpoint() } }
            .onDisappear { session.stop(onFinish: onFinish) }
    }
}

private struct AudioPlayerPage: View {
    @ObservedObject var session: ReaderAudioSession
    @ObservedObject var reader: ReaderViewModel
    @ObservedObject var player: ReaderAudioController
    @EnvironmentObject private var sources: SourceLibraryModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var sheet: Sheet?
    @State private var descending = false
    @State private var scrubTime: Double?
    @State private var panel = Panel.cover
    @State private var confirmsClear = false

    private enum Sheet: Identifiable {
        case chapters, credits, sources(Book)
        var id: String {
            switch self {
            case .chapters: "chapters"
            case .credits: "credits"
            case .sources: "sources"
            }
        }
    }

    private enum Panel: String, Hashable {
        case cover = "封面", lyrics = "歌词", supplement = "副文"
    }

    private var book: Book { reader.book }
    private var isPlaying: Bool { player.isPlaying && !player.isLoading && !player.isBuffering }
    private var panels: [Panel] {
        var result: [Panel] = [.cover]
        if session.chapter?.lyrics.isEmpty == false { result.append(.lyrics) }
        if session.chapter?.supplement.isEmpty == false { result.append(.supplement) }
        return result
    }

    var body: some View {
        GeometryReader { bounds in
            let wide = bounds.size.width >= 650 && bounds.size.width > bounds.size.height
            VStack(spacing: 0) {
                header
                if wide {
                    HStack(spacing: 16) {
                        visual(height: min(480, max(130, bounds.size.height - 128)))
                            .frame(width: min(bounds.size.width * 0.4, 480))
                        ScrollView(showsIndicators: false) {
                            controls.frame(minHeight: max(0, bounds.size.height - 70))
                        }
                    }
                    .padding(.horizontal, 16)
                } else {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 16) {
                            Spacer(minLength: 0)
                            visual(height: min(480, max(150, bounds.size.height - 430)))
                            Spacer(minLength: 0)
                            controls
                        }
                        .frame(maxWidth: 570, minHeight: max(0, bounds.size.height - 70))
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .background {
            LinearGradient(colors: [scheme == .dark ? ReadingTheme.groupedCanvas : ReadingTheme.paper,
                                    ReadingTheme.canvas], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }
        .tint(ReadingTheme.accent)
        .onChange(of: reader.chapterLoadGeneration) { _ in scrubTime = nil }
        .sheet(item: $sheet) { sheetContent($0) }
        .confirmationDialog("清空本章缓存并重新加载音频？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空并重试", role: .destructive) { session.reload(clearCache: true) }
        }
        .alert("听书设置", isPresented: Binding(get: { session.saveError != nil }, set: { _ in session.saveError = nil })) {
            Button("好") { session.saveError = nil }
        } message: { Text(session.saveError ?? "") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.headline).frame(width: 44, height: 44)
            }
            .accessibilityLabel("返回")
            VStack(spacing: 3) {
                Text(book.name).font(.headline)
                if !book.author.isEmpty { Text(book.author).font(.caption).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            Menu {
                Button("换源", systemImage: "arrow.triangle.2.circlepath") { showSources() }
                Button("刷新本章", systemImage: "arrow.clockwise") { session.reload() }
                Button("跳过片头片尾", systemImage: "scissors") { sheet = .credits }
                Button("清空本章缓存", systemImage: "trash", role: .destructive) { confirmsClear = true }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel("更多听书操作")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func showSources() {
        sheet = .sources(session.switchPreview())
    }

    @ViewBuilder private func sheetContent(_ sheet: Sheet) -> some View {
        switch sheet {
        case .chapters:
            ReaderTableOfContents(
                directory: reader.directory, hierarchy: nil, currentIndex: reader.currentIndex, bookTitle: book.name,
                bookURL: book.bookUrl, sourceID: nil, configuration: nil, cache: reader.chapterCache,
                descending: $descending, collapsed: .constant([]), currentLabel: "当前章节"
            ) { index in
                self.sheet = nil
                session.select(index)
            }
        case .sources(let original):
            ReadingNavigationStack {
                SourceSwitchView(book: original, sources: sources.sources) { report, source in
                    guard let current = sources.source(id: source.id) else { return false }
                    return await session.switchSource(from: original, to: report, source: current)
                }
            }
        case .credits:
            AudioCreditsEditor(config: session.config) { start, end in
                session.updateSettings {
                    $0.openCredits = start
                    $0.closeCredits = end
                }
            }
        }
    }

    private func visual(height: CGFloat) -> some View {
        let choices = panels
        let displayed = choices.contains(panel) ? panel : .cover
        return VStack(spacing: 16) {
            Group {
                switch displayed {
                case .cover:
                    cover(height: height)
                case .lyrics:
                    AudioLyrics(lines: session.chapter?.lyrics ?? [], seconds: player.currentTime) {
                        player.seek(to: $0)
                    }
                    .padding(.horizontal, 24)
                case .supplement:
                    ScrollView {
                        Text(session.chapter?.supplement ?? "")
                            .lineSpacing(7).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 26)
                    }
                    .id(reader.chapterLoadGeneration)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            if choices.count > 1 {
                Picker("显示内容", selection: Binding(get: { displayed }, set: { panel = $0 })) {
                    ForEach(choices, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 212)
            }
        }
    }

    private func cover(height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return ZStack {
            Circle()
                .fill(ReadingTheme.coral.opacity(isPlaying ? 0.15 : 0.06))
                .blur(radius: height * 0.16)
                .accessibilityHidden(true)
            BookCoverArtwork(title: book.name, author: book.author, remoteURL: book.displayCoverURL,
                             source: reader.imageSource, bookURL: book.bookUrl, width: height * 0.70, height: height)
                .clipShape(shape)
                .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 1))
                .shadow(color: .black.opacity(isPlaying ? 0.22 : 0.12), radius: isPlaying ? 18 : 9, y: isPlaying ? 12 : 5)
                .scaleEffect(isPlaying ? 1 : 0.94)
        }
        .animation(.easeInOut(duration: 0.35), value: isPlaying)
    }

    private var controls: some View {
        VStack(spacing: 18) {
            chapterInfo
            timeline
            transport
            shortcuts
        }
        .padding(.bottom, 14)
    }

    private var chapterInfo: some View {
        VStack(spacing: 7) {
            Text(session.chapter?.title ?? reader.title)
                .font(.title3.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
            HStack(spacing: 8) {
                Text(reader.imageSource.bookSourceName).lineLimit(1)
                Text("·")
                if player.isLoading || player.isBuffering {
                    ProgressView().controlSize(.small)
                    Text(player.isLoading ? "正在加载" : "正在缓冲")
                } else {
                    Text(session.mode.title)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if let error = player.errorMessage {
                VStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.subheadline).lineLimit(3).multilineTextAlignment(.center)
                    HStack(spacing: 18) {
                        Button("重试") { session.reload() }.readingProminentButtonStyle()
                        Button("换源") { showSources() }.readingSecondaryButtonStyle()
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .padding(.horizontal, 20)
    }

    private var timeline: some View {
        let end = player.duration
        let time = scrubTime ?? player.currentTime
        return VStack(spacing: 2) {
            Slider(value: Binding(
                get: { min(max(0, time), max(0, end)) }, set: { scrubTime = $0 }
            ), in: 0...max(0.01, end)) { editing in
                if editing {
                    if scrubTime == nil { scrubTime = player.currentTime }
                } else if let target = scrubTime {
                    player.seek(to: target)
                    scrubTime = nil
                }
            }
            .disabled(end <= 0 || player.isLoading || player.errorMessage != nil)
            .accessibilityLabel("播放进度")
            .accessibilityValue(audioTime(time))
            HStack {
                Text(audioTime(time))
                Spacer()
                Text(end > 0 ? audioTime(end) : "--:--")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
    }

    private var transport: some View {
        HStack(spacing: 0) {
            transportButton(session.mode.systemImage, "播放模式，\(session.mode.title)") {
                session.updateSettings { $0.playMode = AudioPlayMode(rawPreference: $0.playMode).next().rawValue }
            }
            transportButton("backward.end.fill", "上一章", enabled: session.canGoPrevious) { session.move(-1) }
            transportButton("gobackward.15", "后退 15 秒", enabled: canSeek) { player.skip(-15) }
            Button { player.togglePlayback() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundStyle(ReadingTheme.onAccent)
                    .frame(width: 68, height: 68)
                    .background(ReadingTheme.accentFill, in: Circle())
                    .shadow(color: .black.opacity(0.16), radius: 8, y: 5)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
            transportButton("goforward.15", "前进 15 秒", enabled: canSeek) { player.skip(15) }
            transportButton("forward.end.fill", "下一章", enabled: session.canGoNext) { session.move(1) }
            transportButton("list.bullet", "目录") { sheet = .chapters }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    private var canSeek: Bool { !player.isLoading && player.errorMessage == nil }

    private func transportButton(_ image: String, _ title: String, enabled: Bool = true,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image)
                .font(.system(size: 20, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    private var timerText: String {
        switch player.sleepTimer {
        case .off: "定时关闭"
        case .chapterEnd: "播完本章"
        default: audioTime(Double(player.sleepRemaining))
        }
    }

    private var shortcuts: some View {
        let credits = session.config.openCredits > 0 || session.config.closeCredits > 0
        return HStack(spacing: 8) {
            Menu {
                Picker("播放倍速", selection: Binding(get: { player.speed }, set: { value in
                    session.updateSettings { $0.playSpeed = value }
                })) {
                    ForEach(ReaderAudioController.speeds, id: \.self) { Text("\(String($0))x").tag($0) }
                }
            } label: { capsule("\(String(player.speed))x", image: "speedometer", active: player.speed != 1) }
            .accessibilityLabel("倍速，\(String(player.speed)) 倍")
            Menu {
                Picker("定时关闭", selection: Binding(get: { player.sleepTimer }, set: { player.setSleepTimer($0) })) {
                    ForEach(AudioSleepTimer.allCases) { Text($0.title).tag($0) }
                }
            } label: { capsule(timerText, image: "moon", active: player.sleepTimer != .off) }
            Button { sheet = .credits } label: { capsule("片头片尾", image: "scissors", active: credits) }
                .accessibilityValue(credits ? "片头 \(session.config.openCredits) 秒，片尾 \(session.config.closeCredits) 秒" : "未设置")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
    }

    private func capsule(_ title: String, image: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: image)
            Text(title).monospacedDigit()
        }
        .font(.footnote.weight(.medium))
        .lineLimit(1).minimumScaleFactor(0.75)
        .foregroundStyle(active ? ReadingTheme.onAccent : ReadingTheme.accent)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(active ? ReadingTheme.accentFill : ReadingTheme.accentSoft, in: Capsule())
    }
}

private func audioTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "--:--" }
    let whole = Int(seconds)
    let clock = String(format: "%02d:%02d", whole / 60 % 60, whole % 60)
    return whole < 3_600 ? clock : "\(whole / 3_600):\(clock)"
}

private struct AudioLyrics: View {
    let lines: [LRCLyricLine]
    let seconds: Double
    let seek: (Double) -> Void

    var body: some View {
        let index = LRCLyricParser().activeIndex(at: seconds, in: lines)
        let activeID = index.map { lines[$0].id }
        GeometryReader { bounds in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(lines) { line in
                            let active = line.id == activeID
                            Button { seek(line.time) } label: {
                                Text(line.text)
                                    .font(.body.weight(active ? .semibold : .regular))
                                    .foregroundStyle(active ? ReadingTheme.ink : Color.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(active ? ReadingTheme.coral.opacity(0.14) : .clear,
                                                in: RoundedRectangle(cornerRadius: 12))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("跳转至 \(audioTime(line.time))")
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .id(line.id)
                        }
                    }
                    .padding(.vertical, max(0, bounds.size.height / 2 - 22))
                }
                .onAppear {
                    if let activeID { proxy.scrollTo(activeID, anchor: .center) }
                }
                .onChange(of: activeID) { id in
                    guard let target = id ?? lines.first?.id else { return }
                    withAnimation(.easeInOut(duration: 0.24)) { proxy.scrollTo(target, anchor: .center) }
                }
            }
        }
    }
}

private struct AudioCreditsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var opening: Int
    @State private var closing: Int
    let save: (Int, Int) -> Void

    init(config: BookReadConfig, save: @escaping (Int, Int) -> Void) {
        _opening = State(initialValue: max(0, config.openCredits))
        _closing = State(initialValue: max(0, config.closeCredits))
        self.save = save
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    duration("片头", value: $opening)
                    duration("片尾", value: $closing)
                } footer: {
                    Text("片头仅在从头播放时跳过。章节太短时会完整播放。")
                }
                Button("清除跳过设置") {
                    opening = 0
                    closing = 0
                }
            }
            .navigationTitle("跳过片头片尾")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        save(max(0, opening), max(0, closing))
                        dismiss()
                    }
                }
            }
        }
    }

    private func duration(_ label: String, value: Binding<Int>) -> some View {
        HStack(spacing: 12) {
            Text(label)
            TextField("0", value: value, format: .number.grouping(.never))
                .multilineTextAlignment(.trailing)
                .keyboardType(.numberPad)
                .monospacedDigit()
                .accessibilityLabel("\(label)秒数")
            Text("秒").foregroundStyle(.secondary)
            Stepper(label, value: value, in: 0...Int.max).labelsHidden()
        }
    }
}
