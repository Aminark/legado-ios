import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

private actor FailingSourceRepository: BookSourceRepository {
    func load() -> [BookSource] { [] }
    func save(_ sources: [BookSource]) throws { throw CocoaError(.fileWriteNoPermission) }
}

private actor ControlledSourceLoadRepository: BookSourceRepository {
    private(set) var sources: [BookSource]
    private(set) var saveCount = 0
    private(set) var loadCount = 0
    private var unreadable: Bool
    private var suspendNextLoad = false
    private var pending: CheckedContinuation<Void, Never>?

    init(sources: [BookSource], unreadable: Bool = false) {
        self.sources = sources
        self.unreadable = unreadable
    }
    func load() async throws -> [BookSource] {
        loadCount += 1
        if unreadable { throw CocoaError(.fileReadNoPermission) }
        let snapshot = sources
        if suspendNextLoad {
            suspendNextLoad = false
            await withCheckedContinuation { pending = $0 }
        }
        return snapshot
    }
    func save(_ sources: [BookSource]) {
        saveCount += 1
        self.sources = sources
    }
    func allowReading() { unreadable = false }
    func suspendLoad() { suspendNextLoad = true }
    func waitForLoad() async { while pending == nil { await Task.yield() } }
    func finishLoad() { pending?.resume(); pending = nil }
}
private actor FailingReplaceRepository: ReplaceRuleRepository {
    func load() -> [ReplaceRule] { [] }
    func save(_ sources: [ReplaceRule]) throws { throw CocoaError(.fileWriteNoPermission) }
}

private actor ImportFixtureTransport: HTTPTransport {
    let documents: [String: String]
    private(set) var requests: [URLRequest] = []
    init(documents: [String: String]) { self.documents = documents }
    func data(for request: URLRequest) throws -> HTTPResponse {
        requests.append(request)
        guard let url = request.url, let document = documents[url.absoluteString] else { throw URLError(.fileDoesNotExist) }
        return .init(data: Data(document.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

@MainActor
struct RuleLibraryRegressionTests {
    @Test func sourceImportsAndEditsLoadStoredSourcesBeforeFirstWrite() async throws {
        let old = BookSource(bookSourceUrl: "https://old.test", bookSourceName: "已有书源")
        let new = BookSource(bookSourceUrl: "https://new.test", bookSourceName: "新增书源")
        let data = try JSONEncoder().encode(new)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        for operation in ["file", "subscription", "text", "review", "editor"] {
            let repository = InMemoryBookSourceRepository(sources: [old])
            let model = SourceLibraryModel(repository: repository)
            switch operation {
            case "file": await model.importFiles([file])
            case "subscription": try await model.applySilentSubscription(data)
            case "text": await model.importText(String(decoding: data, as: UTF8.self))
            case "review":
                await model.previewFiles([file])
                await model.commitPendingImport(selectedIDs: [new.id], keepOriginalName: false, keepOriginalGroup: false,
                                                keepOriginalEnabled: false, customGroup: nil, addCustomGroup: false)
            default: #expect(await model.saveSource(new))
            }
            #expect(model.sources.map(\.id) == [old.id, new.id], "failed during \(operation)")
            #expect(await repository.load() == model.sources)
        }
    }

    @Test func failedInitialSourceReadBlocksReplacementWritesUntilRetrySucceeds() async throws {
        let old = BookSource(bookSourceUrl: "https://old.test", bookSourceName: "已有书源")
        let new = BookSource(bookSourceUrl: "https://new.test", bookSourceName: "新增书源")
        let repository = ControlledSourceLoadRepository(sources: [old], unreadable: true)
        let model = SourceLibraryModel(repository: repository)
        let data = try JSONEncoder().encode(new)
        await model.load()
        #expect(await model.saveSource(new) == false)
        await model.importText(String(decoding: data, as: UTF8.self))
        await #expect(throws: CocoaError.self) { try await model.applySilentSubscription(data) }
        #expect(model.notice?.kind == .error)
        #expect(await repository.saveCount == 0)
        #expect(await repository.sources == [old])

        await repository.allowReading()
        #expect(await model.saveSource(new))
        #expect(await repository.sources == [old, new])
    }

    @Test func editingDuringInitialLoadUsesThePendingSnapshot() async {
        let old = BookSource(bookSourceUrl: "https://old.test", bookSourceName: "已有书源")
        let new = BookSource(bookSourceUrl: "https://new.test", bookSourceName: "新增书源")
        let repository = ControlledSourceLoadRepository(sources: [old])
        let model = SourceLibraryModel(repository: repository)
        await repository.suspendLoad()
        let loading = Task { await model.load() }
        await repository.waitForLoad()
        let editing = Task { await model.saveSource(new) }
        await Task.yield()
        await repository.finishLoad()
        await loading.value
        #expect(await editing.value)
        #expect(await repository.loadCount == 1)
        #expect(model.sources == [old, new])
        #expect(await repository.sources == model.sources)
    }

    @Test func staleSourceReloadDoesNotRollBackAnEdit() async {
        let old = BookSource(bookSourceUrl: "https://old.test", bookSourceName: "已有书源")
        let repository = ControlledSourceLoadRepository(sources: [old])
        let model = SourceLibraryModel(repository: repository)
        await model.load()
        await repository.suspendLoad()
        let reload = Task { await model.load(force: true) }
        await repository.waitForLoad()
        var edited = old
        edited.bookSourceName = "手工编辑"
        #expect(await model.saveSource(edited))
        await repository.finishLoad()
        await reload.value
        #expect(model.sources == [edited])
        #expect(await repository.sources == model.sources)
    }

    @Test func overlappingSourceTogglesKeepBothChanges() async {
        let sources = ["a", "b"].map { BookSource(bookSourceUrl: "https://\($0).test", bookSourceName: $0) }
        let repository = SuspendedSourceRepository(sources: sources)
        let model = SourceLibraryModel(repository: repository)
        await model.load()
        let first = Task { await model.setEnabled(false, for: sources[0].id) }
        await repository.waitForSave()
        var secondStarted = false
        let second = Task {
            secondStarted = true
            await model.setExploreEnabled(false, for: sources[1].id)
        }
        while !secondStarted { await Task.yield() }
        await repository.finishSave()
        await first.value
        await second.value

        #expect(model.sources[0].enabled == false)
        #expect(model.sources[1].enabledExplore == false)
        #expect(await repository.load() == model.sources)
    }

    @Test func overlappingPurificationTogglesKeepBothChanges() async {
        let rules = (1...2).map { ReplaceRule(id: Int64($0), name: "规则\($0)", pattern: "广告") }
        let repository = SuspendedReplaceRepository(rules: rules)
        let model = ReplaceRuleLibraryModel(repository: repository)
        await model.load()
        let first = Task { await model.setEnabled(false, for: rules[0].id) }
        await repository.waitForSave()
        var secondStarted = false
        let second = Task {
            secondStarted = true
            await model.setEnabled(false, for: rules[1].id)
        }
        while !secondStarted { await Task.yield() }
        await repository.finishSave()
        await first.value
        await second.value

        #expect(model.rules.allSatisfy { !$0.isEnabled })
        #expect(await repository.load() == model.rules)
    }

    @Test func pickedJSONFilesAreReadTogetherAndReviewedBeforeImport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = [
            ("书源.json", #"{"bookSourceUrl":"https://picked-json.test","bookSourceName":"JSON 书源"}"#),
            ("大写扩展名.JSON", #"[{"bookSourceUrl":"https://picked-uppercase.test","bookSourceName":"大写扩展名"}]"#),
            ("书源.txt", #"{"bookSourceUrl":"https://picked-text.test","bookSourceName":"文本扩展名"}"#)
        ]
        let files = try inputs.map { name, content in
            let url = directory.appendingPathComponent(name)
            try Data(content.utf8).write(to: url)
            return SourceImportFile(url: url)
        }
        let model = SourceLibraryModel.demo(sources: [])

        await model.previewPickedFiles(files)

        #expect(model.notice == nil)
        #expect(!model.isWorking)
        #expect(model.pendingImport?.validCount == 3)
        #expect(model.sources.isEmpty)
        let selectedIDs = Set(try #require(model.pendingImport).items.map(\.id))
        await model.commitPendingImport(selectedIDs: selectedIDs, keepOriginalName: false, keepOriginalGroup: false,
                                        keepOriginalEnabled: false, customGroup: nil, addCustomGroup: true)
        #expect(model.sources.count == 3)
        #expect(model.pendingImport == nil)
    }

    @Test func sharedUTF16SourceFilesReachImportReviewInBothByteOrders() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let document = "\u{FEFF}" + #"[{"bookSourceUrl":"https://utf16.test","bookSourceName":"中文书源"}]"#
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let url = directory.appendingPathComponent("共享书源.txt")
            try #require(document.data(using: encoding)).write(to: url)
            #expect(IncomingURLRoute.classify(url) == .bookSource)
            let model = SourceLibraryModel.demo(sources: [])
            await model.handleDeepLink(url)
            #expect(model.notice == nil)
            #expect(model.pendingImport?.items.map(\.source.bookSourceName) == ["中文书源"])
            #expect(model.sources.isEmpty)
        }
    }

    @Test func missingOrDirectoryImportReportsFailureWithoutChangingSources() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = BookSource(bookSourceUrl: "https://existing-source.test", bookSourceName: "原有书源")
        for url in [directory, directory.appendingPathComponent("missing.json")] {
            let model = SourceLibraryModel.demo(sources: [original])
            await model.load()
            await model.previewFiles([url])
            #expect(model.notice?.kind == .error)
            #expect(model.pendingImport == nil)
            #expect(model.sources == [original])
            #expect(!model.isWorking)
        }
    }

    @Test func largeImportKeepsTheMainActorResponsive() async throws {
        let comment = String(repeating: "规则说明", count: 1_024)
        let entries = (0..<1_000).map { index in
            ["bookSourceUrl": "https://large-\(index).test", "bookSourceName": "书源\(index)", "bookSourceComment": comment]
        }
        let input = String(decoding: try JSONSerialization.data(withJSONObject: entries), as: UTF8.self)
        let model = SourceLibraryModel.demo(sources: [])
        var servicedUIWork = false
        let heartbeat = Task { @MainActor in servicedUIWork = true }
        defer { heartbeat.cancel() }

        await model.previewText(input)

        #expect(servicedUIWork, "Parsing a large catalog must yield the main actor to UI work")
        #expect(model.pendingImport?.validCount == entries.count)
        #expect(model.sources.isEmpty)
        #expect(!model.isWorking)
    }

    @Test func failedSourceSaveAndImportKeepDraftAndReview() async throws {
        let model = SourceLibraryModel(repository: FailingSourceRepository())
        let source = BookSource(bookSourceUrl: "https://test", bookSourceName: "测试")
        #expect(await model.saveSource(source) == false)
        #expect(model.sources.isEmpty)
        await model.previewText(String(decoding: try JSONEncoder().encode(source), as: UTF8.self))
        #expect(model.pendingImport?.validCount == 1)
        await model.commitPendingImport(selectedIDs: [source.id], keepOriginalName: false, keepOriginalGroup: false, keepOriginalEnabled: false, customGroup: nil, addCustomGroup: true)
        #expect(model.pendingImport != nil)
        #expect(model.sources.isEmpty)
    }

    @Test func replacingSourcePreservesOrderAndBothEnabledFlags() async throws {
        var old = BookSource(bookSourceUrl: "https://test", bookSourceName: "旧名称")
        old.customOrder = 42; old.enabled = false; old.enabledExplore = false
        old.bookSourceGroup = "本地分组"
        var new = BookSource(bookSourceUrl: old.id, bookSourceName: "新名称")
        new.lastUpdateTime = 10
        let model = SourceLibraryModel(repository: InMemoryBookSourceRepository(sources: [old]))
        await model.load()
        await model.previewText(String(decoding: try JSONEncoder().encode(new), as: UTF8.self))
        await model.commitPendingImport(selectedIDs: [old.id], keepOriginalName: true, keepOriginalGroup: true, keepOriginalEnabled: true, customGroup: nil, addCustomGroup: true)
        let saved = try #require(model.sources.first)
        #expect(saved.customOrder == 42)
        #expect(!saved.enabled && !saved.enabledExplore)
        #expect(saved.bookSourceName == "旧名称")
        #expect(saved.bookSourceGroup == "本地分组")
    }

    @Test func importReviewDeduplicatesIDsAndKeepsValidEntries() async {
        let model = SourceLibraryModel.demo(sources: [])
        await model.previewText(#"[{"bookSourceUrl":"https://test","bookSourceName":"旧"},{"bookSourceUrl":"https://test","bookSourceName":"新"},{"bookSourceName":"缺地址"},{"bookSourceUrl":"https://bad","bookSourceName":"坏类型","ruleContent":99}]"#)
        #expect(model.pendingImport?.validCount == 1)
        #expect(model.pendingImport?.invalidCount == 2)
        #expect(model.pendingImport?.items.first?.source.bookSourceName == "新")
    }

    @Test func changingSourceURLCannotSilentlyDeleteAnotherSource() async {
        let first = BookSource(bookSourceUrl: "https://first", bookSourceName: "一")
        let second = BookSource(bookSourceUrl: "https://second", bookSourceName: "二")
        let model = SourceLibraryModel(repository: InMemoryBookSourceRepository(sources: [first, second]))
        await model.load()
        var edited = first
        edited.bookSourceUrl = second.id
        #expect(await model.saveSource(edited, replacing: first.id) == false)
        #expect(model.sources == [first, second])
    }

    @Test func shibbolethUsesOnlinePreviewWithoutChangingUserAgentOrSaving() async throws {
        let endpoint = "https://import.test/list.json#requestWithoutUA"
        let transport = ImportFixtureTransport(documents: [
            endpoint: #"{"bookSourceUrl":"https://source.test","bookSourceName":"来自口令"}"#
        ])
        let repository = InMemoryBookSourceRepository()
        let model = SourceLibraryModel(repository: repository, importTransport: transport)
        await model.previewInput(LegadoShibboleth.encode(url: endpoint, kind: .rssSource))
        #expect(model.notice?.detail.contains("类型不匹配") == true)
        #expect(await transport.requests.isEmpty)
        #expect(model.pendingImport == nil)
        let command = LegadoShibboleth.encode(url: endpoint, kind: .bookSource)
        let decoded = try #require(LegadoShibboleth.decode("推荐\n\(command)\n结束"))
        await model.previewInput(decoded.token)
        #expect(model.pendingImport?.items.map(\.source.bookSourceName) == ["来自口令"])
        #expect(await transport.requests.count == 1)
        #expect(await transport.requests.first?.value(forHTTPHeaderField: "User-Agent") == nil)
        #expect(await repository.load().isEmpty)
    }

    @Test func oneClickImportSourceAliasesReachPreviewThroughPasteAndDeepLink() async throws {
        let endpoint = "https://import.test/one-click"
        let document = #"[{"bookSourceUrl":"https://source.test","bookSourceName":"一键导入书源"}]"#
        for route in ["legado://import/importonline", "legado://import/auto", "yuedu://booksource/importonline"] {
            for viaDeepLink in [false, true] {
                let transport = ImportFixtureTransport(documents: [endpoint: document])
                let repository = InMemoryBookSourceRepository()
                let model = SourceLibraryModel(repository: repository, importTransport: transport)
                let input = route + "?src=https%3A%2F%2Fimport.test%2Fone-click"
                if viaDeepLink { await model.handleDeepLink(try #require(URL(string: input))) }
                else { await model.previewInput(input) }
                #expect(await transport.requests.count == 1)
                #expect(model.pendingImport?.items.map(\.source.bookSourceName) == ["一键导入书源"])
                #expect(model.pendingImport?.invalidCount == 0)
                #expect(model.notice == nil)
                #expect(model.sources.isEmpty)
                #expect(await repository.load().isEmpty)
            }
        }
    }

    @Test func oneClickAutomaticImportRejectsRSSAndMixedKindsWithoutSourceMutation() async {
        let rss = #"{"sourceUrl":"https://rss.test","sourceName":"RSS订阅","ruleArticles":"item"}"#
        let source = #"{"bookSourceUrl":"https://source.test","bookSourceName":"书源"}"#
        let original = BookSource(bookSourceUrl: "https://kept.test", bookSourceName: "保留书源")
        let purification = #"{"name":"净化","pattern":"广告","replacement":""}"#
        let unsupportedTheme = #"{"themeName":"主题"}"#
        for (document, errorWord) in [(rss, "RSS"), ("[" + source + "," + rss + "]", "混合"),
                                      (purification, "净化规则"), (unsupportedTheme, "阅读主题")] {
            let transport = ImportFixtureTransport(documents: ["https://import.test/automatic": document])
            let repository = InMemoryBookSourceRepository(sources: [original])
            let model = SourceLibraryModel(repository: repository, importTransport: transport)
            await model.load()
            await model.previewInput("legado://import/auto?src=https%3A%2F%2Fimport.test%2Fautomatic")
            #expect(await transport.requests.count == 1)
            #expect(model.pendingImport == nil)
            #expect(model.notice?.kind == .error)
            #expect(model.notice?.detail.contains(errorWord) == true)
            #expect(model.sources == [original])
            #expect(await repository.load() == [original])
        }
    }

    @Test func remoteManifestFeedsPreviewAndHonorsWithoutUserAgent() async throws {
        let transport = ImportFixtureTransport(documents: [
            "https://import.test/manifest": #"{"sourceUrls":["https://import.test/a#requestWithoutUA","https://import.test/b"]}"#,
            "https://import.test/a": #"{"bookSourceUrl":"https://a.test","bookSourceName":"A"}"#,
            "https://import.test/b": #"[{"bookSourceUrl":"https://b.test","bookSourceName":"B"},{"bookSourceName":"损坏"}]"#
        ])
        let model = SourceLibraryModel(repository: InMemoryBookSourceRepository(), importTransport: transport)
        await model.previewRemoteURL("https://import.test/manifest")
        #expect(model.pendingImport?.validCount == 2)
        #expect(model.pendingImport?.invalidCount == 1)
        let requests = await transport.requests
        #expect(requests.count == 3)
        #expect(requests[1].value(forHTTPHeaderField: "User-Agent") == "null")
        #expect(model.sources.isEmpty)
    }

    @Test func cyclicImportManifestReportsErrorWithoutMutation() async {
        let transport = ImportFixtureTransport(documents: ["https://import.test/cycle": #"{"sourceUrls":["https://import.test/cycle"]}"#])
        let model = SourceLibraryModel(repository: InMemoryBookSourceRepository(), importTransport: transport)
        await model.previewRemoteURL("https://import.test/cycle")
        #expect(model.pendingImport == nil)
        #expect(model.sources.isEmpty)
        #expect(model.notice?.detail.contains("循环") == true)
        #expect(await transport.requests.count == 1)
    }

    @Test func directSubscriptionImportUsesSameManifestResolution() async {
        let transport = ImportFixtureTransport(documents: [
            "https://import.test/list": #"{"sourceUrls":["https://import.test/one"]}"#,
            "https://import.test/one": #"{"bookSourceUrl":"https://one.test","bookSourceName":"订阅"}"#
        ])
        let model = SourceLibraryModel(repository: InMemoryBookSourceRepository(), importTransport: transport)
        await model.importRemoteURL("https://import.test/list")
        #expect(model.sources.first?.bookSourceName == "订阅")
        #expect(model.pendingImport == nil)
    }

    @Test func purificationSaveValidatesAndFailureLeavesLibraryUntouched() async {
        let model = ReplaceRuleLibraryModel(repository: FailingReplaceRepository())
        var rule = model.newRule()
        #expect(await model.save(rule) == false)
        #expect(model.rules.isEmpty)
        rule.pattern = "广告"
        #expect(await model.save(rule) == false)
        #expect(model.rules.isEmpty)
    }

    @Test func purificationCopyGetsDistinctIDAndMovePersistsExecutionOrder() async {
        let repository = InMemoryReplaceRuleRepository()
        let model = ReplaceRuleLibraryModel(repository: repository)
        var rule = model.newRule(); rule.name = "清理"; rule.pattern = "广告"
        #expect(await model.save(rule))
        let copy = model.newRule(copying: rule)
        #expect(copy.id != rule.id)
        #expect(copy.name == "清理 副本")
        #expect(await model.save(copy))
        await model.move(from: [1], to: 0)
        #expect(model.rules.map(\.id) == [copy.id, rule.id])
        #expect(model.rules.map(\.sortOrder) == [0, 1])
        #expect(await repository.load() == model.rules)
    }
}

private actor SuspendedSourceRepository: BookSourceRepository {
    private var sources: [BookSource]
    private var started = false
    private var pending: CheckedContinuation<Void, Never>?
    init(sources: [BookSource]) { self.sources = sources }
    func load() -> [BookSource] { sources }
    func save(_ sources: [BookSource]) async {
        if !started {
            started = true
            await withCheckedContinuation { pending = $0 }
        }
        self.sources = sources
    }
    func waitForSave() async { while !started { await Task.yield() } }
    func finishSave() { pending?.resume(); pending = nil }
}

private actor SuspendedReplaceRepository: ReplaceRuleRepository {
    private var rules: [ReplaceRule]
    private var started = false
    private var pending: CheckedContinuation<Void, Never>?
    init(rules: [ReplaceRule]) { self.rules = rules }
    func load() -> [ReplaceRule] { rules }
    func save(_ rules: [ReplaceRule]) async {
        if !started {
            started = true
            await withCheckedContinuation { pending = $0 }
        }
        self.rules = rules
    }
    func waitForSave() async { while !started { await Task.yield() } }
    func finishSave() { pending?.resume(); pending = nil }
}
