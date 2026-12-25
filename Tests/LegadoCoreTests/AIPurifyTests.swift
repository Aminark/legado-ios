import Foundation
import Testing
@testable import LegadoCore

private actor StubAITransport: HTTPTransport {
    private var responses: [HTTPResponse]
    private(set) var requests: [URLRequest] = []

    init(responses: [HTTPResponse]) {
        self.responses = responses
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else {
            return HTTPResponse(data: Data(), statusCode: 500, headers: [:], finalURL: request.url!)
        }
        return responses.removeFirst()
    }
}

private struct StubAICompleter: AICompleting {
    let completeResponses: [String]
    let streamResponses: [String]

    init(completeResponses: [String] = [], streamResponses: [String] = []) {
        self.completeResponses = completeResponses
        self.streamResponses = streamResponses
    }

    private actor IndexBox {
        var completeIndex = 0
        var streamIndex = 0
        func nextComplete(from values: [String]) -> String {
            defer { completeIndex += 1 }
            return completeIndex < values.count ? values[completeIndex] : (values.last ?? "")
        }
        func nextStream(from values: [String]) -> String {
            defer { streamIndex += 1 }
            return streamIndex < values.count ? values[streamIndex] : (values.last ?? "")
        }
    }

    private let box = IndexBox()

    func complete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        jsonObject: Bool,
        maxTokens: Int?
    ) async throws -> String {
        await box.nextComplete(from: completeResponses)
    }

    func streamComplete(
        messages: [AIMessage],
        configuration: AIConfiguration,
        apiKey: String,
        maxTokens: Int?,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let output = await box.nextStream(from: streamResponses)
        for piece in [String(output.prefix(output.count / 2)), String(output.dropFirst(output.count / 2))] where !piece.isEmpty {
            await onDelta(piece)
        }
        return output
    }
}

struct AIPurifyTests {
    @Test func configurationNormalizesEndpointsAndValidatesBounds() throws {
        let rootOnly = AIConfiguration(preset: .deepSeek, baseURL: "https://api.deepseek.com", model: "deepseek-chat")
        #expect(try rootOnly.chatCompletionsURL().absoluteString == "https://api.deepseek.com/v1/chat/completions")

        let withV1 = AIConfiguration(preset: .openAI, baseURL: "https://api.openai.com/v1/", model: "gpt-4o-mini")
        #expect(try withV1.chatCompletionsURL().absoluteString == "https://api.openai.com/v1/chat/completions")

        let fullPath = AIConfiguration(preset: .custom, baseURL: "https://gateway.example.com/openai/chat/completions", model: "m1")
        #expect(try fullPath.chatCompletionsURL().absoluteString == "https://gateway.example.com/openai/chat/completions")

        let invalidScheme = AIConfiguration(preset: .custom, baseURL: "ftp://example.com", model: "m1")
        #expect(throws: AIConfigurationError.self) { _ = try invalidScheme.validated() }

        let badTemp = AIConfiguration(preset: .deepSeek, temperature: 2.0)
        #expect(throws: AIConfigurationError.self) { _ = try badTemp.validated() }

        let emptyModel = AIConfiguration(preset: .custom, baseURL: "https://api.example.com/v1", model: "   ")
        #expect(throws: AIConfigurationError.self) { _ = try emptyModel.validated() }
    }

    @Test func configurationStorePersistsAndResetsInIsolatedDefaults() throws {
        let suiteName = "legado.ai.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AIConfigurationStore(defaults: defaults)
        var config = AIConfiguration(preset: .siliconFlow, baseURL: "https://api.siliconflow.cn/v1", model: "Qwen/Qwen2.5-7B-Instruct")
        config.temperature = 0.3
        config.maxChunkCharacters = 2_400
        try store.save(config)

        let reopened = AIConfigurationStore(defaults: defaults)
        #expect(reopened.configuration == config)

        reopened.reset()
        #expect(reopened.configuration == AIConfiguration())
    }

    @Test func openAIClientRetriesWithoutResponseFormatOnHTTP400AndParsesSSE() async throws {
        let url = URL(string: "https://api.example.com/v1/chat/completions")!
        let badRequest = HTTPResponse(
            data: Data(#"{"error":{"message":"response_format not supported"}}"#.utf8),
            statusCode: 400,
            headers: [:],
            finalURL: url
        )
        let okReply = HTTPResponse(
            data: Data(#"{"choices":[{"message":{"content":"{\"rules\":[]}"}}]}"#.utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            finalURL: url
        )
        let sseBody = """
            data: {"choices":[{"delta":{"content":"[P1] 第一段"}}]}

            data: {"choices":[{"delta":{"content":"润色完成"}}]}

            data: [DONE]
            """
        let sseReply = HTTPResponse(
            data: Data(sseBody.utf8),
            statusCode: 200,
            headers: ["Content-Type": "text/event-stream"],
            finalURL: url
        )

        let transport = StubAITransport(responses: [badRequest, okReply, sseReply])
        let client = OpenAICompatibleAIClient(transport: transport)
        let config = AIConfiguration(preset: .custom, baseURL: "https://api.example.com/v1", model: "test-model")

        let jsonOut = try await client.complete(
            messages: [.init(role: .user, content: "hi")],
            configuration: config,
            apiKey: "sk-test",
            jsonObject: true
        )
        #expect(jsonOut == #"{"rules":[]}"#)

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let firstBody = try #require(requests[0].httpBody)
        let secondBody = try #require(requests[1].httpBody)
        let firstPayload = try #require(try JSONSerialization.jsonObject(with: firstBody) as? [String: Any])
        let secondPayload = try #require(try JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
        #expect(firstPayload["response_format"] != nil)
        #expect(secondPayload["response_format"] == nil)

        actor DeltaCollector {
            var chunks: [String] = []
            func append(_ value: String) { chunks.append(value) }
        }
        let collector = DeltaCollector()
        let streamed = try await client.streamComplete(
            messages: [.init(role: .user, content: "hi")],
            configuration: config,
            apiKey: "sk-test"
        ) { delta in
            await collector.append(delta)
        }
        #expect(streamed == "[P1] 第一段润色完成")
        #expect(await collector.chunks == ["[P1] 第一段", "润色完成"])
    }

    @Test func openAIClientRequiresKeyForCloudPresetsButAllowsBlankKeyForOllama() async throws {
        let url = URL(string: "http://127.0.0.1:11434/v1/chat/completions")!
        let ok = HTTPResponse(
            data: Data(#"{"choices":[{"message":{"content":"OK"}}]}"#.utf8),
            statusCode: 200,
            headers: [:],
            finalURL: url
        )
        let transport = StubAITransport(responses: [ok])
        let client = OpenAICompatibleAIClient(transport: transport)

        let cloudConfig = AIConfiguration(preset: .deepSeek)
        await #expect(throws: AIClientError.missingAPIKey) {
            _ = try await client.complete(messages: [.init(role: .user, content: "hi")], configuration: cloudConfig, apiKey: "")
        }

        let ollamaConfig = AIConfiguration(preset: .ollama)
        let reply = try await client.complete(messages: [.init(role: .user, content: "hi")], configuration: ollamaConfig, apiKey: "")
        #expect(reply == "OK")
        let sent = await transport.requests
        #expect(sent.first?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func generateReplaceRulesExtractsFencedJSONAndFlagsInvalidOrHighRiskPatterns() async throws {
        let fencedJSON = """
            这里是为你提取的净化规则：
            ```json
            {
              "rules": [
                {
                  "name": "清除盗版水印",
                  "pattern": "【请访问.*?免费阅读】",
                  "replacement": "",
                  "isRegex": true,
                  "reason": "移除行内盗版站点水印"
                },
                {
                  "name": "危险宽泛规则",
                  "pattern": ".*",
                  "replacement": "",
                  "isRegex": true,
                  "reason": "测试高危拦截"
                },
                {
                  "name": "非法正则",
                  "pattern": "[未闭合分组",
                  "replacement": "",
                  "isRegex": true,
                  "reason": "测试语法拦截"
                }
              ]
            }
            ```
            """
        let service = AIPurifyService(client: StubAICompleter(completeResponses: [fencedJSON]))
        let book = Book(bookUrl: "book://1", name: "测试小说", origin: "source://1")
        let chapter = BookChapter(url: "chapter://1", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let content = """
            　　清晨的雾气尚未散尽，山谷里传来一阵清脆的鸟鸣，石阶上还凝着昨夜未干的露水。【请访问www.abc.com免费阅读】
            　　少年推开吱呀作响的木门，披上一件灰布外衣，静静望向远方云雾缭绕的群山与连绵松林。
            　　山风拂过树梢，带来松针和泥土的清香，他握紧腰间长剑，迈步踏上通往镇口的山道。【请访问m.xyz.net免费阅读】
            """
        let config = AIConfiguration(preset: .ollama)

        let candidates = try await service.generateReplaceRules(
            chapterContent: content,
            book: book,
            chapter: chapter,
            scopeGlobal: false,
            configuration: config,
            apiKey: ""
        )

        #expect(candidates.count == 3)

        let safe = candidates[0]
        #expect(safe.isValid)
        #expect(!safe.isHighRisk)
        #expect(safe.matchCount == 2)
        #expect(safe.rule.scope == "测试小说")
        #expect(safe.rule.group == "AI 净化")
        #expect(!safe.previews.isEmpty)

        let highRisk = candidates[1]
        #expect(highRisk.isValid)
        #expect(highRisk.isHighRisk)
        #expect(highRisk.removedCharacterRatio > AIPurifyService.highRiskDeletionThreshold)

        let invalid = candidates[2]
        #expect(!invalid.isValid)
        #expect(invalid.isHighRisk)
        #expect(invalid.validationError != nil)
    }

    @Test func rewriteChapterPreservesImagesHandlesDeletionsAndRespectsPerParagraphAcceptance() async throws {
        let original = """
            　　第一段有错别字和广诰。
            <img src="https://example.com/illustration.png">
            　　求月票求推荐票求收藏！
            　　最后一段正常保留。
            """
        let aiOutput = """
            [P1] 第一段已修正错别字和广告。
            [P2] [DELETE]
            [P3] 最后一段正常保留。
            """
        let service = AIPurifyService(client: StubAICompleter(streamResponses: [aiOutput]))
        let config = AIConfiguration(preset: .ollama, maxChunkCharacters: 1_200)

        var result = try await service.rewriteChapter(
            content: original,
            bookName: "测试小说",
            chapterTitle: "第一章",
            style: .purifyAndFix,
            configuration: config,
            apiKey: ""
        )

        #expect(result.changedCount == 2)
        #expect(result.acceptedChangedCount == 2)
        let matchedImage = result.paragraphs.first(where: \.isImageLine)
        let imageParagraph = try #require(matchedImage)
        #expect(imageParagraph.original == #"<img src="https://example.com/illustration.png">"#)
        #expect(!imageParagraph.isChanged)

        let fullAssembled = result.assembledContent()
        #expect(fullAssembled.contains("　　第一段已修正错别字和广告。"))
        #expect(fullAssembled.contains(#"<img src="https://example.com/illustration.png">"#))
        #expect(!fullAssembled.contains("求月票"))
        #expect(fullAssembled.contains("　　最后一段正常保留。"))

        // Rejecting the deletion paragraph restores that paragraph while keeping the first fix.
        let matchedDeleteIdx = result.paragraphs.firstIndex(where: \.isDeletion)
        let deleteIdx = try #require(matchedDeleteIdx)
        result.paragraphs[deleteIdx].isAccepted = false
        let partialAssembled = result.assembledContent()
        #expect(partialAssembled.contains("　　第一段已修正错别字和广告。"))
        #expect(partialAssembled.contains("求月票求推荐票求收藏！"))
    }

    @Test func spliceSelectionReplacesExactRangeAndFallsBackToSubstring() {
        let content = "第一句。\n这里有错别宇需要改。\n第三句。"
        let target = "这里有错别宇需要改。"
        let nsRange = (content as NSString).range(of: target)
        let exact = AIPurifyService.spliceSelection(in: content, range: nsRange, selectedText: target, replacement: "这里有错别字需要改。")
        #expect(exact == "第一句。\n这里有错别字需要改。\n第三句。")

        let fallback = AIPurifyService.spliceSelection(
            in: content,
            range: NSRange(location: NSNotFound, length: 0),
            selectedText: target,
            replacement: "已润色。"
        )
        #expect(fallback == "第一句。\n已润色。\n第三句。")
    }

    @Test func chapterCoordinatorPreservesEarliestOriginalAndRestoresOnlineAndLocalOverrides() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ChapterContentCache(directory: dir)
        let coordinator = ChapterContentCoordinator(cache: cache)

        // Online chapter: two successive AI edits still revert to the earliest original text.
        let onlineBook = Book(bookUrl: "book://online", name: "网文", origin: "source://a")
        let onlineChapter = BookChapter(url: "ch://1", title: "第一章", bookUrl: onlineBook.bookUrl, index: 0)
        try await cache.save(.init(bookURL: onlineBook.bookUrl, chapterURL: onlineChapter.url, content: "原始正文", sourceID: onlineBook.origin))

        try await coordinator.saveEditedContent(
            book: onlineBook, chapter: onlineChapter, title: "第一章", content: "第一次 AI 改写",
            preservingOriginal: "原始正文", editedByAI: true
        )
        try await coordinator.saveEditedContent(
            book: onlineBook, chapter: onlineChapter, title: "第一章", content: "第二次 AI 改写",
            preservingOriginal: "第一次 AI 改写", editedByAI: true
        )

        let afterSecond = try #require(try await cache.load(bookURL: onlineBook.bookUrl, chapterURL: onlineChapter.url))
        #expect(afterSecond.content == "第二次 AI 改写")
        #expect(afterSecond.originalContent == "原始正文")
        #expect(afterSecond.editedByAI == true)

        let restoredOnline = try await coordinator.restoreOriginalContent(book: onlineBook, chapter: onlineChapter)
        #expect(restoredOnline?.content == "原始正文")
        #expect(restoredOnline?.editedByAI == nil)
        #expect(restoredOnline?.originalContent == nil)

        // Local chapter: override is stored in cache and removed cleanly upon restore.
        let localBook = Book(bookUrl: "file:///tmp/local.txt", name: "本地书", origin: "local")
        let localChapter = BookChapter(url: "local://0", title: "第一章", bookUrl: localBook.bookUrl, index: 0)
        try await coordinator.saveEditedContent(
            book: localBook, chapter: localChapter, title: "第一章", content: "本地书 AI 润色",
            preservingOriginal: "本地原文", editedByAI: true
        )
        let override = await coordinator.cachedEditedOverride(book: localBook, chapter: localChapter)
        #expect(override?.report.content == "本地书 AI 润色")
        #expect(override?.cacheEntry?.editedByAI == true)

        let restoredLocal = try await coordinator.restoreOriginalContent(book: localBook, chapter: localChapter)
        #expect(restoredLocal == nil)
        #expect(await coordinator.cachedEditedOverride(book: localBook, chapter: localChapter) == nil)
    }
}
