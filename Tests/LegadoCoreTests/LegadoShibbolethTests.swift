import Foundation
import Testing
@testable import LegadoCore

struct LegadoShibbolethTests {
    @Test func androidSigmaSamplesUseTheSameTokenStream() throws {
        // Generated with legado-E StringUtils.toShibboleth(url, "sy", 1765400000123L)
        // and DirectLinkUpload expiry set to zero.
        let samples = [
            ("https://source.example.com/04%25/t6.json.zip", "复制口令到阅读导入#L:source殿example垫🛜1刚零是白2勿🎹t留店传垫压！sy©0¥Sigma^"),
            ("https://a.com/b.cn/x.net/r.org/y.xyz/m.me/4560.json", "复制口令到阅读导入#L:a殿🌏1岗b店🛜2刚x电🌏3🎹r垫🌐7岗y垫🌐8🎹m店🛜9杠四勿刘另。🚢！sy©0¥Sigma^")
        ]
        for (url, sample) in samples {
            let decoded = try #require(LegadoShibboleth.decode("转发\n\(sample)\n请查收！"))
            #expect(decoded.url.absoluteString == url)
            #expect(decoded.token == String(sample.dropFirst("复制口令到阅读导入".count)))
            #expect(decoded.kind == .bookSource)
            #expect(decoded.customWord == "Sigma")
            #expect(decoded.expiresAt == nil)
            #expect(!decoded.isExpired)
            #expect(LegadoShibboleth.encode(url: url, kind: .bookSource, seed: 1_765_400_000_123) == sample)
        }
    }

    @Test func everyReplacementAndAdjacentTokenRoundTrips() throws {
        for (original, tokens) in [
            (".", "电店垫殿。"), ("%", "白百拜摆💯"), ("/", "杠刚钢岗🎹"),
            ("zip", "压亚呀牙🦆"), ("json", "串穿船传🚢"), ("4", "四是时丝🕓"),
            ("5", "五武误勿🕔"), ("6", "六刘留陆🕕"), ("0", "零另玲灵⏰")
        ] {
            for token in tokens {
                let decoded = try #require(LegadoShibboleth.decode("#L:a电test杠\(token)20！jh©0¥规则^"))
                #expect(decoded.url.absoluteString == "https://a.test/\(original)20")
                #expect(decoded.customWord == "规则")
            }
        }
        for globe in ["🛜", "🌐", "🌏"] {
            let tokens = [1, 2, 3, 7, 8, 9].map { "\(globe)\($0)" }.joined()
            let decoded = try #require(LegadoShibboleth.decode("#L:a电test杠\(tokens)1！ml©0¥Sigma^"))
            #expect(decoded.url.absoluteString == "https://a.test/comcnnetorgxyzme1")
        }
        let url = "https://a.com/0zip45.json6.cn.net.org.xyz.me/comme?src=https://b.cn/a%20b&x=04#top"
        for seed in 0..<100 {
            let text = LegadoShibboleth.encode(url: url, kind: .rssSource, seed: UInt64(seed))
            #expect(LegadoShibboleth.decode(text)?.url.absoluteString == url)
        }
    }

    @Test func typedImportResolvesRemoteURLAndRejectsOtherKinds() throws {
        let url = try #require(URL(string: "https://example.org/sources.json"))
        for (kind, code) in zip(LegadoShibboleth.Kind.allCases, ["sy", "dy", "jh", "ml", "ld", "zd"]) {
            #expect(kind.code == code)
            let text = LegadoShibboleth.encode(url: url.absoluteString, kind: kind)
            #expect(text.hasSuffix("！\(code)©0¥Sigma^"))
            #expect(LegadoShibboleth.decode(text)?.kind == kind)
            #expect(try RuleImportInput.parse("分享：\(text) 完", kind: kind.rawValue) == .remote(url, withoutUserAgent: false))
            let other = kind == .bookSource ? "rssSource" : "bookSource"
            #expect(throws: BookSourceImportError.self) { try RuleImportInput.parse(text, kind: other) }
        }
        #expect(try RuleImportInput.parse("#L:example电🌐7杠sources店穿！©0¥^") == .remote(url, withoutUserAgent: false))
        #expect(throws: BookSourceImportError.self) { try RuleImportInput.parse("#L:a店test！xx©0¥Sigma^") }
        let json = ##"{"bookSourceName":"#L:测试"}"##
        #expect(try RuleImportInput.parse(json) == .json(json))
    }

    @Test func expiryIsTruncatedToThousandsOfSecondsAndCheckedBeforeImport() throws {
        let text = "#L:rules电test杠a殿船！sy©1600123¥分享^"
        let date = Date(timeIntervalSince1970: 1_600_123_000)
        let decoded = try #require(LegadoShibboleth.decode(text, now: date))
        #expect(decoded.expiresAt == date)
        #expect(!decoded.isExpired)
        #expect(LegadoShibboleth.decode(text, now: date.addingTimeInterval(1))?.isExpired == true)
        #expect(throws: BookSourceImportError.invalidShibboleth("阅读口令已过期，请获取新口令。")) {
            try RuleImportInput.parse(text)
        }
        let now = Date()
        let encoded = LegadoShibboleth.encode(url: "https://rules.test", kind: .httpTTS, expiryDays: 1, seed: 42)
        let interval = try #require(LegadoShibboleth.decode(encoded)?.expiresAt).timeIntervalSince(now)
        #expect((85_400...86_401).contains(interval))
    }

    @Test func invalidAndAmbiguousInputDoesNotBecomeADownload() throws {
        for text in ["普通字符串", "file:///tmp/a", "#L:！sy©0¥Sigma^", "#L:杠bad！sy©0¥Sigma^",
                     "#L:a b！sy©0¥Sigma^", "#L:a.test！sy©nan¥^", "#L:a.test！sy©999999999999999999999¥^"] {
            #expect(LegadoShibboleth.decode(text) == nil)
            #expect(throws: BookSourceImportError.self) { try RuleImportInput.parse(text) }
        }
        let url = "http://example.org/规则电.json"
        let text = LegadoShibboleth.encode(url: url, kind: .rssSource)
        #expect(LegadoShibboleth.decode(text)?.url.absoluteString.removingPercentEncoding == url)
    }
}
