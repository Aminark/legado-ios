import Foundation
import Network

public struct LocalHTTPRequest: Sendable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let queryItems: [String: String]
    public let headers: [String: String]
    public let body: Data
    public let remoteAddress: String

    public init(
        method: String,
        rawTarget: String,
        path: String,
        queryItems: [String: String] = [:],
        headers: [String: String] = [:],
        body: Data = Data(),
        remoteAddress: String = "127.0.0.1"
    ) {
        self.method = method.uppercased()
        self.rawTarget = rawTarget
        self.path = path
        self.queryItems = queryItems
        var lower: [String: String] = [:]
        for (k, v) in headers { lower[k.lowercased()] = v }
        self.headers = lower
        self.body = body
        self.remoteAddress = remoteAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    public var bearerToken: String? {
        if let auth = header("authorization") {
            let trimmed = auth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let queryToken = queryItems["token"], !queryToken.isEmpty {
            return queryToken
        }
        return nil
    }
}

public struct LocalHTTPResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public static func json(_ object: Any, statusCode: Int = 200, headers: [String: String] = [:]) -> Self {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        var all = headers
        all["Content-Type"] = "application/json; charset=utf-8"
        return Self(statusCode: statusCode, headers: all, body: data)
    }

    public static func jsonEncodable<T: Encodable>(_ value: T, statusCode: Int = 200, headers: [String: String] = [:]) -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        var all = headers
        all["Content-Type"] = "application/json; charset=utf-8"
        return Self(statusCode: statusCode, headers: all, body: data)
    }

    public static func html(_ html: String, statusCode: Int = 200) -> Self {
        Self(
            statusCode: statusCode,
            headers: ["Content-Type": "text/html; charset=utf-8"],
            body: Data(html.utf8)
        )
    }

    public static func text(_ text: String, statusCode: Int = 200) -> Self {
        Self(
            statusCode: statusCode,
            headers: ["Content-Type": "text/plain; charset=utf-8"],
            body: Data(text.utf8)
        )
    }

    public static func empty(statusCode: Int = 204, headers: [String: String] = [:]) -> Self {
        Self(statusCode: statusCode, headers: headers, body: Data())
    }

    public static func apiError(statusCode: Int, message: String) -> Self {
        json(["isSuccess": false, "errorMsg": message], statusCode: statusCode)
    }

    public func serialized() -> Data {
        var mergedHeaders = headers
        mergedHeaders["Content-Length"] = "\(body.count)"
        mergedHeaders["Connection"] = "close"
        mergedHeaders["Access-Control-Allow-Origin"] = "*"
        mergedHeaders["Access-Control-Allow-Methods"] = "GET, POST, DELETE, OPTIONS"
        mergedHeaders["Access-Control-Allow-Headers"] = "Authorization, Content-Type, Accept, Mcp-Session-Id"
        if mergedHeaders["Cache-Control"] == nil {
            mergedHeaders["Cache-Control"] = "no-store"
        }

        var head = "HTTP/1.1 \(statusCode) \(Self.reasonPhrase(for: statusCode))\r\n"
        for key in mergedHeaders.keys.sorted() {
            if let value = mergedHeaders[key] {
                head += "\(key): \(value)\r\n"
            }
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    private static func reasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        case 500: "Internal Server Error"
        default: "Status"
        }
    }
}

enum LocalHTTPRequestParser {
    static let maximumHeaderBytes = 64 * 1_024
    static let maximumBodyBytes = 64 * 1_024 * 1_024
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    enum ParseState {
        case needMoreData(needsContinue: Bool)
        case ready(LocalHTTPRequest)
        case error(Int, String)
    }

    static func parse(_ buffer: Data, remoteAddress: String) -> ParseState {
        guard let separatorRange = buffer.range(of: headerTerminator) else {
            if buffer.count > maximumHeaderBytes {
                return .error(431, "请求头过大。")
            }
            return .needMoreData(needsContinue: false)
        }

        let headerData = buffer[..<separatorRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1) else {
            return .error(400, "无法解码 HTTP 请求头。")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .error(400, "缺少 HTTP 请求行。")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .error(400, "HTTP 请求行格式无效。")
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers[name] = value
            }
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0 else {
                return .error(400, "Content-Length 无效。")
            }
            guard parsed <= maximumBodyBytes else {
                return .error(413, "请求体超过 64 MB 上限。")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        let bodyStart = separatorRange.upperBound
        let availableBody = buffer.count - bodyStart
        if availableBody < contentLength {
            let wantsContinue = headers["expect"]?.lowercased().contains("100-continue") == true && availableBody == 0
            return .needMoreData(needsContinue: wantsContinue)
        }

        let body: Data
        if contentLength > 0 {
            body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
        } else {
            body = Data()
        }

        let parsedURL = URLComponents(string: "http://localhost" + rawTarget)
        let path = parsedURL?.path ?? rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        var queryItems: [String: String] = [:]
        for item in parsedURL?.queryItems ?? [] {
            queryItems[item.name] = item.value ?? ""
        }

        let request = LocalHTTPRequest(
            method: method,
            rawTarget: rawTarget,
            path: path,
            queryItems: queryItems,
            headers: headers,
            body: body,
            remoteAddress: remoteAddress
        )
        return .ready(request)
    }
}

/// Lightweight local HTTP/1.1 server built purely on Apple's `Network.framework`.
public actor LocalHTTPServer {
    public typealias Handler = @Sendable (LocalHTTPRequest) async -> LocalHTTPResponse

    private let handler: Handler
    private let queue = DispatchQueue(label: "com.epiboly.legado.localServer", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    public private(set) var boundPort: UInt16?

    public var isRunning: Bool { listener != nil }

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    @discardableResult
    public func start(port: UInt16, loopbackOnly: Bool = false) async throws -> UInt16 {
        await stop()

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if loopbackOnly {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
            )
        }

        let listener: NWListener
        do {
            if loopbackOnly {
                listener = try NWListener(using: parameters)
            } else if port == 0 {
                listener = try NWListener(using: parameters)
            } else if let nwPort = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: parameters, on: nwPort)
            } else {
                throw LocalServerError.invalidPort
            }
        } catch let error as LocalServerError {
            throw error
        } catch {
            throw LocalServerError.failedToStart(error.localizedDescription)
        }

        self.listener = listener
        let readyPort = try await waitForReady(listener: listener)
        boundPort = readyPort
        return readyPort
    }

    public func stop() async {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = nil
        for connection in connections.values {
            connection.cancel()
        }
        connections.removeAll()
    }

    private func waitForReady(listener: NWListener) async throws -> UInt16 {
        let stateBox = ListenerStartupGate()
        return try await withCheckedThrowingContinuation { continuation in
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                Task { await self.accept(connection) }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let actualPort = listener.port?.rawValue ?? 0
                    if stateBox.complete() {
                        continuation.resume(returning: actualPort)
                    }
                case .failed(let error):
                    if stateBox.complete() {
                        continuation.resume(throwing: LocalServerError.failedToStart(error.localizedDescription))
                    }
                case .cancelled:
                    if stateBox.complete() {
                        continuation.resume(throwing: LocalServerError.failedToStart("服务已取消启动。"))
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        let remoteAddress = Self.describeEndpoint(connection.endpoint)
        let requestHandler = handler

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let server = self
                Self.receiveLoop(
                    connection: connection,
                    buffer: Data(),
                    sentContinue: false,
                    remoteAddress: remoteAddress,
                    handler: requestHandler
                ) {
                    guard let server else { return }
                    Task { await server.removeConnection(id) }
                }
            case .failed, .cancelled:
                guard let server = self else { return }
                Task { await server.removeConnection(id) }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func removeConnection(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)
    }

    private static func receiveLoop(
        connection: NWConnection,
        buffer: Data,
        sentContinue: Bool,
        remoteAddress: String,
        handler: @escaping Handler,
        onClose: @escaping @Sendable () -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { chunk, _, isComplete, error in
            var nextBuffer = buffer
            if let chunk, !chunk.isEmpty {
                nextBuffer.append(chunk)
            }

            if let error {
                _ = error
                connection.cancel()
                onClose()
                return
            }

            switch LocalHTTPRequestParser.parse(nextBuffer, remoteAddress: remoteAddress) {
            case .ready(let request):
                Task {
                    let response = await handler(request)
                    let payload = response.serialized()
                    connection.send(content: payload, completion: .contentProcessed { _ in
                        connection.cancel()
                        onClose()
                    })
                }
            case .error(let status, let message):
                let payload = LocalHTTPResponse.apiError(statusCode: status, message: message).serialized()
                connection.send(content: payload, completion: .contentProcessed { _ in
                    connection.cancel()
                    onClose()
                })
            case .needMoreData(let needsContinue):
                if isComplete {
                    connection.cancel()
                    onClose()
                    return
                }
                let frozenBuffer = nextBuffer
                if needsContinue && !sentContinue {
                    let ack = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
                    connection.send(content: ack, completion: .contentProcessed { _ in
                        receiveLoop(
                            connection: connection,
                            buffer: frozenBuffer,
                            sentContinue: true,
                            remoteAddress: remoteAddress,
                            handler: handler,
                            onClose: onClose
                        )
                    })
                } else {
                    receiveLoop(
                        connection: connection,
                        buffer: frozenBuffer,
                        sentContinue: sentContinue,
                        remoteAddress: remoteAddress,
                        handler: handler,
                        onClose: onClose
                    )
                }
            }
        }
    }

    private static func describeEndpoint(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let address):
                return address.debugDescription
            case .ipv6(let address):
                return address.debugDescription
            case .name(let name, _):
                return name
            @unknown default:
                return "lan"
            }
        default:
            return "lan"
        }
    }
}

private final class ListenerStartupGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func complete() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }
}
