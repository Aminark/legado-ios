@preconcurrency import AVFoundation
@preconcurrency import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private final class IncrementalAudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.legado.tts.stream-loader")
    private let contentType: String?
    private let expectedLength: Int64
    private var data = Data()
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var finished = false
    private var failure: Error?
    private var consumeTask: Task<Void, Never>?

    init(stream: HttpTTSAudioStream) {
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
                info.contentType = contentType.flatMap { UTType(mimeType: $0)?.identifier }
                info.contentLength = expectedLength
                info.isByteRangeAccessSupported = false
            }
            if let failure {
                request.finishLoading(with: failure)
                return true
            }
            guard let dataRequest = request.dataRequest else {
                if finished { request.finishLoading(); return true }
                return false
            }
            let offset = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            if offset < data.count {
                let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
                let end = min(data.count, requestedEnd)
                if end > offset { dataRequest.respond(with: data.subdata(in: offset..<end)) }
            }
            let deliveredEnd = max(Int(dataRequest.currentOffset), Int(dataRequest.requestedOffset))
            let requestedEnd = Int(dataRequest.requestedOffset) + dataRequest.requestedLength
            if deliveredEnd >= requestedEnd || finished {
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
        case edge(EdgeSpeechVoice)

        var name: String {
            switch self {
            case .offline: OfflineSpeechSynthesizer.engineName
            case .edge: EdgeSpeechSynthesizer.engineName
            }
        }

        func audio(text: String, rate: Int, followsSystemRate: Bool) async throws -> Data {
            switch self {
            case .offline:
                try await OfflineSpeechSynthesizer.shared.audio(text: text, rate: rate, followsSystemRate: followsSystemRate)
            case .edge(let voice):
                try await EdgeSpeechSynthesizer.shared.audio(text: text, voice: voice, rate: rate, followsSystemRate: followsSystemRate)
            }
        }
    }

    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var currentSegmentIndex = 0
    var hasActivePlayback: Bool { isSpeaking || isPaused }
    private var synthesizer: AVSpeechSynthesizer?
    private var audioSessionActive = false
    private let httpService: HttpTTSService
    private var audioPlayer: AVAudioPlayer?
    private var streamPlayer: AVPlayer?
    private var streamLoader: IncrementalAudioResourceLoader?
    private var streamNotificationTokens: [NSObjectProtocol] = []
    private var streamStatusObservation: NSKeyValueObservation?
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
    private var segmentIndexOffset = 0
    private var followsSystemRate = true
    private var speechRate = 5
    private var readByPage = false
    private var streamsHTTPAudio = true
    private var voiceIdentifier = ""
    private var continuesAcrossChapters = false
    private(set) var awaitsContinuation = false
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

    init(httpService: HttpTTSService = .init()) {
        self.httpService = httpService
        super.init()
    }

    deinit {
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
        if isPaused { pendingContinuation = start }
        else { start() }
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
        if currentUtterance != nil {
            currentUtterance = nil
            synthesizer?.stopSpeaking(at: .immediate)
        }
        stopCurrentHTTPPlayback()
        httpPrefetchTasks.forEach { $0.cancel() }
        httpPrefetchTasks.removeAll()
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
        segmentIndexOffset = 0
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

    func speak(_ text: String, continuesAcrossChapters: Bool = false, segmentIndexOffset: Int = 0) {
        guard let values = preparePlayback(text, continuous: continuesAcrossChapters, offset: segmentIndexOffset) else { return }
        systemSegments = values
        playCurrentSystemSegment()
    }

    func speakHTTP(
        engine: HttpTTS,
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0
    ) {
        guard let values = preparePlayback(text, continuous: continuesAcrossChapters, offset: segmentIndexOffset) else { return }
        httpEngine = engine
        httpSegments = values
        playCurrentHTTPSegment()
        prefetchHTTP(engine: engine, texts: Array(httpSegments.dropFirst()))
    }

    func speakSynthesized(
        _ engine: SynthesisEngine,
        text: String,
        continuesAcrossChapters: Bool = false,
        segmentIndexOffset: Int = 0
    ) {
        guard let values = preparePlayback(text, continuous: continuesAcrossChapters, offset: segmentIndexOffset) else { return }
        synthesisSegments = values
        synthesisEngine = engine
        playCurrentSynthesisSegment()
    }

    private func preparePlayback(_ text: String, continuous: Bool, offset: Int) -> [String]? {
        errorMessage = nil
        let values = segments(for: text)
        guard !values.isEmpty else { stop(); return nil }
        clearPlayback()
        if !audioSessionActive { activateAudioSession() }
        continuesAcrossChapters = continuous
        segmentIndexOffset = max(offset, 0)
        return values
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
        if notificationTokens.isEmpty {
            observeAudioSession()
        }
        if remoteCommandTargets.isEmpty { installRemoteCommands() }
        audioSessionActive = true
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: ignoresAudioFocus ? [.mixWithOthers] : [])
        try? session.setActive(true)
    }

    private func pausePlayback() {
        if let audioPlayer {
            audioPlayer.pause()
        } else if let streamPlayer {
            streamPlayer.pause()
        } else if currentUtterance != nil, let synthesizer, synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        } else if synthesisTask != nil {
            synthesisTask?.cancel()
            synthesisTask = nil
        } else if httpTask != nil {
            httpTask?.cancel()
            httpTask = nil
        } else if !awaitsContinuation {
            return
        }
        endContinuationBackgroundTask()
        isPaused = true
        isSpeaking = false
        updateNowPlaying()
    }

    private func resumePlayback() {
        activateAudioSession()
        if awaitsContinuation {
            beginContinuationBackgroundTask()
            isPaused = false
            isSpeaking = true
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
        let utterance = AVSpeechUtterance(string: systemSegments[systemSegmentIndex])
        utterance.voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        let multiplier = followsSystemRate ? 1 : Float(speechRate + 5) / 10
        utterance.rate = min(
            max(AVSpeechUtteranceDefaultSpeechRate * multiplier, AVSpeechUtteranceMinimumSpeechRate),
            AVSpeechUtteranceMaximumSpeechRate
        )
        utterance.pitchMultiplier = 1
        if synthesizer == nil {
            synthesizer = AVSpeechSynthesizer()
            synthesizer?.delegate = self
        }
        interruptionCoordinator.didStartPlaying()
        currentUtterance = utterance
        synthesizer?.speak(utterance)
        currentSegmentIndex = segmentIndexOffset + systemSegmentIndex
        isSpeaking = true
        isPaused = false
        updateNowPlaying()
    }

    private func skipForward(usesChapterPreference: Bool) {
        if usesChapterPreference && mediaButtonPerNext {
            onNextChapter?()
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
        if usesChapterPreference && mediaButtonPerNext {
            onPreviousChapter?()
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

    private func stopCurrentHTTPPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
        streamNotificationTokens.forEach(NotificationCenter.default.removeObserver)
        streamNotificationTokens.removeAll()
        streamStatusObservation?.invalidate()
        streamStatusObservation = nil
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
            let total = synthesisEngine != nil ? synthesisSegments.count : (httpEngine != nil ? httpSegments.count : systemSegments.count)
            let current = synthesisEngine != nil ? synthesisSegmentIndex : (httpEngine != nil ? httpSegmentIndex : systemSegmentIndex)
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
        currentSegmentIndex = segmentIndexOffset + index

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
        currentSegmentIndex = segmentIndexOffset + httpSegmentIndex
        let rate = speechRate + 5
        httpTask?.cancel()
        httpTask = Task { [weak self] in
            guard let self else { return }
            do {
                if streamsHTTPAudio {
                    let stream = try await httpService.audioStream(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    if stream.isIncremental, stream.expectedContentLength ?? 0 > 0 {
                        playIncrementalHTTPStream(stream)
                    } else {
                        var data = Data()
                        for try await chunk in stream.chunks { data.append(chunk) }
                        try Task.checkCancellation()
                        try playBufferedAudio(data)
                    }
                } else {
                    let audio = try await httpService.audio(engine: engine, text: text, speechRate: rate)
                    try Task.checkCancellation()
                    try playBufferedAudio(audio.data)
                }
                isPaused = false
                updateNowPlaying()
                if !isSpeaking { throw CocoaError(.fileReadCorruptFile) }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                stop()
            }
        }
    }

    private func playBufferedAudio(_ data: Data) throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.prepareToPlay()
        audioPlayer = player
        isSpeaking = player.play()
        if isSpeaking { endContinuationBackgroundTask() }
    }

    private func playIncrementalHTTPStream(_ stream: HttpTTSAudioStream) {
        let url = URL(string: "legado-tts-stream://audio/\(UUID().uuidString)")!
        let asset = AVURLAsset(url: url)
        let loader = IncrementalAudioResourceLoader(stream: stream)
        loader.install(on: asset)
        let item = AVPlayerItem(asset: asset)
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
        player.play()
        isSpeaking = true
        endContinuationBackgroundTask()
    }

    private func incrementalPlayerDidFail(_ item: AVPlayerItem?) {
        guard let item, streamPlayer?.currentItem === item else { return }
        errorMessage = item.error?.localizedDescription ?? "HTTP TTS 音频播放失败"
        stop()
    }

    private func incrementalPlayerDidFinish() {
        stopCurrentHTTPPlayback()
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
        httpSegmentIndex += 1
        if httpSegmentIndex < httpSegments.count {
            playCurrentHTTPSegment()
        } else {
            finishNaturally()
        }
    }

    private func finishNaturally() {
        guard continuesAcrossChapters, let onPlaybackUnitFinished else { stop(); return }
        beginContinuation()
        continueWhenReady(onPlaybackUnitFinished)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        guard currentUtterance === utterance else { return }
        endContinuationBackgroundTask()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard currentUtterance === utterance else { return }
        currentUtterance = nil
        systemSegmentIndex += 1
        if systemSegmentIndex < systemSegments.count { playCurrentSystemSegment() }
        else { finishNaturally() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard currentUtterance === utterance else { return }
        currentUtterance = nil
        guard !synthesizer.isSpeaking else { return }
        stop()
    }
}
