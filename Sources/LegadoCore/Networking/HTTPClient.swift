import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPResponse: Sendable {
    public var data: Data
    public var statusCode: Int
    public var headers: [String: String]
    public var finalURL: URL
    public var requestedCharset: String?
    public var requestVariables: [String: String]
    public var rssArticle: RssArticle?
    // A browser's final cookie state can differ from the original response headers after JS runs.
    var webViewCookies: SourceBrowserCookies?

    public init(data: Data, statusCode: Int, headers: [String: String], finalURL: URL, requestedCharset: String? = nil, requestVariables: [String: String] = [:], rssArticle: RssArticle? = nil) {
        self.data = data
        self.statusCode = statusCode
        self.headers = headers
        self.finalURL = finalURL
        self.requestedCharset = requestedCharset
        self.requestVariables = requestVariables
        self.rssArticle = rssArticle
    }

    private static let contentTypeCharsetRegex = try? NSRegularExpression(
        pattern: #"charset\s*=\s*[\"']?([^;\"'\s]+)"#,
        options: .caseInsensitive
    )

    public var decodedText: String {
        let encoding = requestedCharset.flatMap(HTTPTextDecoder.encoding(named:))
            ?? contentTypeCharset.flatMap(HTTPTextDecoder.encoding(named:))
            ?? HTTPTextDecoder.bomEncoding(data)
            ?? HTTPTextDecoder.htmlEncoding(data)
            ?? .utf8
        if let value = String(data: HTTPTextDecoder.removingBOM(data), encoding: encoding) { return value }
        if encoding != .utf8, let value = String(data: HTTPTextDecoder.removingBOM(data), encoding: .utf8) { return value }
        return String(decoding: data, as: UTF8.self)
    }

    public var decodedJSON: JSONValue? {
        Self.decodeJSON(from: decodedText)
    }

    func decodeTextAndJSON() -> (text: String, json: JSONValue?) {
        let text = decodedText
        return (text, Self.decodeJSON(from: text))
    }

    static func looksLikeJSON(_ text: String) -> Bool {
        for byte in text.utf8 {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D: continue
            case 0x7B, 0x5B, 0x22, 0x2D, 0x30...0x39, 0x74, 0x66, 0x6E: return true // { [ " - 0-9 t f n
            default: return false
            }
        }
        return false
    }

    static func decodeJSON(from text: String) -> JSONValue? {
        guard looksLikeJSON(text) else { return nil }
        return try? JSONValue.decode(data: Data(text.utf8))
    }

    private var contentTypeCharset: String? {
        guard let value = headers.first(where: { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame })?.value,
              let expression = Self.contentTypeCharsetRegex,
              let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let range = Range(match.range(at: 1), in: value) else { return nil }
        return String(value[range])
    }
}

public enum HTTPTextDecoder {
    private static let metaTagRegex = try? NSRegularExpression(pattern: #"<meta\b[^>]*>"#, options: .caseInsensitive)
    private static let metaCharsetRegex = try? NSRegularExpression(pattern: #"charset\s*=\s*["']?\s*([a-zA-Z0-9_-]+)"#, options: .caseInsensitive)

    public static func htmlEncoding(_ data: Data) -> String.Encoding? {
        let head = String(decoding: data.prefix(16_384), as: UTF8.self)
        guard let meta = metaTagRegex, let charset = metaCharsetRegex else { return nil }
        for tag in meta.matches(in: head, range: NSRange(head.startIndex..., in: head)) {
            guard let match = charset.firstMatch(in: head, range: tag.range),
                  let range = Range(match.range(at: 1), in: head),
                  let encoding = encoding(named: String(head[range])) else { continue }
            return encoding
        }
        return nil
    }

    public static func encoding(named rawValue: String) -> String.Encoding? {
        let value = rawValue.lowercased().replacingOccurrences(of: "_", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        switch value {
        case "utf-8", "utf8": return .utf8
        case "utf-16", "utf16": return .utf16
        case "utf-16le", "utf16le": return .utf16LittleEndian
        case "utf-16be", "utf16be": return .utf16BigEndian
        case "utf-32", "utf32": return .utf32
        case "utf-32le", "utf32le": return .utf32LittleEndian
        case "utf-32be", "utf32be": return .utf32BigEndian
        case "gbk", "gb2312", "gb-2312", "gb18030", "gb-18030":
            return foundationEncoding(.GB_18030_2000)
        case "big5", "big-5": return foundationEncoding(.big5)
        case "shift-jis", "shiftjis", "sjis": return .shiftJIS
        case "iso-8859-1", "latin1": return .isoLatin1
        case "windows-1252", "cp1252": return .windowsCP1252
        default: return nil
        }
    }

    private static func foundationEncoding(_ value: CFStringEncodings) -> String.Encoding {
        .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(value.rawValue)))
    }

    public static func bomEncoding(_ data: Data) -> String.Encoding? {
        let prefix = Array(data.prefix(4))
        if prefix.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        if prefix.starts(with: [0xFF, 0xFE, 0x00, 0x00]) { return .utf32LittleEndian }
        if prefix.starts(with: [0x00, 0x00, 0xFE, 0xFF]) { return .utf32BigEndian }
        if prefix.starts(with: [0xFF, 0xFE]) { return .utf16LittleEndian }
        if prefix.starts(with: [0xFE, 0xFF]) { return .utf16BigEndian }
        return nil
    }

    public static func removingBOM(_ data: Data) -> Data {
        let bytes = Array(data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return data.dropFirst(3) }
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) || bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) { return data.dropFirst(4) }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) { return data.dropFirst(2) }
        return data
    }
}

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> HTTPResponse
}

enum LegadoHTTPRequestProperty {
    static let maximumResponseBytes = "LegadoMaximumResponseBytes"
    static let defaultMaximumResponseBytes = 64 * 1_024 * 1_024
    static let sourceHandlesRedirects = "LegadoSourceHandlesRedirects"

    static func sourceHandlesRedirects(for request: URLRequest?) -> Bool {
        guard let request else { return false }
        return URLProtocol.property(forKey: sourceHandlesRedirects, in: request) as? Bool == true
    }

    static func maximumResponseBytes(for request: URLRequest) -> Int {
        if let limit = URLProtocol.property(forKey: maximumResponseBytes, in: request) as? Int, limit > 0 {
            return limit
        }
        return defaultMaximumResponseBytes
    }
}

private extension HTTPResponse {
    var redirectTarget: URL? {
        guard [301, 302, 303, 307, 308].contains(statusCode),
              let location = headers.first(where: { $0.key.caseInsensitiveCompare("Location") == .orderedSame })?.value else { return nil }
        return URL(string: location, relativeTo: finalURL)?.absoluteURL
    }

    func redirectedRequest(from request: URLRequest, to target: URL, redirectsRemaining: Int) throws -> URLRequest {
        guard redirectsRemaining > 0 else { throw URLError(.httpTooManyRedirects) }
        guard ReviewPageAddress.permitsRedirect(for: request, to: target) else { throw HTTPClientError.statusResponse(self) }
        var next = request
        next.url = target
        if statusCode == 303 || ([301, 302].contains(statusCode) && next.httpMethod == "POST") {
            next.httpMethod = "GET"
            next.httpBody = nil
            next.setValue(nil, forHTTPHeaderField: "Content-Length")
            next.setValue(nil, forHTTPHeaderField: "Content-Type")
        }
        if target.host?.lowercased() != request.url?.host?.lowercased()
            || target.scheme?.lowercased() != request.url?.scheme?.lowercased()
            || target.port != request.url?.port {
            next.setValue(nil, forHTTPHeaderField: "Authorization")
            next.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        next.setValue(nil, forHTTPHeaderField: "Host")
        return next
    }
}

enum ReviewPageAddress {
    static let redirectOriginKey = "LegadoCommentPageRedirectOrigin"

    static func normalized(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url.standardized, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        parts.fragment = nil
        return parts.url
    }

    static func sameOrigin(_ target: URL, _ base: URL) -> Bool {
        guard let target = normalized(target), let base = normalized(base) else { return false }
        return target.scheme == base.scheme && target.host == base.host && target.port == base.port
    }

    static func permitsRedirect(for request: URLRequest?, to url: URL?) -> Bool {
        guard let request, let raw = URLProtocol.property(forKey: redirectOriginKey, in: request) as? String else { return true }
        guard let base = URL(string: raw), let url else { return false }
        return sameOrigin(url, base)
    }
}

public final class LegadoUnsafeTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = LegadoUnsafeTrustDelegate()
    private let settingsStore: ApplicationSettingsStore
    private let interceptHostsRedirects: Bool

    public init(settingsStore: ApplicationSettingsStore = .shared, interceptHostsRedirects: Bool = true) {
        self.settingsStore = settingsStore
        self.interceptHostsRedirects = interceptHostsRedirects
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.resolution(for: challenge, ignoreCertificateErrors: settingsStore.settings.ignoreCertificateErrors)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard ReviewPageAddress.permitsRedirect(for: task.originalRequest, to: request.url) else {
            completionHandler(nil)
            return
        }
        let settings = settingsStore.settings
        let address = (try? settingsStore.hostsMap(for: settings))?[request.url?.host?.lowercased() ?? ""]
        completionHandler(interceptHostsRedirects && settings.proxy.isEmpty && address != nil ? nil : request)
    }

    public static func resolve(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let result = resolution(for: challenge)
        completionHandler(result.0, result.1)
    }

    static func resolution(
        for challenge: URLAuthenticationChallenge,
        ignoreCertificateErrors: Bool = ApplicationSettingsStore.shared.settings.ignoreCertificateErrors
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let disposition: URLSession.AuthChallengeDisposition
        let credential: URLCredential?
        if ignoreCertificateErrors,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            disposition = .useCredential
            credential = URLCredential(trust: trust)
        } else {
            disposition = .performDefaultHandling
            credential = nil
        }
        return (disposition, credential)
    }
}

public struct HTTPStreamResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var finalURL: URL
    public var expectedContentLength: Int64?
    public var chunks: AsyncThrowingStream<Data, Error>

    public init(
        statusCode: Int,
        headers: [String: String],
        finalURL: URL,
        expectedContentLength: Int64? = nil,
        chunks: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.finalURL = finalURL
        self.expectedContentLength = expectedContentLength
        self.chunks = chunks
    }
}

public protocol StreamingHTTPTransport: HTTPTransport {
    func stream(for request: URLRequest) async throws -> HTTPStreamResponse
}

public protocol ProxyHTTPTransport: HTTPTransport {
    func data(for request: URLRequest, proxy: String) async throws -> HTTPResponse
}

public enum HTTPClientError: Error, LocalizedError, Sendable {
    case nonHTTPResponse
    case statusCode(Int)
    case statusResponse(HTTPResponse)

    public var errorDescription: String? {
        switch self {
        case .nonHTTPResponse: "服务器没有返回 HTTP 响应"
        case .statusCode(let code): "服务器返回 HTTP \(code)"
        case .statusResponse(let response): "服务器返回 HTTP \(response.statusCode)"
        }
    }
}

public final class URLSessionHTTPTransport: ProxyHTTPTransport, StreamingHTTPTransport, @unchecked Sendable {
    public static let shared = URLSessionHTTPTransport()
    private let configuration: URLSessionConfiguration
    private let settingsStore: ApplicationSettingsStore
    private let lock = NSLock()
    private var cachedSettings: ApplicationSettings?
    private var cachedSession: URLSession?

    public init(configuration: URLSessionConfiguration = .ephemeral, settingsStore: ApplicationSettingsStore = .shared) {
        self.configuration = configuration.copy() as! URLSessionConfiguration
        self.settingsStore = settingsStore
        self.configuration.httpCookieAcceptPolicy = .always
        self.configuration.httpShouldSetCookies = true
        self.configuration.httpCookieStorage = HTTPCookieStorage.shared
        self.configuration.requestCachePolicy = .reloadRevalidatingCacheData
    }

    deinit { cachedSession?.finishTasksAndInvalidate() }

    private func configuredSession(settings: ApplicationSettings) throws -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if settings == cachedSettings, let cachedSession { return cachedSession }
        let config = configuration.copy() as! URLSessionConfiguration
        try settings.configure(config)
        let session = URLSession(configuration: config, delegate: LegadoUnsafeTrustDelegate(settingsStore: settingsStore), delegateQueue: nil)
        cachedSession?.finishTasksAndInvalidate()
        cachedSession = session
        cachedSettings = settings
        return session
    }

    public func data(for request: URLRequest) async throws -> HTTPResponse {
        try await load(request, redirectsRemaining: 10)
    }

    private func load(_ original: URLRequest, redirectsRemaining: Int) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let settings = settingsStore.settings
        let request = settings.configure(original)
        let started = Date()
        do {
            let response: HTTPResponse
            if settings.proxy.isEmpty,
               let address = try settingsStore.hostsMap(for: settings)[request.url?.host?.lowercased() ?? ""] {
                response = try await HostsHTTPTransport.data(for: request, address: address, ignoreCertificateErrors: settings.ignoreCertificateErrors)
            } else {
                let session = try configuredSession(settings: settings)
                response = try await rawData(for: request, session: session)
            }
            if let target = response.redirectTarget {
                DiagnosticLog.shared.network(request, status: response.statusCode, startedAt: started)
                if LegadoHTTPRequestProperty.sourceHandlesRedirects(for: request) { return response }
                let next = try response.redirectedRequest(from: request, to: target, redirectsRemaining: redirectsRemaining)
                return try await load(next, redirectsRemaining: redirectsRemaining - 1)
            }
            guard (200...299).contains(response.statusCode) else { throw HTTPClientError.statusResponse(response) }
            DiagnosticLog.shared.network(request, status: response.statusCode, startedAt: started)
            return response
        } catch {
            DiagnosticLog.shared.network(request, error: error, startedAt: started)
            throw error
        }
    }

    public func download(for request: URLRequest) async throws -> (Data, URLResponse) {
        let value = try await data(for: request)
        guard let response = HTTPURLResponse(url: value.finalURL, statusCode: value.statusCode, httpVersion: nil, headerFields: value.headers) else {
            throw HTTPClientError.nonHTTPResponse
        }
        return (value.data, response)
    }

    public func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        let settings = settingsStore.settings
        let request = settings.configure(request)
        if !settings.hosts.isEmpty, settings.proxy.isEmpty {
            let response = try await data(for: request)
            return .init(statusCode: response.statusCode, headers: response.headers, finalURL: response.finalURL,
                         expectedContentLength: Int64(response.data.count), chunks: AsyncThrowingStream { continuation in
                continuation.yield(response.data)
                continuation.finish()
            })
        }
        let session = try configuredSession(settings: settings)
        let started = Date()
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            DiagnosticLog.shared.network(request, error: error, startedAt: started)
            throw error
        }
        guard let http = response as? HTTPURLResponse, let finalURL = http.url else {
            throw HTTPClientError.nonHTTPResponse
        }
        let headers = Self.headers(from: http)
        DiagnosticLog.shared.network(request, status: http.statusCode, startedAt: started)
        guard (200 ... 299).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            throw HTTPClientError.statusResponse(.init(
                data: body,
                statusCode: http.statusCode,
                headers: headers,
                finalURL: finalURL
            ))
        }
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(32 * 1_024)
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        chunk.append(byte)
                        if chunk.count >= 32 * 1_024 {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return .init(
            statusCode: http.statusCode,
            headers: headers,
            finalURL: finalURL,
            expectedContentLength: http.expectedContentLength >= 0 ? http.expectedContentLength : nil,
            chunks: chunks
        )
    }

    public func data(for original: URLRequest, proxy: String) async throws -> HTTPResponse {
        let settings = settingsStore.settings
        let config = configuration.copy() as! URLSessionConfiguration
        try settings.configure(config, proxyOverride: proxy)
        let session = URLSession(configuration: config, delegate: LegadoUnsafeTrustDelegate(settingsStore: settingsStore, interceptHostsRedirects: false), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let request = settings.configure(original)
        let started = Date()
        do {
            let response = try await rawData(for: request, session: session, interceptHostsRedirects: false)
            guard (200...299).contains(response.statusCode)
                    || (LegadoHTTPRequestProperty.sourceHandlesRedirects(for: request) && response.redirectTarget != nil)
            else { throw HTTPClientError.statusResponse(response) }
            DiagnosticLog.shared.network(request, status: response.statusCode, startedAt: started)
            return response
        } catch {
            DiagnosticLog.shared.network(request, error: error, startedAt: started)
            throw error
        }
    }

    private func rawData(
        for request: URLRequest,
        session: URLSession,
        interceptHostsRedirects: Bool = true
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let maxBytes = LegadoHTTPRequestProperty.maximumResponseBytes(for: request)
        let settings = settingsStore.settings
        let resourceTimeout: TimeInterval
        if settings.timeoutSeconds > 0 {
            resourceTimeout = Double(settings.timeoutSeconds)
        } else {
            let base = request.timeoutInterval > 0 ? request.timeoutInterval : 30
            resourceTimeout = min(max(base * 1.5, base + 4), 180)
        }
        let delegate = BoundedDataTaskDelegate(
            maxBytes: maxBytes,
            settingsStore: settingsStore,
            interceptHostsRedirects: interceptHostsRedirects
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = delegate
                delegate.start(task: task, continuation: continuation, timeout: resourceTimeout)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    fileprivate static func headers(from response: HTTPURLResponse) -> [String: String] {
        response.allHeaderFields.reduce(into: [:]) { result, entry in
            result[String(describing: entry.key)] = String(describing: entry.value)
        }
    }
}

final class BoundedDataTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let settingsStore: ApplicationSettingsStore
    private let interceptHostsRedirects: Bool
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var httpResponse: HTTPURLResponse?
    private var buffer = Data()
    private var terminalError: Error?
    private var finished = false
    private weak var activeTask: URLSessionDataTask?
    private var timeoutWorkItem: DispatchWorkItem?

    init(
        maxBytes: Int,
        settingsStore: ApplicationSettingsStore,
        interceptHostsRedirects: Bool
    ) {
        self.maxBytes = max(maxBytes, 1_024)
        self.settingsStore = settingsStore
        self.interceptHostsRedirects = interceptHostsRedirects
        super.init()
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<HTTPResponse, Error>,
        timeout: TimeInterval
    ) {
        let preCancelledError: Error? = lock.withLock {
            if finished { return terminalError ?? CancellationError() }
            self.activeTask = task
            self.continuation = continuation
            let workItem = DispatchWorkItem { [weak self] in
                self?.failAndCancel(URLError(.timedOut))
            }
            self.timeoutWorkItem = workItem
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(timeout, 1), execute: workItem)
            return nil
        }
        if let preCancelledError {
            task.cancel()
            continuation.resume(throwing: preCancelledError)
            return
        }
        task.resume()
    }

    func cancel() {
        failAndCancel(CancellationError())
    }

    private func failAndCancel(_ error: Error) {
        let payload: (URLSessionDataTask?, CheckedContinuation<HTTPResponse, Error>?, DispatchWorkItem?)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            terminalError = error
            let task = activeTask
            let cont = continuation
            let timer = timeoutWorkItem
            activeTask = nil
            continuation = nil
            timeoutWorkItem = nil
            httpResponse = nil
            buffer.removeAll(keepingCapacity: false)
            return (task, cont, timer)
        }
        guard let (task, cont, timer) = payload else { return }
        timer?.cancel()
        task?.cancel()
        cont?.resume(throwing: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        LegadoUnsafeTrustDelegate.resolution(
            for: challenge,
            ignoreCertificateErrors: settingsStore.settings.ignoreCertificateErrors
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard !LegadoHTTPRequestProperty.sourceHandlesRedirects(for: task.originalRequest),
              ReviewPageAddress.permitsRedirect(for: task.originalRequest, to: request.url) else {
            completionHandler(nil)
            return
        }
        let settings = settingsStore.settings
        let address = (try? settingsStore.hostsMap(for: settings))?[request.url?.host?.lowercased() ?? ""]
        completionHandler(interceptHostsRedirects && settings.proxy.isEmpty && address != nil ? nil : request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(maxBytes) {
            failAndCancel(URLError(.dataLengthExceedsMaximum))
            completionHandler(.cancel)
            return
        }
        let shouldAllow: Bool = lock.withLock {
            guard !finished else { return false }
            httpResponse = response as? HTTPURLResponse
            buffer.removeAll(keepingCapacity: false)
            if response.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(response.expectedContentLength), min(maxBytes, 512 * 1_024)))
            }
            return true
        }
        completionHandler(shouldAllow ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = lock.withLock {
            guard !finished else { return false }
            if buffer.count + data.count > maxBytes { return true }
            buffer.append(data)
            return false
        }
        if exceeded {
            failAndCancel(URLError(.dataLengthExceedsMaximum))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let payload: (CheckedContinuation<HTTPResponse, Error>?, DispatchWorkItem?, HTTPURLResponse?, Data)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let cont = continuation
            let timer = timeoutWorkItem
            let response = httpResponse
            let body = buffer
            continuation = nil
            timeoutWorkItem = nil
            activeTask = nil
            httpResponse = nil
            buffer = Data()
            return (cont, timer, response, body)
        }
        guard let (cont, timer, response, body) = payload else { return }
        timer?.cancel()
        if let error {
            cont?.resume(throwing: error)
        } else if let http = response, let url = http.url {
            cont?.resume(returning: HTTPResponse(
                data: body,
                statusCode: http.statusCode,
                headers: URLSessionHTTPTransport.headers(from: http),
                finalURL: url
            ))
        } else {
            cont?.resume(throwing: HTTPClientError.nonHTTPResponse)
        }
    }
}

public final class LegadoCookieStore: @unchecked Sendable {
    public static let shared = LegadoCookieStore()

    private let storage: HTTPCookieStorage
    private let lock = NSLock()
    private let persistent = PersistentRuntimeCache.shared

    public init(storage: HTTPCookieStorage = .shared) {
        self.storage = storage
    }

    public func cookieHeader(for value: String) -> String {
        guard let url = normalizedURL(value) else { return "" }
        lock.lock()
        let cookies = storage.cookies(for: url) ?? []
        lock.unlock()
        let session = HTTPCookie.requestHeaderFields(with: cookies)["Cookie"] ?? ""
        let saved = persistent.cookie(for: persistenceKey(url)) ?? ""
        return mergeCookieHeaders(saved, session)
    }

    public func cookie(for value: String, key: String) -> String {
        guard let url = normalizedURL(value) else { return "" }
        lock.lock()
        let result = storage.cookies(for: url)?.first(where: { $0.name == key })?.value
        lock.unlock()
        if let result { return result }
        return cookieMap(persistent.cookie(for: persistenceKey(url)) ?? "")[key] ?? ""
    }

    /// Scripts can provide a request Cookie header (multiple pairs) or one
    /// Set-Cookie value with response attributes such as Path and Max-Age.
    func setScriptCookies(_ header: String, for url: String) {
        let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let attributes: Set<String> = ["domain", "path", "expires", "max-age", "samesite", "secure", "httponly", "priority", "partitioned"]
        if parts.dropFirst().contains(where: { attributes.contains($0.prefix(while: { $0 != "=" }).lowercased()) }) {
            setCookie(header, for: url)
        } else {
            for pair in parts where pair.contains("=") { setCookie(pair, for: url) }
        }
    }

    public func setCookie(_ cookie: String, for value: String) {
        guard let url = normalizedURL(value), !cookie.isEmpty else { return }
        var cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": cookie], for: url)
        if cookies.isEmpty,
           let host = url.host,
           let first = cookie.split(separator: ";").first {
            let pair = first.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2, let fallback = HTTPCookie(properties: [
                .name: pair[0].trimmingCharacters(in: .whitespaces),
                .value: pair[1],
                .domain: host,
                .path: "/",
                .secure: url.scheme == "https" ? "TRUE" : "FALSE"
            ]) {
                cookies = [fallback]
            }
        }
        lock.lock()
        defer { lock.unlock() }
        cookies.forEach(storage.setCookie)
        let old = persistent.cookie(for: persistenceKey(url)) ?? ""
        persistent.putCookie(
            key: persistenceKey(url),
            value: mergeCookieHeaders(old, persistentCookieHeader(cookie))
        )
    }

    public func removeCookies(for value: String) {
        guard let url = normalizedURL(value) else { return }
        lock.lock()
        defer { lock.unlock() }
        storage.cookies(for: url)?.forEach(storage.deleteCookie)
        persistent.deleteCookie(key: persistenceKey(url))
    }

    /// A native cookie now owns its scope and expiration. Drop only its name from the old domain-wide fallback.
    fileprivate func retireLegacyCookies(_ cookies: [HTTPCookie]) {
        guard !cookies.isEmpty else { return }
        let groups = Dictionary(grouping: cookies) { Self.persistenceDomain(for: $0.domain) }
        lock.lock()
        defer { lock.unlock() }
        for (key, group) in groups {
            guard let header = persistent.cookie(for: key) else { continue }
            let names = Set(group.map(\.name))
            let pairs = header.split(separator: ";")
            let kept = pairs.filter { pair in
                guard let equals = pair.firstIndex(of: "=") else { return true }
                return !names.contains(pair[..<equals].trimmingCharacters(in: .whitespaces))
            }
            guard kept.count != pairs.count else { continue }
            if kept.isEmpty {
                persistent.deleteCookie(key: key)
            } else {
                persistent.putCookie(key: key, value: kept.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "; "))
            }
        }
    }

    private func normalizedURL(_ value: String) -> URL? {
        if let url = URL(string: value), url.scheme != nil { return url }
        return URL(string: "https://\(value)")
    }

    private func persistenceKey(_ url: URL) -> String {
        guard let host = url.host?.lowercased() else { return url.absoluteString }
        return Self.persistenceDomain(for: host)
    }

    static func persistenceDomain(for host: String) -> String {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, !isIPAddress(host) else { return host }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return host }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        let publicSecondLevels: Set<String> = [
            "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "ac.cn",
            "com.hk", "net.hk", "org.hk", "com.tw", "net.tw", "org.tw",
            "co.uk", "org.uk", "me.uk", "ac.uk", "gov.uk",
            "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp",
            "com.au", "net.au", "org.au", "edu.au", "gov.au",
            "co.nz", "net.nz", "org.nz", "co.kr", "or.kr", "ne.kr",
            "co.in", "firm.in", "net.in", "org.in", "gen.in", "ind.in",
            "com.sg", "net.sg", "org.sg", "com.br", "net.br", "org.br"
        ]
        return publicSecondLevels.contains(lastTwo)
            ? labels.suffix(3).joined(separator: ".")
            : lastTwo
    }

    private static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return host.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." } }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { part in
            guard let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }

    private func cookieMap(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            result[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1].trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private func mergeCookieHeaders(_ headers: String...) -> String {
        var values: [String: String] = [:]
        var order: [String] = []
        for header in headers {
            for part in header.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                let name = pair[0].trimmingCharacters(in: .whitespaces)
                if values[name] == nil { order.append(name) }
                values[name] = pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return order.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }

    private func persistentCookieHeader(_ header: String) -> String {
        let attributes = Set(["path", "domain", "expires", "max-age", "samesite"])
        return header.split(separator: ";").compactMap { part -> String? in
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return nil }
            let name = pair[0].trimmingCharacters(in: .whitespaces)
            guard !attributes.contains(name.lowercased()) else { return nil }
            return "\(name)=\(pair[1].trimmingCharacters(in: .whitespaces))"
        }.joined(separator: "; ")
    }
}

public protocol SourceWebViewRequestExecuting: Sendable {
    @MainActor
    func execute(_ prepared: PreparedRequest, source: BookSource, timeout: TimeInterval) async throws -> HTTPResponse
}

public final class SourceWebViewExecutorRegistry: @unchecked Sendable {
    public static let shared = SourceWebViewExecutorRegistry()

    private let lock = NSLock()
    private var storedExecutor: (any SourceWebViewRequestExecuting)?

    public init() {}

    public func register(_ executor: any SourceWebViewRequestExecuting) {
        lock.lock()
        storedExecutor = executor
        lock.unlock()
    }

    public func executor() -> (any SourceWebViewRequestExecuting)? {
        lock.lock()
        let value = storedExecutor
        lock.unlock()
        return value
    }
}

public struct SourceRateLimit: Sendable, Equatable {
    public var accessLimit: Int
    private var interval: Int64 = 1
    public var intervalMilliseconds: Int64 {
        get { interval }
        set { interval = min(3_600_000, max(1, newValue)) }
    }

    public init?(rawValue: String?) {
        guard let rawValue else { return nil }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "0" else { return nil }
        if let slash = value.firstIndex(of: "/"),
           let count = Int(value[..<slash]),
           let interval = Int64(value[value.index(after: slash)...]),
           count > 0, interval > 0 {
            accessLimit = count
            intervalMilliseconds = interval
        } else if let interval = Int64(value), interval > 0 {
            accessLimit = 1
            intervalMilliseconds = interval
        } else {
            return nil
        }
    }
}

public struct SourceRateWindow: Sendable, Equatable {
    public var startedAt: Int64
    public var frequency: Int

    public init(startedAt: Int64 = 0, frequency: Int = 0) {
        self.startedAt = startedAt
        self.frequency = frequency
    }

    public mutating func reserve(now: Int64, limit: SourceRateLimit) -> Int64 {
        let (elapsed, overflow) = now.subtractingReportingOverflow(startedAt)
        if frequency == 0 || overflow || elapsed < 0 || elapsed >= limit.intervalMilliseconds {
            startedAt = now
            frequency = 1
            return 0
        }
        if frequency < limit.accessLimit {
            frequency += 1
            return 0
        }
        return limit.intervalMilliseconds - elapsed
    }
}

struct SourceBrowserCookies: Sendable {
    let current: [HTTPCookie]
    let removed: [HTTPCookie]
    private let previous: [HTTPCookie]

    init(_ browserCookies: [HTTPCookie], for urls: [URL], replacing previous: [HTTPCookie] = []) {
        func inScope(_ cookie: HTTPCookie) -> Bool { urls.contains { Self.matches(cookie, url: $0) } }
        let scoped = browserCookies.filter(inScope)
        current = scoped
        self.previous = previous.filter(inScope)
        removed = self.previous.filter { old in
            !scoped.contains { Self.sameKey($0, old) }
        }
    }

    func keptValue(of cookie: HTTPCookie) -> Bool {
        previous.contains { Self.sameKey($0, cookie) && $0.value == cookie.value }
    }

    static func sameKey(_ lhs: HTTPCookie, _ rhs: HTTPCookie) -> Bool {
        lhs.name == rhs.name && lhs.domain == rhs.domain && lhs.path == rhs.path
    }

    static func matches(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              !cookie.isSecure || scheme == "https",
              cookie.expiresDate.map({ $0 > Date() }) ?? true else { return false }
        let domain = cookie.domain.lowercased()
        guard host == domain || (domain.hasPrefix(".") && (host == domain.dropFirst() || host.hasSuffix(domain))) else {
            return false
        }
        let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? ""
        let requestPath = path.isEmpty ? "/" : path
        return requestPath == cookie.path || requestPath.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/")
    }
}

public actor SourceNetworkPolicy {
    public static let shared = SourceNetworkPolicy(persistentCookies: true)

    private struct PersistedCookie: Codable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var isSecure: Bool
        var expiresAt: TimeInterval?

        init(_ cookie: HTTPCookie) {
            name = cookie.name
            value = cookie.value
            domain = cookie.domain
            path = cookie.path
            isSecure = cookie.isSecure
            expiresAt = cookie.expiresDate?.timeIntervalSince1970
        }

        func makeCookie() -> HTTPCookie? {
            if let expiresAt, expiresAt <= Date().timeIntervalSince1970 { return nil }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path
            ]
            if isSecure { props[.secure] = "TRUE" }
            if let expiresAt { props[.expires] = Date(timeIntervalSince1970: expiresAt) }
            return HTTPCookie(properties: props)
        }
    }

    private final class PendingCookieQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: [(header: String, url: URL, isSetCookie: Bool)]] = [:]

        func enqueue(header: String, sourceID: String, url: URL, isSetCookie: Bool) {
            guard !sourceID.isEmpty, !header.isEmpty else { return }
            lock.lock()
            entries[sourceID, default: []].append((header, url, isSetCookie))
            lock.unlock()
        }

        func drain(sourceID: String) -> [(header: String, url: URL, isSetCookie: Bool)] {
            lock.lock()
            let drained = entries.removeValue(forKey: sourceID) ?? []
            lock.unlock()
            return drained
        }

        func clear(sourceID: String) {
            lock.lock()
            entries.removeValue(forKey: sourceID)
            lock.unlock()
        }
    }

    private var windows: [String: SourceRateWindow] = [:]
    private var cookies: [String: [HTTPCookie]] = [:]
    private var hydratedSources: Set<String> = []
    private let persistentCookies: Bool
    private let pendingScriptCookies = PendingCookieQueue()
    private let javaScript: JavaScriptRuleEvaluator

    public init(javaScript: JavaScriptRuleEvaluator = .init(), persistentCookies: Bool = false) {
        self.javaScript = javaScript
        self.persistentCookies = persistentCookies
    }

    public nonisolated func enqueueScriptCookies(_ header: String, sourceID: String, url: URL, isSetCookie: Bool = false) {
        pendingScriptCookies.enqueue(header: header, sourceID: sourceID, url: url, isSetCookie: isSetCookie)
    }

    public func execute(
        _ prepared: PreparedRequest,
        source: BookSource,
        transport: any HTTPTransport,
        timeout: TimeInterval,
        webViewExecutor: (any SourceWebViewRequestExecuting)? = nil,
        snapshotRecorder: (any DifferentialSnapshotRecording)? = nil,
        snapshotStage: DifferentialStage = .debug
    ) async throws -> HTTPResponse {
        try await acquire(source: source)
        if prepared.url.scheme?.lowercased() == "data", !prepared.useWebView {
            do {
                let response = try dataURIResponse(for: prepared)
                let transformed = try await transformBodyIfNeeded(response, prepared: prepared, source: source, timeout: timeout)
                await snapshotRecorder?.record(
                    stage: snapshotStage,
                    sourceID: source.id,
                    prepared: prepared,
                    rawResponse: response,
                    response: transformed,
                    timeout: timeout
                )
                return transformed
            } catch {
                await snapshotRecorder?.recordFailure(
                    stage: snapshotStage,
                    sourceID: source.id,
                    prepared: prepared,
                    response: nil,
                    error: error,
                    timeout: timeout
                )
                throw error
            }
        }
        if prepared.useWebView {
            guard let executor = webViewExecutor ?? SourceWebViewExecutorRegistry.shared.executor() else {
                throw RuleEngineError.unsupportedRule(rule: prepared.ruleURL, feature: "后台 WKWebView 请求")
            }
            return try await executeWebView(
                prepared,
                source: source,
                executor: executor,
                transport: transport,
                timeout: timeout,
                snapshotRecorder: snapshotRecorder,
                snapshotStage: snapshotStage
            )
        }
        let request = prepared.urlRequest(timeout: timeout, handleCookies: false)
        let attempts = prepared.retry + 1
        var lastError: Error = HTTPClientError.nonHTTPResponse
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                var (response, _) = try await load(request, prepared: prepared, source: source, transport: transport)
                response.requestedCharset = prepared.charset
                guard (200...299).contains(response.statusCode) else {
                    throw HTTPClientError.statusResponse(response)
                }
                if source.enabledCookieJar == true { captureCookies(response: response, sourceID: source.id) }
                let transformed = try await transformBodyIfNeeded(response, prepared: prepared, source: source, timeout: timeout)
                await snapshotRecorder?.record(stage: snapshotStage, sourceID: source.id, prepared: prepared, rawResponse: response, response: transformed, timeout: timeout)
                return transformed
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if case HTTPClientError.statusResponse(let response) = error,
                   source.enabledCookieJar == true {
                    captureCookies(response: response, sourceID: source.id)
                }
                guard case HTTPClientError.statusResponse = error, attempt + 1 < attempts else { break }
            }
        }
        let failedResponse: HTTPResponse? = if case HTTPClientError.statusResponse(let response) = lastError { response } else { nil }
        await snapshotRecorder?.recordFailure(stage: snapshotStage, sourceID: source.id, prepared: prepared, response: failedResponse, error: lastError, timeout: timeout)
        throw lastError
    }

    private func addingSourceCookies(to request: URLRequest, source: BookSource) -> URLRequest {
        guard source.enabledCookieJar == true, let url = request.url else { return request }
        var request = request
        let merged = mergeCookieHeaders(cookieHeader(sourceID: source.id, url: url), request.value(forHTTPHeaderField: "Cookie") ?? "")
        if !merged.isEmpty { request.setValue(merged, forHTTPHeaderField: "Cookie") }
        return request
    }

    private func load(
        _ original: URLRequest,
        prepared: PreparedRequest,
        source: BookSource,
        transport: any HTTPTransport
    ) async throws -> (HTTPResponse, URLRequest) {
        var current = original
        if source.enabledCookieJar == true {
            let mutable = (original as NSURLRequest).mutableCopy() as! NSMutableURLRequest
            URLProtocol.setProperty(true, forKey: LegadoHTTPRequestProperty.sourceHandlesRedirects, in: mutable)
            current = mutable as URLRequest
        }
        var remaining = 10
        while true {
            try Task.checkCancellation()
            let request = addingSourceCookies(to: current, source: source)
            let response: HTTPResponse
            if let proxy = prepared.proxy {
                guard let proxyTransport = transport as? any ProxyHTTPTransport else {
                    throw RuleEngineError.unsupportedRule(rule: prepared.ruleURL, feature: "当前传输层不支持代理")
                }
                response = try await proxyTransport.data(for: request, proxy: proxy)
            } else {
                response = try await transport.data(for: request)
            }
            guard source.enabledCookieJar == true, let target = response.redirectTarget else { return (response, current) }
            captureCookies(response: response, sourceID: source.id)
            // Carry explicit headers forward. Jar cookies must be selected again for the next URL.
            current = try response.redirectedRequest(from: current, to: target, redirectsRemaining: remaining)
            remaining -= 1
        }
    }

    public func executeStream(
        _ prepared: PreparedRequest,
        source: BookSource,
        transport: any StreamingHTTPTransport,
        timeout: TimeInterval
    ) async throws -> HTTPStreamResponse {
        guard prepared.url.scheme?.lowercased() != "data",
              !prepared.useWebView,
              prepared.bodyJavaScript == nil,
              prepared.responseType == nil else {
            throw RuleEngineError.unsupportedRule(rule: prepared.ruleURL, feature: "流式响应转换")
        }
        guard prepared.proxy == nil else {
            throw RuleEngineError.unsupportedRule(rule: prepared.ruleURL, feature: "流式代理请求")
        }
        try await acquire(source: source)
        let request = addingSourceCookies(to: prepared.urlRequest(timeout: timeout, handleCookies: false), source: source)
        let response = try await transport.stream(for: request)
        if source.enabledCookieJar == true {
            captureCookies(
                response: .init(
                    data: Data(),
                    statusCode: response.statusCode,
                    headers: response.headers,
                    finalURL: response.finalURL
                ),
                sourceID: source.id
            )
        }
        return response
    }

    private func executeWebView(
        _ prepared: PreparedRequest,
        source: BookSource,
        executor: any SourceWebViewRequestExecuting,
        transport: any HTTPTransport,
        timeout: TimeInterval,
        snapshotRecorder: (any DifferentialSnapshotRecording)?,
        snapshotStage: DifferentialStage
    ) async throws -> HTTPResponse {
        let started = Date()
        let request = prepared.urlRequest(timeout: timeout, handleCookies: false)
        let attempts = prepared.retry + 1
        var lastError: Error = HTTPClientError.nonHTTPResponse
        for attempt in 0..<attempts {
            do {
                try Task.checkCancellation()
                var webPrepared = prepared
                webPrepared.headers = addingSourceCookies(to: request, source: source).allHTTPHeaderFields ?? [:]
                if prepared.method == .post, prepared.webViewHTML == nil {
                    let (page, finalRequest) = try await load(request, prepared: prepared, source: source, transport: transport)
                    guard (200...299).contains(page.statusCode) else { throw HTTPClientError.statusResponse(page) }
                    if source.enabledCookieJar == true {
                        captureCookies(response: page, sourceID: source.id)
                        webPrepared.headers = addingSourceCookies(to: finalRequest, source: source).allHTTPHeaderFields ?? [:]
                    }
                    var decoded = page
                    decoded.requestedCharset = prepared.charset ?? page.requestedCharset
                    webPrepared.webViewHTML = decoded.decodedText
                    webPrepared.url = page.finalURL
                }
                try Task.checkCancellation()
                if source.enabledCookieJar == true {
                    webPrepared.webViewCookies = matchingCookies(sourceID: source.id, url: webPrepared.url)
                }
                var response = try await executor.execute(webPrepared, source: source, timeout: timeout)
                try Task.checkCancellation()
                // WKWebView serializes JavaScript results as UTF-8 even when
                // the original document used a legacy encoding.
                response.requestedCharset = response.requestedCharset ?? prepared.charset
                guard (200...299).contains(response.statusCode) else {
                    throw HTTPClientError.statusResponse(response)
                }
                if source.enabledCookieJar == true { captureCookies(response: response, sourceID: source.id) }
                let transformed = try await transformBodyIfNeeded(response, prepared: prepared, source: source, timeout: timeout)
                await snapshotRecorder?.record(stage: snapshotStage, sourceID: source.id, prepared: prepared, rawResponse: response, response: transformed, timeout: timeout)
                DiagnosticLog.shared.network(request, status: response.statusCode, startedAt: started)
                return transformed
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if case HTTPClientError.statusResponse(let response) = error,
                   source.enabledCookieJar == true {
                    captureCookies(response: response, sourceID: source.id)
                }
                guard case HTTPClientError.statusResponse = error, attempt + 1 < attempts else { break }
            }
        }
        let failedResponse: HTTPResponse? = if case HTTPClientError.statusResponse(let response) = lastError { response } else { nil }
        await snapshotRecorder?.recordFailure(stage: snapshotStage, sourceID: source.id, prepared: prepared, response: failedResponse, error: lastError, timeout: timeout)
        DiagnosticLog.shared.network(request, error: lastError, startedAt: started)
        throw lastError
    }

    private nonisolated func transformBodyIfNeeded(
        _ original: HTTPResponse,
        prepared: PreparedRequest,
        source: BookSource,
        timeout: TimeInterval
    ) async throws -> HTTPResponse {
        var response = original
        response.requestVariables = prepared.variables
        response.rssArticle = prepared.rssArticle
        if prepared.responseType != nil {
            response.data = Data(original.data.map { String(format: "%02x", $0) }.joined().utf8)
            response.requestedCharset = "utf-8"
            return response
        }
        guard let script = prepared.bodyJavaScript else { return response }
        let cancellation = RuleExecutionCancellation()
        var execution = RuleExecutionContext(
            variables: response.requestVariables,
            baseURL: response.finalURL.absoluteString,
            key: prepared.key,
            page: prepared.page,
            source: source,
            book: prepared.book,
            chapter: prepared.chapter,
            rssArticle: prepared.rssArticle
        )
        execution.cancellation = cancellation
        execution.explore = prepared.explore
        execution.requestTimeout = timeout
        execution.maximumResponseBytes = prepared.maximumResponseBytes
        let snapshot = execution
        let decodedText = response.decodedText
        let transformed = try await withTaskCancellationHandler {
            try await javaScript.evaluateAsync(
                script: script,
                result: .string(decodedText),
                executionContext: snapshot
            )
        } onCancel: {
            cancellation.cancel()
        }
        response.data = Data(transformed.value.stringValue.utf8)
        response.requestedCharset = "utf-8"
        response.requestVariables = transformed.variables
        response.rssArticle = transformed.rssArticle ?? response.rssArticle
        return response
    }

    private func cookiePersistenceKey(for sourceID: String) -> String {
        "sourceCookies_\(sourceID)"
    }

    private func hydrateCookiesIfNeeded(sourceID: String) {
        if persistentCookies, !hydratedSources.contains(sourceID) {
            hydratedSources.insert(sourceID)
            if let raw = PersistentRuntimeCache.shared.get(cookiePersistenceKey(for: sourceID)),
               let data = raw.data(using: .utf8),
               let stored = try? JSONDecoder().decode([PersistedCookie].self, from: data) {
                for item in stored {
                    if let cookie = item.makeCookie() {
                        upsert(cookie, sourceID: sourceID)
                    }
                }
            }
        }
        let queued = pendingScriptCookies.drain(sourceID: sourceID)
        if !queued.isEmpty {
            var changed = false
            for entry in queued {
                if entry.isSetCookie {
                    let parsed = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": entry.header], for: entry.url)
                    if !parsed.isEmpty {
                        for cookie in parsed {
                            if upsert(cookie, sourceID: sourceID) { changed = true }
                        }
                    } else if applyCookieHeaderPairs(entry.header, sourceID: sourceID, url: entry.url) {
                        changed = true
                    }
                } else if applyCookieHeaderPairs(entry.header, sourceID: sourceID, url: entry.url) {
                    changed = true
                }
            }
            if changed { persistCookies(for: sourceID) }
        }
    }

    private func persistCookies(for sourceID: String) {
        guard persistentCookies else { return }
        let key = cookiePersistenceKey(for: sourceID)
        let active = (cookies[sourceID] ?? []).filter { $0.expiresDate.map { $0 > Date() } ?? true }
        if active.isEmpty {
            PersistentRuntimeCache.shared.remove(key)
            return
        }
        let encoded = active.map(PersistedCookie.init)
        if let data = try? JSONEncoder().encode(encoded),
           let text = String(data: data, encoding: .utf8) {
            PersistentRuntimeCache.shared.put(key, value: text)
        }
    }

    private func applyCookieHeaderPairs(_ header: String, sourceID: String, url: URL) -> Bool {
        guard let host = url.host else { return false }
        var changed = false
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: pair[0].trimmingCharacters(in: .whitespaces),
                .value: pair[1].trimmingCharacters(in: .whitespaces), .domain: host, .path: "/"
            ]
            if url.scheme?.lowercased() == "https" { properties[.secure] = "TRUE" }
            if let cookie = HTTPCookie(properties: properties), upsert(cookie, sourceID: sourceID) { changed = true }
        }
        return changed
    }

    public func cookieHeader(sourceID: String, url: URL) -> String {
        matchingCookies(sourceID: sourceID, url: url).map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private func matchingCookies(sourceID: String, url: URL) -> [HTTPCookie] {
        hydrateCookiesIfNeeded(sourceID: sourceID)
        return (cookies[sourceID] ?? []).filter { SourceBrowserCookies.matches($0, url: url) }
    }

    public func setCookieHeader(_ header: String, sourceID: String, url: URL) {
        hydrateCookiesIfNeeded(sourceID: sourceID)
        if applyCookieHeaderPairs(header, sourceID: sourceID, url: url) {
            persistCookies(for: sourceID)
            BookSourceRuntimeStore.shared.bumpLoginRevision(for: sourceID)
        }
    }

    func syncWebLoginCookies(_ snapshot: SourceBrowserCookies, sourceID: String) {
        if storeWebViewCookies(snapshot, sourceID: sourceID) {
            BookSourceRuntimeStore.shared.bumpLoginRevision(for: sourceID)
        }
    }

    @discardableResult
    private func storeWebViewCookies(_ snapshot: SourceBrowserCookies, sourceID: String) -> Bool {
        hydrateCookiesIfNeeded(sourceID: sourceID)
        var changedCookies: [HTTPCookie] = []
        for old in snapshot.removed {
            // A concurrent request may have refreshed this cookie since the browser opened.
            if let index = cookies[sourceID]?.firstIndex(where: { SourceBrowserCookies.sameKey($0, old) && $0.value == old.value }) {
                cookies[sourceID]?.remove(at: index)
                changedCookies.append(old)
            }
            if let stored = HTTPCookieStorage.shared.cookies?.first(where: { SourceBrowserCookies.sameKey($0, old) && $0.value == old.value }) {
                HTTPCookieStorage.shared.deleteCookie(stored)
                changedCookies.append(old)
            }
        }
        for cookie in snapshot.current {
            if snapshot.keptValue(of: cookie),
               let latest = cookies[sourceID]?.first(where: { SourceBrowserCookies.sameKey($0, cookie) }),
               latest.value != cookie.value { continue }
            HTTPCookieStorage.shared.setCookie(cookie)
            if upsert(cookie, sourceID: sourceID) { changedCookies.append(cookie) }
        }
        LegadoCookieStore.shared.retireLegacyCookies(changedCookies)
        if !changedCookies.isEmpty { persistCookies(for: sourceID) }
        return !changedCookies.isEmpty
    }

    public func removeCookies(sourceID: String) {
        pendingScriptCookies.clear(sourceID: sourceID)
        cookies[sourceID] = nil
        hydratedSources.insert(sourceID)
        if persistentCookies {
            PersistentRuntimeCache.shared.remove(cookiePersistenceKey(for: sourceID))
        }
    }

    private func acquire(source: BookSource) async throws {
        guard let limit = SourceRateLimit(rawValue: source.concurrentRate) else { return }
        while true {
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            var window = windows[source.id] ?? .init()
            let wait = window.reserve(now: now, limit: limit)
            windows[source.id] = window
            guard wait > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
        }
    }

    private func captureCookies(response: HTTPResponse, sourceID: String) {
        if let browserCookies = response.webViewCookies {
            // Routine browser responses may rotate cookies during a chapter's own load.
            storeWebViewCookies(browserCookies, sourceID: sourceID)
            return
        }
        guard let header = response.headers.first(where: { $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame })?.value else { return }
        hydrateCookiesIfNeeded(sourceID: sourceID)
        LegadoCookieStore.shared.setCookie(header, for: response.finalURL.absoluteString)
        var changed = false
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: response.finalURL) {
            if persistentCookies { HTTPCookieStorage.shared.setCookie(cookie) }
            if upsert(cookie, sourceID: sourceID) { changed = true }
        }
        if changed { persistCookies(for: sourceID) }
    }

    private func dataURIResponse(for prepared: PreparedRequest) throws -> HTTPResponse {
        let value = prepared.url.absoluteString
        guard value.lowercased().hasPrefix("data:"),
              let comma = value.firstIndex(of: ",") else {
            throw RuleEngineError.malformedRule(rule: prepared.ruleURL, detail: "data URI 无效")
        }
        let metadata = String(value[value.index(value.startIndex, offsetBy: 5)..<comma])
        let payload = String(value[value.index(after: comma)...])
        let isBase64 = metadata.split(separator: ";").contains { $0.caseInsensitiveCompare("base64") == .orderedSame }
        let data: Data?
        if isBase64 {
            data = Data(base64Encoded: payload.removingPercentEncoding ?? payload, options: .ignoreUnknownCharacters)
        } else {
            data = (payload.removingPercentEncoding ?? payload).data(using: .utf8)
        }
        guard let data else {
            throw RuleEngineError.malformedRule(rule: prepared.ruleURL, detail: "data URI 内容无法解码")
        }
        let mediaType = metadata.split(separator: ";", maxSplits: 1).first.map(String.init)
        let headers = mediaType.flatMap { $0.isEmpty ? nil : ["Content-Type": $0] } ?? [:]
        return HTTPResponse(data: data, statusCode: 200, headers: headers, finalURL: prepared.url)
    }

    @discardableResult
    private func upsert(_ cookie: HTTPCookie, sourceID: String) -> Bool {
        if let index = cookies[sourceID]?.firstIndex(where: { SourceBrowserCookies.sameKey($0, cookie) }),
           let old = cookies[sourceID]?[index] {
            cookies[sourceID]?[index] = cookie
            return old.value != cookie.value || old.isSecure != cookie.isSecure || (old.expiresDate.map { $0 <= Date() } ?? false)
        }
        cookies[sourceID, default: []].append(cookie)
        return true
    }

    private func mergeCookieHeaders(_ headers: String...) -> String {
        var values: [String: String] = [:]
        var order: [String] = []
        for header in headers {
            for part in header.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                let name = pair[0].trimmingCharacters(in: .whitespaces)
                if values[name] == nil { order.append(name) }
                values[name] = pair[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return order.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }
}
