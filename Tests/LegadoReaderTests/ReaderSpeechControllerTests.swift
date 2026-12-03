import Combine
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
