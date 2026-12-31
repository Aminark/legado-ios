import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class HttpTTSLibraryModel: ObservableObject {
    static let importContentTypes: [UTType] = [.item]
    @Published private(set) var engines: [HttpTTS] = []
    @Published var errorMessage: String?

    private let openDatabase: @Sendable () throws -> LegadoDatabase

    init(openDatabase: @escaping @Sendable () throws -> LegadoDatabase = { try .shared() }) {
        self.openDatabase = openDatabase
    }

    func load() async {
        do {
            engines = try await Self.loadStoredEngines(openDatabase: openDatabase)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    nonisolated static func loadStoredEngines(
        openDatabase: @Sendable () throws -> LegadoDatabase = { try .shared() }
    ) async throws -> [HttpTTS] {
        let database = try openDatabase()
        let file = Bundle.main.url(forResource: "retiredHttpTTS", withExtension: "json")
        let retired = try file.map { try JSONDecoder().decode([HttpTTS].self, from: Data(contentsOf: $0)) } ?? []
        let unconfigured = retired.filter { engine in
            BookSourceRuntimeStore.shared.get(sourceID: engine.sourceKey, key: "loginInfo").isEmpty
        }
        return try await database.loadHttpTTS(retiring: unconfigured)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func save(_ value: HttpTTS) async {
        guard !value.isRetiredNextEngine else {
            errorMessage = "Next 引擎已停用。"
            return
        }
        var value = value
        value.lastUpdateTime = Int64(Date().timeIntervalSince1970 * 1_000)
        do {
            engines = sorted(try await openDatabase().importHttpTTS([value]))
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func delete(ids: Set<Int64>) async {
        guard !ids.isEmpty else { return }
        do {
            engines = sorted(try await openDatabase().loadHttpTTS(retiring: [], deleting: ids))
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func importFile(_ file: SecurityScopedImportURL) async {
        guard !file.isDirectory else {
            errorMessage = "所选项目是文件夹，请选择朗读引擎 JSON 文件。"
            return
        }
        do {
            let data = try await Task.detached(priority: .userInitiated) { try file.readData() }.value
            await importData(data)
        } catch {
            errorMessage = "无法读取朗读引擎文件“\(file.url.lastPathComponent)”：\(error.localizedDescription)"
        }
    }

    func importText(_ text: String) async -> String? {
        do {
            let input = try RuleImportInput.parse(text, kind: "httpTTS")
            try await merge(input.documentData())
            return nil
        } catch { return error.localizedDescription }
    }

    func importData(_ data: Data) async {
        do {
            try await merge(data)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func merge(_ data: Data) async throws {
        let imported = try await Task.detached(priority: .userInitiated) { try HttpTTSImporter.decode(data) }.value
        engines = sorted(try await openDatabase().importHttpTTS(imported))
    }

    func exportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(engines)
    }

    private func sorted(_ values: [HttpTTS]) -> [HttpTTS] {
        values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct HttpTTSManagementView: View {
    @EnvironmentObject private var model: HttpTTSLibraryModel
    @State private var showsTextImport = false
    @StateObject private var edgePreview = ReaderSpeechController(preview: true)
    @AppStorage("appTtsEngine") private var appTTSEngine = ""
    @AppStorage("edgeTtsVoice") private var edgeSpeechVoice = EdgeSpeechVoice.xiaoxiao
    @State private var editing: HttpTTS?
    @State private var exportsFile = false
    @State private var exportDocument = HttpTTSJSONDocument(data: Data("[]".utf8))
    @State private var offlineInstallation = OfflineSpeechSynthesizer.InstallationState.checking

    var body: some View {
        List {
            Section {
                EdgeSpeechVoicePicker(selection: $edgeSpeechVoice)
                Button(edgePreview.hasActivePlayback ? "停止 Edge 试听" : "试听 Edge 语音",
                       systemImage: edgePreview.hasActivePlayback ? "stop.fill" : "play.fill") {
                    edgePreview.toggleSynthesized(.edge(edgeSpeechVoice), text: "你好，你正在试听微软 Edge 的中文朗读语音。")
                }
                if appTTSEngine == EdgeSpeechSynthesizer.engineTag {
                    Label("已设为全局朗读引擎", systemImage: "checkmark").foregroundStyle(.secondary)
                } else {
                    Button("设为全局朗读引擎") { appTTSEngine = EdgeSpeechSynthesizer.engineTag }
                }
                if let error = edgePreview.errorMessage {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text(EdgeSpeechSynthesizer.engineName)
            } footer: {
                Text("需要联网，所朗读的文字会发送给微软进行语音合成。")
            }
            Section {
                OfflineSpeechModelControls(installation: offlineInstallation, includesPreview: true)
            } header: {
                Text(OfflineSpeechSynthesizer.engineName)
            } footer: {
                Text("下载一次即可离线朗读，书籍正文留在设备上。")
            }
            Section("离线多音色语音包") {
                VoiceBankControls()
            }
            Section("自定义 HTTP TTS 引擎") {
                let engines = model.engines
                ForEach(engines) { engine in
                    Button {
                        editing = engine
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(engine.name).foregroundStyle(.primary)
                            Text(engine.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .onDelete { offsets in
                    let ids = Set(offsets.map { engines[$0].id })
                    Task { await model.delete(ids: ids) }
                }
                if model.engines.isEmpty {
                    Text("没有自定义 HTTP TTS 引擎。导入支持 JSON、URL 或阅读口令。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("在线朗读引擎")
        .onChange(of: edgeSpeechVoice) { _ in edgePreview.stop() }
        .onDisappear { edgePreview.stop() }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("新建", systemImage: "plus") { editing = HttpTTS() }
                Menu("更多", systemImage: "ellipsis.circle") {
                    Button("粘贴 JSON、URL 或阅读口令", systemImage: "doc.on.clipboard") { showsTextImport = true }
                    Button("导入", systemImage: "square.and.arrow.down") {
                        ReadingDocumentPickerPresenter.present(
                            contentTypes: HttpTTSLibraryModel.importContentTypes,
                            allowsMultipleSelection: false
                        ) { files in
                            guard let file = files.first else { return }
                            Task { await model.importFile(file) }
                        }
                    }
                    Button("导出", systemImage: "square.and.arrow.up") {
                        do {
                            exportDocument = .init(data: try model.exportData())
                            exportsFile = true
                        } catch { model.errorMessage = error.localizedDescription }
                    }
                    Button("清除朗读缓存", systemImage: "trash") {
                        Task {
                            await HttpTTSAudioCache.shared.clear()
                        }
                    }
                }
            }
        }
        .task { await model.load() }
        .task {
            for await state in await OfflineSpeechSynthesizer.shared.installationUpdates() {
                offlineInstallation = state
            }
        }
        .sheet(isPresented: $showsTextImport) {
            RuleTextImportSheet(title: "导入朗读引擎", submit: model.importText)
        }
        .sheet(item: $editing) { engine in
            ReadingNavigationStack {
                HttpTTSEditorView(engine: engine) { value in
                    Task { await model.save(value) }
                }
            }
        }
        .fileExporter(
            isPresented: $exportsFile,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "httpTTS"
        ) { result in
            if case .failure(let error) = result { model.errorMessage = error.localizedDescription }
        }
        .alert("在线朗读引擎", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct EdgeSpeechVoicePicker: View {
    @Binding var selection: EdgeSpeechVoice

    var body: some View {
        NavigationLink {
            EdgeSpeechVoiceList(selection: $selection)
        } label: {
            HStack {
                Text("Edge 音色")
                Spacer()
                Text(selection.name).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
    }
}

private struct EdgeSpeechVoiceList: View {
    @Binding var selection: EdgeSpeechVoice
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(EdgeSpeechVoice.allCases) { voice in
            Button {
                selection = voice
                dismiss()
            } label: {
                HStack {
                    Text(voice.name).foregroundStyle(.primary)
                    Spacer()
                    if voice == selection {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(voice == selection ? .isSelected : [])
        }
        .navigationTitle("Edge 音色")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct OfflineSpeechModelControls: View {
    let installation: OfflineSpeechSynthesizer.InstallationState
    var includesPreview = false
    @AppStorage("appTtsEngine") private var appTTSEngine = ""
    @StateObject private var preview = ReaderSpeechController(preview: true)

    var body: some View {
        Group {
            switch installation {
            case .checking:
                ProgressView("正在检查离线语音…")
            case .installed:
                if includesPreview {
                    Button(preview.hasActivePlayback ? "停止试听" : "试听离线中文语音", systemImage: preview.hasActivePlayback ? "stop.fill" : "play.fill") {
                        preview.toggleSynthesized(.offline, text: "你好，语音已经下载完成。现在可以离线朗读这本书。")
                    }
                    if appTTSEngine == OfflineSpeechSynthesizer.engineTag {
                        Label("已设为全局朗读引擎", systemImage: "checkmark")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("设为全局朗读引擎") { appTTSEngine = OfflineSpeechSynthesizer.engineTag }
                    }
                    if let error = preview.errorMessage {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
            case .downloading(let bytes):
                let total = max(OfflineSpeechSynthesizer.downloadByteCount, 1)
                let clamped = min(max(bytes, 0), total)
                let percentage = clamped * 100 / total
                ProgressView(value: Double(clamped), total: Double(total)) {
                    Text(clamped == 0 ? "正在连接离线语音服务器…" : "正在下载 MeloTTS")
                } currentValueLabel: {
                    Text(String(format: "%lld%% · %.1f / %.1f MB", percentage, Double(clamped) / 1_000_000, Double(total) / 1_000_000))
                        .monospacedDigit()
                }
                .progressViewStyle(.linear)
                Button("取消下载", role: .destructive) {
                    Task { await OfflineSpeechSynthesizer.shared.cancelInstallation() }
                }
            case .verifying:
                ProgressView("正在校验并安装 MeloTTS…")
            case .unavailable, .failed:
                Button("下载 MeloTTS（约 75 MB）", systemImage: "arrow.down.circle") {
                    Task { try? await OfflineSpeechSynthesizer.shared.install() }
                }
                if case .failed(let error) = installation {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .onDisappear { preview.stop() }
    }
}

private struct HttpTTSEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var engine: HttpTTS
    let onSave: (HttpTTS) -> Void
    @StateObject private var speech = ReaderSpeechController(preview: true)
    @State private var testText = "这是一段在线朗读引擎测试文本。"
    @State private var loginInfo: String
    @State private var committedLoginInfo: String
    @State private var didSyncTestLoginInfo = false
    @State private var didSave = false
    @State private var showsLoginForm = false

    init(engine: HttpTTS, onSave: @escaping (HttpTTS) -> Void) {
        _engine = State(initialValue: engine)
        self.onSave = onSave
        let storedLoginInfo = BookSourceRuntimeStore.shared.get(sourceID: engine.sourceKey, key: "loginInfo")
        _loginInfo = State(initialValue: storedLoginInfo)
        _committedLoginInfo = State(initialValue: storedLoginInfo)
    }

    var body: some View {
        Form {
            Section("基本") {
                TextField("名称", text: $engine.name)
                TextEditor(text: $engine.url).frame(minHeight: 110)
                TextField("Content-Type 正则", text: optional(\.contentType))
                TextField("并发率", text: optional(\.concurrentRate))
                Toggle("启用 Cookie", isOn: optionalBool(\.enabledCookieJar))
            }
            Section("请求与脚本") {
                fieldLabel("Header")
                TextEditor(text: optional(\.header)).frame(minHeight: 80)
                fieldLabel("JS 库")
                TextEditor(text: optional(\.jsLib)).frame(minHeight: 100)
                fieldLabel("登录地址/脚本")
                TextEditor(text: optional(\.loginUrl)).frame(minHeight: 80)
                fieldLabel("登录 UI")
                TextEditor(text: optional(\.loginUi)).frame(minHeight: 80)
                fieldLabel("登录信息 JSON")
                TextEditor(text: $loginInfo).frame(minHeight: 80)
                if engine.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                    Button("打开登录表单", systemImage: "key.fill") { showsLoginForm = true }
                }
                fieldLabel("登录检查 JS")
                TextEditor(text: optional(\.loginCheckJs)).frame(minHeight: 100)
            }
            Section("测试") {
                TextField("测试文本", text: $testText)
                Button(speech.hasActivePlayback ? "停止测试" : "播放测试", systemImage: speech.hasActivePlayback ? "stop.fill" : "play.fill") {
                    if !speech.hasActivePlayback {
                        BookSourceRuntimeStore.shared.put(sourceID: engine.sourceKey, key: "loginInfo", value: loginInfo)
                        didSyncTestLoginInfo = true
                    }
                    speech.configure(followsSystemRate: false, speechRate: 5, readByPage: true, streamsHTTPAudio: true)
                    speech.toggleHTTP(engine: engine, text: testText)
                }
                if let error = speech.errorMessage { Text(error).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle(engine.name.isEmpty ? "新建在线朗读引擎" : engine.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    BookSourceRuntimeStore.shared.put(sourceID: engine.sourceKey, key: "loginInfo", value: loginInfo)
                    committedLoginInfo = loginInfo
                    didSave = true
                    onSave(engine)
                    dismiss()
                }
                    .disabled(engine.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || engine.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .sheet(isPresented: $showsLoginForm) {
            ReadingNavigationStack {
                SourceCredentialsForm(source: engine.bookSourceAdapter) { value in
                    loginInfo = value
                    committedLoginInfo = value
                }
            }
        }
        .onDisappear {
            speech.stop()
            if !didSave, didSyncTestLoginInfo {
                BookSourceRuntimeStore.shared.put(sourceID: engine.sourceKey, key: "loginInfo", value: committedLoginInfo)
            }
        }
    }

    private func fieldLabel(_ value: String) -> some View {
        Text(value).font(.subheadline.weight(.medium))
    }

    private func optional(_ keyPath: WritableKeyPath<HttpTTS, String?>) -> Binding<String> {
        Binding(get: { engine[keyPath: keyPath] ?? "" }, set: { engine[keyPath: keyPath] = $0.isEmpty ? nil : $0 })
    }

    private func optionalBool(_ keyPath: WritableKeyPath<HttpTTS, Bool?>) -> Binding<Bool> {
        Binding(get: { engine[keyPath: keyPath] == true }, set: { engine[keyPath: keyPath] = $0 })
    }
}

private struct HttpTTSJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
final class VoiceBankLibrary: ObservableObject {
    static let shared = VoiceBankLibrary()
    @Published private(set) var states: [VoiceBank: OfflineSpeechSynthesizer.InstallationState] = [:]
    var installed: [VoiceBank] { VoiceBank.allCases.filter { states[$0] == .installed } }

    private init() {
        for bank in VoiceBank.allCases {
            Task {
                for await state in await bank.engine.installationUpdates() {
                    states[bank] = state
                }
            }
        }
    }

    func refresh() async {
        for bank in VoiceBank.allCases where states[bank] == nil {
            let state = await bank.engine.currentInstallationState()
            if states[bank] == nil { states[bank] = state }
        }
    }

    func choose(_ speaker: Int, in bank: VoiceBank) {
        objectWillChange.send()
        UserDefaults.standard.set(speaker, forKey: bank.tag + ".speaker")
    }
}

struct VoiceNumberPicker: View {
    let bank: VoiceBank
    @Binding var speaker: Int
    var body: some View {
        VStack {
            Stepper("音色 \(speaker + 1) / \(bank.count)", value: $speaker, in: 0...(bank.count - 1))
                .monospacedDigit()
            Slider(value: Binding(get: { Double(speaker) }, set: { speaker = Int($0.rounded()) }),
                   in: 0...Double(bank.count - 1), step: 1)
                .accessibilityLabel("音色编号").accessibilityValue("\(speaker + 1)")
        }
    }
}

struct VoiceBankControls: View {
    @ObservedObject private var library = VoiceBankLibrary.shared
    @StateObject private var preview = ReaderSpeechController(preview: true)
    @AppStorage("appTtsEngine") private var global = ""
    @State private var removing: VoiceBank?
    @State private var audition: OfflineVoice?

    var body: some View {
        ForEach(VoiceBank.allCases) { bank in
            VStack(alignment: .leading, spacing: 10) {
                Text("\(bank.title) · \(bank.count) 种音色").font(.headline)
                controls(bank, library.states[bank] ?? .checking)
            }
            .padding(.vertical, 6)
            .buttonStyle(.borderless)
        }
        Text("按需下载，离线合成。多人朗读可为每个角色单独选音色。不同语音包之间切换需要重新加载模型。")
            .font(.footnote).foregroundStyle(.secondary)
            .onDisappear { preview.stop() }
            .alert(item: $removing) { bank in
                Alert(title: Text("删除 \(bank.title) 语音包？"), message: Text("再次使用这个语音包的角色前需要重新下载。"),
                      primaryButton: .destructive(Text("删除")) {
                          preview.stop()
                          if global == bank.tag { global = "" }
                          Task { await bank.engine.uninstall() }
                      }, secondaryButton: .cancel(Text("取消")))
            }
    }

    @ViewBuilder
    private func controls(_ bank: VoiceBank, _ state: OfflineSpeechSynthesizer.InstallationState) -> some View {
        let bytes = bank.files.reduce(Int64(0)) { $0 + $1.bytes }
        switch state {
        case .checking: ProgressView("正在检查…")
        case .verifying: ProgressView("校验中…")
        case .downloading(let received):
            ProgressView(value: Double(received), total: Double(bytes))
            Button("取消下载") { Task { await bank.engine.cancelInstallation() } }
        case .failed, .unavailable:
            if case .failed(let reason) = state { Text(reason).font(.caption).foregroundStyle(.red) }
            Button("下载（\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))）", systemImage: "arrow.down.circle") {
                Task { try? await bank.engine.install() }
            }
        case .installed:
            let voice = bank.preferred
            VoiceNumberPicker(bank: bank, speaker: Binding(get: { voice.speaker }, set: {
                preview.stop()
                library.choose($0, in: bank)
            }))
            HStack {
                Button(audition == voice && preview.hasActivePlayback ? "停止" : "试听") {
                    if audition != voice { preview.stop() }
                    audition = voice
                    preview.toggleSynthesized(.bank(voice), text: "晨光透过窗帘，照亮了书桌上摊开的书。")
                }
                Spacer()
                Button(global == bank.tag ? "全局使用中" : "设为全局") { global = bank.tag }.disabled(global == bank.tag)
                Spacer()
                Button("删除", role: .destructive) { removing = bank }
            }
            if audition == voice, let error = preview.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }
}
