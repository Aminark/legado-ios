import Foundation

/// The share format used by legado-E's StringUtils. The substitutions obscure a
/// link for sharing. They do not authenticate the sender or protect the URL.
public enum LegadoShibboleth {
    public enum Kind: String, CaseIterable, Sendable {
        case bookSource, rssSource, replaceRule, textTocRule, httpTTS, dictRule

        public var code: String {
            switch self {
            case .bookSource: "sy"
            case .rssSource: "dy"
            case .replaceRule: "jh"
            case .textTocRule: "ml"
            case .httpTTS: "ld"
            case .dictRule: "zd"
            }
        }

        public var title: String {
            switch self {
            case .bookSource: "书源"
            case .rssSource: "订阅源"
            case .replaceRule: "净化规则"
            case .textTocRule: "TXT 目录规则"
            case .httpTTS: "朗读引擎"
            case .dictRule: "词典规则"
            }
        }

        static func matching(_ name: String) -> Self? {
            if name.lowercased() == "txttocrule" { return .textTocRule }
            return allCases.first { $0.rawValue.lowercased() == name.lowercased() || $0.code == name }
        }
    }

    public struct Decoded: Equatable, Sendable {
        /// Just the command, excluding surrounding clipboard contents.
        public let token: String
        public let url: URL
        public let typeCode: String
        public var kind: Kind? { Kind.allCases.first { $0.code == typeCode } }
        public let expiresAt: Date?
        public let isExpired: Bool
        public let customWord: String
    }

    private static let prefix = "复制口令到阅读导入"
    private static let mappings: [(String, [String])] = [
        ("https://", ["#L:"]),
        (".", ["电", "店", "垫", "殿", "。"]),
        ("%", ["白", "百", "拜", "摆", "💯"]),
        ("/", ["杠", "刚", "钢", "岗", "🎹"]),
        ("zip", ["压", "亚", "呀", "牙", "🦆"]),
        ("json", ["串", "穿", "船", "传", "🚢"]),
        ("4", ["四", "是", "时", "丝", "🕓"]),
        ("5", ["五", "武", "误", "勿", "🕔"]),
        ("6", ["六", "刘", "留", "陆", "🕕"]),
        ("0", ["零", "另", "玲", "灵", "⏰"]),
        ("com", ["🛜1", "🌐1", "🌏1"]),
        ("cn", ["🛜2", "🌐2", "🌏2"]),
        ("net", ["🛜3", "🌐3", "🌏3"]),
        ("org", ["🛜7", "🌐7", "🌏7"]),
        ("xyz", ["🛜8", "🌐8", "🌏8"]),
        ("me", ["🛜9", "🌐9", "🌏9"])
    ]

    private static let forward = Dictionary(grouping: mappings.sorted { $0.0.count > $1.0.count }) { $0.0.first! }
    private static let reverse: [Character: [(String, String)]] = {
        let tokens = mappings.flatMap { key, values in values.map { ($0, key) } }
        return Dictionary(grouping: tokens.sorted { $0.0.count > $1.0.count }) { $0.0.first! }
    }()

    public static func encode(url: String, kind: Kind, expiryDays: Int = 0, seed: UInt64? = nil) -> String {
        let now = UInt64(Date().timeIntervalSince1970 * 1_000)
        var random = KotlinRandom(seed: seed ?? now)
        // Escape literal Chinese/emoji in a URL so they cannot become tokens.
        var input = (url.addingPercentEncoding(withAllowedCharacters: .init(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/?#[]@!$&'()*+,;=%"
        )) ?? url)[...]
        var encoded = ""
        while let first = input.first {
            if let (key, values) = forward[first]?.first(where: { input.hasPrefix($0.0) }) {
                encoded += values[random.index(count: values.count)]
                input = input.dropFirst(key.count)
            } else {
                encoded.append(input.removeFirst())
            }
        }
        let days = min(UInt64(max(expiryDays, 0)), (UInt64.max - now) / 86_400_000)
        let expiry = days == 0 ? 0 : now + days * 86_400_000
        return "\(prefix)\(encoded)！\(kind.code)©\(String(expiry).prefix(7))¥Sigma^"
    }

    public static func decode(_ text: String, now: Date = Date()) -> Decoded? {
        // Only HTTPS has a marker in Sigma. Recognize a literal HTTP scheme
        // solely inside the original wrapper, never in arbitrary pasted prose.
        let marker = text.range(of: "#L:")?.lowerBound
        let http = text.range(of: prefix + "http:")?.lowerBound
        guard let start = [marker, http].compactMap({ $0 }).min() else { return nil }
        let body = text[start...].dropFirst(start == http ? prefix.count : 0)
        let end = body.firstIndex(of: "！") ?? body.endIndex
        var input = body[..<end]
        var restored = ""
        while let first = input.first {
            if let (token, key) = reverse[first]?.first(where: { input.hasPrefix($0.0) }) {
                restored += key
                input = input.dropFirst(token.count)
            } else {
                restored.append(input.removeFirst())
            }
        }
        guard !restored.contains(where: { $0.isWhitespace || $0 == "\\" }),
              let url = URL(string: restored), ["https", "http"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.port.map({ (1...65535).contains($0) }) != false else { return nil }

        var tokenEnd = end == body.endIndex ? end : body.index(after: end)
        var type = ""
        var expiresAt: Date?
        var customWord = ""
        let suffix = body[end...].dropFirst()
        if let copyright = suffix.firstIndex(of: "©") {
            type = String(suffix[..<copyright])
            let date = suffix[copyright...].dropFirst()
            guard let yen = date.firstIndex(of: "¥"), (1...7).contains(date[..<yen].count),
                  let prefix = UInt64(date[..<yen]) else { return nil }
            // Sigma takes seven leading digits of epoch milliseconds. The
            // Android decoder multiplies that prefix by 1,000,000 ms.
            if prefix > 0 { expiresAt = Date(timeIntervalSince1970: Double(prefix) * 1_000) }
            let custom = date[yen...].dropFirst()
            tokenEnd = custom.startIndex
            if let stop = custom.firstIndex(of: "^") {
                customWord = String(custom[..<stop])
                tokenEnd = custom.index(after: stop)
            }
        }
        return Decoded(token: String(text[start..<tokenEnd]), url: url, typeCode: type, expiresAt: expiresAt,
                       isExpired: expiresAt.map { $0 < now } ?? false, customWord: customWord)
    }

    public static func validated(_ text: String, now: Date = Date()) throws -> Decoded {
        guard let decoded = decode(text, now: now) else {
            throw BookSourceImportError.invalidShibboleth("未找到有效的阅读口令，请复制完整口令。")
        }
        guard !decoded.isExpired else {
            throw BookSourceImportError.invalidShibboleth("阅读口令已过期，请获取新口令。")
        }
        return decoded
    }

    // Kotlin Random(Long) uses XorWow with 64 warm-up rounds. Even the
    // one-element scheme mapping consumes a draw in StringUtils.toShibboleth.
    private struct KotlinRandom {
        var x, y, z, w, v, addend: UInt32

        init(seed: UInt64) {
            x = UInt32(truncatingIfNeeded: seed)
            y = UInt32(seed >> 32)
            z = 0
            w = 0
            v = ~x
            addend = (x << 10) ^ (y >> 4)
            for _ in 0..<64 { _ = next() }
        }

        mutating func next() -> UInt32 {
            let t = x ^ (x >> 2)
            (x, y, z, w, v) = (y, z, w, v, t ^ (t << 1) ^ v ^ (v << 4))
            addend &+= 362_437
            return v &+ addend
        }

        mutating func index(count: Int) -> Int {
            // The only bounds used by the mapping are 1, 3 and 5.
            let limit = (1 << 31) / count * count
            var value: Int
            repeat { value = Int(next() >> 1) } while value >= limit
            return value % count
        }
    }
}
