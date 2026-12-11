import Combine
import CryptoKit
import UniformTypeIdentifiers
import XCTest
@testable import Legado

@MainActor
final class ReaderSpeechControllerTests: XCTestCase {
    func testEdgeVoiceCatalogHasDistinctPickerLabelsAndUsesTheReadAloudLocales() {
        let catalog = [
            ("zh-CN-XiaoxiaoNeural", "zh-CN", "晓晓（普通话女声）"),
            ("zh-CN-YunxiNeural", "zh-CN", "云希（普通话男声）"),
            ("zh-CN-YunyangNeural", "zh-CN", "云扬（普通话男声）"),
            ("zh-CN-XiaoyiNeural", "zh-CN", "晓伊（普通话女声）"),
            ("zh-CN-YunjianNeural", "zh-CN", "云健（普通话男声）"),
            ("zh-CN-YunxiaNeural", "zh-CN", "云夏（普通话男声）"),
            ("zh-CN-liaoning-XiaobeiNeural", "zh-CN-liaoning", "晓北（东北话女声）"),
            ("zh-CN-shaanxi-XiaoniNeural", "zh-CN-shaanxi", "晓妮（陕西话女声）"),
            ("zh-HK-HiuMaanNeural", "zh-HK", "晓曼（粤语女声）"),
            ("zh-HK-HiuGaaiNeural", "zh-HK", "晓佳（粤语女声）"),
            ("zh-HK-WanLungNeural", "zh-HK", "云龙（粤语男声）"),
            ("zh-TW-HsiaoChenNeural", "zh-TW", "晓臻（台湾国语女声）"),
            ("zh-TW-HsiaoYuNeural", "zh-TW", "晓雨（台湾国语女声）"),
            ("zh-TW-YunJheNeural", "zh-TW", "云哲（台湾国语男声）")
        ]
        XCTAssertEqual(EdgeSpeechVoice(rawValue: "zh-CN-XiaoxiaoNeural"), .xiaoxiao)
        XCTAssertEqual(EdgeSpeechVoice(rawValue: "zh-CN-YunxiNeural"), .yunxi)
        let voices = EdgeSpeechVoice.allCases
        XCTAssertEqual(Set(voices.map(\.id)), Set(catalog.map { $0.0 }))
        XCTAssertEqual(Set(voices.map(\.id)).count, voices.count)
        XCTAssertEqual(Set(voices.map(\.name)).count, voices.count)
        for (shortName, locale, label) in catalog {
            let voice = EdgeSpeechVoice(rawValue: shortName)
            XCTAssertEqual(voice?.locale, locale, shortName)
            XCTAssertEqual(voice?.name, label, shortName)
        }
    }

    func testEdgeSSMLUsesSelectedShortNameAndLocaleAndEscapesReaderText() {
        let examples: [(EdgeSpeechVoice, String, Int, String)] = [
            (.yunyang, "zh-CN", 10, "+10%"),
            (.hiuMaan, "zh-HK", -20, "-20%"),
            (.hsiaoChen, "zh-TW", 0, "+0%"),
            (.xiaoni, "zh-CN-shaanxi", 0, "+0%"),
            (.xiaobei, "zh-CN-liaoning", 0, "+0%")
        ]
        for (voice, locale, rate, speed) in examples {
            let messages = EdgeSpeechSynthesizer.ssmlParts(text: "云扬 & <朗读>\u{01}", voice: voice, rate: rate)
            XCTAssertEqual(messages, [
                "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='\(locale)'>" +
                "<voice name='\(voice.rawValue)'><prosody pitch='+0Hz' rate='\(speed)' volume='+0%'>" +
                "云扬 &amp; &lt;朗读&gt;</prosody></voice></speak>"
            ])
        }
    }

    func testImportsPickedTextFileAndMergesOnlyActiveEnginesByID() async throws {
        XCTAssertEqual(HttpTTSLibraryModel.importContentTypes, [.item])
        for type in [UTType.json, .text, .plainText, .data] {
            XCTAssertTrue(HttpTTSLibraryModel.importContentTypes.contains { type.conforms(to: $0) })
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try LegadoDatabase(url: directory.appendingPathComponent("reader.sqlite"))
        let existing = HttpTTS(id: 7, name: "保留", url: "https://tts.example/keep")
        try await db.replaceHttpTTS([
            existing, HttpTTS(id: 8, name: "旧名称", url: "old"),
            HttpTTS(id: 11, name: "Next 引擎", url: "old")
        ])
        let model = HttpTTSLibraryModel { db }
        let file = directory.appendingPathComponent("聊天附件.txt")
        let json = #"""
        [
            {"id":"8","name":"更新","url":"https://tts.example/update","concurrentRate":4,"header":{"Voice":"云扬"}},
            {"id":"1768175007437","name":"已改名的旧引擎","url":"old"},
            {"id":10,"name":"Ｎｅｘｔ 引擎 - 长按切换音色","url":"old"},
            {"id":9,"name":"新声音","url":"https://tts.example/new","enabledCookieJar":"1","lastUpdateTime":"123"}
        ]
        """#
        try Data(("\u{FEFF}\r\n" + json + "\t ").utf8).write(to: file)
        await model.importFile(SecurityScopedImportURL(url: file))
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(Set(model.engines.map(\.id)), [7, 8, 9])
        XCTAssertEqual(model.engines.first { $0.id == 7 }, existing)
        let updated = try XCTUnwrap(model.engines.first { $0.id == 8 })
        XCTAssertEqual(updated.name, "更新")
        XCTAssertEqual(updated.concurrentRate, "4")
        let header = try XCTUnwrap(updated.header)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(header.utf8)), ["Voice": "云扬"])
        let added = try XCTUnwrap(model.engines.first { $0.id == 9 })
        XCTAssertEqual(added.enabledCookieJar, true)
        XCTAssertEqual(added.lastUpdateTime, 123)
        let stored = try await db.loadHttpTTS()
        XCTAssertEqual(Set(stored), Set(model.engines))
    }

    func testImportReportsDirectoriesAndUnreadableFilesInChinese() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = HttpTTSLibraryModel {
            XCTFail("A file read failure must occur before opening the database")
            throw CocoaError(.fileReadUnknown)
        }
        await model.importFile(SecurityScopedImportURL(url: URL(fileURLWithPath: directory.path, isDirectory: false)))
        XCTAssertEqual(model.errorMessage, "所选项目是文件夹，请选择朗读引擎 JSON 文件。")
        await model.importFile(SecurityScopedImportURL(url: directory.appendingPathComponent("不存在.json")))
        XCTAssertTrue(model.errorMessage?.contains("无法读取朗读引擎文件“不存在.json”") == true)
    }

    func testInvalidEmptyAndRetiredImportsPreserveExistingEngines() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try LegadoDatabase(url: directory.appendingPathComponent("reader.sqlite"))
        let model = HttpTTSLibraryModel { db }
        let valid = Data(#"{"id":"1","name":"保留","url":"https://tts.example","lastUpdateTime":123}"#.utf8)
        await model.importData(valid)
        let original = model.engines
        XCTAssertEqual(original.map(\.name), ["保留"])
        let failures = [
            ("  \n", "朗读引擎 JSON 为空"), ("[]", "朗读引擎 JSON 为空"), ("{", "无法解析朗读引擎 JSON"),
            (#"[{"id":2,"name":"新增","url":"ok"},{"name":"缺地址"}]"#, "第 2 个朗读引擎缺少"),
            (#"{"id":"1768175007437"}"#, "Next 引擎已停用")
        ]
        for (json, message) in failures {
            await model.importData(Data(json.utf8))
            XCTAssertTrue(model.errorMessage?.contains(message) == true, json)
            XCTAssertEqual(model.engines, original)
            let stored = try await db.loadHttpTTS()
            XCTAssertEqual(stored, original)
        }
        await model.importData(valid)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.engines, original)
    }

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
