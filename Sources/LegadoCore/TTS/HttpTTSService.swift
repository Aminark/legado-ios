import Foundation
import CryptoKit

public enum HttpTTSServiceError: Error, LocalizedError, Sendable {
    case emptyText
    case invalidContentType(expected: String, actual: String, body: String)
    case textResponse(contentType: String, body: String)

    public var errorDescription: String? {
        switch self {
        case .emptyText:
            "朗读文本为空"
        case .invalidContentType(let expected, let actual, let body):
            "TTS 返回类型不匹配（期望 \(expected)，实际 \(actual)）：\(body)"
        case .textResponse(_, let body):
            body
        }
    }
}

public struct HttpTTSAudio: Sendable {
    public var data: Data
    public var contentType: String?
    public var finalURL: URL

    public init(data: Data, contentType: String?, finalURL: URL) {
        self.data = data
        self.contentType = contentType
        self.finalURL = finalURL
    }
}

public struct HttpTTSAudioStream: Sendable {
    public var contentType: String?
    public var finalURL: URL
    public var expectedContentLength: Int64?
    public var chunks: AsyncThrowingStream<Data, Error>
    public var isIncremental: Bool

    public init(
        contentType: String?,
        finalURL: URL,
        expectedContentLength: Int64?,
        chunks: AsyncThrowingStream<Data, Error>,
        isIncremental: Bool
    ) {
        self.contentType = contentType
        self.finalURL = finalURL
        self.expectedContentLength = expectedContentLength
        self.chunks = chunks
        self.isIncremental = isIncremental
    }
}

public actor HttpTTSAudioCache {
    public static let shared = HttpTTSAudioCache()
    private let directory: URL
    private let maximumBytes: Int64

    public init(directory: URL? = nil, maximumBytes: Int64 = 128 * 1_024 * 1_024) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/httpTTS_cache", isDirectory: true)
        self.maximumBytes = maximumBytes
    }

    public func data(for key: String) -> Data? {
        let url = directory.appendingPathComponent(key + ".audio")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    public func store(_ data: Data, for key: String) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(key + ".audio"), options: .atomic)
            trimIfNeeded()
        } catch { }
    }

    public func clear() { try? FileManager.default.removeItem(at: directory) }

    private func trimIfNeeded() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(URL, Int64, Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        guard total > maximumBytes else { return }
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > maximumBytes {
            try? FileManager.default.removeItem(at: entry.0)
            total -= entry.1
        }
    }
}

public actor HttpTTSService {
    private let urlBuilder: LegadoURLBuilder
    private let networkPolicy: SourceNetworkPolicy
    private let transport: any HTTPTransport
    private let cache: HttpTTSAudioCache
    private var inflight: [String: (id: UUID, task: Task<HttpTTSAudio, Error>, waiters: Set<UUID>)] = [:]

    public init(
        urlBuilder: LegadoURLBuilder = .init(),
        networkPolicy: SourceNetworkPolicy = .shared,
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        cache: HttpTTSAudioCache = .shared
    ) {
        self.urlBuilder = urlBuilder
        self.networkPolicy = networkPolicy
        self.transport = transport
        self.cache = cache
    }

    private static let timeout: TimeInterval = 30
    private static let maximumSegmentBytes = 32 * 1_024 * 1_024

    private struct Segment: Encodable, Sendable {
        let engine: HttpTTS
        let text: String
        let speechRate: Int
        // Omit optional keys when unused to retain existing on-disk cache entries.
        let voice: String?
        let loginInfo: String?
        let loginRevision: UInt64?

        init(engine: HttpTTS, text: String, speechRate: Int, voice: String) throws {
            try Task.checkCancellation()
            self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !self.text.isEmpty else { throw HttpTTSServiceError.emptyText }
            self.engine = engine
            self.speechRate = speechRate
            self.voice = voice.isEmpty ? nil : voice
            let storedLoginInfo = BookSourceRuntimeStore.shared.get(sourceID: engine.sourceKey, key: "loginInfo")
            self.loginInfo = storedLoginInfo.isEmpty ? nil : storedLoginInfo
            let rev = BookSourceRuntimeStore.shared.loginRevision(for: engine.sourceKey)
            self.loginRevision = rev == 0 ? nil : rev
        }

        var variables: [String: String] {
            ["speakText": text, "speakSpeed": String(speechRate), "speakVoice": voice ?? ""]
        }

        func cacheKey() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }

    private func prepare(_ segment: Segment) async throws -> PreparedRequest {
        try Task.checkCancellation()
        let source = segment.engine.bookSourceAdapter
        let builder = self.urlBuilder
        let cancellation = RuleExecutionCancellation()
        return try await withTaskCancellationHandler {
            try await RuleExecutionWorker.run {
                var context = URLTemplateContext(key: segment.text, variables: segment.variables, source: source)
                context.cancellation = cancellation
                context.requestTimeout = Self.timeout
                context.maximumResponseBytes = Self.maximumSegmentBytes
                let headers = try BookSourceHeaderResolver().resolve(
                    source, cancellation: cancellation, requestTimeout: Self.timeout, maximumResponseBytes: Self.maximumSegmentBytes,
                    variables: segment.variables
                )
                var prepared = try builder.prepare(segment.engine.url, context: context, defaultHeaders: headers)
                // Retrying a synthesis request can bill twice. The playback session
                // decides whether the current segment is still needed after an outage.
                prepared.retry = 0
                prepared.maximumResponseBytes = Self.maximumSegmentBytes
                return prepared
            }
        } onCancel: { cancellation.cancel() }
    }

    public func audio(engine: HttpTTS, text: String, speechRate: Int, voice: String = "") async throws -> HttpTTSAudio {
        let segment = try Segment(engine: engine, text: text, speechRate: speechRate, voice: voice)
        return try await coalescedLoad(segment: segment, key: try segment.cacheKey())
    }

    func inflightWaiterCount(engine: HttpTTS, text: String, speechRate: Int, voice: String = "") throws -> Int {
        inflight[try Segment(engine: engine, text: text, speechRate: speechRate, voice: voice).cacheKey()]?.waiters.count ?? 0
    }

    private func coalescedLoad(
        segment: Segment,
        key: String,
        prepared: PreparedRequest? = nil
    ) async throws -> HttpTTSAudio {
        try Task.checkCancellation()
        let waiter = UUID()
        let entryID: UUID
        let task: Task<HttpTTSAudio, Error>
        if var existing = inflight[key] {
            existing.waiters.insert(waiter)
            inflight[key] = existing
            entryID = existing.id
            task = existing.task
        } else {
            let id = UUID()
            let created = Task {
                defer { if self.inflight[key]?.id == id { self.inflight[key] = nil } }
                if let data = await self.cache.data(for: key) {
                    try Task.checkCancellation()
                    return HttpTTSAudio(data: data, contentType: segment.engine.contentType, finalURL: self.cacheURL(engine: segment.engine))
                }
                let request = if let prepared { prepared } else { try await self.prepare(segment) }
                return try await self.load(segment, request: request, key: key)
            }
            inflight[key] = (id, created, [waiter])
            entryID = id
            task = created
        }
        return try await withTaskCancellationHandler {
            defer { removeWaiter(waiter, for: key, id: entryID, cancelIfEmpty: false) }
            let value = try await task.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            Task { await self.removeWaiter(waiter, for: key, id: entryID, cancelIfEmpty: true) }
        }
    }

    private func removeWaiter(_ waiter: UUID, for key: String, id: UUID, cancelIfEmpty: Bool) {
        guard var entry = inflight[key], entry.id == id else { return }
        entry.waiters.remove(waiter)
        if entry.waiters.isEmpty {
            inflight[key] = nil
            if cancelIfEmpty { entry.task.cancel() }
        } else {
            inflight[key] = entry
        }
    }

    private func load(_ segment: Segment, request: PreparedRequest, key: String) async throws -> HttpTTSAudio {
        let engine = segment.engine
        let source = engine.bookSourceAdapter
        var prepared = request
        var response: HTTPResponse
        do {
            response = try await networkPolicy.execute(prepared, source: source, transport: transport, timeout: Self.timeout)
        } catch HTTPClientError.statusResponse(let failed) {
            response = failed
        }
        try Task.checkCancellation()
        // A login script may request one fresh synthesis after refreshing the
        // engine's headers. Never run it again on the replacement response.
        if try await evaluateLoginCheckIfNeeded(segment: segment, response: response) {
            prepared = try await prepare(segment)
            response = try await networkPolicy.execute(prepared, source: source, transport: transport, timeout: Self.timeout)
        } else if !(200...299).contains(response.statusCode) {
            throw HTTPClientError.statusResponse(response)
        }
        try Task.checkCancellation()
        let contentType = Self.contentType(from: response.headers)
        try validateContentType(engine: engine, contentType: contentType, response: response)
        let transformed = prepared.useWebView || prepared.bodyJavaScript != nil || prepared.responseType != nil
        let expected = transformed ? nil : try Self.decodedLength(response.statusCode, headers: response.headers)
        try Self.validateLength(response.data.count, expected: expected, finished: true)
        await cache.store(response.data, for: key)
        return .init(data: response.data, contentType: contentType, finalURL: response.finalURL)
    }

    public func audioStream(engine: HttpTTS, text: String, speechRate: Int, voice: String = "") async throws -> HttpTTSAudioStream {
        let segment = try Segment(engine: engine, text: text, speechRate: speechRate, voice: voice)
        let cacheKey = try segment.cacheKey()
        if inflight[cacheKey] != nil {
            let value = try await coalescedLoad(segment: segment, key: cacheKey)
            return Self.bufferedStream(data: value.data, contentType: value.contentType, finalURL: value.finalURL)
        }
        if let data = await cache.data(for: cacheKey) {
            try Task.checkCancellation()
            return Self.bufferedStream(data: data, contentType: engine.contentType, finalURL: cacheURL(engine: engine))
        }
        let requiresLogin = engine.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard inflight[cacheKey] == nil, !requiresLogin,
              let streamingTransport = transport as? any StreamingHTTPTransport else {
            let value = try await coalescedLoad(segment: segment, key: cacheKey)
            return Self.bufferedStream(data: value.data, contentType: value.contentType, finalURL: value.finalURL)
        }
        let request = try await prepare(segment)
        if let data = await cache.data(for: cacheKey) {
            try Task.checkCancellation()
            return Self.bufferedStream(data: data, contentType: engine.contentType, finalURL: cacheURL(engine: engine))
        }
        guard inflight[cacheKey] == nil,
              request.url.scheme?.lowercased() != "data", !request.useWebView,
              request.bodyJavaScript == nil, request.responseType == nil, request.proxy == nil else {
            let value = try await coalescedLoad(segment: segment, key: cacheKey, prepared: request)
            return Self.bufferedStream(data: value.data, contentType: value.contentType, finalURL: value.finalURL)
        }
        let response = try await networkPolicy.executeStream(
            request, source: engine.bookSourceAdapter, transport: streamingTransport, timeout: Self.timeout
        )
        try Task.checkCancellation()
        guard (200...299).contains(response.statusCode) else { throw HTTPClientError.statusCode(response.statusCode) }
        let contentType = Self.contentType(from: response.headers)
        try validateContentType(engine: engine, contentType: contentType)
        let expected = try Self.decodedLength(response.statusCode, headers: response.headers, fallback: response.expectedContentLength)
        try Self.validateLength(0, expected: expected, finished: false)
        let upstream = response.chunks
        let cache = self.cache
        let cachedChunks = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                var complete = Data()
                if let expected { complete.reserveCapacity(min(Int(expected), 128 * 1_024)) }
                do {
                    for try await chunk in upstream {
                        try Task.checkCancellation()
                        guard !chunk.isEmpty else { continue }
                        try Self.validateLength(complete.count + chunk.count, expected: expected, finished: false)
                        complete.append(chunk)
                        if case .terminated = continuation.yield(chunk) { return }
                    }
                    // A cancelled AsyncThrowingStream can end with nil, just like
                    // a successful EOF. Never promote partial audio to the cache.
                    try Task.checkCancellation()
                    try Self.validateLength(complete.count, expected: expected, finished: true)
                    await cache.store(complete, for: cacheKey)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return .init(contentType: contentType, finalURL: response.finalURL, expectedContentLength: expected,
                     chunks: cachedChunks, isIncremental: true)
    }

    private static func decodedLength(_ status: Int, headers: [String: String], fallback: Int64? = nil) throws -> Int64? {
        func field(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?
                .value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var length = field("Content-Length").flatMap(Int64.init) ?? fallback
        // A range response can satisfy its own Content-Length while still
        // missing the beginning or end of the requested clip.
        if status == 206 {
            let range = field("Content-Range")?.lowercased().split(separator: "/")
            guard let range, range.count == 2, let size = Int64(range[1]), size > 0,
                  range[0] == "bytes 0-\(size - 1)" else { throw URLError(.networkConnectionLost) }
            length = size
        }
        // URLSession decompresses response bodies. Content-Length in that case
        // measures the wire representation and cannot be compared to the audio.
        if let encoding = field("Content-Encoding"), !encoding.isEmpty, encoding.lowercased() != "identity" {
            return nil
        }
        guard let length, length >= 0 else { return nil }
        return length
    }

    private static func validateLength(_ count: Int, expected: Int64?, finished: Bool) throws {
        guard count <= maximumSegmentBytes, (expected ?? 0) <= Int64(maximumSegmentBytes) else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        if let expected, Int64(count) > expected { throw URLError(.cannotDecodeContentData) }
        if finished, count == 0 || Int64(count) < (expected ?? 0) {
            throw URLError(.networkConnectionLost)
        }
    }

    private static func bufferedStream(data: Data, contentType: String?, finalURL: URL) -> HttpTTSAudioStream {
        .init(
            contentType: contentType,
            finalURL: finalURL,
            expectedContentLength: Int64(data.count),
            chunks: AsyncThrowingStream { continuation in
                continuation.yield(data)
                continuation.finish()
            },
            isIncremental: false
        )
    }

    private static func contentType(from headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?
            .value.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cacheURL(engine: HttpTTS) -> URL {
        URL(string: engine.url.components(separatedBy: ",").first ?? "")
            ?? URL(fileURLWithPath: "/httpTTS-cache")
    }

    private func evaluateLoginCheckIfNeeded(segment: Segment, response: HTTPResponse) async throws -> Bool {
        guard let script = segment.engine.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty else { return false }
        let cancellation = RuleExecutionCancellation()
        return try await withTaskCancellationHandler {
            try await RuleExecutionWorker.run {
                try Self.evaluateLoginCheckSynchronously(segment: segment, response: response, script: script, cancellation: cancellation)
            }
        } onCancel: { cancellation.cancel() }
    }

    private nonisolated static func evaluateLoginCheckSynchronously(
        segment: Segment,
        response: HTTPResponse,
        script: String,
        cancellation: RuleExecutionCancellation
    ) throws -> Bool {
        try cancellation.check()
        let headers = response.headers.mapValues(JSONValue.string)
        let input = JSONValue.object([
            "code": .number(Double(response.statusCode)),
            "body": .string(response.decodedText),
            "headers": .object(headers),
            "url": .string(response.finalURL.absoluteString)
        ])
        let wrapped = """
            (function () {
              var raw = result;
              var rebuildRequest = false;
              function header(name) {
                var wanted = String(name).toLowerCase();
                for (var key in raw.headers) if (key.toLowerCase() === wanted) return raw.headers[key];
                return null;
              }
              result = {
                code: function () { return raw.code; },
                statusCode: function () { return raw.code; },
                body: function () { return { string: function () { return raw.body; } }; },
                header: header,
                headers: function () { return { get: header }; },
                url: function () { return { toString: function () { return raw.url; } }; }
              };
              java.getHeaderMap = function () {
                return { putAll: function () {}, put: function () {} };
              };
              java.getResponse = function () { rebuildRequest = true; return result; };
              java.initUrl = function () { rebuildRequest = true; return result; };
              java.ruleUrl = raw.url;
              (function () {
                \(script)
              })();
              return { rebuildRequest: rebuildRequest };
            })()
            """
        var context = RuleExecutionContext(
            variables: segment.variables,
            baseURL: response.finalURL.absoluteString,
            source: segment.engine.bookSourceAdapter
        )
        context.cancellation = cancellation
        context.requestTimeout = Self.timeout
        context.maximumResponseBytes = Self.maximumSegmentBytes
        let result = try JavaScriptRuleEvaluator().evaluate(script: wrapped, result: input, executionContext: context)
        if case .object(let object) = result.value,
           case .bool(let requested)? = object["rebuildRequest"] {
            return requested
        }
        return false
    }

    private func validateContentType(engine: HttpTTS, contentType: String?, response: HTTPResponse? = nil) throws {
        guard let contentType, !contentType.isEmpty else { return }
        let mime = contentType.lowercased()
        if mime == "application/json" || mime.hasSuffix("+json") || mime.hasPrefix("text/") {
            throw HttpTTSServiceError.textResponse(contentType: contentType, body: response?.decodedText ?? "TTS 返回了文本响应")
        }
        guard let expected = engine.contentType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else { return }
        let expression = try NSRegularExpression(pattern: expected)
        let range = NSRange(contentType.startIndex..., in: contentType)
        guard expression.firstMatch(in: contentType, range: range) != nil else {
            throw HttpTTSServiceError.invalidContentType(
                expected: expected,
                actual: contentType,
                body: response?.decodedText ?? ""
            )
        }
    }
}

public extension HttpTTS {
    var sourceKey: String { "httpTts:\(id)" }

    var bookSourceAdapter: BookSource {
        var source = BookSource(bookSourceUrl: sourceKey, bookSourceName: name)
        source.concurrentRate = concurrentRate
        source.loginUrl = loginUrl
        source.loginUi = loginUi
        source.header = header
        source.jsLib = jsLib
        source.enabledCookieJar = enabledCookieJar
        source.loginCheckJs = loginCheckJs
        source.lastUpdateTime = lastUpdateTime
        return source
    }
}
