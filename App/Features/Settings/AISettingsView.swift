import Foundation
import Security
import SwiftUI

/// Stores the AI API key in the iOS Keychain rather than UserDefaults,
/// with a backup-excluded fallback file in unsigned/simulator environments.
enum AIKeychain {
    private static let service = "com.epiboly.legado.ai"
    private static let account = "primary-api-key"

    static func loadAPIKey() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) {
            return value
        }
        guard status == errSecItemNotFound || status == errSecMissingEntitlement else { return "" }
        return loadFallbackKey() ?? ""
    }

    static func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if trimmed.isEmpty {
            let status = SecItemDelete(baseQuery as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            try removeFallbackKey()
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(baseQuery.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        if status == errSecSuccess {
            try removeFallbackKey()
        } else if status == errSecMissingEntitlement {
            try saveFallbackKey(trimmed)
        } else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static var fallbackURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent(".ai-secret")
    }

    private static func loadFallbackKey() -> String? {
        guard let url = fallbackURL,
              let data = try? Data(contentsOf: url),
              let decoded = Data(base64Encoded: data) else { return nil }
        return String(data: decoded, encoding: .utf8)
    }

    private static func saveFallbackKey(_ key: String) throws {
        guard var url = fallbackURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoded = Data(key.utf8).base64EncodedData()
        try encoded.write(to: url, options: [.atomic, .completeFileProtection])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
    }

    private static func removeFallbackKey() throws {
        guard let url = fallbackURL, FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

struct AISettingsView: View {
    @Environment(\.dismiss) private var dismiss
    var presentedModally = false
    var onSaved: (() -> Void)?

    @State private var configuration = AIConfigurationStore.shared.configuration
    @State private var apiKey = AIKeychain.loadAPIKey()
    @State private var showsAPIKey = false
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var testResult: String?
    @State private var testSucceeded = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if presentedModally {
                ReadingNavigationStack { formContent }
            } else {
                formContent
            }
        }
    }

    private var formContent: some View {
        Form {
            Section {
                Picker("服务商预设", selection: $configuration.preset) {
                    ForEach(AIProviderPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .onChange(of: configuration.preset) { next in
                    applyPresetDefaults(next)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("接口地址（Base URL）").font(.caption).foregroundStyle(.secondary)
                    TextField("例如 https://api.deepseek.com/v1", text: $configuration.baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .accessibilityLabel("接口地址")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("模型名称").font(.caption).foregroundStyle(.secondary)
                    TextField("例如 deepseek-chat / gpt-4o-mini", text: $configuration.model)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .accessibilityLabel("模型名称")
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(configuration.preset.requiresAPIKey ? "API Key" : "API Key（本地模型可留空）")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(showsAPIKey ? "隐藏" : "显示") { showsAPIKey.toggle() }
                            .font(.caption)
                    }
                    HStack {
                        Group {
                            if showsAPIKey {
                                TextField("sk-...", text: $apiKey)
                            } else {
                                SecureField("sk-...", text: $apiKey)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .accessibilityLabel("API Key")
                        if !apiKey.isEmpty {
                            Button { apiKey = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除 API Key")
                        }
                    }
                }
            } header: {
                Text("模型接口")
            } footer: {
                Text("支持任何 OpenAI 兼容接口（/v1/chat/completions）。API Key 仅保存在本机钥匙串，不会包含在 WebDAV 或本机书库备份中。")
            }

            Section {
                Button {
                    Task { await runConnectionTest() }
                } label: {
                    HStack {
                        Label(isTesting ? "正在测试连接…" : "测试连接", systemImage: "bolt.horizontal.circle")
                        Spacer()
                        if isTesting { ProgressView() }
                    }
                }
                .disabled(isTesting || isSaving)

                if let testResult {
                    Label(testResult, systemImage: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(testSucceeded ? .green : .red)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    ReadingLabeledContent("随机性（Temperature）", value: String(format: "%.1f", configuration.temperature))
                    Slider(value: $configuration.temperature, in: 0.0...1.5, step: 0.1)
                }
                Picker("请求超时", selection: $configuration.timeoutSeconds) {
                    ForEach([15, 30, 60, 120, 180, 300], id: \.self) { seconds in
                        Text("\(seconds) 秒").tag(seconds)
                    }
                }
                Stepper("整章分段字数：\(configuration.maxChunkCharacters)", value: $configuration.maxChunkCharacters, in: 600...4_000, step: 200)
            } header: {
                Text("生成参数")
            } footer: {
                Text("净化和纠错建议保持较低温度（0.1～0.3），既稳定又不易改动原剧情。")
            }

            Section {
                TextEditor(text: $configuration.customPurifyInstruction)
                    .frame(minHeight: 96)
                    .accessibilityLabel("默认补充要求")
            } header: {
                Text("默认补充要求（可选）")
            } footer: {
                Text("例如“保留角色口癖”“将人名统一为常见译名”等，会在 AI 净化和改写时自动附带。")
            }

            Section {
                Button("恢复默认设置", role: .destructive) {
                    configuration = AIConfiguration()
                    testResult = nil
                }
            }
        }
        .readingScrollDismissesKeyboard()
        .disabled(isSaving)
        .navigationTitle("AI 净化设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if presentedModally {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? "保存中" : "保存") { save() }
                    .disabled(isSaving || isTesting)
            }
        }
        .alert("无法保存 AI 设置", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func applyPresetDefaults(_ preset: AIProviderPreset) {
        testResult = nil
        if preset != .custom {
            configuration.baseURL = preset.defaultBaseURL
            configuration.model = preset.defaultModel
        }
    }

    @MainActor private func runConnectionTest() async {
        isTesting = true
        testResult = nil
        testSucceeded = false
        defer { isTesting = false }
        do {
            let result = try await OpenAICompatibleAIClient().testConnection(
                configuration: configuration,
                apiKey: apiKey
            )
            testSucceeded = true
            let snippet = result.reply.prefix(24)
            testResult = "连接成功（\(result.elapsedMilliseconds) ms），回复：\(snippet)"
        } catch {
            testSucceeded = false
            testResult = error.localizedDescription
        }
    }

    private func save() {
        isSaving = true
        defer { isSaving = false }
        do {
            try AIConfigurationStore.shared.save(configuration)
            try AIKeychain.saveAPIKey(apiKey)
            DiagnosticLog.shared.record(category: "AI", message: "AI 净化配置已保存（模型：\(configuration.model)）")
            onSaved?()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
