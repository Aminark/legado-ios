import Foundation
import Security
import SwiftUI
import UIKit

enum LocalServerKeychain {
    private static let service = "com.epiboly.legado.localServer"
    private static let account = "bearer-token"

    static func loadOrCreateToken() -> String {
        let existing = loadToken()
        if !existing.isEmpty { return existing }
        let generated = LocalServerNetworkInfo.generateBearerToken()
        try? saveToken(generated)
        return generated
    }

    static func loadToken() -> String {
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
        return loadFallbackToken() ?? ""
    }

    static func saveToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(baseQuery.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        if status == errSecSuccess {
            try removeFallbackToken()
        } else if status == errSecMissingEntitlement {
            try saveFallbackToken(trimmed)
        } else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static var fallbackURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Legado", isDirectory: true)
            .appendingPathComponent(".local-server-secret")
    }

    private static func loadFallbackToken() -> String? {
        guard let url = fallbackURL,
              let data = try? Data(contentsOf: url),
              let decoded = Data(base64Encoded: data) else { return nil }
        return String(data: decoded, encoding: .utf8)
    }

    private static func saveFallbackToken(_ token: String) throws {
        guard var url = fallbackURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(token.utf8).base64EncodedData().write(to: url, options: [.atomic, .completeFileProtection])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
    }

    private static func removeFallbackToken() throws {
        guard let url = fallbackURL, FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

private final class AppLocalServerDataProvider: LocalServerDataProvider, @unchecked Sendable {
    private weak var bookLibrary: BookLibraryModel?
    private weak var sourceLibrary: SourceLibraryModel?
    private weak var replaceRules: ReplaceRuleLibraryModel?
    private weak var readingActivity: ReadingActivityModel?

    init(
        bookLibrary: BookLibraryModel,
        sourceLibrary: SourceLibraryModel,
        replaceRules: ReplaceRuleLibraryModel,
        readingActivity: ReadingActivityModel
    ) {
        self.bookLibrary = bookLibrary
        self.sourceLibrary = sourceLibrary
        self.replaceRules = replaceRules
        self.readingActivity = readingActivity
    }

    func loadBooks() async throws -> [Book] {
        guard let bookLibrary else { return [] }
        return await MainActor.run { bookLibrary.books }
    }

    func loadBookGroups() async throws -> [BookGroup] {
        guard let bookLibrary else { return [] }
        return await MainActor.run { bookLibrary.groups }
    }

    func loadChapters(book: Book) async throws -> [BookChapter] {
        if book.origin == "local" {
            let stored = (try? await AppBookChapterRepository.live().load(bookURL: book.bookUrl)) ?? []
            if !stored.isEmpty { return stored }
            return try await Task.detached {
                try LocalBookService.live().loadChapters(book: book).chapters
            }.value
        }
        return try await AppBookChapterRepository.live().load(bookURL: book.bookUrl)
    }

    func readChapterContent(book: Book, chapter: BookChapter) async throws -> String {
        let coordinator = ChapterContentCoordinator(cache: .live())
        if book.origin == "local" {
            if let override = await coordinator.cachedEditedOverride(book: book, chapter: chapter) {
                return override.report.content
            }
            let report = try await Task.detached {
                try LocalBookService.live().loadContent(book: book, chapter: chapter)
            }.value
            return report.content
        }
        if let entry = try await ChapterContentCache.live().load(bookURL: book.bookUrl, chapterURL: chapter.url),
           entry.sourceID == nil || entry.sourceID == book.origin {
            return entry.content
        }
        let sources = try await loadBookSources()
        guard let source = sources.first(where: { $0.id == book.origin }) else {
            throw LocalServerError.notFound("本章尚未缓存，且找不到对应书源。")
        }
        let loaded = await coordinator.load(book: book, chapter: chapter, source: source)
        if let err = loaded.report.diagnostics.first(where: { $0.severity == .error })?.message,
           loaded.report.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LocalServerError.badRequest(err)
        }
        return loaded.report.content
    }

    func searchPassages(query: String, bookURL: String?, limit: Int) async throws -> [LocalPassageHit] {
        let books = try await loadBooks()
        let targets = bookURL.map { targetURL in books.filter { $0.bookUrl == targetURL } } ?? books
        let rules = try await loadReplaceRules()
        let search = try LibraryPassageSearch(cache: .live())
        for book in targets {
            let chapters = (try? await loadChapters(book: book)) ?? []
            guard !chapters.isEmpty else { continue }
            try? await search.collect(book: book, chapters: chapters, rules: rules)
        }
        let hits = try await search.matches(query, limit: limit)
        let booksByID = Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return hits.map { hit in
            LocalPassageHit(
                bookUrl: hit.bookID,
                bookName: booksByID[hit.bookID]?.name ?? hit.bookID,
                chapterIndex: hit.chapterOffset,
                chapterTitle: hit.title,
                position: hit.position,
                excerpt: hit.excerpt
            )
        }
    }

    func loadBookmarks(query: String?, bookName: String?) async throws -> [Bookmark] {
        guard let readingActivity else { return [] }
        let all = await MainActor.run { readingActivity.bookmarks }
        let service = ReadingActivityService()
        var filtered = service.sortedBookmarks(all)
        if let bookName, !bookName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filtered = filtered.filter { $0.bookName.localizedCaseInsensitiveContains(bookName) }
        }
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filtered = service.filteredBookmarks(filtered, query: query)
        }
        return filtered
    }

    func loadReadRecords() async throws -> [ReadRecord] {
        guard let readingActivity else { return [] }
        return await MainActor.run { readingActivity.readRecords }
    }

    func loadBookSources() async throws -> [BookSource] {
        guard let sourceLibrary else { return [] }
        return await MainActor.run { sourceLibrary.sources }
    }

    func loadReplaceRules() async throws -> [ReplaceRule] {
        guard let replaceRules else { return [] }
        return await MainActor.run { replaceRules.rules }
    }

    func saveBookProgress(bookURL: String, chapterIndex: Int, chapterPos: Int, chapterTitle: String?) async throws {
        guard let bookLibrary else { throw LocalServerError.badRequest("书架未就绪。") }
        let books = await MainActor.run { bookLibrary.books }
        guard let book = books.first(where: { $0.bookUrl == bookURL }) else {
            throw LocalServerError.notFound("书架中不存在该书籍。")
        }
        let chapters = (try? await loadChapters(book: book)) ?? []
        let targetChapter = chapters.indices.contains(chapterIndex)
            ? chapters[chapterIndex]
            : BookChapter(url: book.bookUrl, title: chapterTitle ?? book.durChapterTitle ?? "第 \(chapterIndex + 1) 章", bookUrl: book.bookUrl, index: chapterIndex)
        await bookLibrary.updateProgress(for: book, chapter: targetChapter, position: max(0, chapterPos))
    }

    func updateBookRemark(bookURL: String, remark: String) async throws {
        guard let bookLibrary else { throw LocalServerError.badRequest("书架未就绪。") }
        let books = await MainActor.run { bookLibrary.books }
        guard let book = books.first(where: { $0.bookUrl == bookURL }) else {
            throw LocalServerError.notFound("书架中不存在该书籍。")
        }
        let ok = await bookLibrary.updateRemark(remark, for: book)
        if !ok { throw LocalServerError.badRequest("保存书籍备注失败。") }
    }

    func saveHighlightNote(book: Book, chapter: BookChapter, quote: String, note: String) async throws -> Bookmark {
        guard let readingActivity else { throw LocalServerError.badRequest("笔记模块未就绪。") }
        let text = quote.isEmpty ? note : quote
        if let saved = await readingActivity.addHighlight(
            book: book,
            chapter: chapter,
            position: 0,
            length: max(1, text.utf16.count),
            quote: text,
            color: .amber,
            note: note
        ) {
            return saved
        }
        throw LocalServerError.badRequest("保存书摘笔记失败。")
    }

    func saveReplaceRules(_ rules: [ReplaceRule]) async throws -> Int {
        guard let replaceRules else { throw LocalServerError.badRequest("规则模块未就绪。") }
        var saved = 0
        for var rule in rules {
            let identity = await MainActor.run { replaceRules.newRule() }
            if rule.id == 0 { rule.id = identity.id }
            if rule.sortOrder == Int.min { rule.sortOrder = identity.sortOrder }
            if await replaceRules.save(rule) { saved += 1 }
        }
        return saved
    }

    func saveBookSources(_ sources: [BookSource]) async throws -> Int {
        guard let sourceLibrary else { throw LocalServerError.badRequest("书源模块未就绪。") }
        var saved = 0
        for source in sources {
            if await sourceLibrary.saveSource(source) { saved += 1 }
        }
        return saved
    }

    func debugBookSource(url: String, keyword: String) async throws -> BookSourceDebugReport {
        let sources = try await loadBookSources()
        guard let source = sources.first(where: { $0.bookSourceUrl == url }) else {
            throw LocalServerError.notFound("找不到书源：\(url)")
        }
        return await BookSourceDebugger().run(source: source, keyword: keyword)
    }

    func uploadLocalBook(filename: String, data: Data) async throws -> LocalBookImportReport {
        guard let bookLibrary else { throw LocalServerError.badRequest("书架未就绪。") }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("legado-lan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let tempFile = tempDir.appendingPathComponent(safeName)
        guard LocalBookService.supports(tempFile) else {
            throw LocalBookError.unsupportedFormat
        }
        try data.write(to: tempFile, options: .atomic)
        let previewReport = try await Task.detached {
            try LocalBookService.live().openFile(at: tempFile)
        }.value

        await bookLibrary.importLocalFiles([tempFile])
        if let err = await MainActor.run(body: { bookLibrary.errorMessage }) {
            await MainActor.run { bookLibrary.clearError() }
            throw LocalServerError.badRequest(err)
        }
        return previewReport
    }
}

@MainActor
final class LocalServerController: ObservableObject {
    static let shared = LocalServerController()

    @Published var configuration = LocalServerConfigurationStore.shared.configuration
    @Published var bearerToken = LocalServerKeychain.loadOrCreateToken()
    @Published private(set) var isRunning = false
    @Published private(set) var boundPort: UInt16?
    @Published private(set) var lanAddress: String?
    @Published private(set) var auditEntries: [LocalServerAuditEntry] = []
    @Published var errorMessage: String?

    private var server: LocalHTTPServer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var managedIdleTimer = false

    private init() {
        lanAddress = LocalServerNetworkInfo.primaryLANIPv4Address()
    }

    var displayHost: String {
        if configuration.bindLoopbackOnly { return "127.0.0.1" }
        return lanAddress ?? "127.0.0.1"
    }

    var baseURLString: String {
        let activePort = boundPort ?? configuration.port
        return "http://\(displayHost):\(activePort)"
    }

    var mcpEndpointString: String {
        "\(baseURLString)/mcp"
    }

    var mcpClientConfigJSON: String {
        var serverEntry: [String: Any] = [
            "type": "http",
            "url": mcpEndpointString
        ]
        if configuration.requireToken {
            serverEntry["headers"] = ["Authorization": "Bearer \(bearerToken)"]
        }
        let root: [String: Any] = ["mcpServers": ["legado-ios": serverEntry]]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    func refreshNetworkAddress() {
        lanAddress = LocalServerNetworkInfo.primaryLANIPv4Address()
    }

    func saveConfiguration() {
        do {
            try LocalServerConfigurationStore.shared.save(configuration)
            syncIdleTimer()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func regenerateToken() {
        let next = LocalServerNetworkInfo.generateBearerToken()
        do {
            try LocalServerKeychain.saveToken(next)
            bearerToken = next
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearAuditLog() {
        auditEntries.removeAll()
    }

    func start(
        bookLibrary: BookLibraryModel,
        sourceLibrary: SourceLibraryModel,
        replaceRules: ReplaceRuleLibraryModel,
        readingActivity: ReadingActivityModel
    ) async {
        errorMessage = nil
        do {
            let validated = try configuration.validated()
            try LocalServerConfigurationStore.shared.save(validated)
            configuration = validated
            refreshNetworkAddress()

            let provider = AppLocalServerDataProvider(
                bookLibrary: bookLibrary,
                sourceLibrary: sourceLibrary,
                replaceRules: replaceRules,
                readingActivity: readingActivity
            )
            let router = LocalAPIRouter(
                provider: provider,
                configurationProvider: { LocalServerConfigurationStore.shared.configuration },
                tokenProvider: { LocalServerKeychain.loadOrCreateToken() },
                onAudit: { [weak self] entry in
                    await MainActor.run {
                        self?.appendAudit(entry)
                    }
                }
            )
            let newServer = LocalHTTPServer { request in
                await router.handle(request)
            }
            let port = try await newServer.start(port: validated.port, loopbackOnly: validated.bindLoopbackOnly)
            server = newServer
            boundPort = port
            isRunning = true
            syncIdleTimer()
            DiagnosticLog.shared.record(category: "本地服务", message: "MCP / Web 服务已启动（端口 \(port)）")
        } catch {
            isRunning = false
            boundPort = nil
            syncIdleTimer()
            errorMessage = error.localizedDescription
        }
    }

    func stop() async {
        await server?.stop()
        server = nil
        boundPort = nil
        isRunning = false
        syncIdleTimer()
        endBackgroundTask()
        DiagnosticLog.shared.record(category: "本地服务", message: "MCP / Web 服务已停止")
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            if isRunning {
                // Release idle timer immediately and allow in-flight requests a short grace period.
                setIdleTimer(false)
                if backgroundTask == .invalid {
                    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "LegadoLocalServer") { [weak self] in
                        Task { @MainActor in
                            await self?.stop()
                        }
                    }
                }
            }
        case .active:
            endBackgroundTask()
            refreshNetworkAddress()
            syncIdleTimer()
        default:
            break
        }
    }

    private func appendAudit(_ entry: LocalServerAuditEntry) {
        auditEntries.insert(entry, at: 0)
        if auditEntries.count > 100 {
            auditEntries.removeLast(auditEntries.count - 100)
        }
    }

    private func syncIdleTimer() {
        setIdleTimer(isRunning && configuration.keepScreenAwake)
    }

    private func setIdleTimer(_ disabled: Bool) {
        if disabled {
            UIApplication.shared.isIdleTimerDisabled = true
            managedIdleTimer = true
        } else if managedIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = false
            managedIdleTimer = false
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

struct LocalServerView: View {
    @EnvironmentObject private var bookLibrary: BookLibraryModel
    @EnvironmentObject private var sourceLibrary: SourceLibraryModel
    @EnvironmentObject private var replaceRules: ReplaceRuleLibraryModel
    @EnvironmentObject private var readingActivity: ReadingActivityModel
    @ObservedObject private var controller = LocalServerController.shared

    @State private var portText = String(LocalServerController.shared.configuration.port)
    @State private var showsToken = false
    @State private var copiedNotice: String?
    @State private var isToggling = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Circle()
                        .fill(controller.isRunning ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(controller.isRunning ? "服务运行中" : "服务已停止")
                            .font(.headline)
                        Text(controller.isRunning ? controller.baseURLString : "开启后可通过局域网浏览器或 AI Agent（MCP）访问")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(controller.isRunning ? "停止" : "启动") {
                        Task { await toggleServer() }
                    }
                    .readingProminentButtonStyle()
                    .disabled(isToggling)
                }
                .padding(.vertical, 4)

                if let copiedNotice {
                    Label(copiedNotice, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            } header: {
                Text("状态")
            } footer: {
                Text("受 iOS 系统后台限制，建议在局域网传书或连接 AI Agent 调试时保持本页在前台开启。")
            }

            Section {
                copyableRow(title: "网页工作台 / Web API", value: controller.baseURLString)
                copyableRow(title: "MCP 端点（Streamable HTTP）", value: controller.mcpEndpointString)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Bearer Token").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(showsToken ? "隐藏" : "显示") { showsToken.toggle() }
                            .font(.caption)
                        Button("复制") { copy(controller.bearerToken, label: "Bearer Token 已复制") }
                            .font(.caption)
                        Button("重置") { controller.regenerateToken(); copiedNotice = "已生成新的 Bearer Token" }
                            .font(.caption)
                    }
                    Text(showsToken ? controller.bearerToken : String(repeating: "•", count: 16))
                        .font(.footnote.monospaced())
                        .foregroundStyle(.primary)
                }

                Button {
                    copy(controller.mcpClientConfigJSON, label: "MCP 客户端配置 JSON 已复制")
                } label: {
                    Label("复制 MCP 客户端配置（Claude Code / Cursor）", systemImage: "doc.on.doc")
                }
            } header: {
                Text("连接信息")
            } footer: {
                Text("在电脑浏览器打开「网页工作台」可直接拖拽上传 TXT / EPUB / CBZ / ZIP 漫画包；在支持 Streamable HTTP 的 MCP 客户端中填入上方 JSON 即可直接查询书架、正文与笔记。")
            }

            Section {
                HStack {
                    Text("监听端口")
                    Spacer()
                    TextField("1122", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                        .disabled(controller.isRunning)
                        .onChange(of: portText) { value in
                            if let parsed = UInt16(value), parsed >= 1024 {
                                controller.configuration.port = parsed
                                controller.saveConfiguration()
                            }
                        }
                }
                Toggle("允许外部写入与真机调试", isOn: Binding(
                    get: { controller.configuration.allowWrite },
                    set: {
                        controller.configuration.allowWrite = $0
                        controller.saveConfiguration()
                    }
                ))
                Toggle("需要 Bearer Token 验证", isOn: Binding(
                    get: { controller.configuration.requireToken },
                    set: {
                        controller.configuration.requireToken = $0
                        controller.saveConfiguration()
                    }
                ))
                Toggle("仅本机访问（127.0.0.1）", isOn: Binding(
                    get: { controller.configuration.bindLoopbackOnly },
                    set: {
                        controller.configuration.bindLoopbackOnly = $0
                        controller.saveConfiguration()
                    }
                ))
                .disabled(controller.isRunning)
                Toggle("运行时保持屏幕常亮", isOn: Binding(
                    get: { controller.configuration.keepScreenAwake },
                    set: {
                        controller.configuration.keepScreenAwake = $0
                        controller.saveConfiguration()
                    }
                ))
                Toggle("导出书源时保留敏感 Header", isOn: Binding(
                    get: { controller.configuration.exposeSourceSecrets },
                    set: {
                        controller.configuration.exposeSourceSecrets = $0
                        controller.saveConfiguration()
                    }
                ))
            } header: {
                Text("安全与权限")
            } footer: {
                Text("默认开启「只读模式」与「Bearer Token 验证」。仅当需要局域网传书、外部 AI 写笔记/存规则或真机调试书源时再开启写入权限；修改端口或监听地址需重启服务生效。")
            }

            Section {
                if controller.auditEntries.isEmpty {
                    Text("暂无请求记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.auditEntries.prefix(30)) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("\(entry.method) \(entry.operation)")
                                    .font(.caption.monospaced().weight(.semibold))
                                Spacer()
                                Text("\(entry.statusCode)")
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((entry.statusCode >= 400 ? Color.red : Color.green).opacity(0.14), in: Capsule())
                                    .foregroundStyle(entry.statusCode >= 400 ? .red : .green)
                                if entry.isWrite {
                                    Text("写入")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text(entry.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    Button("清空调用记录", role: .destructive) {
                        controller.clearAuditLog()
                    }
                }
            } header: {
                Text("最近调用记录（\(controller.auditEntries.count)）")
            }
        }
        .readingScrollDismissesKeyboard()
        .navigationTitle("MCP 与局域网服务")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            controller.refreshNetworkAddress()
            portText = String(controller.configuration.port)
        }
        .alert("服务提示", isPresented: Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )) {
            Button("好") { controller.errorMessage = nil }
        } message: {
            Text(controller.errorMessage ?? "")
        }
    }

    private func copyableRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("复制") { copy(value, label: "\(title)已复制") }
                    .font(.caption)
            }
            Text(value)
                .font(.footnote.monospaced())
                .textSelection(.enabled)
        }
    }

    private func copy(_ value: String, label: String) {
        UIPasteboard.general.string = value
        copiedNotice = label
    }

    @MainActor private func toggleServer() async {
        isToggling = true
        defer { isToggling = false }
        if controller.isRunning {
            await controller.stop()
        } else {
            if let parsed = UInt16(portText), parsed >= 1024 {
                controller.configuration.port = parsed
            } else {
                controller.errorMessage = LocalServerError.invalidPort.localizedDescription
                return
            }
            await controller.start(
                bookLibrary: bookLibrary,
                sourceLibrary: sourceLibrary,
                replaceRules: replaceRules,
                readingActivity: readingActivity
            )
        }
    }
}
