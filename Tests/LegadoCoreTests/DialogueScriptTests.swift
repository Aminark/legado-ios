import Foundation
import Testing
@testable import LegadoCore

struct DialogueScriptTests {
    private typealias Role = DialogueScript.Role

    private func roles(_ text: String, names: Set<String> = [], aliases: [String: String] = [:]) -> [Role] {
        DialogueScript(text: text, names: names, aliases: aliases)
            .lines().map(\.role).filter { $0 != .narration }
    }

    @Test func reportingVerbsBeforeAndAfterQuotesSeedTwoPersonTurns() {
        let text = """
        林安低声问：“要走吗？”
        「还早。」叶青答道。
        “真的？”
        “当然。”
        """
        #expect(roles(text) == [.named("林安"), .named("叶青"), .named("林安"), .named("叶青")])
    }

    @Test func interruptedSpeechContinuesWithSameSpeaker() {
        let text = "“好。”林安说，“明早出发。”叶青对林安说道：“我也去。”"
        #expect(roles(text, names: ["林安", "叶青"]) == [.named("林安"), .named("林安"), .named("叶青")])
        let addressed = "林安笑着对叶青说：“你看。”\n有人向叶青喊道：“回来！”"
        #expect(roles(addressed, names: ["叶青"]) == [.named("林安"), .dialogue])
    }

    @Test func actionClausesAndUnambiguousPronouns() {
        let text = """
        林安摇了摇头，轻声说：“别走。”
        他又问：“好不好？”
        “行。”叶青笑了笑。
        “那就好。”他点点头。
        """
        #expect(roles(text) == [.named("林安"), .named("林安"), .named("叶青"), .named("林安")])
    }

    @Test func vagueSubjectsAndConflictingPronounsKeepGenericVoice() {
        let text = """
        她说：“快走！”
        有人喊道：“慢一点！”
        众人答道：“好。”
        他们说：“走吧。”
        林安说：“你好。”
        他道：“好久不见。”
        她问：“你还好吗？”
        """
        #expect(roles(text) == [.dialogue, .dialogue, .dialogue, .dialogue, .named("林安"), .named("林安"), .dialogue])
    }

    @Test func voiceHintsUseOnlyNearbyPronounsReferringToOneSpeaker() {
        let text = """
        林安说：“天亮了。”
        他又问：“要走吗？”

        “等一下。”小叶轻声说。
        “外面有雨。”她补充道。
        """
        let script = DialogueScript(text: text, aliases: ["小叶": "叶青"])
        #expect(script.voiceHints == ["林安": "他", "叶青": "她"])
    }

    @Test func titlesProvideHintsForCanonicalSpeakersOnly() {
        let text = """
        李女士：张先生在吗？
        “快请进。”张先生笑道。
        师姐说：“有人找你。”
        林安对王公子说：“请留步。”
        """
        let script = DialogueScript(text: text, aliases: ["李女士": "李安"])
        #expect(script.voiceHints == ["李安": "她", "张先生": "他", "师姐": "她"])
    }

    @Test func voiceHintsIgnoreNamesRecipientsAndAmbiguousReferences() {
        let text = """
        王芳说：“他问过她的姐姐。”
        李强说：“先生来了。”
        她问：“哪位？”

        林安对叶青说：“天亮了。”
        她说：“知道了。”

        李明说：“等等。”
        巷子里传来一阵响动。
        他问：“谁？”
        """
        #expect(DialogueScript(text: text).voiceHints.isEmpty)
    }

    @Test func contradictoryHintsRemainSuppressedEvenAcrossScenesAndAliases() {
        let text = """
        林安说：“天亮了。”
        他又问：“走吗？”
        她又说：“再等等。”

        林安说：“回去吧。”
        他继续说：“不早了。”
        李先生：好的。
        李女士：马上来。
        """
        let aliases = ["李先生": "李安", "李女士": "李安"]
        #expect(DialogueScript(text: text, aliases: aliases).voiceHints.isEmpty)
    }

    @Test func inlineQuotationsMetadataAndTitlesStayInNarration() {
        let text = """
        第十二章：“局外人”
        作者：小白
        她把“自由”写在纸上。
        “梦想”是个好词。
        备注：明日更新
        """
        let script = DialogueScript(text: text)
        #expect(script.lines().map(\.text) == text.components(separatedBy: "\n"))
        #expect(script.lines().allSatisfy { $0.role == .narration })
    }

    @Test func scriptStyleLabelsCoverQuotedWordsAndSpokenText() {
        let text = """
           林安：听说过“山海经”吗？
        小叶: 听过。
        林安说：这是一本奇书。
        小叶：
          我也觉得。
        """
        let lines = DialogueScript(text: text).lines()
        #expect(lines.map(\.text) == ["林安：", "听说过“山海经”吗？", "小叶:", "听过。", "林安说：", "这是一本奇书。", "小叶：", "我也觉得。"])
        #expect(lines.map(\.role) == [.narration, .named("林安"), .narration, .named("小叶"), .narration, .named("林安"), .narration, .named("小叶")])
    }

    @Test func stagedLabelsRecoverAfterMalformedParagraphs() {
        let text = """
        小叶说：“刚才，船开了
        林安（低声）：“没关系。”
        【小叶】：还会有下一班。
        有人喊道：快走！
        """
        #expect(roles(text) == [.named("小叶"), .named("林安"), .named("小叶"), .dialogue])
    }

    @Test func knownNamesDoNotSuppressNewNamesOrAbsorbDialoguePunctuation() {
        let text = """
        林笑道：“风大。”
        王小明说：“林笑说：明天见。”
        “快走！”门突然开了。
        """
        #expect(roles(text, names: ["林笑", "小明"]) == [.named("林笑"), .named("王小明"), .dialogue])
    }

    @Test func consecutiveQuotesInOneTurnAndTraditionalChinese() {
        let text = "葉青輕聲說道：「慢些。」 「不急。」\n林安問道：「真的嗎？」"
        #expect(roles(text) == [.named("葉青"), .named("葉青"), .named("林安")])
    }

    @Test func aliasesAreCanonicalizedAndManualNamesTakePrecedence() {
        let text = "小叶问：“是你？”\n叶子说：“我们认识。”\n雪道：「是我。」"
        let aliases = ["小叶": "叶青", "叶子": "小叶"]
        #expect(roles(text, names: ["雪"], aliases: aliases) == [.named("叶青"), .named("叶青"), .named("雪")])
        #expect(roles("甲：“好。”", aliases: ["甲": "乙", "乙": "甲"]) == [.named("甲")])
    }

    @Test func nestedAndReopenedQuotesRetainAttributionAcrossParagraphs() {
        let text = """
        林安说：
          “前一句没有结束
          “引自「归来」与‘别离’的后一句。”
        叶青答道：『我说「好」。』
        """
        let script = DialogueScript(text: text)
        let spoken = script.lines().filter { $0.role != .narration }
        #expect(spoken.map(\.role) == [.named("林安"), .named("林安"), .named("叶青")])
        #expect(spoken.map(\.text) == ["“前一句没有结束", "“引自「归来」与‘别离’的后一句。”", "『我说「好」。』"])
    }

    @Test func paragraphAndHeadingBoundariesEndOpenQuotesAndAlternation() {
        let text = """
        林安说：“去吧。”
        叶青说：“我
        第一章：明天
        “出发。”
        林安说：“没问题。”
        叶青说：“等等。”
            \u{3000}
        “天亮了。”
        """
        #expect(roles(text) == [.named("林安"), .named("叶青"), .dialogue, .named("林安"), .named("叶青"), .dialogue])
    }

    @Test func escapedQuotesAndApostrophesAreNotDialogueBoundaries() {
        let text = #"Alice: Don't panic. "You can do this."# + "\n" + #"Bob说："Try \"again\" now.""#
        #expect(roles(text) == [.named("Alice"), .named("Bob")])
    }

    @Test func partialPageKeepsCueIdentityAndAccurateUTF16Offset() throws {
        let text = "🌊 海边。\r\n　林安说：“听听🏝️  风的声音。”\r\n叶青点头。"
        let script = DialogueScript(text: text)
        let source = text as NSString
        let cue = try #require(script.cues.first { $0.role == .named("林安") })
        let selection = source.range(of: "  风的声音")
        let offset = source.range(of: "风").location
        #expect(script.lines(in: selection) == [.init(text: "风的声音", role: .named("林安"), offset: offset)])
        let corrected = script.lines(in: selection, overrides: [cue.id: .named("叶青")])
        #expect(corrected == [.init(text: "风的声音", role: .named("叶青"), offset: offset)])
        #expect(script.excerpt(cue.range) == "“听听🏝️  风的声音。”")
        #expect(script.fingerprint == DialogueScript.digest(text))
    }

    @Test func clipsInvalidSelectionsWithoutReadingPartialSurrogatePairs() {
        let script = DialogueScript(text: "🌊啊🌊")
        #expect(script.excerpt(NSRange(location: 1, length: 3)) == "啊")
        #expect(script.lines(in: NSRange(location: NSNotFound, length: 1)).isEmpty)
        #expect(script.lines(in: NSRange(location: -1, length: 2)).isEmpty)
        #expect(script.lines(in: NSRange(location: 0, length: -1)).isEmpty)
        #expect(script.lines(in: NSRange(location: 0, length: Int.max)) == script.lines())
        #expect(script.lines(in: NSRange(location: 0, length: 1)).isEmpty)
    }

    @Test func skipsImageMarkupEvenWhenPageBreakBisectsAttributes() {
        let text = #"<img src="https://assets.test/a.jpg">林安说：“东<mip-img src="/map.png,{"key":"a>b"}">西。”"#
        let script = DialogueScript(text: text)
        let source = text as NSString
        let lines = script.lines()
        #expect(lines.map(\.text) == ["林安说：", "“东西。”"])
        #expect(lines.map(\.role) == [.narration, .named("林安")])
        #expect(lines.first?.offset == source.range(of: "林安").location)
        #expect(script.lines(in: source.range(of: "https://assets.test")).isEmpty)
        let partial = source.range(of: #"map.png,{"key":"a>b"}">西"#)
        let end = script.lines(in: partial)
        #expect(end == [.init(text: "西", role: .named("林安"), offset: source.range(of: "西").location)])
    }

    @Test func longChapterPreservesEveryCueAndPageLookupAtEnd() {
        let text = String(repeating: "林安问：“真的？”\n叶青说：“当然。”\n", count: 1_000)
        let script = DialogueScript(text: text)
        #expect(script.cues.count == 4_000)
        let last = (text as NSString).range(of: "当然", options: .backwards)
        #expect(script.lines(in: last) == [.init(text: "当然", role: .named("叶青"), offset: last.location)])
    }

    @Test func longSpeechPrefersSentencesAndReusesCorrectionAfterImages() throws {
        let first = "“" + String(repeating: "山", count: 125) + "。"
        let second = String(repeating: "海", count: 70) + "，" + String(repeating: "云", count: 90) + "！”"
        let image = #"<img src="https://assets.test/🌻.jpg">"#
        let text = "林安说：" + first + "   " + image + "　" + second
        let script = DialogueScript(text: text)
        let cue = try #require(script.cues.last)
        #expect(cue.role == .named("林安"))
        let lines = script.lines(in: cue.range, overrides: [cue.id: .named("叶青")])
        #expect(lines.map(\.text) == [first, second])
        #expect(lines.map(\.role) == [.named("叶青"), .named("叶青")])
        #expect(lines.map(\.offset) == [cue.id, (text as NSString).range(of: second).location])
    }

    @Test func longSpeechCanSplitOnCommaAndRetainPageOffsets() {
        let start = "🌕   "
        let first = String(repeating: "风", count: 190) + "，"
        let second = String(repeating: "沙", count: 80)
        let text = start + first + second
        let script = DialogueScript(text: text)
        let lines = script.lines(in: (text as NSString).range(of: first + second))
        #expect(lines.map(\.text) == [first, second])
        #expect(lines.map(\.offset) == [start.utf16.count, (start + first).utf16.count])
    }

    @Test func unpunctuatedSpeechRespectsGraphemeBoundariesAndUTF16Offsets() {
        let first = String(repeating: "风", count: 239) + "👨‍👩‍👧‍👦"
        let second = String(repeating: "e\u{301}", count: 239) + "🇨🇳"
        let text = first + second + "尾声。"
        let lines = DialogueScript(text: text).lines()
        #expect(lines.map(\.text) == [first, second, "尾声。"])
        #expect(lines.map(\.offset) == [0, first.utf16.count, (first + second).utf16.count])
        #expect(lines.allSatisfy { $0.text.count <= 240 })
        let trailing = first + "。”"
        #expect(DialogueScript(text: trailing).lines().map(\.text).joined() == trailing)
    }

    @Test func gesturesUseKnownSubjectsAndPreserveUncertainTurns() {
        #expect(roles("顾平打开房门。“快进来！”") == [.named("顾平")])
        #expect(roles("“快走。”林青山拿起背包。") == [.named("林青山")])
        #expect(roles("叶青放下手里的书：“天亮了。”") == [.named("叶青")])
        let people: Set<String> = ["沈岚", "顾平"]
        for snippet in ["沈岚放下手中的茶杯。“明天再来。”", "“休息吧。”沈岚擦了擦额头的汗。",
                        "沈岚推开门，朝顾平招手。“还不进来？”"] {
            #expect(roles(snippet, names: people) == [.named("沈岚")])
        }
        #expect(roles("“车来了。”小顾收起雨伞。", aliases: ["小顾": "顾平"]) == [.named("顾平")])
        for snippet in ["“顾平，慢点！”顾平闻声回头。", "“欢迎光临。”沈岚听见身后有人说话。",
                        "“很快就好。”顾平听到这句话，立即站起来。", "沈岚放下笔。“怎么了？”顾平推开门。",
                        "“顾平，等等！”顾平停下脚步。", "沈岚走到大厅。广播里响起：“请进站。”"] {
            #expect(roles(snippet, names: people) == [.dialogue])
        }
        #expect(roles("顾平说：“别动！”沈岚抬起头。", names: people) == [.named("顾平")])
    }

    @Test func lineRangesPreserveExactSourceSpansAcrossImagesAndSplits() throws {
        let image = #"<mip-img src="/map.png,{"key":"a>b"}">"#
        let text = "林安说：“东" + image + "西。”  \n叶青答：“好。”"
        let source = text as NSString
        let lines = DialogueScript(text: text).lines()
        #expect(lines.map(\.text) == ["林安说：", "“东西。”", "叶青答：", "“好。”"])
        #expect(lines.map { source.substring(with: $0.range) } == [
            "林安说：",
            "“东" + image + "西。”",
            "叶青答：",
            "“好。”"
        ])

        let first = "“" + String(repeating: "山", count: 125) + "。"
        let second = String(repeating: "海", count: 70) + "，" + String(repeating: "云", count: 90) + "！”"
        let inlineImage = #"<img src="https://assets.test/🌻.jpg">"#
        let longText = "林安说：" + first + "   " + inlineImage + "　" + second
        let longSource = longText as NSString
        let cue = try #require(DialogueScript(text: longText).cues.last)
        let splitLines = DialogueScript(text: longText).lines(in: cue.range)
        #expect(splitLines.count == 2)
        #expect(longSource.substring(with: splitLines[0].range) == first)
        #expect(longSource.substring(with: splitLines[1].range) == second)
    }
}
