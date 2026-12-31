import AVFoundation
import Combine
import MediaPlayer
import UIKit

/// All reader windows share one audio session and remote command center.
/// Preserve the existing TTS preview/continuation behavior within text readers.
@MainActor
enum ReaderAudioFocus {
    private static weak var audio: ReaderAudioController?
    private static let speech = NSHashTable<ReaderSpeechController>.weakObjects()

    static var hasActiveSession: Bool {
        audio != nil || !speech.allObjects.isEmpty
    }

    static func claim(_ player: ReaderAudioController) {
        guard audio !== player else { return }
        let previous = audio
        audio = player
        previous?.yieldAudioSession()
        for controller in speech.allObjects {
            controller.stop()
            if !controller.preview {
                controller.onRemoteStop?()
            }
        }
    }

    @discardableResult
    static func release(_ player: ReaderAudioController) -> Bool {
        if audio === player { audio = nil }
        return !hasActiveSession
    }

    static func claim(_ controller: ReaderSpeechController) {
        let existing = speech.allObjects.filter { $0 !== controller }
        speech.add(controller)
        audio?.yieldAudioSession()
        for other in existing {
            if controller.preview && !other.preview {
                other.pauseForPreviewIfNeeded()
            } else {
                other.stop()
                if !other.preview { other.onRemoteStop?() }
            }
        }
    }

    @discardableResult
    static func release(_ controller: ReaderSpeechController) -> Bool {
        speech.remove(controller)
        if let primary = speech.allObjects.first(where: { !$0.preview }) {
            primary.restoreSessionAfterPreview()
            return false
        }
        return !hasActiveSession
    }
}

enum AudioSleepTimer: Int, CaseIterable, Identifiable, Sendable {
    case off = 0, minutes15 = 15, minutes30 = 30, minutes45 = 45, minutes60 = 60, chapterEnd = -1

    var id: Self { self }
    var title: String {
        switch self {
        case .off: "关闭"
        case .chapterEnd: "播完本章"
        default: "\(rawValue) 分钟"
        }
    }
}

@MainActor
final class ReaderAudioController: ObservableObject {
    static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    @Published private(set) var isLoading = false
    @Published private(set) var isBuffering = false
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var speed: Float = 1
    @Published private(set) var errorMessage: String?
    @Published private(set) var sleepTimer = AudioSleepTimer.off
    @Published private(set) var sleepRemaining = 0

    var onNextChapter: (() -> Void)?
    var onPreviousChapter: (() -> Void)?
    var onChapterFinished: (() -> Void)?
    var onRetry: (() -> Void)?
    /// The second argument describes actual playback, excluding buffering and seeks.
    var onProgress: ((Double, Bool) -> Void)?

    private let credits = AudioCreditsPolicy()
    private var openCredits = 0
    private var closeCredits = 0
    private var assets: [AVURLAsset] = []
    private var timeline = AudioChapterTimeline()
    private var durationTask: Task<Void, Never>?
    private var player: AVQueuePlayer?
    private var items: [AVPlayerItem] = []
    private var failedSegment: (index: Int, message: String)?
    private var observations: [NSKeyValueObservation] = []
    private var itemNotifications: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var seekGeneration = 0
    private var pendingOffset: Double?
    private var initialResume: Int?
    private var seeking = false
    private var finished = false
    private var timerTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?

    private var ownsSession = false
    private var resumeAfterInterruption = false
    private var sessionNotifications: [NSObjectProtocol] = []
    private var removeCommands: [() -> Void] = []
    private var metadata: [String: Any] = [:]
    private var coverTask: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    isolated deinit {
        tearDown()
    }

    func setSpeed(_ speed: Float) {
        self.speed = speed.isFinite ? min(3, max(0.5, speed)) : 1
        if isPlaying && !isLoading && pendingOffset == nil { player?.rate = self.speed }
        updateNowPlaying()
    }

    func setCredits(open: Int, close: Int) {
        openCredits = max(0, open)
        closeCredits = max(0, close)
    }

    func setSleepTimer(_ value: AudioSleepTimer) {
        timerTask?.cancel()
        timerTask = nil
        player?.volume = 1
        sleepTimer = value
        sleepRemaining = max(0, value.rawValue * 60)
        guard sleepRemaining > 0 else { return }
        let deadline = Date().addingTimeInterval(Double(sleepRemaining))
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = deadline.timeIntervalSinceNow
                guard let self else { return }
                if remaining <= 0 {
                    pause()
                    setSleepTimer(.off)
                    return
                }
                sleepRemaining = Int(ceil(remaining))
                if remaining < 1 { player?.volume = Float(remaining) }
                do {
                    try await Task.sleep(nanoseconds: remaining <= 2 ? 80_000_000 : 1_000_000_000)
                } catch { return }
            }
        }
    }

    /// Keep the background task and sleep deadline across the chapter's network request.
    func beginLoading() {
        ReaderAudioFocus.claim(self)
        beginBackgroundTask()
        suspendPlayback()
        clearChapter()
        errorMessage = nil
        currentTime = 0
        duration = 0
        isPlaying = true
        isLoading = true
    }

    func load(streams: [AudioStreamRequest], book: Book, source: BookSource, chapterTitle: String, savedMilliseconds: Int) {
        if !isLoading || !assets.isEmpty { beginLoading() }
        guard !streams.isEmpty else { fail("本章未找到可播放的音频地址"); return }
        if isPlaying && !activateSession() { return }
        setMetadata(book: book, source: source, chapterTitle: chapterTitle)
        assets = streams.map { AVURLAsset(url: $0.url, options: ["AVURLAssetHTTPHeaderFieldsKey": $0.headers]) }
        timeline = AudioChapterTimeline(count: assets.count)
        initialResume = savedMilliseconds
        monitorBuffering()
        if savedMilliseconds <= 0 && openCredits == 0 {
            position(at: 0)
            if assets.count <= 1 { return }
        }
        loadDurations(savedMilliseconds: savedMilliseconds)
    }

    func play() {
        if errorMessage != nil { onRetry?(); return }
        guard !isPlaying, isLoading || !assets.isEmpty, activateSession() else { return }
        resumeAfterInterruption = false
        isPlaying = true
        if isLoading || finished { beginBackgroundTask() }
        if finished {
            position(at: initialSeconds(savedMilliseconds: 0))
        } else if !isLoading && pendingOffset == nil {
            player?.rate = speed
        }
        monitorBuffering()
        refresh()
    }

    func pause() {
        suspendPlayback()
        endBackgroundTask()
    }

    fileprivate func yieldAudioSession() {
        pause()
        releaseSession()
    }

    private func suspendPlayback() {
        resumeAfterInterruption = false
        player?.pause()
        isPlaying = false
        isBuffering = false
        monitorBuffering()
        reportProgress()
        updateNowPlaying()
    }

    func togglePlayback() {
        if isPlaying { pause() } else { play() }
    }

    func skip(_ seconds: Double) {
        seek(to: currentTime + seconds)
    }

    func seek(to seconds: Double) {
        guard !isLoading, !assets.isEmpty, seconds.isFinite else { return }
        position(at: max(0, duration > 0 ? min(seconds, duration) : seconds))
    }

    func fail(_ message: String) {
        pause()
        clearChapter()
        isLoading = false
        errorMessage = message
        releaseSession()
    }

    func stop() {
        pause()
        setSleepTimer(.off)
        tearDown()
        isLoading = false
        onNextChapter = nil
        onPreviousChapter = nil
        onChapterFinished = nil
        onRetry = nil
        onProgress = nil
    }

    private func tearDown() {
        timerTask?.cancel()
        clearChapter()
        endBackgroundTask()
        releaseSession()
    }

    private func clearChapter() {
        clearQueue()
        stallTask?.cancel()
        stallTask = nil
        durationTask?.cancel()
        durationTask = nil
        assets.forEach { $0.cancelLoading() }
        assets.removeAll()
        timeline = AudioChapterTimeline()
        initialResume = nil
        finished = false
        coverTask?.cancel()
        coverTask = nil
        metadata = [:]
    }

    private func clearQueue() {
        seekGeneration += 1
        seeking = false
        pendingOffset = nil
        failedSegment = nil
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        itemNotifications.forEach(NotificationCenter.default.removeObserver)
        itemNotifications.removeAll()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        player?.removeAllItems()
        player = nil
        items.removeAll()
    }

    // MARK: - Chapter timeline

    private func initialSeconds(savedMilliseconds: Int) -> Double {
        credits.initialPlaybackSeconds(
            savedMilliseconds: savedMilliseconds, durationSeconds: duration > 0 ? duration : nil,
            openCredits: openCredits, closeCredits: closeCredits
        )
    }

    /// Look ahead without blocking playback on the last URL of a long list. A resume
    /// point can be mapped as soon as the known prefix also covers the credits.
    private func loadDurations(savedMilliseconds: Int) {
        durationTask = Task { [weak self, assets] in
            await withTaskGroup(of: (Int, Double).self) { [weak self] group in
                var unmeasured = assets.indices.makeIterator()
                func measureNext() {
                    guard let index = unmeasured.next() else { return }
                    group.addTask {
                        let length = try? await assets[index].load(.duration)
                        return (index, length?.seconds ?? 0)
                    }
                }
                for _ in 0..<4 { measureNext() }
                for await (part, seconds) in group {
                    guard !Task.isCancelled, let self else { return }
                    measureNext()
                    updateLength(seconds, at: part)
                    guard player == nil, !finished else { continue }
                    let needed = max(Double(savedMilliseconds) / 1000, Double(openCredits) + 3) + Double(closeCredits)
                    if timeline.knownPrefix > needed || group.isEmpty {
                        position(at: initialSeconds(savedMilliseconds: savedMilliseconds))
                    }
                }
            }
        }
    }

    private func updateLength(_ seconds: Double, at index: Int) {
        if timeline.measure(seconds, at: index), let total = timeline.duration {
            duration = total
            updateNowPlaying()
        }
    }

    private func index(of item: AVPlayerItem) -> Int? {
        guard let offset = items.firstIndex(of: item) else { return nil }
        return assets.count - items.count + offset
    }

    private func position(at seconds: Double) {
        guard let target = timeline.location(at: seconds) else { return }
        player?.pause()
        if seeking { player?.currentItem?.cancelPendingSeeks() }
        if player?.currentItem.flatMap(self.index(of:)) != target.index {
            installQueue(startingAt: target.index)
        }
        finished = false
        seekGeneration += 1
        seeking = false
        pendingOffset = target.offset
        currentTime = duration > 0 ? min(seconds, duration) : seconds
        // A user can close the page while the network seek is still pending.
        // Preserve their target without overwriting a pending initial resume.
        if !isLoading {
            onProgress?(currentTime, false)
            updateNowPlaying()
        }
        refresh()
    }

    /// AVQueuePlayer prebuffers the next segment. Only a seek outside the current
    /// segment needs a new queue, because previously played items have been dequeued.
    private func installQueue(startingAt first: Int) {
        clearQueue()
        items = assets[first...].map {
            let item = AVPlayerItem(asset: $0)
            item.audioTimePitchAlgorithm = .timeDomain
            return item
        }
        let queue = AVQueuePlayer(items: items)
        player = queue
        let refresh: @Sendable () -> Void = { [weak self, weak queue] in
            Task { @MainActor [weak self] in
                guard let self, let queue, player === queue else { return }
                self.refresh()
            }
        }
        observations = [
            queue.observe(\.currentItem) { @Sendable _, _ in refresh() },
            queue.observe(\.timeControlStatus) { @Sendable _, _ in refresh() },
            queue.observe(\.status) { @Sendable _, _ in refresh() }
        ]
        let center = NotificationCenter.default
        for (offset, item) in items.enumerated() {
            let index = first + offset
            observations.append(item.observe(\.duration) { @Sendable _, _ in refresh() })
            observations.append(item.observe(\.status) { @Sendable [weak self, weak queue] item, _ in
                guard item.status == .failed else { refresh(); return }
                Task { @MainActor [weak self] in
                    guard let self, let queue, player === queue else { return }
                    recordFailure(at: index, error: item.error)
                }
            })
            itemNotifications.append(center.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { [weak self, weak queue, weak item] _ in
                Task { @MainActor [weak self] in
                    guard let self, let queue, player === queue, let item else { return }
                    if timeline.length(at: index) == 0 { updateLength(item.currentTime().seconds, at: index) }
                    if index == assets.count - 1 { finishChapter() }
                    else { self.refresh() }
                }
            })
            itemNotifications.append(center.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
            ) { [weak self, weak queue] notification in
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                Task { @MainActor [weak self] in
                    guard let self, let queue, player === queue else { return }
                    recordFailure(at: index, error: error)
                }
            })
        }
        timeObserver = queue.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { _ in refresh() }
    }

    /// An error on a prebuffered item must not cut short a healthy earlier
    /// segment. Surface it when the queue reaches (or skips) that item.
    private func recordFailure(at index: Int, error: Error?) {
        if index < (failedSegment?.index ?? Int.max) {
            failedSegment = (index, error?.localizedDescription ?? "音频加载失败，请重试")
        }
        refresh()
    }

    private func refresh() {
        guard let player else { return }
        let current = player.currentItem.flatMap(index(of:))
        if let failedSegment, (current ?? assets.count) >= failedSegment.index {
            fail(failedSegment.message)
            return
        }
        if player.status == .failed || player.currentItem?.status == .failed {
            fail((player.error ?? player.currentItem?.error)?.localizedDescription ?? "音频加载失败，请重试")
            return
        }
        guard let item = player.currentItem, let index = current else { return }
        updateLength(item.duration.seconds, at: index)
        if item.status == .readyToPlay, let offset = pendingOffset, !seeking {
            // Some streams expose a finite duration only after the item is ready.
            // Recheck the short-chapter protection before issuing the initial seek.
            if let saved = initialResume, duration > 0 {
                initialResume = nil
                let target = initialSeconds(savedMilliseconds: saved)
                if target != currentTime {
                    position(at: target)
                    return
                }
            }
            // Loading this item may have resolved an unknown boundary. The
            // requested time may actually lie in a later segment.
            if let target = timeline.location(at: currentTime), target.index != index {
                position(at: currentTime)
                return
            }
            if offset == 0 && item.currentTime().seconds == 0 {
                completeSeek()
            } else {
                seeking = true
                let generation = seekGeneration
                player.seek(to: CMTime(seconds: offset, preferredTimescale: 1000),
                            toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
                    Task { @MainActor [weak self] in
                        guard let self, generation == seekGeneration else { return }
                        guard completed else { fail("音频定位失败，请重试"); return }
                        completeSeek()
                        refresh()
                    }
                }
            }
        }
        let waiting = isPlaying && !isLoading && (pendingOffset != nil || player.timeControlStatus != .playing)
        if waiting != isBuffering { isBuffering = waiting }
        monitorBuffering()
        if !isBuffering && !isLoading { endBackgroundTask() }
        reportProgress()
        if isPlaying && !isLoading && pendingOffset == nil && credits.shouldFinishEarly(
            currentSeconds: currentTime, durationSeconds: duration, openCredits: openCredits, closeCredits: closeCredits
        ) {
            finishChapter()
        }
    }

    private func completeSeek() {
        initialResume = nil
        seeking = false
        pendingOffset = nil
        isLoading = false
        if isPlaying { player?.rate = speed }
    }

    private func monitorBuffering() {
        guard isPlaying, isLoading || isBuffering, !assets.isEmpty else {
            stallTask?.cancel()
            stallTask = nil
            return
        }
        guard stallTask == nil else { return }
        stallTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            self?.fail("音频缓冲超时，请重试")
        }
    }

    private func reportProgress() {
        guard !isLoading, pendingOffset == nil, let player else { return }
        if let item = player.currentItem, let index = index(of: item), index < (failedSegment?.index ?? Int.max) {
            let time = item.currentTime().seconds
            if time.isFinite { currentTime = timeline.chapterTime(segment: index, offset: time) }
        }
        onProgress?(currentTime, isPlaying && player.timeControlStatus == .playing)
        updateNowPlaying()
    }

    private func finishChapter() {
        guard !finished else { return }
        finished = true
        let advance = isPlaying && sleepTimer != .chapterEnd
        if advance { beginBackgroundTask() }
        if player?.currentItem == nil && duration > 0 { currentTime = duration }
        suspendPlayback()
        clearQueue()
        if sleepTimer == .chapterEnd { setSleepTimer(.off) }
        if advance { onChapterFinished?() }
        if !isLoading { endBackgroundTask() }
    }

    // MARK: - Background playback

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Load audiobook chapter") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func activateSession() -> Bool {
        ReaderAudioFocus.claim(self)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        } catch {
            fail(error.localizedDescription)
            return false
        }
        if !ownsSession {
            ownsSession = true
            observeSession(session)
            installCommands()
        }
        return true
    }

    private func releaseSession() {
        let shouldDeactivate = ReaderAudioFocus.release(self)
        guard ownsSession else { return }
        ownsSession = false
        sessionNotifications.forEach(NotificationCenter.default.removeObserver)
        sessionNotifications.removeAll()
        removeCommands.forEach { $0() }
        removeCommands.removeAll()
        guard shouldDeactivate else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observeSession(_ session: AVAudioSession) {
        let center = NotificationCenter.default
        sessionNotifications.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, ownsSession, let type else { return }
                switch AVAudioSession.InterruptionType(rawValue: type) {
                case .began:
                    let shouldResume = isPlaying
                    pause()
                    resumeAfterInterruption = shouldResume
                case .ended:
                    let shouldResume = resumeAfterInterruption
                    resumeAfterInterruption = false
                    if shouldResume && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                        play()
                    }
                default: break
                }
            }
        })
        sessionNotifications.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] notification in
            guard let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: reason) == .oldDeviceUnavailable else { return }
            Task { @MainActor [weak self] in self?.pause() }
        })
    }

    private func installCommands() {
        let center = MPRemoteCommandCenter.shared()
        addCommand(center.playCommand) { controller, _ in controller.play() }
        addCommand(center.pauseCommand) { controller, _ in controller.pause() }
        addCommand(center.togglePlayPauseCommand) { controller, _ in controller.togglePlayback() }
        addCommand(center.previousTrackCommand) { controller, _ in controller.onPreviousChapter?() }
        addCommand(center.nextTrackCommand) { controller, _ in controller.onNextChapter?() }
        addCommand(center.skipBackwardCommand) { controller, _ in controller.skip(-15) }
        addCommand(center.skipForwardCommand) { controller, _ in controller.skip(15) }
        addCommand(center.changePlaybackPositionCommand) { controller, time in
            if let time { controller.seek(to: time) }
        }
    }

    private func addCommand(_ command: MPRemoteCommand,
                            action: @escaping @MainActor (ReaderAudioController, Double?) -> Void) {
        let enabled = command.isEnabled
        let skip = command as? MPSkipIntervalCommand
        let intervals = skip?.preferredIntervals
        skip?.preferredIntervals = [15]
        command.isEnabled = true
        let target = command.addTarget { @Sendable [weak self] event in
            guard self != nil else { return .noSuchContent }
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            if Thread.isMainThread {
                return MainActor.assumeIsolated {
                    guard let self, self.ownsSession else { return .noActionableNowPlayingItem }
                    action(self, position)
                    return .success
                }
            }
            Task { @MainActor [weak self] in
                guard let self, ownsSession else { return }
                action(self, position)
            }
            return .success
        }
        removeCommands.append {
            command.removeTarget(target)
            command.isEnabled = enabled
            if let intervals { skip?.preferredIntervals = intervals }
        }
    }

    private func setMetadata(book: Book, source: BookSource, chapterTitle: String) {
        metadata = [
            MPMediaItemPropertyTitle: chapterTitle,
            MPMediaItemPropertyAlbumTitle: book.name,
            MPMediaItemPropertyArtist: book.author
        ]
        updateNowPlaying()
        guard let url = book.displayCoverURL, !url.isEmpty else { return }
        coverTask = Task { [weak self] in
            guard let image = await BookCoverCache.load(remoteURL: url, source: source,
                                                       bookURL: book.bookUrl, maxPixelSize: 480),
                  !Task.isCancelled, let self else { return }
            metadata[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
            updateNowPlaying()
        }
    }

    private func updateNowPlaying() {
        guard ownsSession, !metadata.isEmpty else { return }
        metadata[MPNowPlayingInfoPropertyDefaultPlaybackRate] = speed
        metadata[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying && player?.timeControlStatus == .playing ? speed : 0
        metadata[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        if duration > 0 { metadata[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = metadata
    }
}
