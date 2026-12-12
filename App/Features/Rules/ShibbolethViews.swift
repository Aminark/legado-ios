import SwiftUI
import UIKit

@MainActor
final class ShibbolethClipboard: ObservableObject {
    struct Request {
        let decoded: LegadoShibboleth.Decoded
        let kind: LegadoShibboleth.Kind
    }

    @Published var request: Request?
    @Published var message: String?
    private var lastChange: Int?
    private var importing = false

    func startObserving() {
        lastChange = UIPasteboard.general.changeCount
    }

    func copy(_ text: String) {
        UIPasteboard.general.string = text
        startObserving()
    }

    func read(automatically: Bool = false, for target: LegadoShibboleth.Kind? = nil) {
        guard !importing, request == nil, message == nil else { return }
        let pasteboard = UIPasteboard.general
        if automatically, lastChange == pasteboard.changeCount { return }
        // Mark before reading. A system paste prompt may change the scene phase.
        lastChange = pasteboard.changeCount
        let text = pasteboard.string ?? ""
        if automatically, !text.contains("#L:") { return }
        do {
            let decoded = try LegadoShibboleth.validated(text)
            let kind = decoded.typeCode.isEmpty ? (target ?? .bookSource) : decoded.kind
            guard let kind, kind != .dictRule, kind != .textTocRule else {
                if !automatically {
                    message = decoded.kind == .textTocRule ? "请在 TXT 目录规则中粘贴此口令。" : "暂不支持导入此类型的阅读口令。"
                }
                return
            }
            if let target, target != kind {
                message = "阅读口令类型不匹配。请在\(kind.title)导入页粘贴此口令。"
                return
            }
            request = Request(decoded: decoded, kind: kind)
        } catch {
            if !automatically || LegadoShibboleth.decode(text)?.isExpired == true {
                message = error.localizedDescription
            }
        }
    }

    func confirm(_ item: Request, bookSources: SourceLibraryModel, rss: RSSLibraryModel,
                 rules: ReplaceRuleLibraryModel, tts: HttpTTSLibraryModel) async {
        guard !importing else { return }
        importing = true
        defer { importing = false }
        // Revalidate at confirmation. A URL fragment such as #requestWithoutUA
        // in a shared link must not turn into an import option.
        let token = item.decoded.token
        switch item.kind {
        case .bookSource:
            await bookSources.previewInput(token)
        case .rssSource:
            message = await rss.importText(token, reportError: false) ?? "订阅源已导入。"
        case .replaceRule:
            message = await rules.importText(token, report: false).detail
        case .httpTTS:
            message = await tts.importText(token) ?? "朗读引擎已导入。"
        case .dictRule, .textTocRule:
            break
        }
    }
}

struct ShibbolethGenerator: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var clipboard: ShibbolethClipboard
    @State private var url: String
    @State private var kind: LegadoShibboleth.Kind
    @State private var copied = false
    private let allowsTypeSelection: Bool
    @State private var seed = UInt64.random(in: .min ... .max)

    init(url: String = "", kind: LegadoShibboleth.Kind = .bookSource, allowsTypeSelection: Bool = true) {
        _url = State(initialValue: url)
        _kind = State(initialValue: kind)
        self.allowsTypeSelection = allowsTypeSelection
    }

    private var token: String? {
        let text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("https://"), !text.contains(where: \.isWhitespace),
              let parsed = URL(string: text), parsed.host?.isEmpty == false,
              parsed.user == nil, parsed.password == nil else { return nil }
        let token = LegadoShibboleth.encode(url: text, kind: kind, seed: seed)
        guard LegadoShibboleth.decode(token)?.url == parsed else { return nil }
        return token
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    if allowsTypeSelection {
                        Picker("规则类型", selection: $kind) {
                            ForEach(LegadoShibboleth.Kind.allCases, id: \.self) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                    }
                    ReadingTextField("https://example.com/rules.json", text: $url, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                } header: {
                    Text("在线规则 URL")
                } footer: {
                    Text("请填写可直接下载规则的 HTTPS 地址。口令包含完整链接，请勿分享含有私密信息的地址。")
                }
                if let token {
                    Section("阅读口令") {
                        Text(token).textSelection(.enabled)
                        Button(copied ? "已复制" : "复制口令", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            clipboard.copy(token)
                            copied = true
                        }
                        ReadingShareLink(item: token) { Label("分享口令", systemImage: "square.and.arrow.up") }
                    }
                } else if !url.isEmpty {
                    Text("地址无效。安卓阅读只能自动识别以 https:// 开头的口令链接。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .onChange(of: url) { _ in copied = false }
            .onChange(of: kind) { _ in copied = false }
            .navigationTitle("生成阅读口令")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

struct RuleTextImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var importing = false
    @State private var error: String?
    let title: String
    let submit: (String) async -> String?

    var body: some View {
        ReadingNavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("支持 JSON、URL 或阅读口令").font(.footnote).foregroundStyle(.secondary)
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                TextEditor(text: $text)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .font(.system(.body, design: .monospaced))
            }
            .padding()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importing ? "导入中…" : "导入") {
                        importing = true
                        error = nil
                        Task {
                            error = await submit(text)
                            importing = false
                            if error == nil { dismiss() }
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .disabled(importing)
            .interactiveDismissDisabled(importing)
        }
    }
}
