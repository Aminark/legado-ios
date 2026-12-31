@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class IncrementalAudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static func resolvedContentTypeIdentifier(for mimeType: String?) -> String? {
        guard let raw = mimeType?.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return nil }
        switch raw {
        case "audio/mpeg", "audio/mp3", "audio/mpeg3", "audio/x-mp3":
            return UTType.mp3.identifier
        case "audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave":
            return UTType.wav.identifier
        case "audio/aac", "audio/aacp":
            return "public.aac-audio"
        case "audio/mp4", "audio/m4a", "audio/x-m4a":
            return UTType.mpeg4Audio.identifier
        default:
            let resolved = UTType(mimeType: raw)
            return resolved?.isDynamic == true ? nil : resolved?.identifier
        }
    }

    private let queue = DispatchQueue(label: "io.legado.tts.stream-loader")
    private let contentType: String?
    private let expectedLength: Int64
    private var data = Data()
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var finished = false
    private var failure: Error?
    private var consumeTask: Task<Void, Never>?

    init(stream: HttpTTSAudioStream, onFailure: @escaping @Sendable (Error) -> Void) {
        contentType = stream.contentType
        expectedLength = stream.expectedContentLength ?? 0
        super.init()
        consumeTask = Task { [weak self] in
            do {
                for try await chunk in stream.chunks {
                    guard let self else { return }
                    self.queue.async { [weak self] in
                        self?.data.append(chunk)
                        self?.processPendingRequests()
                    }
                }
                self?.queue.async { [weak self] in
                    self?.finished = true
                    self?.processPendingRequests()
                }
            } catch {
                guard !Task.isCancelled else { return }
                onFailure(error)
                self?.queue.async { [weak self] in
                    self?.failure = error
                    self?.finished = true
                    self?.processPendingRequests()
                }
            }
        }
    }

    deinit { consumeTask?.cancel() }

    func cancel() {
        consumeTask?.cancel()
        queue.async { [weak self] in
            guard let self, !finished else { return }
            failure = CancellationError()
            finished = true
            processPendingRequests()
        }
    }

    func install(on asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        pending.append(loadingRequest)
        processPendingRequests()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        pending.removeAll { $0 === loadingRequest }
    }

    private func processPendingRequests() {
        pending.removeAll { request in
            if let info = request.contentInformationRequest {
                info.contentType = Self.resolvedContentTypeIdentifier(for: contentType)
                info.contentLength = expectedLength
                info.isByteRangeAccessSupported = false
            }
            if let failure {
                request.finishLoading(with: failure)
                return true
            }
            guard let dataRequest = request.dataRequest else {
                if request.contentInformationRequest != nil || finished {
                    request.finishLoading()
                    return true
                }
                return false
            }
            let offset = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            let (sumEnd, overflow) = Int(dataRequest.requestedOffset).addingReportingOverflow(dataRequest.requestedLength)
            let requestedEnd = (dataRequest.requestsAllDataToEndOfResource || overflow) ? Int.max : sumEnd
            if offset < data.count {
                let end = min(data.count, requestedEnd)
                if end > offset { dataRequest.respond(with: data.subdata(in: offset..<end)) }
            }
            let deliveredEnd = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            if (!dataRequest.requestsAllDataToEndOfResource && deliveredEnd >= requestedEnd) || finished {
                request.finishLoading()
                return true
            }
            return false
        }
    }
}

@MainActor
final class ReaderSpeechController: NSObject, ObservableObject, @preconcurrency AVSpeechSynthesizerDelegate, @preconcurrency AVAudioPlayerDelegate {
    enum SynthesisEngine {
        case offline
        case bank(OfflineVoice)
        case edge(EdgeSpeechVoice)

        var name: String {
            switch self {
            case .offline: OfflineSpeechSynthesizer.engineName
            case .bank(let voice): voice.name
            case .edge: EdgeSpeechSynthesizer.engineName
            }
        }

        func audio(text: String, rate: Int, followsSystemRate: Bool) async throws -> Data {
            switch self {
            case .offline:
                try await OfflineSpeechSynthesizer.shared.audio(text: text, rate: rate, followsSystemRate: followsSystemRate)
            case .bank(let voice):
                try await voice.audio(text: text, rate: rate, followsSystemRate: followsSystemRate)
            case .edge(let voice):
                try await EdgeSpeechSynthesizer.shared.audio(text: text, voice: voice, rate: rate, followsSystemRate: followsSystemRate)
            }
        }
    }

    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var currentSegmentIndex = 0
    @Published private(set) var castPosition: Int?
    @Published private(set) var isReadingByPage = false
    @Published private(set) var speaker: String?
    @Published private(set) var playbackNotice: String?
    @Published private(set) var sleepTimerRemainingSeconds = 0
    private var sleepTimerDeadline: Date?
    private var pausedSleepTimerRemaining: TimeInterval?
    nonisolated(unsafe) private var sleepExpiryTimer: DispatchSourceTimer?
    private var sleepTickTask: Task<Void, Never>?
    private let now: () -> Date
    private var castParts: [CastPart] = []
    private var castIndex = 0
    private var castPrefetch: (index: Int, task: Task<PreparedVoice, Error>)?
    private var castRequest: Task<Void, Never>?
    private var recovery = SpeechRecovery()
    private var stallWatch: Task<Void, Never>?
    var hasActivePlayback: Bool { isSpeaking || isPaused }
    private var synthesizer: AVSpeechSynthesizer?
    private var audioSessionActive = false
    private let httpService: HttpTTSService
    private var audioPlayer: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamLoader: IncrementalAudioResourceLoader?
    private var streamNotificationTokens: [NSObjectProtocol] = []
    private var streamStatusObservation: NSKeyValueObservation?
    private var streamTimeControlObservation: NSKeyValueObservation?
    private var httpTask: Task<Void, Never>?
    private var httpPrefetchTasks: [Task<Void, Never>] = []
    private var httpSegments: [String] = []
    private var httpSegmentIndex = 0
    private var httpEngine: HttpTTS?
    private var synthesisTask: Task<Void, Never>?
    private var synthesisPrefetch: (index: Int, task: Task<Data, Error>)?
    private var synthesisSegments: [String] = []
    private var synthesisSegmentIndex = 0
    private var synthesisEngine: SynthesisEngine?
    private var systemSegments: [String] = []
    private var systemSegmentIndex = 0
    private var followsSystemRate = true
    private var speechRate = 5
    private var readByPage = false
    private var streamsHTTPAudio = true
    private var voiceIdentifier = ""
    private var continuesAcrossChapters = false
    @Published private(set) var awaitsContinuation = false
    private var pendingContinuation: (() -> Void)?
    private var continuationBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private var notificationTokens: [NSObjectProtocol] = []
    nonisolated(unsafe) private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []
    private var interruptionCoordinator = SpeechInterruptionCoordinator()
    private var resumeTransientInterruptions = true
    private var currentUtterance: AVSpeechUtterance?
    private var ignoresAudioFocus = false
    private var pausesForPhoneCalls = false
    private var mediaButtonPerNext = false
    private var bookName = ""
    private var chapterTitle = ""
    private var author = ""
    var onPlaybackUnitFinished: (() -> Void)?
    var onNextChapter: (() -> Void)?
    var onPreviousChapter: (() -> Void)?
    var onRemoteStop: (() -> Void)?
    var onSleepTimerExpired: (() -> Void)?

    private let preview: Bool
    private var httpLookahead: (index: Int, task: Task<HttpTTSAudio, Error>)?

    init(httpService: HttpTTSService = .init(), preview: Bool = false, now: @escaping () -> Date = Date.init) {
        self.preview = preview
        self.httpService = httpService
        self.now = now
        super.init()
    }

    deinit {
        sleepExpiryTimer?.cancel()
        sleepTickTask?.cancel()
        stallWatch?.cancel()
        httpLookahead?.task.cancel()
        castRequest?.cancel()
        castPrefetch?.task.cancel()
        httpTask?.cancel()
        httpPrefetchTasks.forEach { $0.cancel() }
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        streamNotificationTokens.forEach(NotificationCenter.default.removeObserver)
        remoteCommandTargets.forEach { command, target in command.removeTarget(target) }
        let task = continuationBackgroundTask
        if task != .invalid { Task { @MainActor in UIApplication.shared.endBackgroundTask(task) } }
    }

    func toggle(text: String, continuesAcrossChapters: Bool = false) {
        if hasActivePlayback {
            stop()
            return
        }
        speak(text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func toggleHTTP(engine: HttpTTS, text: String, continuesAcrossChapters: Bool = false) {
        if hasActivePlayback {
            stop()
            return
        }
        speakHTTP(engine: engine, text: text, continuesAcrossChapters: continuesAcrossChapters)
    }

    func toggleSynthesized(_ engine: SynthesisEngine, text: String) {
        if hasActivePlayback {
            stop()
            return
        }
        speakSynthesized(engine, text: text)
    }

    func clearError() {
        errorMessage = nil
    }

    func stop() {
        interruptionCoordinator.didStop()
        clearSleepTimer()
        guard audioSessionActive || !httpPrefetchTasks.isEmpty else { return }
        clearPlayback()
        endContinuationBackgroundTask()
        isSpeaking = false
        isPaused = false
        guard audioSessionActive else { return }
        updateNowPlaying()
        remoteCommandTargets.forEach { command, target in command.removeTarget(target) }
        remoteCommandTargets.removeAll()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        audioSessionActive = false
        ReaderAudioFocus.release(self)
    }

    func setSleepTimer(minutes: Int) {
        setSleepTimer(seconds: TimeInterval(max(0, minutes) * 60))
    }

    func setSleepTimer(seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else {
            clearSleepTimer()
            return
        }
        cancelSleepTimerSchedules()
        if isPaused {
            sleepTimerDeadline = nil
            pausedSleepTimerRemaining = seconds
            sleepTimerRemainingSeconds = Int(ceil(seconds))
        } else {
            pausedSleepTimerRemaining = nil
            sleepTimerDeadline = now().addingTimeInterval(seconds)
            sleepTimerRemainingSeconds = Int(ceil(seconds))
            startSleepTimerSchedules(for: seconds)
        }
    }

    func refreshSleepTimer() {
        _ = enforceSleepTimerIfExpired()
    }

    static func formattedSleepTimerClock(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func formattedSleepTimerCaption(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return "\(hours) 小时 \(minutes) 分 \(String(format: "%02d", secs)) 秒"
        }
        if minutes > 0 {
            return "\(minutes) 分 \(String(format: "%02d", secs)) 秒"
        }
        return "\(secs) 秒"
    }

    private func clearSleepTimer() {
        cancelSleepTimerSchedules()
        sleepTimerDeadline = nil
        pausedSleepTimerRemaining = nil
        if sleepTimerRemainingSeconds != 0 {
            sleepTimerRemainingSeconds = 0
        }
    }

    private func cancelSleepTimerSchedules() {
        sleepExpiryTimer?.cancel()
        sleepExpiryTimer = nil
        sleepTickTask?.cancel()
        sleepTickTask = nil
    }

    private func startSleepTimerSchedules(for remaining: TimeInterval) {
        cancelSleepTimerSchedules()
        let clamped = min(max(0.01, remaining), 24 * 60 * 60)
        // Use a strict wall-clock timer so background / lock-screen playback
        // expires on time instead of drifting with throttled Task.sleep loops.
        let expiry = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        expiry.schedule(wallDeadline: .now() + clamped, leeway: .milliseconds(250))
        expiry.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshSleepTimer()
            }
        }
        expiry.resume()
        sleepExpiryTimer = expiry

        sleepTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let deadline = self.sleepTimerDeadline else { return }
                let left = deadline.timeIntervalSince(self.now())
                if left <= 0 {
                    self.handleSleepTimerExpiration()
                    return
                }
                let rounded = Int(ceil(left))
                if self.sleepTimerRemainingSeconds != rounded {
                    self.sleepTimerRemainingSeconds = rounded
                }
                let nextSecond = left - floor(max(0, left - 0.001))
                let delay = min(left, max(0.05, min(nextSecond, 1.0)))
                let nanoseconds = UInt64(max(delay, 0.02) * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return
                }
            }
        }
    }

    @discardableResult
    private func pauseSleepTimerAndCheckExpired() -> Bool {
        guard let deadline = sleepTimerDeadline else { return false }
        let remaining = deadline.timeIntervalSince(now())
        cancelSleepTimerSchedules()
        sleepTimerDeadline = nil
        if remaining <= 0 {
            pausedSleepTimerRemaining = nil
            sleepTimerRemainingSeconds = 0
            handleSleepTimerExpiration()
            return true
        }
        pausedSleepTimerRemaining = remaining
        sleepTimerRemainingSeconds = Int(ceil(remaining))
        return false
    }

    private func resumeSleepTimer() {
        guard let remaining = pausedSleepTimerRemaining else { return }
        pausedSleepTimerRemaining = nil
        guard remaining > 0 else {
            handleSleepTimerExpiration()
            return
        }
        sleepTimerDeadline = now().addingTimeInterval(remaining)
        sleepTimerRemainingSeconds = Int(ceil(remaining))
        startSleepTimerSchedules(for: remaining)
    }

    @discardableResult
    private func enforceSleepTimerIfExpired() -> Bool {
        if let deadline = sleepTimerDeadline {
            let remaining = deadline.timeIntervalSince(now())
            if remaining <= 0 {
                handleSleepTimerExpiration()
                return true
            }
            let rounded = Int(ceil(remaining))
            if sleepTimerRemainingSeconds != rounded {
                sleepTimerRemainingSeconds = rounded
            }
            return false
        }
        if let remaining = pausedSleepTimerRemaining, remaining <= 0 {
            handleSleepTimerExpiration()
            return true
        }
        return false
    }

    private func handleSleepTimerExpiration() {
        let expired = onSleepTimerExpired
        stop()
        expired?()
    }

    func beginContinuation() {
        clearPlayback()
        // An empty trailing page can advance before the first utterance starts.
        if !audioSessionActive {
            activateAudioSession()
            interruptionCoordinator.didStartPlaying()
            isSpeaking = true
        }
        awaitsContinuation = true
        if !isPaused { beginContinuationBackgroundTask() }
    }

    func continueWhenReady(_ start: @escaping () -> Void) {
        guard awaitsContinuation else { return }
        guard !enforceSleepTimerIfExpired() else { return }
        if isPaused { pendingContinuation = start }
        else { start() }
    }

    func restartWhenReady(_ start: @escaping () -> Void) {
        beginContinuation()
        continueWhenReady(start)
    }

    private func beginContinuationBackgroundTask() {
        guard continuationBackgroundTask == .invalid else { return }
        continuationBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Continue reading aloud") { [weak self] in
            self?.endContinuationBackgroundTask()
        }
    }

    private func endContinuationBackgroundTask() {
        guard continuationBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(continuationBackgroundTask)
        continuationBackgroundTask = .invalid
    }

    private func clearPlayback() {
        awaitsContinuation = false
        pendingContinuation = nil
        if currentUtterance != nil || synthesizer?.isSpeaking == true || synthesizer?.isPaused == true {
            currentUtterance = nil
            synthesizer?.stopSpeaking(at: .immediate)
        }
        castRequest?.cancel()
        castRequest = nil
        castPrefetch?.task.cancel()
        castPrefetch = nil
        castPosition = nil
        isReadingByPage = false
        speaker = nil
        castParts = []
        castIndex = 0
        stopCurrentHTTPPlayback()
        httpPrefetchTasks.forEach { $0.cancel() }
        httpPrefetchTasks.removeAll()
        httpLookahead?.task.cancel()
        httpLookahead = nil
        httpSegments = []
        httpSegmentIndex = 0
        httpEngine = nil
        synthesisTask?.cancel()
        synthesisTask = nil
        synthesisPrefetch?.task.cancel()
        synthesisPrefetch = nil
        synthesisSegments = []
        synthesisSegmentIndex = 0
        synthesisEngine = nil
        systemSegments = []
        systemSegmentIndex = 0
        continuesAcrossChapters = false
    }

    func configure(
        followsSystemRate: Bool,
        speechRate: Int,
        readByPage: Bool,
        streamsHTTPAudio: Bool = true,
        voiceIdentifier: String = "",
        ignoresAudioFocus: Bool = false,
        pausesForPhoneCalls: Bool = false,
        resumeTransientInterruptions: Bool = true,
        mediaButtonPerNext: Bool = false,
        bookName: String = "",
        chapterTitle: String = "",
        author: String = ""
    ) {
        self.followsSystemRate = followsSystemRate
        self.speechRate = min(max(speechRate, 0), 45)
        self.readByPage = readByPage
        self.streamsHTTPAudio = streamsHTTPAudio
        self.voiceIdentifier = voiceIdentifier
        self.ignoresAudioFocus = ignoresAudioFocus
        self.pausesForPhoneCalls = pausesForPhoneCalls
        self.resumeTransientInterruptions = resumeTransientInterruptions
        self.mediaButtonPerNext = mediaButtonPerNext
        self.bookName = bookName
        self.chapterTitle = chapterTitle
        self.author = author
    }

    func speak(_ text: String, continuesAcrossChapters: Bool = false, startSegment: Int = 0) {
        guard let (values, index) = preparePlayback(text, continuous: continuesAcrossChapters, start: startSegment) else { return }
        systemSegments = values
        systemSegmentIndex = index
        playCurrentSystemSegment()
    }

    func speakHTTP(
        engine: HttpTTS,
        text: String,
        continuesAcrossChapters: Bool = false,
        startSegment: Int = 0
    ) {
        guard let (values, index) = preparePlayback(text, continuous: continuesAcrossChapters, start: startSegment) else { return }
        httpEngine = engine
        httpSegments = values
        httpSegmentIndex = index
        playCurrentHTTPSegment()
    }

    func speakSynthesized(
        _ engine: SynthesisEngine,
        text: String,
        continuesAcrossChapters: Bool = false,
        startSegment: Int = 0
    ) {
        guard let (values, index) = preparePlayback(text, continuous: continuesAcrossChapters, start: startSegment) else { return }
        synthesisSegments = values
        synthesisEngine = engine
        synthesisSegmentIndex = index
        playCurrentSynthesisSegment()
    }

    private func preparePlayback(_ text: String, continuous: Bool, start: Int) -> ([String], Int)? {
        errorMessage = nil
        let values = segments(for: text)
        guard !values.isEmpty else { stop(); return nil }
        clearPlayback()
        if !audioSessionActive { activateAudioSession() }
        isReadingByPage = readByPage
        continuesAcrossChapters = continuous
        return (values, min(max(start, 0), values.count - 1))
    }

    func prefetchHTTP(engine: HttpTTS, text: String, limit: Int = 10) {
        let values = Array(segments(for: text).prefix(max(limit, 0)))
        prefetchHTTP(engine: engine, texts: values)
    }

    func togglePlaybackPause() {
        if isPaused {
            interruptionCoordinator.didResumeByUser()
            resumePlayback()
        } else if isSpeaking {
            interruptionCoordinator.didPauseByUser()
            pausePlayback()
        }
    }

    private func segments(for text: String) -> [String] {
        let values = readByPage ? [text] : text.components(separatedBy: .newlines)
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func activateAudioSession() {
        ReaderAudioFocus.claim(self)
        if notificationTokens.isEmpty {
            observeAudioSession()
        }
        if !preview && remoteCommandTargets.isEmpty { installRemoteCommands() }
        audioSessionActive = true
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: ignoresAudioFocus ? [.mixWithOthers] : [])
        try? session.setActive(true)
    }

    private func pausePlayback() {
        if let audioPlayer {
            audioPlayer.pause()
        } else if let streamPlayer {
            let elapsed = streamPlayer.currentTime().seconds
            let started = streamPlayer.currentItem?.status == .readyToPlay
                && streamPlayer.error == nil
                && streamPlayer.currentItem?.error == nil
                && elapsed.isFinite && elapsed > 0.05
            if started {
                streamPlayer.pause()
            } else {
                // Stream never produced audio before pause; tear down so resume starts a clean request.
                stopCurrentHTTPPlayback()
            }
        } else if currentUtterance != nil, let synthesizer {
            if !synthesizer.pauseSpeaking(at: .immediate) {
                currentUtterance = nil
                synthesizer.stopSpeaking(at: .immediate)
            }
        } else if castRequest != nil {
            castRequest?.cancel()
            castRequest = nil
        } else if synthesisTask != nil {
            synthesisTask?.cancel()
            synthesisTask = nil
        } else if httpTask != nil {
            httpTask?.cancel()
            httpTask = nil
        } else if !awaitsContinuation {
            return
        }
        if pauseSleepTimerAndCheckExpired() { return }
        endContinuationBackgroundTask()
        isPaused = true
        isSpeaking = false
        updateNowPlaying()
    }

    private func resumePlayback() {
        if enforceSleepTimerIfExpired() { return }
        activateAudioSession()
        if let streamPlayer,
           streamPlayer.status == .failed || streamPlayer.currentItem?.status == .failed
               || streamPlayer.error != nil || streamPlayer.currentItem?.error != nil {
            stopCurrentHTTPPlayback()
        }
        if awaitsContinuation {
            beginContinuationBackgroundTask()
            isPaused = false
            isSpeaking = true
            resumeSleepTimer()
            updateNowPlaying()
            let start = pendingContinuation
            pendingContinuation = nil
            start?()
            return
        } else if let audioPlayer {
            guard audioPlayer.play() else {
                errorMessage = "无法恢复朗读播放"
                stop()
                return
            }
            isSpeaking = true
        } else if let streamPlayer {
            streamPlayer.play()
            isSpeaking = true
        } else if currentUtterance != nil, let synthesizer, synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isSpeaking = true
        } else if !castParts.isEmpty {
            beginContinuationBackgroundTask()
            playCastPart()
        } else if !systemSegments.isEmpty {
            playCurrentSystemSegment()
        } else if synthesisEngine != nil, synthesisSegments.indices.contains(synthesisSegmentIndex) {
            beginContinuationBackgroundTask()
            isSpeaking = true
            playCurrentSynthesisSegment()
        } else if httpEngine != nil, httpSegments.indices.contains(httpSegmentIndex) {
            beginContinuationBackgroundTask()
            isSpeaking = true
            playCurrentHTTPSegment()
        } else {
            return
        }
        isPaused = false
        resumeSleepTimer()
        updateNowPlaying()
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in self?.handleAudioInterruption(type: type, options: options) }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in self?.handleRouteChange(reason: reason) }
        })
    }

    private func handleAudioInterruption(type raw: UInt?, options rawOptions: UInt) {
        guard let raw,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            let action = interruptionCoordinator.handleInterruptionBegan(
                ignoresAudioFocus: ignoresAudioFocus,
                pausesForPhoneCalls: pausesForPhoneCalls
            )
            if action == .pause { pausePlayback() }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            let action = interruptionCoordinator.handleInterruptionEnded(
                shouldResume: options.contains(.shouldResume),
                ignoresAudioFocus: ignoresAudioFocus,
                pausesForPhoneCalls: pausesForPhoneCalls,
                resumeTransientWithoutHint: resumeTransientInterruptions
            )
            if action == .resume { resumePlayback() }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reason raw: UInt?) {
        guard let raw,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        if interruptionCoordinator.handleRouteDisconnected() == .pause {
            pausePlayback()
        }
    }

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        addRemoteTarget(center.playCommand) { controller in
            guard controller.isPaused else { return }
            controller.interruptionCoordinator.didResumeByUser()
            controller.resumePlayback()
        }
        addRemoteTarget(center.pauseCommand) { controller in
            controller.interruptionCoordinator.didPauseByUser()
            controller.pausePlayback()
        }
        addRemoteTarget(center.togglePlayPauseCommand) { controller in
            controller.togglePlaybackPause()
        }
        addRemoteTarget(center.stopCommand) { controller in
            controller.stop()
            controller.onRemoteStop?()
        }
        addRemoteTarget(center.nextTrackCommand) { $0.skipForward(usesChapterPreference: true) }
        addRemoteTarget(center.previousTrackCommand) { $0.skipBackward(usesChapterPreference: true) }
    }

    private func addRemoteTarget(_ command: MPRemoteCommand, action: @escaping @MainActor (ReaderSpeechController) -> Void) {
        let target = command.addTarget { [weak self] _ in
            guard self != nil else { return .noSuchContent }
            Task { @MainActor [weak self] in
                guard let self, self.audioSessionActive else { return }
                action(self)
            }
            return .success
        }
        remoteCommandTargets.append((command, target))
    }

    func nextSegment() {
        guard isSpeaking || isPaused else { return }
        skipForward(usesChapterPreference: false)
    }

    func previousSegment() {
        guard isSpeaking || isPaused else { return }
        skipBackward(usesChapterPreference: false)
    }

    private func playCurrentSystemSegment() {
        guard systemSegments.indices.contains(systemSegmentIndex) else {
            finishNaturally()
            return
        }
        currentSegmentIndex = systemSegmentIndex
        speakLocally(systemSegments[systemSegmentIndex], voice: voiceIdentifier, pitch: 100)
    }

    private func speakLocally(_ text: String, voice: String, pitch: Int) {
        guard !enforceSleepTimerIfExpired() else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(identifier: voice)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        let multiplier = followsSystemRate ? 1 : Float(speechRate + 5) / 10
        utterance.rate = min(
            max(AVSpeechUtteranceDefaultSpeechRate * multiplier, AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate
        )
        utterance.pitchMultiplier = Float(min(150, max(60, pitch))) / 100
        if synthesizer == nil {
            synthesizer = AVSpeechSynthesizer()
            synthesizer?.delegate = self
        }
        interruptionCoordinator.didStartPlaying()
        currentUtterance = utterance
        synthesizer?.speak(utterance)
        isSpeaking = true
        isPaused = false
        updateNowPlaying()
    }

    private func skipForward(usesChapterPreference: Bool) {
        guard !enforceSleepTimerIfExpired() else { return }
        if isPaused {
            interruptionCoordinator.didResumeByUser()
            resumeSleepTimer()
        }
        if usesChapterPreference && mediaButtonPerNext {
            onNextChapter?()
        } else if !castParts.isEmpty && castParts.indices.contains(castIndex + 1) {
            moveCast(to: castIndex + 1)
        } else if synthesisEngine != nil, synthesisSegmentIndex + 1 < synthesisSegments.count {
            stopCurrentSynthesisPlayback()
            synthesisSegmentIndex += 1
            playCurrentSynthesisSegment()
        } else if httpEngine != nil, httpSegmentIndex + 1 < httpSegments.count {
            stopCurrentHTTPPlayback()
            httpSegmentIndex += 1
            playCurrentHTTPSegment()
        } else if !systemSegments.isEmpty, systemSegmentIndex + 1 < systemSegments.count {
            changeSystemSegment(to: systemSegmentIndex + 1)
        } else {
            onNextChapter?()
        }
    }

    private func skipBackward(usesChapterPreference: Bool) {
        guard !enforceSleepTimerIfExpired() else { return }
        if isPaused {
            interruptionCoordinator.didResumeByUser()
            resumeSleepTimer()
        }
        if usesChapterPreference && mediaButtonPerNext {
            onPreviousChapter?()
        } else if !castParts.isEmpty && castIndex > 0 {
            moveCast(to: castIndex - 1)
        } else if synthesisEngine != nil, synthesisSegmentIndex > 0 {
            stopCurrentSynthesisPlayback()
            synthesisSegmentIndex -= 1
            playCurrentSynthesisSegment()
        } else if httpEngine != nil, httpSegmentIndex > 0 {
            stopCurrentHTTPPlayback()
            httpSegmentIndex -= 1
            playCurrentHTTPSegment()
        } else if !systemSegments.isEmpty, systemSegmentIndex > 0 {
            changeSystemSegment(to: systemSegmentIndex - 1)
        } else {
            onPreviousChapter?()
        }
    }

    private func stopCurrentSynthesisPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        synthesisTask?.cancel()
        synthesisTask = nil
    }

    private func stopCurrentHTTPPlayback(keepProgress: Bool = false) {
        stallWatch?.cancel()
        stallWatch = nil
        if !keepProgress {
            recovery = .init()
            playbackNotice = nil
        }
        audioPlayer?.stop()
        audioPlayer = nil
        streamNotificationTokens.forEach(NotificationCenter.default.removeObserver)
        streamNotificationTokens.removeAll()
        streamStatusObservation?.invalidate()
        streamStatusObservation = nil
        streamTimeControlObservation?.invalidate()
        streamTimeControlObservation = nil
        streamPlayer?.pause()
        streamLoader?.cancel()
        streamPlayer = nil
        streamLoader = nil
        httpTask?.cancel()
        httpTask = nil
    }

    private func changeSystemSegment(to index: Int) {
        currentUtterance = nil
        synthesizer?.stopSpeaking(at: .immediate)
        systemSegmentIndex = index
        playCurrentSystemSegment()
    }

    private func updateNowPlaying() {
        guard audioSessionActive, !preview else { return }
        guard isSpeaking || isPaused else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapterTitle,
            MPMediaItemPropertyAlbumTitle: bookName,
            MPMediaItemPropertyArtist: author,
            MPNowPlayingInfoPropertyPlaybackRate: isSpeaking ? 1 : 0
        ]
        if let player = audioPlayer, player.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = player.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        } else {
            let total = max(castParts.count, synthesisSegments.count, httpSegments.count, systemSegments.count)
            let current = currentSegmentIndex
            if total > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = Double(total)
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(min(current, total))
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func playCurrentSynthesisSegment() {
        guard let synthesisEngine, synthesisSegments.indices.contains(synthesisSegmentIndex) else {
            finishNaturally()
            return
        }
        let index = synthesisSegmentIndex
        let text = synthesisSegments[index]
        let rate = speechRate
        let followSystem = followsSystemRate
        interruptionCoordinator.didStartPlaying()
        isSpeaking = true
        isPaused = false
        currentSegmentIndex = index
        beginContinuationBackgroundTask()

        let prepared = synthesisPrefetch?.index == index ? synthesisPrefetch?.task : nil
        if prepared == nil { synthesisPrefetch?.task.cancel() }
        synthesisPrefetch = nil

        synthesisTask?.cancel()
        synthesisTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audio: Data
                if let prepared {
                    audio = try await withTaskCancellationHandler {
                        try await prepared.value
                    } onCancel: {
                        prepared.cancel()
                    }
                } else {
                    audio = try await synthesisEngine.audio(text: text, rate: rate, followsSystemRate: followSystem)
                }
                try Task.checkCancellation()
                guard !self.enforceSleepTimerIfExpired() else { return }
                try self.playBufferedAudio(audio)
                self.isPaused = false
                self.updateNowPlaying()
                if !self.isSpeaking { throw CocoaError(.fileReadCorruptFile) }
                let next = index + 1
                if self.synthesisSegments.indices.contains(next) {
                    let nextText = self.synthesisSegments[next]
                    self.synthesisPrefetch = (next, Task(priority: .utility) {
                        try await synthesisEngine.audio(text: nextText, rate: rate, followsSystemRate: followSystem)
                    })
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
                self.stop()
            }
        }
    }

    private func playCurrentHTTPSegment() {
        guard let engine = httpEngine, httpSegments.indices.contains(httpSegmentIndex) else {
            stop()
            return
        }
        let text = httpSegments[httpSegmentIndex]
        interruptionCoordinator.didStartPlaying()
        isSpeaking = true
        isPaused = false
        currentSegmentIndex = httpSegmentIndex
        beginContinuationBackgroundTask()
        let rate = speechRate + 5
        let prepared = httpLookahead?.index == httpSegmentIndex ? httpLookahead?.task : nil
        if prepared != nil {
            httpLookahead = nil
        } else if httpLookahead?.index != httpSegmentIndex + 1 {
            httpLookahead?.task.cancel()
            httpLookahead = nil
        }
        let useStream = prepared == nil && streamsHTTPAudio && recovery.attempts == 0
        httpTask?.cancel()
        httpTask = Task { [weak self] in
            guard let self else { return }
            do {
                if useStream {
                    let stream = try await httpService.audioStream(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    guard !self.enforceSleepTimerIfExpired() else { return }
                    if stream.isIncremental, stream.expectedContentLength ?? 0 > 0 {
                        playIncrementalHTTPStream(stream)
                    } else {
                        var data = Data()
                        for try await chunk in stream.chunks { data.append(chunk) }
                        try Task.checkCancellation()
                        guard !self.enforceSleepTimerIfExpired() else { return }
                        try playBufferedAudio(data)
                    }
                } else {
                    let audio: HttpTTSAudio
                    if let prepared {
                        audio = try await withTaskCancellationHandler {
                            try await prepared.value
                        } onCancel: { prepared.cancel() }
                    } else {
                        audio = try await httpService.audio(engine: engine, text: text, speechRate: rate)
                    }
                    try Task.checkCancellation()
                    guard !self.enforceSleepTimerIfExpired() else { return }
                    try playBufferedAudio(audio.data, resumeAt: recovery.elapsed)
                }
                playbackNotice = nil
                let next = httpSegmentIndex + 1
                if httpSegments.indices.contains(next), httpLookahead?.index != next {
                    let nextText = httpSegments[next]
                    httpLookahead = (next, Task(priority: .utility) { [httpService] in
                        try await httpService.audio(engine: engine, text: nextText, speechRate: rate)
                    })
                }
                isPaused = false
                updateNowPlaying()
                if !isSpeaking { throw CocoaError(.fileReadCorruptFile) }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                retryHTTP(error)
            }
        }
    }

    private func retryHTTP(_ error: Error) {
        guard httpEngine != nil else { return }
        recovery.remember(streamPlayer?.currentTime().seconds ?? 0)
        stopCurrentHTTPPlayback(keepProgress: true)
        guard let delay = recovery.nextDelay(for: error) else {
            errorMessage = "本段朗读失败，" + error.localizedDescription
            stop()
            return
        }
        playbackNotice = "正在重连 · \(recovery.attempts)/\(SpeechRecovery.limit)"
        guard !isPaused else { return }
        beginContinuationBackgroundTask()
        httpTask = Task { [weak self] in
            do { try await SpeechRecovery.wait(delay) } catch { return }
            guard let self, isSpeaking, !isPaused, !Task.isCancelled else { return }
            playCurrentHTTPSegment()
        }
    }

    private func playBufferedAudio(_ data: Data, resumeAt: TimeInterval = 0) throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.prepareToPlay()
        if resumeAt.isFinite, resumeAt > 0, player.duration > 0 {
            player.currentTime = min(max(resumeAt - 0.2, 0), max(player.duration - 0.2, 0))
        }
        audioPlayer = player
        isSpeaking = player.play()
        if isSpeaking { endContinuationBackgroundTask() }
    }

    private func playIncrementalHTTPStream(_ stream: HttpTTSAudioStream) {
        let url = URL(string: "legado-tts-stream://audio/\(UUID().uuidString)")!
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let loader = IncrementalAudioResourceLoader(stream: stream) { [weak self, weak item] error in
            Task { @MainActor in
                guard let self, let item, self.streamPlayer?.currentItem === item else { return }
                self.retryHTTP(error)
            }
        }
        loader.install(on: asset)
        let player = AVPlayer(playerItem: item)
        streamLoader = loader
        streamPlayer = player
        let center = NotificationCenter.default
        streamNotificationTokens.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self, let player, self.streamPlayer === player else { return }
                self.incrementalPlayerDidFinish()
            }
        })
        streamNotificationTokens.append(center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in self?.incrementalPlayerDidFail(item) }
        })
        streamStatusObservation = item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.incrementalPlayerDidFail(item) }
        }
        // Keep the background task alive across chapter boundaries until AVPlayer actually renders audio.
        streamTimeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { @Sendable [weak self] observed, _ in
            guard observed.timeControlStatus == .playing else { return }
            Task { @MainActor in
                guard let self, self.streamPlayer === observed else { return }
                self.endContinuationBackgroundTask()
            }
        }
        player.play()
        isSpeaking = true
        stallWatch = Task { [weak self, weak player] in
            var previous: Double = -1
            var idle = 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, let player, self.streamPlayer === player else { return }
                let now = player.currentTime().seconds
                if isPaused || (now.isFinite && now > previous + 0.01) { idle = 0 }
                else { idle += 1 }
                if now.isFinite { previous = now }
                if idle >= 15 {
                    retryHTTP(URLError(.timedOut))
                    return
                }
            }
        }
    }

    private func incrementalPlayerDidFail(_ item: AVPlayerItem?) {
        guard let item, streamPlayer?.currentItem === item else { return }
        // AVFoundation often wraps the transport failure as a decoding error.
        // An incremental player can fall back to one complete file.
        retryHTTP(URLError(.networkConnectionLost))
    }

    private func incrementalPlayerDidFinish() {
        stopCurrentHTTPPlayback()
        guard !enforceSleepTimerIfExpired() else { return }
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count { playCurrentHTTPSegment() }
        else { finishNaturally() }
    }

    private func prefetchHTTP(engine: HttpTTS, texts: [String]) {
        guard !texts.isEmpty else { return }
        let rate = speechRate + 5
        let task = Task { [weak self] in
            guard let self else { return }
            for text in texts {
                guard !Task.isCancelled else { return }
                _ = try? await self.httpService.audio(engine: engine, text: text, speechRate: rate)
            }
        }
        httpPrefetchTasks.append(task)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard audioPlayer === player else { return }
        audioPlayer = nil
        guard !enforceSleepTimerIfExpired() else { return }
        if !castParts.isEmpty {
            if flag { finishCastPart() }
            else { fallbackForCastPart() }
            return
        }
        guard flag else {
            errorMessage = "\(synthesisEngine?.name ?? "HTTP TTS")音频播放失败"
            stop()
            return
        }
        if synthesisEngine != nil {
            synthesisSegmentIndex += 1
            if synthesisSegmentIndex < synthesisSegments.count {
                playCurrentSynthesisSegment()
            } else {
                finishNaturally()
            }
            return
        }
        recovery = .init()
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count {
            playCurrentHTTPSegment()
        } else {
            finishNaturally()
        }
    }

    private func finishNaturally() {
        guard !enforceSleepTimerIfExpired() else { return }
        guard continuesAcrossChapters, let onPlaybackUnitFinished else { stop(); return }
        restartWhenReady(onPlaybackUnitFinished)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        guard currentUtterance === utterance else { return }
        endContinuationBackgroundTask()
        _ = enforceSleepTimerIfExpired()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard currentUtterance === utterance else { return }
        currentUtterance = nil
        guard !enforceSleepTimerIfExpired() else { return }
        if !castParts.isEmpty { finishCastPart(); return }
        systemSegmentIndex += 1
        if systemSegmentIndex < systemSegments.count {
            if !isPaused { playCurrentSystemSegment() }
        } else { finishNaturally() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard currentUtterance === utterance else { return }
        currentUtterance = nil
        guard !synthesizer.isSpeaking else { return }
        stop()
    }
}

// A cast shares the session, interruption handling and chapter callbacks with
// single-voice playback. The queue index is never a paragraph index.
extension ReaderSpeechController {
    func speakCast(_ parts: [CastPart], from offset: Int, continues: Bool = true) {
        guard !parts.isEmpty else { stop(); return }
        clearPlayback()
        errorMessage = nil
        if !audioSessionActive { activateAudioSession() }
        continuesAcrossChapters = continues
        castParts = parts
        castIndex = parts.lastIndex { $0.line.offset <= offset } ?? 0
        let line = parts[castIndex].line
        if offset >= line.offset + line.text.utf16.count && parts.indices.contains(castIndex + 1) {
            castIndex += 1
        }
        playCastPart()
    }

    private func moveCast(to index: Int) {
        currentUtterance = nil
        synthesizer?.stopSpeaking(at: .immediate)
        audioPlayer?.stop()
        audioPlayer = nil
        castRequest?.cancel()
        castRequest = nil
        recovery = .init()
        castIndex = index
        playCastPart()
    }

    private func finishCastPart() {
        guard castParts.indices.contains(castIndex + 1) else { finishNaturally(); return }
        if isPaused {
            castIndex += 1
            recovery = .init()
        } else { moveCast(to: castIndex + 1) }
    }

    private func bufferedVoice(_ part: CastPart) -> Task<Data, Error>? {
        let rate = speechRate, follows = followsSystemRate
        switch part.voice {
        case .system: return nil
        case .offline:
            return Task {
                try await OfflineSpeechSynthesizer.shared.audio(text: part.line.text, rate: rate, followsSystemRate: follows)
            }
        case let .bank(voice):
            return Task {
                try await voice.audio(text: part.line.text, rate: rate, followsSystemRate: follows)
            }
        case let .edge(raw):
            guard let voice = EdgeSpeechVoice(rawValue: raw) else { return nil }
            return Task {
                try await EdgeSpeechSynthesizer.shared.audio(text: part.line.text, voice: voice, rate: rate, followsSystemRate: follows)
            }
        case let .http(_, voice):
            guard let engine = part.engine else { return nil }
            return Task { [httpService] in
                try await httpService.audio(engine: engine, text: part.line.text, speechRate: rate + 5, voice: voice).data
            }
        }
    }

    /// Prepares just the next clip while this one is playing. Reusing the
    /// prepared player avoids reopening a decoder at each change of speaker.
    @MainActor private final class PreparedVoice {
        let player: AVAudioPlayer

        init(data: Data) throws {
            player = try AVAudioPlayer(data: data)
            guard player.prepareToPlay() else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    private func prepareVoice(_ part: CastPart) -> Task<PreparedVoice, Error>? {
        guard let request = bufferedVoice(part) else { return nil }
        return Task {
            let bytes = try await withTaskCancellationHandler {
                try await request.value
            } onCancel: { request.cancel() }
            try Task.checkCancellation()
            return try PreparedVoice(data: bytes)
        }
    }

    private func prepareFollowingPart() {
        let next = castIndex + 1
        guard castParts.indices.contains(next), castPrefetch?.index != next else { return }
        castPrefetch?.task.cancel()
        castPrefetch = nil
        if let task = prepareVoice(castParts[next]) { castPrefetch = (next, task) }
    }

    private func playCastPart() {
        guard castParts.indices.contains(castIndex) else { stop(); return }
        let part = castParts[castIndex]
        let prepared = castPrefetch?.index == castIndex ? castPrefetch?.task : nil
        if prepared == nil { castPrefetch?.task.cancel() }
        castPrefetch = nil
        interruptionCoordinator.didStartPlaying()
        isSpeaking = true
        isPaused = false
        speaker = part.line.role.label
        castPosition = part.line.offset
        currentSegmentIndex = castIndex
        playbackNotice = nil
        if case let .system(id, pitch) = part.voice {
            speakLocally(part.line.text, voice: id, pitch: pitch)
            prepareFollowingPart()
            return
        }
        beginContinuationBackgroundTask()
        guard let audio = prepared ?? prepareVoice(part) else { fallbackForCastPart(); return }
        castRequest = Task { [weak self] in
            do {
                let prepared = try await withTaskCancellationHandler {
                    try await audio.value
                } onCancel: { audio.cancel() }
                try Task.checkCancellation()
                guard let self, !self.enforceSleepTimerIfExpired() else { return }
                let player = prepared.player
                player.delegate = self
                audioPlayer = player
                guard player.play() else { throw CocoaError(.fileReadCorruptFile) }
                endContinuationBackgroundTask()
                updateNowPlaying()
                prepareFollowingPart()
            } catch {
                guard !Task.isCancelled, let self else { return }
                if let delay = recovery.nextDelay(for: error) {
                    playbackNotice = "正在重连 · \(recovery.attempts)/\(SpeechRecovery.limit)"
                    do { try await SpeechRecovery.wait(delay) } catch { return }
                    guard !Task.isCancelled, isSpeaking, !isPaused else { return }
                    playCastPart()
                } else { fallbackForCastPart() }
            }
        }
    }

    private func fallbackForCastPart() {
        guard castParts.indices.contains(castIndex) else { return }
        audioPlayer = nil
        playbackNotice = "此音色暂不可用，本句改用系统声音"
        speakLocally(castParts[castIndex].line.text, voice: voiceIdentifier, pitch: 100)
        prepareFollowingPart()
    }
}
