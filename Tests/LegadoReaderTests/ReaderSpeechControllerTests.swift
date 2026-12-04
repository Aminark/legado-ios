import Combine
import CryptoKit
import XCTest
@testable import Legado

@MainActor
final class ReaderSpeechControllerTests: XCTestCase {
    func testFailedIncrementalStreamStopsPlaybackAndReportsDismissibleError() async {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let failed = expectation(description: "Stream playback failed")
        let observation = controller.$errorMessage.compactMap { $0 }.sink { _ in failed.fulfill() }
        defer { observation.cancel() }

        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        controller.speakHTTP(engine: engine, text: "朗读")
        XCTAssertTrue(controller.isSpeaking)
        await fulfillment(of: [failed], timeout: 10)

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(controller.isPaused)
        XCTAssertNotNil(controller.errorMessage)
        controller.clearError()
        XCTAssertNil(controller.errorMessage)
    }

    func testPausedPreviewRemainsActiveUntilToggledOff() {
        let controller = ReaderSpeechController(httpService: .init(transport: FailingStreamTransport()))
        defer { controller.stop() }
        let engine = HttpTTS(name: "测试", url: "https://tts.example/audio")
        controller.toggleHTTP(engine: engine, text: "朗读")
        controller.togglePlaybackPause()
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertTrue(controller.isPaused)
        XCTAssertTrue(controller.hasActivePlayback)

        controller.toggleHTTP(engine: engine, text: "朗读")
        XCTAssertFalse(controller.hasActivePlayback)
    }

    func testOfflineSynthesizerFallsBackAcrossMirrorsHandles200And206ResumeAndReportsProgress() async throws {
        let tokenData = Data("token-content".utf8)
        let modelData = Data((0..<4096).map { UInt8($0 & 0xff) })
        let files: [OfflineSpeechSynthesizer.ModelFile] = [
            .init(path: "tokens.txt", bytes: Int64(tokenData.count), checksum: sha256(tokenData)),
            .init(path: "dict/model.bin", bytes: Int64(modelData.count), checksum: sha256(modelData))
        ]
        let state = MockMeloServerState(tokenData: tokenData, modelData: modelData)
        MockMeloURLProtocol.state = state
        defer { MockMeloURLProtocol.state = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockMeloURLProtocol.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("melo-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let synthesizer = OfflineSpeechSynthesizer(
            directory: root.appendingPathComponent("model", isDirectory: true),
            mirrors: [
                URL(string: "https://broken.mirror.test/repo/")!,
                URL(string: "https://healthy.mirror.test/repo/")!
            ],
            files: files,
            sessionConfiguration: config
        )

        var observedStates: [OfflineSpeechSynthesizer.InstallationState] = []
        let observer = Task {
            for await item in await synthesizer.installationUpdates() {
                observedStates.append(item)
                if item == .installed { break }
            }
        }
        defer { observer.cancel() }

        try await synthesizer.install()
        _ = await observer.value

        let installed = await synthesizer.isInstalled
        XCTAssertTrue(installed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("model/dict/model.bin")), modelData)
        XCTAssertTrue(observedStates.contains { if case .downloading(let bytes) = $0 { return bytes > 0 }; return false })
        XCTAssertEqual(observedStates.last, .installed)
        XCTAssertTrue(state.sawRangeRequest)
    }

    func testOfflineSynthesizerAccepts200FullResponseWhenProxyIgnoresRangeHeader() async throws {
        let modelData = Data((0..<4096).map { UInt8(($0 * 7) & 0xff) })
        let files: [OfflineSpeechSynthesizer.ModelFile] = [
            .init(path: "model.bin", bytes: Int64(modelData.count), checksum: sha256(modelData))
        ]
        let state = MockMeloServerState(tokenData: Data(), modelData: modelData, ignoreRangeWith200: true)
        MockMeloURLProtocol.state = state
        defer { MockMeloURLProtocol.state = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockMeloURLProtocol.self]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("melo-200-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let synthesizer = OfflineSpeechSynthesizer(
            directory: root.appendingPathComponent("model", isDirectory: true),
            mirrors: [URL(string: "https://healthy.mirror.test/repo/")!],
            files: files,
            sessionConfiguration: config
        )

        try await synthesizer.install()
        let installed = await synthesizer.isInstalled
        XCTAssertTrue(installed)
        XCTAssertTrue(state.sawRangeRequest)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("model/model.bin")), modelData)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class MockMeloServerState: @unchecked Sendable {
    private let lock = NSLock()
    let tokenData: Data
    let modelData: Data
    let ignoreRangeWith200: Bool
    private var modelAttempts = 0
    private(set) var sawRangeRequest = false

    init(tokenData: Data, modelData: Data, ignoreRangeWith200: Bool = false) {
        self.tokenData = tokenData
        self.modelData = modelData
        self.ignoreRangeWith200 = ignoreRangeWith200
    }

    func nextModelAttempt(hasRange: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if hasRange { sawRangeRequest = true }
        modelAttempts += 1
        return modelAttempts
    }
}

private final class MockMeloURLProtocol: URLProtocol, @unchecked Sendable {
    private final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: MockMeloServerState?
        var current: MockMeloServerState? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); defer { lock.unlock() }; value = newValue }
        }
    }
    private static let stateBox = StateBox()
    static var state: MockMeloServerState? {
        get { stateBox.current }
        set { stateBox.current = newValue }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let state = Self.state, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.host == "broken.mirror.test" {
            let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.lastPathComponent == "tokens.txt" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: state.tokenData)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.lastPathComponent == "model.bin" {
            let range = request.value(forHTTPHeaderField: "Range")
            let attempt = state.nextModelAttempt(hasRange: range != nil)
            if attempt == 1 {
                // Simulate a real mid-stream connection drop after the first chunk arrives.
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard let self else { return }
                    self.client?.urlProtocol(self, didLoad: state.modelData.prefix(2048))
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                        guard let self else { return }
                        self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }
                }
                return
            }
            if attempt == 2, let range, range == "bytes=2048-", !state.ignoreRangeWith200 {
                let headers = ["Content-Range": "bytes 2048-\(state.modelData.count - 1)/\(state.modelData.count)"]
                let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: state.modelData.dropFirst(2048))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: state.modelData)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct FailingStreamTransport: StreamingHTTPTransport {
    func data(for request: URLRequest) async throws -> HTTPResponse {
        XCTFail("Expected incremental audio")
        throw URLError(.unsupportedURL)
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        .init(
            statusCode: 200,
            headers: ["Content-Type": "audio/mpeg"],
            finalURL: try XCTUnwrap(request.url),
            expectedContentLength: 4096,
            chunks: AsyncThrowingStream { $0.finish(throwing: URLError(.networkConnectionLost)) }
        )
    }
}
