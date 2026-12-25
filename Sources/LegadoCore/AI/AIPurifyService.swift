import CryptoKit
import Foundation

public enum AIPurifyStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case purifyAndFix
    case polishTranslation
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .purifyAndFix: "防盗纠错与净化"
        case .polishTranslation: "机翻润色"
        case .custom: "自定义指令"
        }
    }

    public var subtitle: String {
        switch self {
        case .purifyAndFix: "去除插播广告、防盗水印和乱码，修正谐音防盗字与明显错别字，不改动原剧情。"
        case .polishTranslation: "将生硬机翻润色为自然流畅的中文小说文风，保持人名、设定与剧情一致。"
        case .custom: "按照你的自定义要求改写或整理正文。"
        }
    }
}

public struct AIPurifyRuleCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public var rule: ReplaceRule
    public var reason: String
    public var matchCount: Int
    public var removedCharacterRatio: Double
    public var isHighRisk: Bool
    public var validationError: String?
    public var previews: [RuleChangePreview]

    public var isValid: Bool { validationError == nil }

    public init(
        id: String = UUID().uuidString,
        rule: ReplaceRule,
        reason: String,
        matchCount: Int,
        removedCharacterRatio: Double,
        isHighRisk: Bool,
        validationError: String?,
        previews: [RuleChangePreview]
    ) {
        self.id = id
        self.rule = rule
        self.reason = reason
        self.matchCount = matchCount
        self.removedCharacterRatio = removedCharacterRatio
        self.isHighRisk = isHighRisk
        self.validationError = validationError
        self.previews = previews
    }
}

public struct AIParagraphChange: Identifiable, Equatable, Sendable {
    public let id: Int
    public let original: String
    public let revised: String
    public let isImageLine: Bool
    public var isAccepted: Bool

    public var isChanged: Bool { !isImageLine && original != revised }
    public var isDeletion: Bool { isChanged && revised.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public init(id: Int, original: String, revised: String, isImageLine: Bool = false, isAccepted: Bool = true) {
        self.id = id
        self.original = original
        self.revised = revised
        self.isImageLine = isImageLine
        self.isAccepted = isAccepted
    }
}

public struct AIRewriteProgress: Equatable, Sendable {
    public let completedChunks: Int
    public let totalChunks: Int
    public let streamingPreview: String

    public init(completedChunks: Int, totalChunks: Int, streamingPreview: String = "") {
        self.completedChunks = completedChunks
        self.totalChunks = totalChunks
        self.streamingPreview = streamingPreview
    }
}

public struct AIRewriteResult: Equatable, Sendable {
    public let originalContent: String
    public var paragraphs: [AIParagraphChange]

    public var changedCount: Int {
        paragraphs.filter(\.isChanged).count
    }

    public var acceptedChangedCount: Int {
        paragraphs.filter { $0.isChanged && $0.isAccepted }.count
    }

    public init(originalContent: String, paragraphs: [AIParagraphChange]) {
        self.originalContent = originalContent
        self.paragraphs = paragraphs
    }

    public func assembledContent() -> String {
        var lines: [String] = []
        lines.reserveCapacity(paragraphs.count)
        for item in paragraphs {
            let chosen = (item.isChanged && item.isAccepted) ? item.revised : item.original
            if item.isChanged && item.isAccepted && chosen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Drop paragraphs intentionally deleted by an accepted purification change.
                continue
            }
            lines.append(chosen)
        }
        return lines.joined(separator: "\n")
    }
}

public struct AIPurifyService: Sendable {
    public static let highRiskDeletionThreshold: Double = 0.40

    private let client: any AICompleting

    public init(client: any AICompleting = OpenAICompatibleAIClient()) {
        self.client = client
    }

    // MARK: - Mode A: AI Regex / ReplaceRule Generation

    public func generateReplaceRules(
        selectedText: String? = nil,
        chapterContent: String,
        book: Book,
        chapter: BookChapter,
        scopeGlobal: Bool = false,
        configuration: AIConfiguration,
        apiKey: String
    ) async throws -> [AIPurifyRuleCandidate] {
        try Task.checkCancellation()
        let messages = Self.buildRuleGenerationMessages(
            selectedText: selectedText,
            chapterContent: chapterContent,
            bookName: book.name,
            chapterTitle: chapter.title,
            customInstruction: configuration.customPurifyInstruction
        )
        let raw = try await client.complete(
            messages: messages,
            configuration: configuration,
            apiKey: apiKey,
            jsonObject: true
        )
        let drafts = try Self.parseRuleDrafts(from: raw)
        guard !drafts.isEmpty else {
            return []
        }

        let scope = scopeGlobal ? nil : book.name
        var candidates: [AIPurifyRuleCandidate] = []
        candidates.reserveCapacity(drafts.count)
        var seenPatterns = Set<String>()

        for draft in drafts {
            let dedupeKey = "\(draft.isRegex)|\(draft.pattern)|\(draft.replacement)"
            guard seenPatterns.insert(dedupeKey).inserted else { continue }
            let rule = Self.makeRule(from: draft, scope: scope)
            let candidate = verify(
                rule: rule,
                reason: draft.reason,
                book: book,
                chapter: chapter,
                chapterContent: chapterContent
            )
            candidates.append(candidate)
        }
        return candidates
    }

    public func verify(
        rule: ReplaceRule,
        reason: String = "",
        book: Book,
        chapter: BookChapter,
        chapterContent: String
    ) -> AIPurifyRuleCandidate {
        let stableID = "rule-\(rule.id)-\(rule.pattern.hashValue)"
        do {
            try ReplaceRuleValidator.validate(rule)
        } catch {
            return AIPurifyRuleCandidate(
                id: stableID,
                rule: rule,
                reason: reason,
                matchCount: 0,
                removedCharacterRatio: 0,
                isHighRisk: true,
                validationError: error.localizedDescription,
                previews: []
            )
        }

        let matches = Self.countMatches(rule: rule, in: chapterContent)
        let report = ContentSanitizer().process(
            book: book,
            chapter: chapter,
            content: chapterContent,
            rules: [rule],
            removeDuplicateTitle: false,
            resegment: false,
            rulesPreFiltered: true,
            previewChanges: true
        )

        let errorDiag = report.diagnostics.first(where: { $0.severity == .error })?.message
        let originalLen = max(1, chapterContent.count)
        let sanitizedLen = report.content.count
        let removedRatio = max(0.0, Double(originalLen - sanitizedLen) / Double(originalLen))
        let deletionThreshold = chapterContent.count >= 120 ? Self.highRiskDeletionThreshold : 0.70
        let wildcardDanger = rule.isRegex && Self.looksLikeOverbroadRegex(rule.pattern)
        let isHighRisk = errorDiag != nil || removedRatio > deletionThreshold || wildcardDanger

        return AIPurifyRuleCandidate(
            id: stableID,
            rule: rule,
            reason: reason,
            matchCount: matches,
            removedCharacterRatio: removedRatio,
            isHighRisk: isHighRisk,
            validationError: errorDiag,
            previews: report.changes
        )
    }

    // MARK: - Mode B: AI Paragraph / Chapter Rewrite

    public func rewriteChapter(
        content: String,
        bookName: String,
        chapterTitle: String,
        style: AIPurifyStyle,
        customInstruction: String = "",
        configuration: AIConfiguration,
        apiKey: String,
        onProgress: (@Sendable (AIRewriteProgress) async -> Void)? = nil
    ) async throws -> AIRewriteResult {
        try Task.checkCancellation()
        let lines = content.components(separatedBy: "\n")
        let chunks = AITextChunker.chunk(lines: lines, maxCharacters: configuration.maxChunkCharacters)

        if chunks.isEmpty {
            let items = lines.enumerated().map { idx, line in
                AIParagraphChange(id: idx, original: line, revised: line, isImageLine: AITextChunker.isImageLine(line), isAccepted: false)
            }
            return AIRewriteResult(originalContent: content, paragraphs: items)
        }

        var revisedByIndex: [Int: String] = [:]
        let effectiveInstruction = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? configuration.customPurifyInstruction
            : customInstruction

        for (chunkOffset, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            await onProgress?(AIRewriteProgress(completedChunks: chunkOffset, totalChunks: chunks.count, streamingPreview: ""))

            let messages = Self.buildRewriteChunkMessages(
                chunk: chunk,
                bookName: bookName,
                chapterTitle: chapterTitle,
                style: style,
                customInstruction: effectiveInstruction
            )
            let streamBuffer = LockedTextBuffer()
            let output = try await client.streamComplete(
                messages: messages,
                configuration: configuration,
                apiKey: apiKey
            ) { delta in
                let preview = streamBuffer.append(delta)
                await onProgress?(AIRewriteProgress(
                    completedChunks: chunkOffset,
                    totalChunks: chunks.count,
                    streamingPreview: preview
                ))
            }

            let mapped = AITextChunker.parseChunkOutput(output, for: chunk)
            for (index, text) in mapped {
                revisedByIndex[index] = text
            }
            await onProgress?(AIRewriteProgress(completedChunks: chunkOffset + 1, totalChunks: chunks.count, streamingPreview: ""))
        }

        let changes = lines.enumerated().map { idx, original -> AIParagraphChange in
            let isImage = AITextChunker.isImageLine(original)
            let revised = isImage ? original : (revisedByIndex[idx] ?? original)
            return AIParagraphChange(
                id: idx,
                original: original,
                revised: revised,
                isImageLine: isImage,
                isAccepted: !isImage && original != revised
            )
        }
        return AIRewriteResult(originalContent: content, paragraphs: changes)
    }

    public func rewriteSelection(
        selectedText: String,
        contextBefore: String = "",
        contextAfter: String = "",
        bookName: String,
        style: AIPurifyStyle,
        customInstruction: String = "",
        configuration: AIConfiguration,
        apiKey: String,
        onDelta: (@Sendable (String) async -> Void)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let effectiveInstruction = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? configuration.customPurifyInstruction
            : customInstruction

        let messages = Self.buildSelectionRewriteMessages(
            selectedText: selectedText,
            contextBefore: contextBefore,
            contextAfter: contextAfter,
            bookName: bookName,
            style: style,
            customInstruction: effectiveInstruction
        )
        let raw = try await client.streamComplete(
            messages: messages,
            configuration: configuration,
            apiKey: apiKey
        ) { delta in
            await onDelta?(delta)
        }
        return Self.stripWrappingFences(raw)
    }

    public static func spliceSelection(
        in chapterContent: String,
        range: NSRange,
        selectedText: String,
        replacement: String
    ) -> String? {
        let source = chapterContent as NSString
        if range.location != NSNotFound,
           range.location >= 0,
           range.length > 0,
           NSMaxRange(range) <= source.length,
           source.substring(with: range) == selectedText {
            return source.replacingCharacters(in: range, with: replacement)
        }
        if let fallbackRange = chapterContent.range(of: selectedText) {
            return chapterContent.replacingCharacters(in: fallbackRange, with: replacement)
        }
        return nil
    }

    // MARK: - Prompt Builders & Parsers

    struct AIRuleDraft: Equatable {
        let name: String
        let pattern: String
        let replacement: String
        let isRegex: Bool
        let reason: String
    }

    static func buildRuleGenerationMessages(
        selectedText: String?,
        chapterContent: String,
        bookName: String,
        chapterTitle: String,
        customInstruction: String
    ) -> [AIMessage] {
        var system = """
            你是小说文本净化与正则表达式专家。根据用户提供的脏文本或章节内容，提取精准、安全的 Legado 替换净化规则。
            要求：
            1. 仅针对明显的广告、网站水印、防盗提示、乱码符号、催更求票语或重复脏前缀生成规则，绝不能误删正常小说正文。
            2. 正则表达式必须符合 ICU / NSRegularExpression 语法，尽量具体，禁止使用 `.*`、`[\\s\\S]+` 等宽泛通配符匹配整章。
            3. 如果固定字符串就能精准匹配，优先设置 `"isRegex": false`；如果存在变体网址、随机字母或变化数字，则设置 `"isRegex": true`。
            4. 严格输出合法 JSON，不要附加任何解释或 Markdown 标记，格式如下：
            {"rules":[{"name":"规则名称","pattern":"匹配模式","replacement":"","isRegex":true,"reason":"简短说明"}]}
            5. 如果文本很干净没有需要净化的内容，返回 {"rules":[]}。
            """
        if !customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\n用户补充要求：\(customInstruction)"
        }

        let sample = boundedSample(of: chapterContent, limit: 4_500)
        var userParts: [String] = ["书名：《\(bookName)》", "章节：\(chapterTitle)"]
        if let selectedText, !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userParts.append("用户划选的待净化文本：\n\(selectedText)")
            userParts.append("所在章节片段（用于泛化同类型广告/水印并避免误伤正文）：\n\(sample)")
            userParts.append("请优先针对用户划选文本生成 1～3 条精准替换规则。")
        } else {
            userParts.append("章节正文：\n\(sample)")
            userParts.append("请扫描本章，提取最多 6 条最有价值的净化规则。")
        }

        return [
            AIMessage(role: .system, content: system),
            AIMessage(role: .user, content: userParts.joined(separator: "\n\n"))
        ]
    }

    static func buildRewriteChunkMessages(
        chunk: AITextChunk,
        bookName: String,
        chapterTitle: String,
        style: AIPurifyStyle,
        customInstruction: String
    ) -> [AIMessage] {
        let styleGuide: String
        switch style {
        case .purifyAndFix:
            styleGuide = "清理插播广告、防盗水印、乱码符号和求票废话，修正谐音防盗字、拆字防盗及明显错别字与标点错误；严禁改变人物、剧情或擅自扩写。"
        case .polishTranslation:
            styleGuide = "将生硬机翻润色为流畅自然的中文小说表达，统一语气与标点，保留所有人名、地名、设定和剧情细节，不得删减剧情。"
        case .custom:
            let trimmed = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
            styleGuide = trimmed.isEmpty
                ? "清理广告、乱码与错别字，保持小说原文风貌与剧情完整。"
                : trimmed
        }

        var system = """
            你是专业中文小说校对与净化编辑。任务：\(styleGuide)
            严格遵守输出格式：
            1. 输入按段落编号为 [P1]、[P2]...，请逐段输出对应编号 [P1]、[P2]...。
            2. 保持原段落编号与顺序，不要合并或拆分段落，不要输出任何额外说明或前后缀。
            3. 若某段完全是广告/水印/防盗废话应整段删除，请输出 `[Pk] [DELETE]`。
            4. 若某段无需修改，直接原样输出该段。
            """
        if style != .custom, !customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\n额外要求：\(customInstruction)"
        }

        let numbered = chunk.entries.enumerated().map { offset, entry in
            "[P\(offset + 1)] \(entry.text)"
        }.joined(separator: "\n")

        let user = """
            书名：《\(bookName)》  章节：\(chapterTitle)
            待处理段落：
            \(numbered)
            """
        return [
            AIMessage(role: .system, content: system),
            AIMessage(role: .user, content: user)
        ]
    }

    static func buildSelectionRewriteMessages(
        selectedText: String,
        contextBefore: String,
        contextAfter: String,
        bookName: String,
        style: AIPurifyStyle,
        customInstruction: String
    ) -> [AIMessage] {
        let styleGuide: String
        switch style {
        case .purifyAndFix:
            styleGuide = "去除防盗乱码、插播广告和错别字/谐音防盗字，修正标点，忠实原文不改变剧情。"
        case .polishTranslation:
            styleGuide = "将生硬机翻润色为自然流畅的中文小说文风，保持人名与剧情一致。"
        case .custom:
            let trimmed = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
            styleGuide = trimmed.isEmpty ? "清理乱码与错别字并保持文意通顺。" : trimmed
        }

        var system = """
            你是专业中文小说校对编辑。任务：\(styleGuide)
            只输出改写后的选段文本本身，不要输出解释、引号包装、编号或前后文。
            """
        if style != .custom, !customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\n额外要求：\(customInstruction)"
        }

        var parts: [String] = ["书名：《\(bookName)》"]
        if !contextBefore.isEmpty { parts.append("前文参考（勿输出）：\(contextBefore)") }
        parts.append("需要改写的选段：\n\(selectedText)")
        if !contextAfter.isEmpty { parts.append("后文参考（勿输出）：\(contextAfter)") }
        return [
            AIMessage(role: .system, content: system),
            AIMessage(role: .user, content: parts.joined(separator: "\n\n"))
        ]
    }

    static func parseRuleDrafts(from raw: String) throws -> [AIRuleDraft] {
        let jsonString = extractJSONString(from: raw)
        guard let data = jsonString.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            throw AIClientError.invalidJSON("AI 未返回可解析的规则 JSON。")
        }

        let items: [[String: Any]]
        if let dict = parsed as? [String: Any] {
            if let array = dict["rules"] as? [[String: Any]] {
                items = array
            } else if dict["pattern"] is String {
                items = [dict]
            } else {
                items = []
            }
        } else if let array = parsed as? [[String: Any]] {
            items = array
        } else {
            throw AIClientError.invalidJSON("规则 JSON 顶层结构无效。")
        }

        return items.compactMap { item -> AIRuleDraft? in
            guard let pattern = item["pattern"] as? String, !pattern.isEmpty else { return nil }
            let replacement = (item["replacement"] as? String) ?? ""
            let isRegex = (item["isRegex"] as? Bool) ?? true
            let rawName = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let reason = (item["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackSnippet = pattern.prefix(16)
            let name = rawName.isEmpty ? "AI 净化「\(fallbackSnippet)」" : rawName
            return AIRuleDraft(
                name: name,
                pattern: pattern,
                replacement: replacement,
                isRegex: isRegex,
                reason: reason
            )
        }
    }

    static func extractJSONString(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fenced = extractCodeFenceContent(from: trimmed) {
            return fenced
        }
        if let start = trimmed.firstIndex(where: { $0 == "{" || $0 == "[" }) {
            let opener = trimmed[start]
            let closer: Character = opener == "{" ? "}" : "]"
            if let end = trimmed.lastIndex(of: closer), end >= start {
                return String(trimmed[start...end])
            }
        }
        return trimmed
    }

    private static func extractCodeFenceContent(from text: String) -> String? {
        guard let fenceStart = text.range(of: "```") else { return nil }
        let afterOpening = text[fenceStart.upperBound...]
        let bodyStart = afterOpening.firstIndex(of: "\n").map { afterOpening.index(after: $0) } ?? afterOpening.startIndex
        guard let fenceEnd = text[bodyStart...].range(of: "```") else { return nil }
        return String(text[bodyStart..<fenceEnd.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripWrappingFences(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fenced = extractCodeFenceContent(from: trimmed) {
            return fenced
        }
        return trimmed
    }

    private static func makeRule(from draft: AIRuleDraft, scope: String?) -> ReplaceRule {
        let key = "aiPurify:\(scope ?? ""):\(draft.isRegex):\(draft.pattern):\(draft.replacement)"
        let id = SHA256.hash(data: Data(key.utf8)).prefix(6).reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        var rule = ReplaceRule(id: id, name: draft.name, pattern: draft.pattern, replacement: draft.replacement)
        rule.group = "AI 净化"
        rule.scope = scope
        rule.scopeTitle = false
        rule.scopeContent = true
        rule.isRegex = draft.isRegex
        rule.isEnabled = true
        return rule
    }

    private static func countMatches(rule: ReplaceRule, in content: String) -> Int {
        guard !rule.pattern.isEmpty, !content.isEmpty else { return 0 }
        if rule.isRegex {
            guard let expression = try? NSRegularExpression(pattern: rule.pattern, options: .anchorsMatchLines) else {
                return 0
            }
            let ns = content as NSString
            return expression.numberOfMatches(in: content, range: NSRange(location: 0, length: ns.length))
        }
        var count = 0
        var searchRange = content.startIndex..<content.endIndex
        while let found = content.range(of: rule.pattern, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<content.endIndex
        }
        return count
    }

    private static func looksLikeOverbroadRegex(_ pattern: String) -> Bool {
        let compact = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let dangerous: Set<String> = [".*", ".+", "[\\s\\S]*", "[\\s\\S]+", "(?s).*", "(?s).+", "^.*$", "^.+$"]
        return dangerous.contains(compact)
    }

    private static func boundedSample(of content: String, limit: Int) -> String {
        guard content.count > limit else { return content }
        let headCount = Int(Double(limit) * 0.45)
        let midCount = Int(Double(limit) * 0.25)
        let tailCount = limit - headCount - midCount
        let head = String(content.prefix(headCount))
        let midStart = content.index(content.startIndex, offsetBy: (content.count - midCount) / 2)
        let midEnd = content.index(midStart, offsetBy: midCount)
        let middle = String(content[midStart..<midEnd])
        let tail = String(content.suffix(tailCount))
        return "\(head)\n\n……（中间省略）……\n\n\(middle)\n\n……（中间省略）……\n\n\(tail)"
    }
}

public struct AITextChunk: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let lineIndex: Int
        public let text: String

        public init(lineIndex: Int, text: String) {
            self.lineIndex = lineIndex
            self.text = text
        }
    }

    public let entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }
}

public enum AITextChunker {
    private static let markerRegex = try! NSRegularExpression(pattern: #"^\[P(\d+)\]\s*(.*)$"#)

    public static func isImageLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("<img") || trimmed.hasPrefix("<mip-img")
    }

    public static func chunk(lines: [String], maxCharacters: Int) -> [AITextChunk] {
        let limit = max(200, maxCharacters)
        var chunks: [AITextChunk] = []
        var current: [AITextChunk.Entry] = []
        var currentLength = 0

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isImageLine(line) else { continue }
            let cost = line.count + 8
            if !current.isEmpty, currentLength + cost > limit {
                chunks.append(AITextChunk(entries: current))
                current = []
                currentLength = 0
            }
            current.append(.init(lineIndex: index, text: line))
            currentLength += cost
        }
        if !current.isEmpty {
            chunks.append(AITextChunk(entries: current))
        }
        return chunks
    }

    public static func parseChunkOutput(_ raw: String, for chunk: AITextChunk) -> [Int: String] {
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var parsedBySlot: [Int: String] = [:]
        var activeSlot: Int?

        for rawLine in cleaned.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed == "```" || trimmed.hasPrefix("```") { continue }
            let ns = trimmed as NSString
            if let match = markerRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               let numberRange = Range(match.range(at: 1), in: trimmed),
               let slot = Int(trimmed[numberRange]),
               (1...chunk.entries.count).contains(slot),
               let bodyRange = Range(match.range(at: 2), in: trimmed) {
                let body = String(trimmed[bodyRange])
                parsedBySlot[slot] = normalizeDeletedToken(body)
                activeSlot = slot
            } else if let slot = activeSlot, !trimmed.isEmpty {
                let existing = parsedBySlot[slot] ?? ""
                if !existing.isEmpty {
                    parsedBySlot[slot] = existing + trimmed
                } else {
                    parsedBySlot[slot] = normalizeDeletedToken(trimmed)
                }
            }
        }

        if !parsedBySlot.isEmpty {
            var result: [Int: String] = [:]
            for (offset, entry) in chunk.entries.enumerated() {
                let slot = offset + 1
                if let revised = parsedBySlot[slot] {
                    result[entry.lineIndex] = preserveIndent(original: entry.text, revised: revised)
                }
            }
            return result
        }

        // Fallback if a model ignored [Pn] markers and returned plain paragraphs.
        let plainLines = cleaned
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
        guard plainLines.count == chunk.entries.count else {
            if chunk.entries.count == 1, !plainLines.isEmpty {
                let entry = chunk.entries[0]
                return [entry.lineIndex: preserveIndent(original: entry.text, revised: plainLines.joined(separator: "\n"))]
            }
            return [:]
        }
        var result: [Int: String] = [:]
        for (entry, text) in zip(chunk.entries, plainLines) {
            result[entry.lineIndex] = preserveIndent(original: entry.text, revised: normalizeDeletedToken(text))
        }
        return result
    }

    private static func normalizeDeletedToken(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[DELETE]" || trimmed == "（删除）" || trimmed == "[删除]" {
            return ""
        }
        return value
    }

    private static func preserveIndent(original: String, revised: String) -> String {
        let trimmedRevised = revised.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRevised.isEmpty else { return "" }
        let leading = original.prefix(while: { $0 == "　" || $0 == " " || $0 == "\t" })
        if !leading.isEmpty && !revised.hasPrefix(leading) {
            return String(leading) + trimmedRevised
        }
        return revised
    }
}

private final class LockedTextBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ delta: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        text += delta
        if text.count > 240 {
            return "…" + String(text.suffix(240))
        }
        return text
    }
}
