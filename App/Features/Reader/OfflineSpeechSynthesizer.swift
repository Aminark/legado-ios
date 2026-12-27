import CryptoKit
import Foundation
import SherpaOnnxC

/// A model revision and a speaker number are independent of a role's name.
enum VoiceBank: String, CaseIterable, Codable, Identifiable, Sendable {
    case ll = "sherpa-onnx-vits-zh-ll"
    case fanchen = "vits-zh-hf-fanchen-C"
    case theresa = "vits-zh-hf-theresa"

    var id: String { rawValue }
    var tag: String { "builtin:vits:" + rawValue }
    var count: Int {
        switch self {
        case .ll: 5
        case .fanchen: 187
        case .theresa: 804
        }
    }
    var title: String {
        switch self {
        case .ll: "LL"
        case .fanchen: "Fanchen C"
        case .theresa: "Theresa"
        }
    }
    var revision: String {
        switch self {
        case .ll: "7ddf37bcacf05ed56afee360d96835be633a5265"
        case .fanchen: "a2beb33fb9dd3f20861a7ee09823b2fe0cee7a6d"
        case .theresa: "8eb892ec7526421845a543c53459a3afd6579728"
        }
    }

    var mirrors: [URL] {
        ["huggingface.co", "hf-mirror.com"].compactMap {
            URL(string: "https://\($0)/csukuangfj/\(rawValue)/resolve/\(revision)/")
        }
    }

    var files: [OfflineSpeechSynthesizer.ModelFile] {
        let core: [OfflineSpeechSynthesizer.ModelFile]
        switch self {
        case .ll:
            core = [
                .init(path: "model.onnx", bytes: 121_100_803, checksum: "6c349bdd73dc928234dd7bc86929748bba32cd5264d32d915bf7b7aa0595965b"),
                .init(path: "tokens.txt", bytes: 331, checksum: "34b035b9aeb070df6188b022f29c00e0e142c7ade9f25611ced65db5e9cc8402"),
                .init(path: "lexicon.txt", bytes: 376_868, checksum: "b3a82f16b286c424953dea3686039e7ab465fa8e15d87ef8abd0ec69175beb21"),
            ]
        case .fanchen:
            core = [
                .init(path: "vits-zh-hf-fanchen-C.onnx", bytes: 121_266_652, checksum: "77c4bf60602d7d83f0e320063d15655e3bfc51d25b728d727203cd13e77521ab"),
                .init(path: "tokens.txt", bytes: 331, checksum: "34b035b9aeb070df6188b022f29c00e0e142c7ade9f25611ced65db5e9cc8402"),
                .init(path: "lexicon.txt", bytes: 2_457_843, checksum: "9af2824e49e731bf615927c768fdc36bbbe894cac57d8e0088d9c94331b07320"),
            ]
        case .theresa:
            core = [
                .init(path: "theresa.onnx", bytes: 121_913_906, checksum: "fc5dec60bff656f529096cb8fe18cfece8acb2802cbd8afc88c1a3fb0677c098"),
                .init(path: "tokens.txt", bytes: 268, checksum: "ca85bcef54e1cb549875df82f2e9f23259abf1c52a34e79c2bccba2511ef47d1"),
                .init(path: "lexicon.txt", bytes: 2_764_076, checksum: "735e35d1a79eb8152624488b264d5e784b3d73c79892c2d299087fe9198f0099"),
            ]
        }
        // All three pinned repositories use the same normalization rules and Jieba dictionary.
        return core + OfflineSpeechSynthesizer.defaultFiles.filter {
            $0.path.hasSuffix(".fst") || $0.path.hasPrefix("dict/")
        }
    }

    var engine: OfflineSpeechSynthesizer { Self.engines[self]! }
    private static let engines = Dictionary(uniqueKeysWithValues: allCases.map {
        ($0, OfflineSpeechSynthesizer(bank: $0))
    })

    static func named(_ tag: String) -> Self? { allCases.first { $0.tag == tag } }

    var preferred: OfflineVoice {
        OfflineVoice(bank: self, speaker: UserDefaults.standard.integer(forKey: tag + ".speaker"))
    }
}

struct OfflineVoice: Codable, Hashable, Sendable {
    let bank: VoiceBank
    private let index: Int
    var speaker: Int { min(max(index, 0), bank.count - 1) }
    var name: String { "\(bank.title) · 音色 \(speaker + 1)" }

    init(bank: VoiceBank, speaker: Int) {
        self.bank = bank
        self.index = min(max(speaker, 0), bank.count - 1)
    }

    func audio(text: String, rate: Int, followsSystemRate: Bool) async throws -> Data {
        try await bank.engine.audio(text: text, rate: rate, followsSystemRate: followsSystemRate, speaker: speaker)
    }
}

actor OfflineSpeechSynthesizer {
    static let shared = OfflineSpeechSynthesizer()
    static let engineTag = "builtin:melo"
    static let engineName = "离线中文语音（MeloTTS）"

    enum InstallationState: Equatable, Sendable {
        case checking, unavailable, downloading(Int64), verifying, installed, failed(String)

        var isInstalled: Bool { self == .installed }
    }

    struct ModelFile: Sendable {
        let path: String
        let bytes: Int64
        let checksum: String
    }

    static let defaultMirrors: [URL] = [
        URL(string: "https://hf-mirror.com/csukuangfj/vits-melo-tts-zh_en/resolve/a0d5c6a264c0ef92d70d8661d8cc502d79627cd6/")!,
        URL(string: "https://huggingface.co/csukuangfj/vits-melo-tts-zh_en/resolve/a0d5c6a264c0ef92d70d8661d8cc502d79627cd6/")!
    ]
    private static let modelFile = "model.int8.onnx"
    private static let rules = ["date.fst", "phone.fst", "number.fst", "new_heteronym.fst"]
    static let defaultFiles: [ModelFile] = [
        .init(path: modelFile, bytes: 53_517_430, checksum: "f085f5079e05f039b800aeb542f5253c26a303211b0c6465d0d9387977855a63"),
        .init(path: "LICENSE", bytes: 1_053, checksum: "88a50e5a02bbc2a5c2f084dc19da751aa97b1690f5fda76cd8005c8634d1ca70"),
        .init(path: "tokens.txt", bytes: 655, checksum: "d18664a7e12bd7ea1022ddaf951e534e136815016c5a809d6b64156bffb4369d"),
        .init(path: "lexicon.txt", bytes: 6_837_671, checksum: "7236884b02435ac5d10cf69b4be40a61b45aa676b5300f0e412f185748fee528"),
        .init(path: "date.fst", bytes: 59_154, checksum: "eb8aa079ae3cb81d8f4404992f39d61a0cb990947512b5b8d1e54d1f6980e718"),
        .init(path: "phone.fst", bytes: 88_630, checksum: "1ac2b6fa56b1442320c4de7db08353bab8963a2b57f365eebcdd3a2d3562f8d7"),
        .init(path: "number.fst", bytes: 64_482, checksum: "743f402181fcfebf76cc2f0546b71fa26476e626fbe4e460fb7b4c3a7a8bd5bd"),
        .init(path: "new_heteronym.fst", bytes: 21_974, checksum: "ca14b2127e27baa571664e4bb791e143e7425f56a6bc29db08d74f97e6aa4e29"),
        .init(path: "dict/hmm_model.utf8", bytes: 519_739, checksum: "f17790586ac86dd048c8adffed052c4bd2b28ed0682972c1275e59040c0589a7"),
        .init(path: "dict/idf.utf8", bytes: 5_998_717, checksum: "dbd1e03d72b2263cc8d84a4304ed77677eed9e7deaf43a1a5133bbba9733b535"),
        .init(path: "dict/jieba.dict.utf8", bytes: 5_071_204, checksum: "3043b77068e09c9904f27cad82f12b6ebe9dbdb5aeff3b25e45ab7f9c1122b55"),
        .init(path: "dict/stop_words.utf8", bytes: 8_974, checksum: "b788b8a939d2e2fe079abd579ea98f12f9fb84370bfd0dddd81bb9381f7ab42c"),
        .init(path: "dict/user.dict.utf8", bytes: 49, checksum: "495bbf49270408a1234690e1e6a97328f30a482a7a72aa769e8a12e8714b0c62"),
        .init(path: "dict/pos_dict/char_state_tab.utf8", bytes: 327_139, checksum: "28b7be1dd7369766a51445af4d42e9a2ba4bf374c13be5bc1ca7721e27271dbb"),
        .init(path: "dict/pos_dict/prob_emit.utf8", bytes: 1_687_686, checksum: "c33c4cb7edf3b3a5947df7209b6e9f267eae1f21335d9e2bd2521ea07105457a"),
        .init(path: "dict/pos_dict/prob_start.utf8", bytes: 4_347, checksum: "13623ea0e9300bdb597cb2da28770b7b385d6c0098d66e516083fb01b6bd5d96"),
        .init(path: "dict/pos_dict/prob_trans.utf8", bytes: 124_159, checksum: "f22363e2307408293d180c6f9f6b5cb75879d52f722f7764fa2d3d0ae2400236")
    ]
    static let downloadByteCount = defaultFiles.reduce(Int64(0)) { $0 + $1.bytes }

    private let directory: URL
    private let mirrors: [URL]
    private let files: [ModelFile]
    private let sessionConfiguration: URLSessionConfiguration?
    private var installation: Task<Void, Error>?
    private var installationState: InstallationState = .unavailable
    private var installationObservers: [UUID: AsyncStream<InstallationState>.Continuation] = [:]
    private let bank: VoiceBank?
    private static let renderer = Renderer()

    init(
        directory: URL? = nil,
        mirrors: [URL] = OfflineSpeechSynthesizer.defaultMirrors,
        files: [ModelFile] = OfflineSpeechSynthesizer.defaultFiles,
        sessionConfiguration: URLSessionConfiguration? = nil,
        bank: VoiceBank? = nil
    ) {
        self.bank = bank
        let folder = bank.map { "\($0.rawValue)-\($0.revision.prefix(8))" } ?? "MeloTTS-a0d5c6a"
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folder, isDirectory: true)
        self.mirrors = bank?.mirrors ?? (mirrors.isEmpty ? Self.defaultMirrors : mirrors)
        self.files = bank?.files ?? files
        self.sessionConfiguration = sessionConfiguration
    }

    var isInstalled: Bool {
        files.allSatisfy { file in
            let url = directory.appendingPathComponent(file.path)
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(file.bytes)
        }
    }

    func currentInstallationState() -> InstallationState {
        if installation == nil {
            if isInstalled {
                updateInstallationState(.installed)
            } else if installationState.isInstalled {
                updateInstallationState(.unavailable)
            }
        }
        return installationState
    }

    func installationUpdates() -> AsyncStream<InstallationState> {
        let state = currentInstallationState()
        let id = UUID()
        let (stream, continuation) = AsyncStream<InstallationState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        installationObservers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeInstallationObserver(id) }
        }
        return stream
    }

    private func removeInstallationObserver(_ id: UUID) {
        installationObservers[id] = nil
    }

    private func updateInstallationState(_ state: InstallationState) {
        guard state != installationState else { return }
        installationState = state
        installationObservers.values.forEach { $0.yield(state) }
    }

    private func updateDownloadedBytes(_ completed: Int64) {
        guard case .downloading = installationState else { return }
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        let clamped = min(max(completed, 0), total)
        updateInstallationState(.downloading(clamped))
    }

    private func beginVerification() {
        guard case .downloading = installationState else { return }
        updateInstallationState(.verifying)
    }

    func cancelInstallation() {
        installation?.cancel()
        installation = nil
        updateInstallationState(isInstalled ? .installed : .unavailable)
    }

    func install() async throws {
        if let installation { return try await installation.value }
        guard !isInstalled else {
            updateInstallationState(.installed)
            return
        }
        updateInstallationState(.downloading(0))
        let targetDirectory = directory
        let configuredMirrors = mirrors
        let modelFiles = files
        let customConfiguration = sessionConfiguration
        let installation = Task {
            try await Self.downloadModel(
                to: targetDirectory,
                mirrors: configuredMirrors,
                files: modelFiles,
                sessionConfiguration: customConfiguration,
                onProgress: { total in
                    await self.updateDownloadedBytes(total)
                },
                onVerifying: {
                    await self.beginVerification()
                }
            )
        }
        self.installation = installation
        defer {
            if self.installation == installation {
                self.installation = nil
            }
        }
        do {
            try await installation.value
            updateInstallationState(.installed)
        } catch where Self.isCancellation(error) {
            updateInstallationState(isInstalled ? .installed : .unavailable)
            throw CancellationError()
        } catch {
            updateInstallationState(.failed(error.localizedDescription))
            throw error
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private static func makeSessionConfiguration(basedOn custom: URLSessionConfiguration?) -> URLSessionConfiguration {
        let configuration = (custom?.copy() as? URLSessionConfiguration) ?? .ephemeral
        if custom == nil {
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 600
            configuration.httpMaximumConnectionsPerHost = 4
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        }
        return configuration
    }

    private static func downloadModel(
        to directory: URL,
        mirrors: [URL],
        files: [ModelFile],
        sessionConfiguration: URLSessionConfiguration?,
        onProgress: @escaping @Sendable (Int64) async -> Void,
        onVerifying: @escaping @Sendable () async -> Void
    ) async throws {
        let manager = FileManager.default
        var stage = directory.deletingLastPathComponent().appendingPathComponent(".melo-\(UUID().uuidString)")
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: stage) }
        for file in files {
            let parent = stage.appendingPathComponent(file.path).deletingLastPathComponent()
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try stage.setResourceValues(attributes)

        let client = StreamingDownloadClient(configuration: makeSessionConfiguration(basedOn: sessionConfiguration))
        defer { client.invalidate() }

        let totalBytes = files.reduce(Int64(0)) { $0 + $1.bytes }
        let tracker = ProgressTracker(total: totalBytes) { completed in
            Task { await onProgress(completed) }
        }
        let orderedMirrors = await prioritizeMirrors(mirrors, probeFile: files.min(by: { $0.bytes < $1.bytes }), client: client)

        let concurrency = min(max(files.count, 1), 3)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            func enqueue() {
                guard nextIndex < files.count else { return }
                let file = files[nextIndex]
                nextIndex += 1
                let destination = stage.appendingPathComponent(file.path)
                group.addTask {
                    try await downloadFile(
                        file,
                        mirrors: orderedMirrors,
                        to: destination,
                        client: client,
                        tracker: tracker
                    )
                }
            }
            for _ in 0..<concurrency { enqueue() }
            for try await _ in group {
                try Task.checkCancellation()
                enqueue()
            }
        }

        try Task.checkCancellation()
        await onVerifying()

        for file in files {
            try Task.checkCancellation()
            let destination = stage.appendingPathComponent(file.path)
            let data = try Data(contentsOf: destination, options: .mappedIfSafe)
            guard data.count == Int(file.bytes) else { throw Failure.download(file.path, detail: "文件大小不完整") }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == file.checksum else { throw Failure.checksum(file.path) }
        }

        if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
        try manager.moveItem(at: stage, to: directory)
    }

    /// Race a tiny file across mirrors so China direct connections pick
    /// `hf-mirror.com` immediately while overseas/global-VPN networks use
    /// `huggingface.co` without waiting on a blocked host to time out.
    private static func prioritizeMirrors(
        _ mirrors: [URL],
        probeFile: ModelFile?,
        client: StreamingDownloadClient
    ) async -> [URL] {
        guard mirrors.count > 1, let probeFile else { return mirrors }
        let winner: URL? = await withTaskGroup(of: URL?.self) { group in
            for mirror in mirrors {
                group.addTask {
                    var request = makeRequest(url: mirror.appendingPathComponent(probeFile.path), offset: 0, identityEncoding: false, timeout: 8)
                    request.timeoutInterval = 8
                    let probeURL = FileManager.default.temporaryDirectory.appendingPathComponent(".melo-probe-\(UUID().uuidString)")
                    defer { try? FileManager.default.removeItem(at: probeURL) }
                    do {
                        FileManager.default.createFile(atPath: probeURL.path, contents: nil)
                        let handle = try FileHandle(forWritingTo: probeURL)
                        defer { try? handle.close() }
                        let outcome = try await client.transfer(request, to: handle, expectedOffset: 0, maxBytes: probeFile.bytes) { _ in }
                        guard case .completed(_, let bytesWritten) = outcome, bytesWritten == probeFile.bytes else { return nil }
                        let data = try Data(contentsOf: probeURL)
                        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                        return digest == probeFile.checksum ? mirror : nil
                    } catch {
                        return nil
                    }
                }
            }
            for await candidate in group {
                if let winner = candidate {
                    group.cancelAll()
                    return winner
                }
            }
            return nil
        }
        guard let winner else { return mirrors }
        return [winner] + mirrors.filter { $0 != winner }
    }

    private static func makeRequest(url: URL, offset: Int64, identityEncoding: Bool, timeout: TimeInterval = 20) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.assumesHTTP3Capable = false
        request.setValue("Legado-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if offset > 0 {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        } else if identityEncoding {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        return request
    }

    private static func downloadFile(
        _ file: ModelFile,
        mirrors: [URL],
        to destination: URL,
        client: StreamingDownloadClient,
        tracker: ProgressTracker
    ) async throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        var written: Int64 = 0
        var lastError: Error?

        func resetOutput() throws {
            try output.truncate(atOffset: 0)
            try output.seek(toOffset: 0)
            if written > 0 {
                tracker.add(-written, forceFlush: true)
                written = 0
            }
        }

        for mirror in mirrors {
            let url = mirror.appendingPathComponent(file.path)
            var mirrorChecksumMismatch = false
            for attempt in 0..<3 {
                try Task.checkCancellation()
                let resumeOffset = written
                let request = makeRequest(url: url, offset: resumeOffset, identityEncoding: file.bytes >= 1_000_000)
                var attemptReported = resumeOffset
                do {
                    let outcome = try await client.transfer(
                        request,
                        to: output,
                        expectedOffset: resumeOffset,
                        maxBytes: file.bytes
                    ) { delta in
                        tracker.add(delta, forceFlush: delta < 0)
                    }
                    switch outcome {
                    case .completed(_, let totalWritten):
                        written = totalWritten
                        attemptReported = min(totalWritten, file.bytes)
                        guard totalWritten == file.bytes else {
                            lastError = Failure.download(file.path, detail: "文件传输不完整")
                            if attempt < 2 {
                                try resetOutput()
                                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 400_000_000)
                                continue
                            }
                            break
                        }
                        let data = try Data(contentsOf: destination, options: .mappedIfSafe)
                        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                        guard digest == file.checksum else {
                            lastError = Failure.checksum(file.path)
                            try resetOutput()
                            mirrorChecksumMismatch = true
                            break
                        }
                        tracker.flush()
                        return
                    case .httpError(let http):
                        if http.statusCode == 416 || http.statusCode == 206 {
                            try resetOutput()
                            if attempt < 2 { continue }
                            lastError = Failure.download(file.path, detail: "HTTP \(http.statusCode)")
                            break
                        }
                        lastError = Failure.download(file.path, detail: "HTTP \(http.statusCode)")
                        if http.statusCode == 429 || (500...599).contains(http.statusCode), attempt < 2 {
                            let delaySeconds = retryDelaySeconds(from: http, attempt: attempt)
                            try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                            continue
                        }
                        break
                    }
                    if mirrorChecksumMismatch { break }
                } catch where isCancellation(error) {
                    throw CancellationError()
                } catch {
                    let currentSize = (try? output.offset()).map { Int64($0) } ?? attemptReported
                    written = min(max(currentSize, 0), file.bytes)
                    lastError = Failure.download(file.path, detail: error.localizedDescription)
                    if attempt < 2 {
                        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 400_000_000)
                        continue
                    }
                }
            }
            if written >= file.bytes || mirrorChecksumMismatch {
                try resetOutput()
            }
        }
        throw lastError ?? Failure.download(file.path, detail: nil)
    }

    private static func retryDelaySeconds(from response: HTTPURLResponse, attempt: Int) -> Double {
        if let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let seconds = Double(raw), seconds.isFinite, seconds > 0 {
            return min(max(seconds, 0.5), 3.0)
        }
        return Double(attempt + 1) * 0.5
    }

    static func releaseIdleModel() async {
        await renderer.release()
    }

    func uninstall() async {
        guard bank != nil, installation == nil else { return }
        do {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
            updateInstallationState(.unavailable)
            await Self.renderer.release(directory)
        } catch {
            updateInstallationState(.failed(error.localizedDescription))
        }
    }

    func audio(text: String, rate: Int, followsSystemRate: Bool, speaker: Int = 0) async throws -> Data {
        try Task.checkCancellation()
        guard isInstalled else {
            if installationState.isInstalled { updateInstallationState(.unavailable) }
            throw Failure.needsDownload
        }
        return try await Self.renderer.render(directory: directory, bank: bank, speaker: speaker,
                                              text: text, rate: rate, followsSystemRate: followsSystemRate)
    }

    // Serialize native calls and release the previous model before loading another bank.
    private actor Renderer {
        private var cached: (directory: URL, model: Model)?

        func release(_ directory: URL? = nil) {
            if directory == nil || cached?.directory == directory { cached = nil }
        }

        func render(directory: URL, bank: VoiceBank?, speaker: Int, text: String,
                    rate: Int, followsSystemRate: Bool) throws -> Data {
            try Task.checkCancellation()
            if cached?.directory != directory {
                cached = nil
                let weights = bank?.files.first(where: { $0.path.hasSuffix(".onnx") })?.path ?? OfflineSpeechSynthesizer.modelFile
                let model = try Model(directory: directory, modelFile: weights, rules: OfflineSpeechSynthesizer.rules)
                cached = (directory, model)
            }
            guard let engine = cached?.model, speaker >= 0, speaker < (bank?.count ?? 1),
                  bank == nil || speaker < Int(SherpaOnnxOfflineTtsNumSpeakers(engine.handle)) else {
                throw Failure.initialization
            }
            let speed: Float = followsSystemRate ? 1 : min(max(Float(rate + 5) / 10, 0.5), 2.5)
            var pcm = Data()
            var start = text.startIndex
            while start < text.endIndex {
                try Task.checkCancellation()
                let limit = text.index(start, offsetBy: 240, limitedBy: text.endIndex) ?? text.endIndex
                let end = limit == text.endIndex ? limit : text[start..<limit].lastIndex(where: { "。！？；.!?\n".contains($0) })
                    .map { text.index(after: $0) } ?? limit
                pcm.append(engine.pcm(text: String(text[start..<end]), speed: speed, speaker: speaker))
                start = end
            }
            guard !pcm.isEmpty else { throw Failure.emptyAudio }
            return OfflineSpeechSynthesizer.wave(pcm, sampleRate: engine.sampleRate)
        }
    }

    private final class Model {
        let handle: OpaquePointer
        let sampleRate: UInt32

        init(directory: URL, modelFile: String, rules: [String]) throws {
            var strings: [UnsafeMutablePointer<CChar>] = []
            defer { strings.forEach { free($0) } }
            func cString(_ string: String) -> UnsafePointer<CChar>? {
                guard let pointer = strdup(string) else { return nil }
                strings.append(pointer)
                return UnsafePointer(pointer)
            }
            func path(_ relativePath: String) -> String {
                directory.appendingPathComponent(relativePath).path
            }
            var config = SherpaOnnxOfflineTtsConfig()
            config.model.vits.model = cString(path(modelFile))
            config.model.vits.lexicon = cString(path("lexicon.txt"))
            config.model.vits.tokens = cString(path("tokens.txt"))
            config.model.vits.dict_dir = cString(path("dict"))
            config.model.vits.noise_scale = 0.667
            config.model.vits.noise_scale_w = 0.8
            config.model.vits.length_scale = 1
            config.model.num_threads = 2
            config.model.provider = cString("cpu")
            config.rule_fsts = cString(rules.map(path).joined(separator: ","))
            config.max_num_sentences = 1
            config.silence_scale = 0.2
            guard let handle = SherpaOnnxCreateOfflineTts(&config) else { throw Failure.initialization }
            let rate = SherpaOnnxOfflineTtsSampleRate(handle)
            guard rate > 0 else {
                SherpaOnnxDestroyOfflineTts(handle)
                throw Failure.initialization
            }
            self.handle = handle
            self.sampleRate = UInt32(rate)
        }

        deinit { SherpaOnnxDestroyOfflineTts(handle) }

        func pcm(text: String, speed: Float, speaker: Int) -> Data {
            var config = SherpaOnnxGenerationConfig()
            config.sid = Int32(speaker)
            config.speed = speed
            config.silence_scale = 0.2
            guard let audio = SherpaOnnxOfflineTtsGenerateWithConfig(handle, text, &config, nil, nil) else { return Data() }
            defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio) }
            let buffer = UnsafeBufferPointer(start: audio.pointee.samples, count: Int(audio.pointee.n))
            let samples = buffer.map { sample in
                Int16(min(max(sample.isFinite ? sample : 0, -1), 1) * Float(Int16.max)).littleEndian
            }
            return samples.withUnsafeBytes { Data($0) }
        }
    }

    private static func wave(_ pcm: Data, sampleRate: UInt32) -> Data {
        var wave = Data()
        func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
        }
        wave.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + pcm.count))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1)) // Linear PCM
        append(UInt16(1)) // Mono
        append(sampleRate)
        append(sampleRate * 2)
        append(UInt16(2))
        append(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count))
        wave.append(pcm)
        return wave
    }

    enum Failure: LocalizedError {
        case needsDownload, initialization, emptyAudio
        case download(String, detail: String?)
        case checksum(String)

        var errorDescription: String? {
            switch self {
            case .needsDownload: "请先在朗读设置中下载离线中文语音。"
            case .initialization: "离线中文语音初始化失败。"
            case .emptyAudio: "离线中文语音未生成音频。"
            case .download(let file, let detail):
                if let detail, !detail.isEmpty {
                    "下载离线语音失败（\(file)：\(detail)），请检查网络后重试。"
                } else {
                    "下载离线语音失败（\(file)），请检查网络后重试。"
                }
            case .checksum(let file): "离线语音文件校验失败（\(file)），请重新下载。"
            }
        }
    }
}

private final class ProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private let publish: @Sendable (Int64) -> Void
    private var completed: Int64 = 0
    private var lastPublished: Int64 = 0
    private var lastPublishTime: TimeInterval = 0

    init(total: Int64, publish: @escaping @Sendable (Int64) -> Void) {
        self.total = total
        self.publish = publish
    }

    func add(_ delta: Int64, forceFlush: Bool = false) {
        let valueToPublish: Int64?
        lock.lock()
        completed = min(max(completed + delta, 0), total)
        let now = ProcessInfo.processInfo.systemUptime
        if forceFlush || abs(completed - lastPublished) >= 131_072 || now - lastPublishTime >= 0.1 {
            lastPublished = completed
            lastPublishTime = now
            valueToPublish = completed
        } else {
            valueToPublish = nil
        }
        lock.unlock()
        if let valueToPublish { publish(valueToPublish) }
    }

    func flush() {
        lock.lock()
        let value = completed
        lastPublished = value
        lastPublishTime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        publish(value)
    }
}

private final class StreamingDownloadClient: @unchecked Sendable {
    enum Outcome: Sendable {
        case completed(HTTPURLResponse, bytesWritten: Int64)
        case httpError(HTTPURLResponse)
    }

    private final class Transfer {
        let output: FileHandle
        let expectedOffset: Int64
        let maxBytes: Int64
        let onProgress: @Sendable (Int64) -> Void
        var response: HTTPURLResponse?
        var baseOffset: Int64
        var receivedBytes: Int64 = 0
        var reportedBytes: Int64
        var rejectResponse = false
        var writeError: Error?
        var continuation: CheckedContinuation<Outcome, Error>?

        init(
            output: FileHandle,
            expectedOffset: Int64,
            maxBytes: Int64,
            onProgress: @escaping @Sendable (Int64) -> Void,
            continuation: CheckedContinuation<Outcome, Error>
        ) {
            self.output = output
            self.expectedOffset = expectedOffset
            self.baseOffset = expectedOffset
            self.reportedBytes = min(expectedOffset, maxBytes)
            self.maxBytes = maxBytes
            self.onProgress = onProgress
            self.continuation = continuation
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var transfers: [Int: Transfer] = [:]

        func register(_ transfer: Transfer, for taskID: Int) {
            lock.lock()
            transfers[taskID] = transfer
            lock.unlock()
        }

        private func transfer(for taskID: Int) -> Transfer? {
            lock.lock()
            defer { lock.unlock() }
            return transfers[taskID]
        }

        private func removeTransfer(for taskID: Int) -> Transfer? {
            lock.lock()
            defer { lock.unlock() }
            return transfers.removeValue(forKey: taskID)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            var redirected = request
            redirected.assumesHTTP3Capable = false
            if let original = task.originalRequest {
                for header in ["Range", "Accept-Encoding", "User-Agent"] {
                    if redirected.value(forHTTPHeaderField: header) == nil,
                       let value = original.value(forHTTPHeaderField: header) {
                        redirected.setValue(value, forHTTPHeaderField: header)
                    }
                }
            }
            completionHandler(redirected)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let transfer = transfer(for: dataTask.taskIdentifier) else {
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                transfer.writeError = URLError(.badServerResponse)
                completionHandler(.cancel)
                return
            }
            transfer.response = http
            if http.statusCode == 200 {
                if transfer.expectedOffset > 0 {
                    do {
                        try transfer.output.truncate(atOffset: 0)
                        try transfer.output.seek(toOffset: 0)
                        let rollback = transfer.reportedBytes
                        transfer.baseOffset = 0
                        transfer.reportedBytes = 0
                        if rollback > 0 { transfer.onProgress(-rollback) }
                    } catch {
                        transfer.writeError = error
                        completionHandler(.cancel)
                        return
                    }
                } else {
                    do {
                        try transfer.output.truncate(atOffset: 0)
                        try transfer.output.seek(toOffset: 0)
                    } catch {
                        transfer.writeError = error
                        completionHandler(.cancel)
                        return
                    }
                }
                completionHandler(.allow)
            } else if http.statusCode == 206, transfer.expectedOffset > 0 {
                let rangeHeader = http.value(forHTTPHeaderField: "Content-Range")?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                guard rangeHeader.hasPrefix("bytes \(transfer.expectedOffset)-") else {
                    transfer.rejectResponse = true
                    completionHandler(.cancel)
                    return
                }
                do {
                    try transfer.output.seek(toOffset: UInt64(transfer.expectedOffset))
                } catch {
                    transfer.writeError = error
                    completionHandler(.cancel)
                    return
                }
                completionHandler(.allow)
            } else {
                transfer.rejectResponse = true
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let transfer = transfer(for: dataTask.taskIdentifier), !data.isEmpty else { return }
            do {
                try transfer.output.write(contentsOf: data)
                transfer.receivedBytes += Int64(data.count)
                let targetReported = min(transfer.baseOffset + transfer.receivedBytes, transfer.maxBytes)
                let delta = targetReported - transfer.reportedBytes
                if delta > 0 {
                    transfer.reportedBytes = targetReported
                    transfer.onProgress(delta)
                }
            } catch {
                transfer.writeError = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let transfer = removeTransfer(for: task.taskIdentifier),
                  let continuation = transfer.continuation else { return }
            transfer.continuation = nil
            if let writeError = transfer.writeError {
                continuation.resume(throwing: writeError)
            } else if transfer.rejectResponse, let http = transfer.response {
                continuation.resume(returning: .httpError(http))
            } else if let error {
                continuation.resume(throwing: error)
            } else if let http = transfer.response {
                continuation.resume(returning: .completed(http, bytesWritten: transfer.baseOffset + transfer.receivedBytes))
            } else {
                continuation.resume(throwing: URLError(.badServerResponse))
            }
        }
    }

    private let delegate = Delegate()
    private let session: URLSession

    init(configuration: URLSessionConfiguration) {
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    func transfer(
        _ request: URLRequest,
        to output: FileHandle,
        expectedOffset: Int64,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> Outcome {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let transfer = Transfer(
                    output: output,
                    expectedOffset: expectedOffset,
                    maxBytes: maxBytes,
                    onProgress: onProgress,
                    continuation: continuation
                )
                delegate.register(transfer, for: task.taskIdentifier)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}
