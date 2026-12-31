import CryptoKit
import Foundation
import Testing
@testable import LegadoCore

struct HttpTTSSegmentTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let engine = HttpTTS(id: 3101, name: "语音", url: #"https://tts.example/segment,{"retry":8}"#)

    private func service(_ transport: SegmentTransport) -> HttpTTSService {
        HttpTTSService(networkPolicy: .init(), transport: transport, cache: .init(directory: directory))
    }

    @Test(arguments: ["@js:({'X-Speaker': speakVoice})", "<js>({'X-Speaker': speakVoice})</js>"])
    func voiceReachesHeaderAndBodyAndUsesItsOwnCache(header: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = SegmentTransport([.init(chunks: [Data([1])]), .init(chunks: [Data([2])])])
        let service = service(transport)
        var engine = self.engine
        engine.header = header
        engine.url = #"""
        https://tts.example/segment,{"method":"POST","body":{
            "voice":{{JSON.stringify(speakVoice)}},
            "alternate":{{JSON.stringify(java.get('speakVoice'))}},
            "text":{{JSON.stringify(speakText)}}
        }}
        """#
        let text = "来吧，\"一起走\"。"
        let first = try await service.audio(engine: engine, text: text, speechRate: 10, voice: "A")
        #expect(first.data == Data([1]))
        let cached = try await service.audioStream(engine: engine, text: text, speechRate: 10, voice: "A")
        #expect(!cached.isIncremental)
        #expect(try await collect(cached) == first.data)
        let stream = try await service.audioStream(engine: engine, text: text, speechRate: 10, voice: "B")
        #expect(stream.isIncremental)
        #expect(try await collect(stream) == Data([2]))
        let second = try await service.audio(engine: engine, text: text, speechRate: 10, voice: "B")
        #expect(second.data == Data([2]))

        let requests = await transport.requests
        #expect(requests.count == 2)
        for (request, voice) in zip(requests, ["A", "B"]) {
            #expect(request.value(forHTTPHeaderField: "X-Speaker") == voice)
            let body = try JSONValue.decode(data: #require(request.httpBody))
            #expect(body["voice"] == .string(voice))
            #expect(body["alternate"] == .string(voice))
            #expect(body["text"] == .string(text))
        }
    }

    @Test func defaultVoiceRetainsPreviousCacheKey() async throws {
        struct PreviousKey: Encodable {
            let engine: HttpTTS
            let text: String
            let speechRate: Int
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bytes = try encoder.encode(PreviousKey(engine: engine, text: "你好", speechRate: 8))
        let key = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        await HttpTTSAudioCache(directory: directory).store(Data([8]), for: key)
        let transport = SegmentTransport([.init(chunks: [Data([9])])])
        let service = service(transport)
        let previous = try await service.audio(engine: engine, text: " 你好 ", speechRate: 8)
        let other = try await service.audio(engine: engine, text: "你好", speechRate: 8, voice: "other")
        #expect(previous.data == Data([8]))
        #expect(other.data == Data([9]))
        #expect(await transport.requests.count == 1)
    }

    @Test func incompleteAudioIsNeverCachedOrRepeatedBehindTheCaller() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = SegmentTransport([
            .init(chunks: [Data([1])], length: 2),
            .init(chunks: [Data([1])], length: 1, headers: ["Content-Range": "bytes 0-0/2"], status: 206),
            .init(chunks: [Data()]),
            .init(chunks: [Data([1])], error: URLError(.timedOut)),
            .init(chunks: [Data([1])], error: URLError(.cancelled)),
            .init(chunks: [], length: .max),
            .init(chunks: [Data([1])], headers: ["content-length": "2"]),
            .init(chunks: [Data([1, 2])], length: 30, headers: ["Content-Encoding": "gzip"])
        ])
        let service = service(transport)
        let errors: [URLError.Code] = [
            .networkConnectionLost, .networkConnectionLost, .networkConnectionLost, .timedOut, .cancelled, .dataLengthExceedsMaximum
        ]
        for expected in errors {
            do {
                let stream = try await service.audioStream(engine: engine, text: "断流", speechRate: 10)
                _ = try await collect(stream)
                Issue.record("Expected stream failure")
            } catch let error as URLError {
                #expect(error.code == expected)
            }
        }
        do {
            _ = try await service.audio(engine: engine, text: "断流", speechRate: 10)
            Issue.record("Expected buffered length validation")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
        let complete = try await service.audioStream(engine: engine, text: "断流", speechRate: 10)
        #expect(complete.expectedContentLength == nil)
        #expect(try await collect(complete) == Data([1, 2]))
        let cached = try await service.audio(engine: engine, text: "断流", speechRate: 10)
        #expect(cached.data == Data([1, 2]))
        #expect(await transport.requests.count == errors.count + 2)
    }

    @Test func statusFailuresRequireExplicitLoginRecoveryAndKeepVoice() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let denied = SegmentTransport.Delivery(chunks: [Data("login".utf8)], status: 401)
        let transport = SegmentTransport([denied, denied, .init(chunks: [Data([3])])])
        let service = service(transport)
        var engine = self.engine
        engine.header = "@js:({'X-Speaker':speakVoice})"
        do {
            _ = try await service.audio(engine: engine, text: "登录", speechRate: 9, voice: "M")
            Issue.record("Expected HTTP failure")
        } catch HTTPClientError.statusResponse(let response) {
            #expect(response.statusCode == 401)
        }
        #expect(await transport.requests.count == 1)
        engine.loginCheckJs = "if (speakVoice === 'M' && result.code() === 401) java.initUrl()"
        let stream = try await service.audioStream(engine: engine, text: "登录", speechRate: 9, voice: "M")
        #expect(!stream.isIncremental)
        #expect(try await collect(stream) == Data([3]))
        let requests = await transport.requests
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Speaker") == "M" })
    }

    @Test func concurrentRequestsForSameSegmentCoalesceAndSurviveSingleCallerCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = DelayedCoalescingTransport(payload: Data([0x49, 0x44, 0x33, 0x01]))
        let service = HttpTTSService(networkPolicy: .init(), transport: transport, cache: .init(directory: directory))
        let engine = HttpTTS(id: 3102, name: "合并", url: "https://tts.example/coalesce?speed={{speakSpeed}}")

        let first = Task { try await service.audio(engine: engine, text: "并发合并测试", speechRate: 15) }
        await transport.waitUntilStarted()
        let second = Task {
            let stream = try await service.audioStream(engine: engine, text: "并发合并测试", speechRate: 15)
            #expect(!stream.isIncremental)
            return try await collect(stream)
        }
        while try await service.inflightWaiterCount(engine: engine, text: "并发合并测试", speechRate: 15) < 2 {
            await Task.yield()
        }
        first.cancel()
        await transport.releaseAll()

        let surviving = try await second.value
        #expect(surviving == Data([0x49, 0x44, 0x33, 0x01]))
        #expect(await transport.requestCount == 1)
        do {
            _ = try await first.value
            Issue.record("Expected cancelled caller to throw CancellationError")
        } catch is CancellationError {
            // Expected for the cancelled caller.
        }

        let cancelledStream = Task { try await service.audioStream(engine: engine, text: "回退并发测试", speechRate: 15) }
        await transport.waitUntilStarted()
        cancelledStream.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledStream.value
        }

        let nextStream = Task {
            let stream = try await service.audioStream(engine: engine, text: "回退并发测试", speechRate: 15)
            #expect(!stream.isIncremental)
            return try await collect(stream)
        }
        await transport.waitUntilStarted()
        let nextAudio = Task { try await service.audio(engine: engine, text: "回退并发测试", speechRate: 15).data }
        while try await service.inflightWaiterCount(engine: engine, text: "回退并发测试", speechRate: 15) < 2 {
            await Task.yield()
        }
        await transport.releaseAll()

        #expect(try await nextStream.value == Data([0x49, 0x44, 0x33, 0x01]))
        #expect(try await nextAudio.value == Data([0x49, 0x44, 0x33, 0x01]))
        #expect(await transport.requestCount == 3)
    }

    private func collect(_ stream: HttpTTSAudioStream) async throws -> Data {
        var result = Data()
        for try await chunk in stream.chunks { result.append(chunk) }
        return result
    }
}

private actor SegmentTransport: StreamingHTTPTransport {
    struct Delivery: Sendable {
        var chunks: [Data]
        var length: Int64?
        var headers: [String: String] = ["Content-Type": "audio/mpeg"]
        var status = 200
        var error: URLError?
    }

    private var queue: [Delivery]
    private(set) var requests: [URLRequest] = []

    init(_ queue: [Delivery]) { self.queue = queue }

    private func next(_ request: URLRequest) throws -> Delivery {
        requests.append(request)
        guard !queue.isEmpty else { throw URLError(.badServerResponse) }
        return queue.removeFirst()
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let value = try next(request)
        if let error = value.error { throw error }
        return .init(data: value.chunks.reduce(Data(), +), statusCode: value.status,
                     headers: value.headers, finalURL: try #require(request.url))
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        let value = try next(request)
        return .init(statusCode: value.status, headers: value.headers, finalURL: try #require(request.url),
                     expectedContentLength: value.length, chunks: AsyncThrowingStream { continuation in
                         for chunk in value.chunks { continuation.yield(chunk) }
                         continuation.finish(throwing: value.error)
                     })
    }
}

private actor DelayedCoalescingTransport: HTTPTransport {
    private let payload: Data
    private(set) var requestCount = 0
    private let started = AsyncStream<Void>.makeStream()
    private var gates: [AsyncStream<Void>.Continuation] = []

    init(payload: Data) { self.payload = payload }

    func waitUntilStarted() async {
        for await _ in started.stream { break }
    }

    func releaseAll() {
        gates.forEach { $0.finish() }
        gates.removeAll()
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        requestCount += 1
        let gate = AsyncStream<Void>.makeStream()
        gates.append(gate.continuation)
        started.continuation.yield(())
        for await _ in gate.stream { break }
        try Task.checkCancellation()
        return .init(data: payload, statusCode: 200, headers: ["Content-Type": "audio/mpeg"],
                     finalURL: try #require(request.url))
    }
}
