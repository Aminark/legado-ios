import CoreFoundation
import Foundation

public enum RuleImportInput: Sendable, Equatable {
    case json(String)
    case remote(URL, withoutUserAgent: Bool)

    public static func parse(_ input: String, kind: String = "bookSource") throws -> Self {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        if value.hasPrefix("{"), value.hasSuffix("}") { return .json(value) }
        if value.hasPrefix("["), value.hasSuffix("]"), (try? JSONValue.decode(data: Data(value.utf8))) != nil {
            return .json(value)
        }
        if value.contains("#L:") || value.contains("复制口令到阅读导入http:") {
            let decoded = try LegadoShibboleth.validated(value)
            if !decoded.typeCode.isEmpty, !kind.isEmpty {
                let target = LegadoShibboleth.Kind.matching(kind)
                guard let actual = decoded.kind, actual == target else {
                    let name = decoded.kind?.title ?? "未知类型"
                    throw BookSourceImportError.invalidShibboleth(
                        "阅读口令类型不匹配，收到的是\(name)口令，当前入口需要\(target?.title ?? kind)口令。"
                    )
                }
            }
            return .remote(decoded.url, withoutUserAgent: false)
        }
        if let start = value.range(of: "]("), value.hasSuffix(")") {
            value = String(value[start.upperBound..<value.index(before: value.endIndex)])
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "*`<> \n\r\t"))
        if let url = URL(string: value), ["legado", "yuedu"].contains(url.scheme?.lowercased() ?? "") {
            guard isDeepLink(url, for: kind),
                  let src = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "src" })?.value,
                  !["legado", "yuedu"].contains(URL(string: src.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme?.lowercased() ?? "") else {
                throw BookSourceImportError.invalidDocument("二维码或深链类型不匹配，需要 \(kind)")
            }
            return try parse(src, kind: kind)
        }
        let marker = "#requestWithoutUA"
        let withoutUA = value.hasSuffix(marker)
        if withoutUA { value = String(value.dropLast(marker.count)) }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false else {
            throw BookSourceImportError.invalidDocument("请输入 JSON、HTTP(S) 地址、阅读口令或 Legado 导入二维码")
        }
        return .remote(url, withoutUserAgent: withoutUA)
    }

    /// The generic Android import routes are resolved in the existing source
    /// preview, which checks the downloaded JSON type before presenting it.
    public static func isDeepLink(_ url: URL, for kind: String) -> Bool {
        guard ["legado", "yuedu"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let host = url.host?.lowercased()
        let path = url.path.lowercased()
        let kind = kind.lowercased()
        if host == "import" {
            if path == "/" + kind { return true }
            return kind == "booksource" && ["/auto", "/importonline"].contains(path)
        }
        guard path == "/importonline" else { return false }
        switch kind {
        case "booksource": return host == "booksource"
        case "replacerule": return host == "replace"
        default: return false
        }
    }

    public func request() -> URLRequest? {
        guard case .remote(let url, let withoutUA) = self else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        if withoutUA { request.setValue("null", forHTTPHeaderField: "User-Agent") }
        return request
    }

    public func documentData() async throws -> Data {
        if case .json(let json) = self { return Data(json.utf8) }
        guard let request = request() else { throw URLError(.badURL) }
        let (data, response) = try await URLSessionHTTPTransport.shared.download(for: request)
        if let response = response as? HTTPURLResponse, !(200...299).contains(response.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

public enum IncomingURLRoute: Sendable, Equatable {
    case libraryBackup
    case localBook
    case bookSource
    case replaceRuleDeepLink
    case rssSourceDeepLink
    case httpTTSDeepLink
    case txtTocRuleDeepLink

    private static let sniffPrefixBytes = 64 * 1_024

    public static func classify(_ url: URL) -> Self {
        if url.isFileURL {
            switch url.pathExtension.lowercased() {
            case "legadobackup":
                return .libraryBackup
            case "epub", "cbz", "zip":
                return .localBook
            case "txt":
                return isBookSourceTextFile(at: url) ? .bookSource : .localBook
            default:
                return .bookSource
            }
        }
        if RuleImportInput.isDeepLink(url, for: "replaceRule") {
            return .replaceRuleDeepLink
        }
        if RuleImportInput.isDeepLink(url, for: "rssSource") {
            return .rssSourceDeepLink
        }
        if RuleImportInput.isDeepLink(url, for: "httpTTS") {
            return .httpTTSDeepLink
        }
        if RuleImportInput.isDeepLink(url, for: "textTocRule") {
            return .txtTocRuleDeepLink
        }
        return .bookSource
    }

    private static func isBookSourceTextFile(at url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var matched = false
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            matched = inspectBookSourceTextFile(at: readableURL)
        }
        return coordinationError == nil && matched
    }

    private static func inspectBookSourceTextFile(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return false
        }
        if let fileSize = values.fileSize, fileSize <= 0 || fileSize > BookSourceImporter.maximumDocumentBytes {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: sniffPrefixBytes), !prefix.isEmpty else {
            return false
        }
        guard looksLikeJSONContainerPrefix(prefix) else {
            return false
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let normalized = try? BookSourceImporter().normalizedData(data),
              let document = try? JSONValue.decode(data: normalized) else {
            return false
        }
        return isBookSourceDocument(document)
    }

    private static func looksLikeJSONContainerPrefix(_ prefix: Data) -> Bool {
        if prefix.count > 10, prefix[0] == 0x1F, prefix[1] == 0x8B, prefix[2] == 0x08 {
            return true
        }
        guard let text = decodePrefixText(prefix) else { return false }
        let scalars = text.unicodeScalars.drop { CharacterSet.whitespacesAndNewlines.contains($0) }
        guard let first = scalars.first else { return false }
        if first == "{" {
            let afterOpen = scalars.dropFirst().drop { CharacterSet.whitespacesAndNewlines.contains($0) }
            return afterOpen.first == "\""
        }
        if first == "[" {
            let afterArray = scalars.dropFirst().drop { CharacterSet.whitespacesAndNewlines.contains($0) }
            return afterArray.first == "{"
        }
        return false
    }

    private static func decodePrefixText(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return decodeTrimmed(Data(data.dropFirst(3)), encoding: .utf8)
        }
        if data.starts(with: [0xFF, 0xFE]) {
            var body = Data(data.dropFirst(2))
            if body.count % 2 == 1 { body.removeLast() }
            return String(data: body, encoding: .utf16LittleEndian)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            var body = Data(data.dropFirst(2))
            if body.count % 2 == 1 { body.removeLast() }
            return String(data: body, encoding: .utf16BigEndian)
        }
        if let utf8 = decodeTrimmed(data, encoding: .utf8) {
            return utf8
        }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        return decodeTrimmed(data, encoding: gb18030)
    }

    private static func decodeTrimmed(_ data: Data, encoding: String.Encoding) -> String? {
        for drop in 0...min(3, data.count) {
            let slice = drop == 0 ? data : Data(data.dropLast(drop))
            if let text = String(data: slice, encoding: encoding) {
                return text
            }
        }
        return nil
    }

    private static func isBookSourceDocument(_ document: JSONValue) -> Bool {
        if case .object = document,
           case .array(let urls) = document["sourceUrls"],
           !urls.isEmpty,
           urls.allSatisfy({
               if case .string(let value) = $0 {
                   return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
               }
               return false
           }) {
            return true
        }
        let entries: [JSONValue]
        switch document {
        case .object:
            entries = [document]
        case .array(let values) where !values.isEmpty:
            entries = values
        default:
            return false
        }
        var hasBookSource = false
        for entry in entries {
            guard case .object = entry else { return false }
            if case .string(let url) = entry["bookSourceUrl"],
               !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hasBookSource = true
            }
        }
        return hasBookSource
    }
}
