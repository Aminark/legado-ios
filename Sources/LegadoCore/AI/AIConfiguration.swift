import Foundation

public enum AIProviderPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAI
    case deepSeek
    case siliconFlow
    case openRouter
    case ollama
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .openAI: "OpenAI"
        case .deepSeek: "DeepSeek"
        case .siliconFlow: "硅基流动"
        case .openRouter: "OpenRouter"
        case .ollama: "Ollama（本地）"
        case .custom: "自定义（OpenAI 兼容）"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .deepSeek: "https://api.deepseek.com/v1"
        case .siliconFlow: "https://api.siliconflow.cn/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .ollama: "http://127.0.0.1:11434/v1"
        case .custom: ""
        }
    }

    public var defaultModel: String {
        switch self {
        case .openAI: "gpt-4o-mini"
        case .deepSeek: "deepseek-chat"
        case .siliconFlow: "Qwen/Qwen2.5-7B-Instruct"
        case .openRouter: "google/gemini-2.5-flash"
        case .ollama: "qwen2.5:7b"
        case .custom: ""
        }
    }

    public var requiresAPIKey: Bool {
        self != .ollama
    }
}

public enum AIConfigurationError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpoint(String)
    case emptyModel
    case invalidParameter(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let message): message
        case .emptyModel: "请填写模型名称。"
        case .invalidParameter(let message): message
        }
    }
}

/// Non-secret AI client settings persisted in UserDefaults.
/// API keys are stored separately in Keychain and are never serialized here.
public struct AIConfiguration: Codable, Equatable, Sendable {
    public var preset: AIProviderPreset = .deepSeek
    public var baseURL: String = AIProviderPreset.deepSeek.defaultBaseURL
    public var model: String = AIProviderPreset.deepSeek.defaultModel
    public var temperature: Double = 0.2
    public var timeoutSeconds: Int = 60
    public var maxChunkCharacters: Int = 1_800
    public var customPurifyInstruction: String = ""

    public init(
        preset: AIProviderPreset = .deepSeek,
        baseURL: String? = nil,
        model: String? = nil,
        temperature: Double = 0.2,
        timeoutSeconds: Int = 60,
        maxChunkCharacters: Int = 1_800,
        customPurifyInstruction: String = ""
    ) {
        self.preset = preset
        self.baseURL = baseURL ?? preset.defaultBaseURL
        self.model = model ?? preset.defaultModel
        self.temperature = temperature
        self.timeoutSeconds = timeoutSeconds
        self.maxChunkCharacters = maxChunkCharacters
        self.customPurifyInstruction = customPurifyInstruction
    }

    public var isConfigured: Bool {
        (try? chatCompletionsURL()) != nil && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func validated() throws -> Self {
        var value = self
        value.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        value.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        value.customPurifyInstruction = customPurifyInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try value.chatCompletionsURL()
        guard !value.model.isEmpty else { throw AIConfigurationError.emptyModel }
        guard !value.model.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw AIConfigurationError.invalidParameter("模型名称不能包含换行。")
        }
        guard (0.0...1.5).contains(value.temperature) else {
            throw AIConfigurationError.invalidParameter("温度参数需在 0.0 到 1.5 之间。")
        }
        guard (10...300).contains(value.timeoutSeconds) else {
            throw AIConfigurationError.invalidParameter("超时时间需在 10 到 300 秒之间。")
        }
        guard (400...6_000).contains(value.maxChunkCharacters) else {
            throw AIConfigurationError.invalidParameter("分段字数需在 400 到 6000 之间。")
        }
        return value
    }

    /// Resolves common OpenAI-compatible base URL forms:
    /// - `https://api.deepseek.com` -> `https://api.deepseek.com/v1/chat/completions`
    /// - `https://api.deepseek.com/v1` -> `https://api.deepseek.com/v1/chat/completions`
    /// - `https://example.com/openai/v1/chat/completions` -> unchanged
    public func chatCompletionsURL() throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AIConfigurationError.invalidEndpoint("请填写接口地址（Base URL）。")
        }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty else {
            throw AIConfigurationError.invalidEndpoint("接口地址无效，应以 http:// 或 https:// 开头。")
        }
        components.fragment = nil
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix("/chat/completions") {
            components.path = path
        } else if path.isEmpty {
            components.path = "/v1/chat/completions"
        } else {
            components.path = path + "/chat/completions"
        }
        guard let url = components.url else {
            throw AIConfigurationError.invalidEndpoint("无法构造有效的接口地址。")
        }
        return url
    }
}

public final class AIConfigurationStore: @unchecked Sendable {
    public static let shared = AIConfigurationStore()
    public static let key = "legado.aiConfiguration.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cachedData: Data?
    private var hasCachedValue = false
    private var cachedConfiguration = AIConfiguration()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var configuration: AIConfiguration {
        let data = defaults.data(forKey: Self.key)
        lock.lock()
        if hasCachedValue, cachedData == data {
            let value = cachedConfiguration
            lock.unlock()
            return value
        }
        lock.unlock()

        let resolved: AIConfiguration
        if let data, let decoded = try? JSONDecoder().decode(AIConfiguration.self, from: data) {
            resolved = (try? decoded.validated()) ?? decoded
        } else {
            resolved = AIConfiguration()
        }

        lock.lock()
        cachedData = data
        cachedConfiguration = resolved
        hasCachedValue = true
        lock.unlock()
        return resolved
    }

    public func save(_ value: AIConfiguration) throws {
        let validated = try value.validated()
        let encoded = try JSONEncoder().encode(validated)
        defaults.set(encoded, forKey: Self.key)
        lock.lock()
        cachedData = encoded
        cachedConfiguration = validated
        hasCachedValue = true
        lock.unlock()
    }

    public func reset() {
        defaults.removeObject(forKey: Self.key)
        lock.lock()
        cachedData = nil
        cachedConfiguration = AIConfiguration()
        hasCachedValue = true
        lock.unlock()
    }
}
