import Foundation
import CryptoKit

/// Source ranges always refer to the original UTF-16 document. A page break can
/// bisect a quotation without changing the speaker on the next page.
struct DialogueScript: Sendable {
    enum Role: Hashable, Codable, Sendable {
        case narration, dialogue, named(String)

        var label: String {
            switch self {
            case .narration: "旁白"
            case .dialogue: "未识别对白"
            case .named(let name): name
            }
        }
    }

    struct Cue: Sendable, Identifiable, Equatable {
        let range: NSRange
        let role: Role
        var id: Int { range.location }
    }

    struct Line: Sendable, Equatable {
        let text: String
        let role: Role
        let offset: Int
        let length: Int

        var range: NSRange { NSRange(location: offset, length: length) }

        init(text: String, role: Role, offset: Int, length: Int? = nil) {
            self.text = text
            self.role = role
            self.offset = offset
            self.length = length ?? text.utf16.count
        }
    }

    let text: String
    let fingerprint: String
    let cues: [Cue]
    let voiceHints: [String: String]
    private let units: [UInt16]
    private static let attachment: UInt16 = 0xfffc

    init(text: String, names: Set<String> = [], aliases: [String: String] = [:]) {
        self.text = text
        fingerprint = Self.digest(text)

        // Keep the source offsets intact even for relative images and legacy
        // markup with quoted options. Speech never needs to resolve an image.
        var masked = Array(text.utf16)
        if text.contains("<") {
            for span in ChapterImageMarkup.ranges(in: text) {
                let range = NSRange(span, in: text)
                for index in range.location..<NSMaxRange(range) { masked[index] = Self.attachment }
            }
        }
        units = masked
        var parser = SpeakerReader(names: names.union(aliases.keys).union(aliases.values), aliases: aliases)
        cues = parser.read(String(decoding: masked, as: UTF16.self) as NSString)
        voiceHints = parser.voiceHints
    }

    static func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func clipped(_ range: NSRange) -> NSRange? {
        guard range.location >= 0, range.location < units.count, range.length > 0 else { return nil }
        var start = range.location
        var end = start + min(range.length, units.count - start)
        // A stale selection can land inside a UTF-16 surrogate pair.
        if UTF16.isTrailSurrogate(units[start]) { start += 1 }
        if UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    func excerpt(_ range: NSRange) -> String {
        guard let valid = clipped(range) else { return "" }
        let part = units[valid.location..<NSMaxRange(valid)]
        let speech = part.contains(Self.attachment)
            ? String(decoding: part.filter { $0 != Self.attachment }, as: UTF16.self)
            : String(decoding: part, as: UTF16.self)
        return speech.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func lines(in selection: NSRange? = nil, overrides: [Int: Role] = [:]) -> [Line] {
        guard let window = clipped(selection ?? NSRange(location: 0, length: units.count)) else { return [] }
        var lower = 0, upper = cues.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if NSMaxRange(cues[mid].range) <= window.location { lower = mid + 1 }
            else { upper = mid }
        }
        var lines: [Line] = []
        for cue in cues.dropFirst(lower) {
            if cue.id >= NSMaxRange(window) { break }
            var overlap = NSIntersectionRange(cue.range, window)
            while overlap.length > 0, SpeakerReader.isPadding(units[overlap.location]) {
                overlap.location += 1
                overlap.length -= 1
            }
            guard overlap.length > 0 else { continue }
            let words = excerpt(overlap)
            let role = overrides[cue.id] ?? cue.role
            var remaining = words[...]
            var offset = overlap.location
            while !remaining.isEmpty {
                let cut = Self.speechBreak(in: remaining)
                let part = remaining[..<cut]
                if part.contains(where: { $0.isLetter || $0.isNumber || $0.isSymbol }) {
                    let text = cut == words.endIndex && offset == overlap.location
                        ? words : part.trimmingCharacters(in: .whitespacesAndNewlines)
                    var lineEnd = offset
                    var remainingUnits = text.utf16.count
                    while lineEnd < NSMaxRange(overlap), remainingUnits > 0 {
                        if units[lineEnd] != Self.attachment {
                            remainingUnits -= 1
                        }
                        lineEnd += 1
                    }
                    lines.append(Line(text: text, role: role, offset: offset, length: max(0, lineEnd - offset)))
                }
                guard cut != words.endIndex else { break }
                let next = remaining[cut...].drop(while: \.isWhitespace)
                // Reconcile the visible text with the original source. A single
                // image can span thousands of UTF-16 units between spoken words.
                var consumed = remaining[..<next.startIndex].utf16.count
                while offset < NSMaxRange(overlap) {
                    if units[offset] != Self.attachment {
                        if consumed == 0 { break }
                        consumed -= 1
                    }
                    offset += 1
                }
                remaining = next
            }
        }
        return lines
    }

    /// Keep network requests short without changing the identity of a cue.
    /// Character indices keep combining marks, flags and ZWJ emoji together.
    private static func speechBreak(in words: Substring) -> String.Index {
        let limit = 240
        guard let hard = words.index(words.startIndex, offsetBy: limit, limitedBy: words.endIndex),
              hard != words.endIndex else { return words.endIndex }
        let window = words[words.index(words.startIndex, offsetBy: limit / 3)..<hard]
        let finalMarks = "。！？!?…."
        let pauses = "，、；：,;:"
        let closing = "”’」』）》】)\""
        let mark = window.lastIndex { finalMarks.contains($0) }
            ?? window.lastIndex { pauses.contains($0) }
            ?? window.lastIndex(where: \.isWhitespace)
        var cut = mark.map { words.index(after: $0) } ?? hard
        while cut < hard, closing.contains(words[cut]) || finalMarks.contains(words[cut]) {
            words.formIndex(after: &cut)
        }
        // Leave a word with punctuation which would otherwise be stranded.
        if cut == hard, closing.contains(words[hard]) || finalMarks.contains(words[hard]) {
            repeat { words.formIndex(before: &cut) }
            while cut > window.startIndex && (closing.contains(words[cut]) || finalMarks.contains(words[cut]))
        }
        return cut
    }
}

private struct SpeakerReader {
    typealias Role = DialogueScript.Role
    private static let openers: [unichar: unichar] = [
        0x201c: 0x201d, 0x2018: 0x2019, 0x300c: 0x300d, 0x300e: 0x300f, 34: 34, 0xff02: 0xff02
    ]
    private static let padding = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\u{fffc}"))
    private static let stops = CharacterSet(charactersIn: "，。！？；：、,.:!?;…—\t\n\r”」』“「『‘’\"")
    private static let header = try! NSRegularExpression(pattern: #"""
        ^(?: 第\s*[\d零〇一二三四五六七八九十百千万两]+\s*[章节卷回部篇集話话]
           | 卷[\d一二三四五六七八九十]+ | (?i:chapter\s+\d+)
           | (?:序章|楔子|尾声|後記|后记|番外)(?:\s|[：:]|$) )
        """#, options: .allowCommentsAndWhitespace)
    private static let speech = try! NSRegularExpression(pattern: #"""
        (?: 轻轻|不禁|忽然|突然|微微|冷冷|低声|小声|轻声|大声|沉声|厉声|高声|柔声|缓缓|平静|淡淡|轻笑|笑着
          | 开口|继续|连忙|急忙|随口|接着|又|也|忙|便|才|只|地|着|笑|喊|问|答|怒|叹|反|追|回|叫|喝|低|惊
          | 补充|抢先|忍不住|压低声音|轻|厉|冷|急|忙不迭|輕聲|低聲|笑著 ){0,5}
        (?: 询问|回答|说道|问道|答道|笑道|喊道|叹道|说完|开口|说|问|道|喊|答|叫|吼|喝|嚷|嘀咕|解释|提醒|呢喃
          | 低语|回应|反驳|打断|叹息|表示|命令|嘱咐|吩咐|喊着|问着|說|問|說道|問道|說著|說着|说着|回答道
          | 低语道|解释道|补充道|喃喃道|喃喃自语|开口道|喊了声|应道|应声|应了一声|回应道|嘟囔道|嘱咐道
          | 开玩笑道|反驳道|提醒道|吩咐道|安慰道|安慰|劝道|嘀咕道|喝道|應道|嘆道 )$
        """#, options: .allowCommentsAndWhitespace)
    private static let action = try! NSRegularExpression(pattern: #"""
        (?: 微微|轻轻|连忙|又|也|咧嘴 )?
        (?: 笑了笑|笑了|苦笑|轻笑|一笑|微笑|抿嘴|摆了摆手|挥了挥手|摇了摇头|摇摇头|点了点头|点点头|抬起头
          | 低下头|抬头|低头|转过身|转身|皱眉|皱了皱眉|叹了口气|叹气|看了他一眼|看了她一眼|点头|摇头|回头
          | 起身|沉默片刻|顿了顿|停了停|冷哼一声|一愣|一怔|愣了愣|咬牙|咳嗽一声|笑出声|點頭|搖頭 )(?:后|着|道)?$
        """#, options: .allowCommentsAndWhitespace)
    private static let nonNames: Set<String> = [
        "有人","众人","所有人","两人","他们","她们","我们","你们","大家","对方","有人在","有人又","没有人",
        "这时","此时","这才","突然","然后","于是","只见","只听","只好","心里","心中","有人说","似乎","声音",
        "其实","接着","这样","那样","一句话","一句","一声","轻声","低声","大声","抬头","回头","点头","摇头",
        "沉默","不禁","只是","但是","如果","怎么","应该","正在","继续","终于","连忙","连连","缓缓","笑着",
        "刚才","刚刚","那人","那个人","男人","女人","少年","少女","开口","看到","什么","只有","自己","一边",
        "这里","时间","日期","地点","作者","正文","提示","注释","注意","说明","目录","手机","电话","短信","消息",
        "说话","说着","声音传来","突然间","传来","门外","屋里","想起","不知","知道","听到","听见","听说",
        "如下","比如","例如","来源","标题","书名","本章","本书","系统","公告","备注","关键字","关键词","简介","旁白","场景"
    ]
    private var names: Set<String>
    private let aliases: [String: String]
    private var recent: [String] = []
    private var lastLine = -10
    private var byPronoun: [String: String] = [:]
    private(set) var voiceHints: [String: String] = [:]
    private var conflictingHints: Set<String> = []
    private var unambiguousSpeaker: String?
    private static let titles: [String: String] = [
        "女士": "她", "小姐": "她", "姑娘": "她", "夫人": "她", "太太": "她", "公主": "她",
        "师姐": "她", "师妹": "她", "師姐": "她", "師妹": "她", "姐姐": "她", "妹妹": "她",
        "妈妈": "她", "媽媽": "她", "母亲": "她", "母親": "她", "阿姨": "她", "奶奶": "她",
        "先生": "他", "公子": "他", "少爷": "他", "少爺": "他", "王爷": "他", "王爺": "他",
        "师兄": "他", "师弟": "他", "師兄": "他", "師弟": "他", "哥哥": "他", "弟弟": "他",
        "爸爸": "他", "父亲": "他", "父親": "他", "叔叔": "他", "爷爷": "他", "爺爺": "他"
    ]
    private var quotes: [unichar] = []
    private var continuedRole = Role.dialogue
    private var nextTurn: String?

    init(names: Set<String>, aliases: [String: String]) {
        self.names = names
        self.aliases = aliases
    }

    static func isPadding(_ unit: UInt16) -> Bool {
        guard let scalar = UnicodeScalar(unit) else { return false }
        return padding.contains(scalar)
    }

    private mutating func resetScene() {
        recent.removeAll()
        byPronoun.removeAll()
        unambiguousSpeaker = nil
        quotes.removeAll()
        nextTurn = nil
    }

    mutating func read(_ body: NSString) -> [DialogueScript.Cue] {
        var output: [DialogueScript.Cue] = [], location = 0, line = 0
        func emit(_ start: Int, _ end: Int, _ role: Role) {
            var from = start, to = end
            while from < to && Self.isPadding(body.character(at: from)) { from += 1 }
            while to > from && Self.isPadding(body.character(at: to - 1)) { to -= 1 }
            guard from < to else { return }
            if role == .narration, let last = output.last, last.role == role, last.id >= location {
                // Keep an inline quotation used as a title with the surrounding sentence.
                output[output.count - 1] = .init(range: NSRange(location: last.id, length: to - last.id), role: role)
            } else {
                output.append(.init(range: NSRange(location: from, length: to - from), role: role))
            }
        }

        while location < body.length {
            if Task.isCancelled { break }
            let range = body.lineRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(range); line += 1 }
            var first = location, end = NSMaxRange(range)
            while first < end && Self.isPadding(body.character(at: first)) { first += 1 }
            while end > first && Self.isPadding(body.character(at: end - 1)) { end -= 1 }
            guard first < end else { resetScene(); continue }

            let prefix = body.substring(with: NSRange(location: first, length: min(36, end - first)))
            if Self.header.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil {
                resetScene()
                emit(first, end, .narration)
                continue
            }
            if line - lastLine > 2 { recent.removeAll(); byPronoun.removeAll() }
            let carried = nextTurn
            nextTurn = nil
            var start = first, cursor = first
            if let colon = prefix.firstIndex(where: { $0 == "：" || $0 == ":" }),
               let subject = labelSubject(String(prefix[..<colon])) {
                // A fresh speaker label also lets us recover from an unmatched
                // quote in the previous paragraph.
                quotes.removeAll()
                let split = first + colon.utf16Offset(in: prefix) + 1
                var content = split
                while content < end, Self.isPadding(body.character(at: content)) { content += 1 }
                if content == end {
                    nextTurn = subject
                } else if Self.openers[body.character(at: content)] == nil {
                    // A script label governs the whole line, including quoted words within it.
                    emit(first, split, .narration)
                    emit(content, end, identify(subject, line: line, attribution: String(prefix[..<colon])) ?? .dialogue)
                    continue
                }
            }
            var continuation = !quotes.isEmpty
            if continuation, Self.openers[body.character(at: start)] == quotes.first { cursor += 1 }
            while cursor < end {
                if cursor.isMultiple(of: 4096), Task.isCancelled { return output }
                let char = body.character(at: cursor)
                if char == 34, cursor > first, body.character(at: cursor - 1) == 92 {
                    cursor += 1
                    continue
                }
                if char == quotes.last {
                    quotes.removeLast()
                    if quotes.isEmpty {
                        let role = continuation ? continuedRole : infer(body, start: start, end: cursor + 1, line: line,
                            paragraph: range, carried: start == first ? carried : nil)
                        emit(start, cursor + 1, role)
                        start = cursor + 1
                        continuation = false
                    }
                } else if let closing = Self.openers[char], quotes.count < 16 {
                    if quotes.isEmpty {
                        emit(start, cursor, .narration)
                        start = cursor
                    }
                    quotes.append(closing)
                }
                cursor += 1
            }
            if !quotes.isEmpty {
                if !continuation {
                    continuedRole = infer(body, start: start, end: end, line: line, paragraph: range, carried: start == first ? carried : nil)
                }
                emit(start, end, continuedRole)
            } else if start == first, let carried {
                emit(start, end, identify(carried, line: line) ?? .dialogue)
            } else { emit(start, end, .narration) }
        }
        return output
    }

    private mutating func infer(_ text: NSString, start: Int, end: Int, line: Int,
                                paragraph: NSRange, carried: String?) -> Role {
        let left = max(paragraph.location, start - 48)
        let before = text.substring(with: NSRange(location: left, length: start - left)).trimmingCharacters(in: Self.padding)
        let after = text.substring(with: NSRange(location: end, length: min(40, NSMaxRange(paragraph) - end))).trimmingCharacters(in: Self.padding)
        let colon = before.hasSuffix("：") || before.hasSuffix(":")
        let lead = before.trimmingCharacters(in: CharacterSet(charactersIn: "：:，, "))
        let previous = lead.components(separatedBy: Self.stops)
        let last = previous.last ?? ""
        let tail = after.components(separatedBy: Self.stops).first ?? ""
        var person = speaker(in: last)
        // A reporting verb may have its subject in the preceding action clause.
        if person == "", previous.count > 1 { person = actor(in: previous[previous.count - 2]) ?? "" }
        if person == nil, colon { person = actionName(in: last) ?? labelSubject(last) }
        if let candidate = person ?? carried ?? speaker(in: tail) {
            let attribution = person != nil ? last : (carried == nil ? tail : "")
            return identify(candidate, line: line, attribution: attribution) ?? .dialogue
        }
        // An action can frame a full utterance. Keep inline quotations and
        // people reacting to the line out of the attribution path.
        let terminal = end >= start + 3 && UnicodeScalar(text.character(at: end - 2))
            .map { "。！？?!…".unicodeScalars.contains($0) } == true
        if terminal && !colon {
            let opening = text.substring(with: NSRange(location: start + 1, length: min(25, end - start - 2)))
            let reply = Self.listenerCues.contains { tail.contains($0) }
            if reply { return .dialogue }
            if let subject = actor(in: tail), Self.isVocative(subject, opening) { return .dialogue }
            let separators = CharacterSet(charactersIn: "。！？!?；;”」』’\"＂")
            let precedingSentence = before.trimmingCharacters(in: separators)
                .components(separatedBy: separators).last ?? ""
            let leftAction = before.last.map { "。，,！？!?；;".contains($0) } == true
                ? actionName(in: precedingSentence) : nil
            let rightAction = actionName(in: tail)
            if let leftAction, let rightAction, leftAction != rightAction { return .dialogue }
            if let name = rightAction ?? leftAction {
                guard !Self.isVocative(name, opening) else { return .dialogue }
                if let role = identify(name, line: line) { return role }
            }
        }
        if !colon, let preceding = before.last, !"。！？!?".contains(preceding) {
            if "”」』’\"＂".contains(preceding), lastLine == line, let name = recent.last { return .named(name) }
            return .narration
        }
        if let candidate = actor(in: tail), let role = identify(candidate, line: line) { return role }
        if let head = after.first, head.isLetter, !colon {
            // “梦想”是… is a quoted term. “等一下！”门突然开了。 is speech.
            let sentenceEnd = end - start >= 3 ? UnicodeScalar(text.character(at: end - 2)) : nil
            guard let sentenceEnd, "。！？!?…".unicodeScalars.contains(sentenceEnd) else { return .narration }
            return .dialogue
        }
        if before.isEmpty, recent.count == 2, line == lastLine + 1, let prior = recent.first {
            return identify(prior, line: line) ?? .dialogue
        }
        return .dialogue
    }

    private static let listenerCues = ["闻声", "聞聲", "闻言", "听到", "听见", "听罢", "聽見",
                                       "聽到", "听着", "被叫", "吓了", "吓得", "这句话", "这番话", "这话"]
    // Before a role has been introduced, only accept a conventional short
    // personal name with a strong physical cue. Registered aliases always win.
    private static let surnames = Set("赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜谢邹苏潘葛范彭郎鲁韦马方唐罗薛伍余米贝姚孟顾尹江钟徐林叶萧白宋夏洛陆温刘程黄邓高梁杜段任柳傅莫胡郭肖郝卢熊武丁贺乔穆楚欧宁尉商简黎冉贾鄭劉陳張趙蘇顧葉陸蕭")
    private static let movement = try! NSRegularExpression(pattern:
        #"^(?:正好|连忙|轻轻|慢慢|顺手|随手|忙|又|便|也)?(?:放下|搁下|端起|举起|拿起|收起|拉开|推开|打开|关上|抬起|扬起|弯下|转过|转身|伸出|伸手|指着|拍了|拍着|摆手|招了|招手|挥手|握住|递给|将手|摸了|揉了|擦了|掏出|抽出|从.{1,10}(?:取出|掏出|拿出)|撇了|皱起|眨了|挑眉|挑了|耸了|咧嘴|抿了|咬了|笑着|笑了|叹了|站起|起身|坐下|走到|停下|俯身|摇头|点头|愣了|抬头|低头|放開|揮手|舉起|點頭|搖頭)"#)

    private static func isVocative(_ name: String, _ words: String) -> Bool {
        let words = words.trimmingCharacters(in: padding)
        return !name.isEmpty && words.hasPrefix(name) && words.dropFirst(name.count).first.map {
            "，、！! ,：:？?".contains($0)
        } == true
    }

    private func actionName(in sentence: String) -> String? {
        let clauses = sentence.components(separatedBy: Self.stops).filter { !$0.isEmpty }
        guard !clauses.isEmpty, clauses.count <= 3,
              !Self.listenerCues.contains(where: sentence.contains),
              !["广播", "声音", "有人", "传来", "傳來", "响起"].contains(where: sentence.contains) else { return nil }
        var found: String?
        for clause in clauses {
            let value = clause.trimmingCharacters(in: Self.padding)
            // Only a subject at the start of the clause is eligible. A name
            // after an action or a preposition is frequently its object.
            let maxLength = min(16, max(1, value.count - 1))
            for length in (1...maxLength).reversed() {
                let name = String(value.prefix(length))
                let known = names.contains(name)
                let plausible = (2...3).contains(length) && name.first.map(Self.surnames.contains) == true
                    && valid(name) && !["白天", "叶子", "夏天", "林中", "周围", "门口"].contains(name)
                guard known || plausible else { continue }
                let predicate = String(value.dropFirst(length))
                guard Self.movement.firstMatch(in: predicate, range: NSRange(predicate.startIndex..., in: predicate)) != nil else {
                    if known { return nil }
                    continue
                }
                // Avoid absorbing an adverb into a new character's name.
                if !known && length == 3 && name.last.map({ "又也便忙才正".contains($0) }) == true { continue }
                if let found, found != name { return nil }
                found = name
                break
            }
        }
        return found
    }

    private func labelSubject(_ label: String) -> String? {
        var name = label.trimmingCharacters(in: Self.padding)
        guard name.rangeOfCharacter(from: Self.stops) == nil else { return nil }
        if let opening = name.firstIndex(where: { $0 == "（" || $0 == "(" }),
           name.hasSuffix("）") || name.hasSuffix(")") {
            name = name[..<opening].trimmingCharacters(in: Self.padding)
        }
        if name.hasPrefix("【"), name.hasSuffix("】") { name = String(name.dropFirst().dropLast()) }
        if names.contains(name) { return name }
        return speaker(in: name) ?? actor(in: name) ?? (valid(name) ? name : nil)
    }

    /// Return a subject even when it is a pronoun. An empty subject still marks
    /// reported speech, so “有人说” or “问道” cannot become a character name.
    private func speaker(in clause: String) -> String? {
        let value = clause.trimmingCharacters(in: Self.padding)
        guard let match = Self.speech.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let suffix = Range(match.range, in: value) else { return nil }
        // A known name may end with a modifier such as 笑 in 林笑道.
        var split = suffix.lowerBound
        while !names.isEmpty, split < value.endIndex {
            value.formIndex(after: &split)
            let candidate = String(value[..<split])
            if names.contains(candidate),
               Self.speech.firstMatch(in: value, options: .anchored, range: NSRange(split..., in: value)) != nil {
                return candidate
            }
        }
        let lead = String(value[..<suffix.lowerBound])
        return actor(in: lead) ?? subject(in: lead)
    }

    private func actor(in clause: String) -> String? {
        guard let match = Self.action.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)),
              let suffix = Range(match.range, in: clause) else { return nil }
        return subject(in: String(clause[..<suffix.lowerBound]))
    }

    private func subject(in clause: String) -> String {
        var subject = clause.trimmingCharacters(in: Self.padding)
        for word in ["只听见","只听","只见","这时","此时","忽然","随后","接着","却见","就听","突然","然后","于是","原来是"] where subject.hasPrefix(word) {
            subject.removeFirst(word.count)
        }
        if names.contains(subject) { return subject }
        // Remove the person being addressed before consulting known names.
        if let receiver = subject.firstIndex(where: { "对向朝看冲望對".contains($0) }),
           receiver != subject.startIndex, subject.index(after: receiver) != subject.endIndex {
            var prefix = String(subject[..<receiver])
            if names.contains(prefix) { return prefix }
            for modifier in ["微笑着", "笑着", "笑著", "轻声", "低声", "转身", "转头", "回头", "又"] where prefix.hasSuffix(modifier) {
                prefix.removeLast(modifier.count)
            }
            if valid(prefix) || prefix == "他" || prefix == "她" { return prefix }
            // An unknown speaker addressing a familiar character is still unknown.
            return subject
        }
        // Look at the bounded clause, never scan the whole chapter's growing cast.
        if !names.isEmpty && !valid(subject) {
            var i = subject.startIndex
            while i < subject.endIndex {
                subject.formIndex(after: &i)
                let candidate = String(subject[i...])
                if names.contains(candidate) { return candidate }
            }
        }
        return subject
    }

    private func valid(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        if names.contains(value) { return true }
        guard !Self.nonNames.contains(value), let first = value.first, value.allSatisfy({ $0.isLetter || $0 == "·" }) else { return false }
        if first.isASCII { return first.isUppercase && (2...16).contains(value.count) }
        if value.count == 1 { return "甲乙丙丁".contains(first) }
        return (2...4).contains(value.count) && !"这那有一他她它你我只又也就正都却从把被很的".contains(first)
            && !value.contains("的") && !value.hasSuffix("地") && !value.hasSuffix("着")
    }

    private mutating func noteHint(_ pronoun: String, for name: String) {
        guard !conflictingHints.contains(name) else { return }
        if let previous = voiceHints[name], previous != pronoun {
            // Once contradicted, suppress the hint for the entire chapter, even
            // if a later scene repeats just one of the two pronouns.
            conflictingHints.insert(name)
            voiceHints[name] = nil
        } else {
            voiceHints[name] = pronoun
        }
    }

    private mutating func identify(_ subject: String, line: Int, attribution: String = "") -> Role? {
        let person = subject.trimmingCharacters(in: Self.padding)
        let previous = unambiguousSpeaker
        unambiguousSpeaker = nil
        // Avoid inferring from an addressee, from the words spoken, or from
        // automatic two-person alternation. Only inspect the reporting clause.
        let isolated = !attribution.isEmpty && !attribution.contains(where: { "对對向朝看冲望答".contains($0) })
        let pronoun = person == "她" || person == "他"
        var name: String
        if pronoun, aliases[person] == nil {
            guard let resolved = byPronoun[person] ?? (recent.count == 1 ? recent.first : nil),
                  recent.contains(resolved) else { return nil }
            if isolated, recent.count == 1, previous == resolved, line - lastLine <= 1 {
                noteHint(person, for: resolved)
            }
            guard byPronoun[person == "她" ? "他" : "她"] != resolved else { return nil }
            name = resolved
            byPronoun[person] = name
        } else {
            guard valid(person) else { return nil }
            name = person
            var seen = Set<String>()
            while let target = aliases[name], !target.isEmpty, seen.insert(name).inserted { name = target }
            if let hint = pronoun ? person : Self.titles[String(person.suffix(2))] {
                noteHint(hint, for: name)
            }
        }
        if isolated { unambiguousSpeaker = name }
        names.insert(name)
        recent.removeAll { $0 == name }
        recent.append(name)
        if recent.count > 2 { recent.removeFirst() }
        lastLine = line
        return .named(name)
    }
}
