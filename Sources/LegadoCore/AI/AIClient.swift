import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AIMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case system
        case user
        case assistant
    }

    public var role: Role
    public var content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

public struct AIConnectionCheckResult: Equatable, Sendable {
    public let model: String
    public let reply: String
    public let elapsedMilliseconds: Int

    public init(model: String, reply: String, elapsedMilliseconds: Int) {
        self.model = model
        self.reply = reply
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

public enum AIClientError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidEndpoint(String)
    case httpStatus(Int, String)
    case emptyResponse
    case invalidJSON(String)
    case cancelled
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "尚未配置 AI API Key，请先在 AI 设置中填写。"
        case .invalidEndpoint(let message):
            message
        case .httpStatus(let code, let detail):
            detail.isEmpty ? "AI 服务返回错误（HTTP \(code)）。" : "AI 服务返回错误（HTTP \(code)）：\(detail)"
        case .emptyResponse:
            "AI 返回内容为空，请稍后重试或切换模型。"
        case .invalidJSON(let message):
            "无法解析 AI 返回格式：\(message)"
        case .cancelled:
            "已取消 AI 处理。"
        case .network(let message):
            "网络请求失败：\(message)"
        }
    }
}

public protocol AICompleting: Sendable {
    func complete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        jsonObject: Bool,
        maxTokens: Int?
    ) async throws -> String

    func streamComplete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        maxTokens: Int?,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String
}

public extension AICompleting {
    func complete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        jsonObject: Bool = false
    ) async throws -> String {
        try await complete(messages: messages, configuration: configuration, apiKey: apiKey, jsonObject: jsonObject, maxTokens: nil)
    }

    func streamComplete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try await streamComplete(messages: messages, configuration: configuration, apiKey: apiKey, maxTokens: nil, onDelta: onDelta)
    }
}

public struct OpenAICompatibleAIClient: AICompleting, Sendable {
    private let transport: (any HTTPTransport)?
    private let settingsStore: ApplicationSettingsStore

    public init(
        transport: (any HTTPTransport)? = nil,
        settingsStore: ApplicationSettingsStore = .shared
    ) {
        self.transport = transport
        self.settingsStore = settingsStore
    }

    public func complete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        jsonObject: Bool = false,
        maxTokens: Int? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let validated = try validatedConfiguration(configuration, apiKey: apiKey)
        do {
            return try await sendNonStreaming(
                messages: messages,
                configuration: validated,
                apiKey: apiKey,
                jsonObject: jsonObject,
                maxTokens: maxTokens
            )
        } catch AIClientError.httpStatus(400, _) where jsonObject {
            // Some OpenAI-compatible gateways reject response_format=json_object.
            return try await sendNonStreaming(
                messages: messages,
                configuration: validated,
                apiKey: apiKey,
                jsonObject: false,
                maxTokens: maxTokens
            )
        }
    }

    public func streamComplete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        maxTokens: Int? = nil,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let validated = try validatedConfiguration(configuration, apiKey: apiKey)
        // Custom injected transports (used in unit tests) do not expose URLSession.AsyncBytes;
        // parse SSE or JSON directly from the buffered response.
        if let transport {
            let request = try buildRequest(
                messages: messages,
                configuration: validated,
                apiKey: apiKey,
                stream: true,
                jsonObject: false,
                maxTokens: maxTokens
            )
            let response = try await execute(request, using: transport)
            return try await Self.consumeBufferedStream(response: response, onDelta: onDelta)
        }

        let request = try buildRequest(
            messages: messages,
            configuration: validated,
            apiKey: apiKey,
            stream: true,
            jsonObject: false,
            maxTokens: maxTokens
        )
        let session = try makeSession(timeoutSeconds: validated.timeoutSeconds)
        defer { session.finishTasksAndInvalidate() }

        let bytes: URLSession.AsyncBytes
        let rawResponse: URLResponse
        do {
            (bytes, rawResponse) = try await session.bytes(for: request)
        } catch is CancellationError {
            throw AIClientError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AIClientError.cancelled
        } catch {
            throw AIClientError.network(error.localizedDescription)
        }

        guard let http = rawResponse as? HTTPURLResponse else {
            throw AIClientError.network("未收到有效的 HTTP 响应。")
        }

        if !(200..<300).contains(http.statusCode) {
            var errorData = Data()
            do {
                for try await byte in bytes {
                    errorData.append(byte)
                    if errorData.count >= 64 * 1_024 { break }
                }
            } catch {}
            throw AIClientError.httpStatus(http.statusCode, Self.extractErrorDetail(from: errorData))
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("application/json") && !contentType.contains("event-stream") {
            var body = Data()
            do {
                for try await byte in bytes {
                    try Task.checkCancellation()
                    body.append(byte)
                    if body.count >= 16 * 1_024 * 1_024 { break }
                }
            } catch is CancellationError {
                throw AIClientError.cancelled
            } catch {
                throw AIClientError.network(error.localizedDescription)
            }
            let text = try Self.extractCompletionContent(from: body)
            await onDelta(text)
            return text
        }

        var accumulated = ""
        var rawLines: [String] = []
        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                rawLines.append(trimmed)
                if let event = Self.parseSSELine(trimmed) {
                    switch event {
                    case .done:
                        break
                    case .delta(let chunk):
                        if !chunk.isEmpty {
                            accumulated += chunk
                            await onDelta(chunk)
                        }
                    }
                }
            }
        } catch is CancellationError {
            throw AIClientError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AIClientError.cancelled
        } catch {
            if !accumulated.isEmpty { return accumulated }
            throw AIClientError.network(error.localizedDescription)
        }

        if accumulated.isEmpty, !rawLines.isEmpty {
            let joined = rawLines.joined(separator: "\n")
            if let fallback = try? Self.extractCompletionContent(from: Data(joined.utf8)) {
                accumulated = fallback
                await onDelta(fallback)
            }
        }
        guard !accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIClientError.emptyResponse
        }
        return accumulated
    }

    public func testConnection(
        configuration: AIConfiguration,
        apiKey: String
    ) async throws -> AIConnectionCheckResult {
        let started = DispatchTime.now().uptimeNanoseconds
        let reply = try await complete(
            messages: [
                .init(role: .system, content: "你是一个连接测试助手。"),
                .init(role: .user, content: "请只回复：OK")
            ],
            configuration: configuration,
            apiKey: apiKey,
            jsonObject: false,
            maxTokens: 16
        )
        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        return AIConnectionCheckResult(
            model: configuration.model.trimmingCharacters(in: .whitespacesAndNewlines),
            reply: reply.trimmingCharacters(in: .whitespacesAndNewlines),
            elapsedMilliseconds: max(1, elapsed)
        )
    }

    private func sendNonStreaming(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        jsonObject: Bool,
        maxTokens: Int?
    ) async throws -> String {
        let request = try buildRequest(
            messages: messages,
            configuration: configuration,
            apiKey: apiKey,
            stream: false,
            jsonObject: jsonObject,
            maxTokens: maxTokens
        )
        let response: HTTPResponse
        if let transport {
            response = try await execute(request, using: transport)
        } else {
            let session = try makeSession(timeoutSeconds: configuration.timeoutSeconds)
            defer { session.finishTasksAndInvalidate() }
            do {
                let (data, raw) = try await session.data(for: request)
                guard let http = raw as? HTTPURLResponse else {
                    throw AIClientError.network("未收到有效的 HTTP 响应。")
                }
                var headers: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    if let key = key as? String, let value = value as? String {
                        headers[key] = value
                    }
                }
                response = HTTPResponse(
                    data: data,
                    statusCode: http.statusCode,
                    headers: headers,
                    finalURL: http.url ?? request.url!
                )
            } catch is CancellationError {
                throw AIClientError.cancelled
            } catch let error as URLError where error.code == .cancelled {
                throw AIClientError.cancelled
            } catch let error as AIClientError {
                throw error
            } catch {
                throw AIClientError.network(error.localizedDescription)
            }
        }

        guard (200..<300).contains(response.statusCode) else {
            throw AIClientError.httpStatus(response.statusCode, Self.extractErrorDetail(from: response.data))
        }
        return try Self.extractCompletionContent(from: response.data)
    }

    private func execute(_ request: URLRequest, using transport: any HTTPTransport) async throws -> HTTPResponse {
        do {
            return try await transport.data(for: request)
        } catch is CancellationError {
            throw AIClientError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AIClientError.cancelled
        } catch let error as AIClientError {
            throw error
        } catch {
            throw AIClientError.network(error.localizedDescription)
        }
    }

    private func validatedConfiguration(_ configuration: AIConfiguration, apiKey: String) throws -> AIConfiguration {
        let validated: AIConfiguration
        do {
            validated = try configuration.validated()
        } catch {
            throw AIClientError.invalidEndpoint(error.localizedDescription)
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if validated.preset.requiresAPIKey && key.isEmpty {
            throw AIClientError.missingAPIKey
        }
        return validated
    }

    private func makeSession(timeoutSeconds: Int) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        let appSettings = settingsStore.settings
        try? appSettings.configure(config)
        config.timeoutIntervalForRequest = TimeInterval(timeoutSeconds)
        config.timeoutIntervalForResource = TimeInterval(max(timeoutSeconds * 3, 180))
        return URLSession(configuration: config)
    }

    func buildRequest(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        stream: Bool,
        jsonObject: Bool,
        maxTokens: Int?
    ) throws -> URLRequest {
        let url: URL
        do {
            url = try configuration.chatCompletionsURL()
        } catch {
            throw AIClientError.invalidEndpoint(error.localizedDescription)
        }

        var payload: [String: Any] = [
            "model": configuration.model,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "temperature": configuration.temperature,
            "stream": stream
        ]
        if jsonObject {
            payload["response_format"] = ["type": "json_object"]
        }
        if let maxTokens {
            payload["max_tokens"] = maxTokens
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(configuration.timeoutSeconds)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "text/event-stream, application/json" : "application/json", forHTTPHeaderField: "Accept")
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    enum SSEEvent: Equatable {
        case delta(String)
        case done
    }

    static func parseSSELine(_ line: String) -> SSEEvent? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first else {
            return nil
        }
        if let delta = first["delta"] as? [String: Any], let content = delta["content"] as? String {
            return .delta(content)
        }
        if let message = first["message"] as? [String: Any], let content = message["content"] as? String {
            return .delta(content)
        }
        return nil
    }

    private static func consumeBufferedStream(
        response: HTTPResponse,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        guard (200..<300).contains(response.statusCode) else {
            throw AIClientError.httpStatus(response.statusCode, extractErrorDetail(from: response.data))
        }
        let text = response.decodedText
        if text.contains("data:") {
            var accumulated = ""
            for line in text.components(separatedBy: .newlines) {
                try Task.checkCancellation()
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if let event = parseSSELine(trimmed) {
                    switch event {
                    case .done:
                        break
                    case .delta(let chunk):
                        if !chunk.isEmpty {
                            accumulated += chunk
                            await onDelta(chunk)
                        }
                    }
                }
            }
            if !accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return accumulated
            }
        }
        let content = try extractCompletionContent(from: response.data)
        await onDelta(content)
        return content
    }

    static func extractCompletionContent(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIClientError.invalidJSON("响应不是有效的 JSON 对象。")
        }
        if let error = json["error"] as? [String: Any], let message = error["message"] as? String, !message.isEmpty {
            throw AIClientError.network(message)
        }
        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first else {
            throw AIClientError.emptyResponse
        }
        if let message = first["message"] as? [String: Any] {
            if let text = message["content"] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return text }
            } else if let parts = message["content"] as? [[String: Any]] {
                let joined = parts.compactMap { $0["text"] as? String }.joined()
                if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return joined }
            }
        }
        if let text = first["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        throw AIClientError.emptyResponse
    }

    static func extractErrorDetail(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? [String: Any], let message = error["message"] as? String {
                return message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let message = json["message"] as? String {
                return message.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let raw = String(decoding: data.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.count > 200 ? String(raw.prefix(200)) + "…" : raw
    }
}
