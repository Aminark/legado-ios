import Foundation

/// Sigma treats only these leading markers as formatting instructions. Other
/// HTML found in a metadata field is still ordinary text to be cleaned.
public enum BookIntroContent: Equatable, Sendable {
    case plain(String)
    case web(html: String)
    case html(String)
    case markdown(String)

    private enum Wrapper: String, CaseIterable {
        case web = "<useweb>"
        case html = "<usehtml>"
        case markdown = "<md>"
    }

    private static func normalize(_ value: String) -> (text: String, wrapper: Wrapper?) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let wrapper = Wrapper.allCases.first(where: { trimmed.hasPrefix($0.rawValue) }) {
            return (trimmed, wrapper)
        }
        return (MetadataTextSanitizer().clean(trimmed) ?? "", nil)
    }

    public static func preservingMarkup(_ value: String) -> String {
        normalize(value).text
    }

    /// Use this at the boundary between rule evaluation and storing book data.
    public static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = preservingMarkup(value)
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func parse(_ value: String) -> Self {
        let (text, wrapper) = normalize(value)
        guard let wrapper else { return .plain(text) }
        // BookInfoActivity accepts nonstandard closing tags and falls back
        // to displaying the whole string when the last '<' is missing.
        let body = text.dropFirst(wrapper.rawValue.count)
        guard let end = body.lastIndex(of: "<") else { return .plain(text) }
        let content = String(body[..<end])
        switch wrapper {
        case .web: return .web(html: content)
        case .html: return .html(content)
        case .markdown: return .markdown(content)
        }
    }

    /// List rows receive already-cleaned metadata. Keep markup out of previews.
    public static func summary(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        guard value.hasPrefix("<") else { return value }
        switch parse(value) {
        case .plain(let text): return text.isEmpty ? nil : text
        case .web(let html), .html(let html): return MetadataTextSanitizer().clean(html)
        case .markdown(let markdown):
            let text = String(renderMarkdown(markdown).characters)
            return text.isEmpty ? nil : text
        }
    }

    public static func webURL(_ url: URL?) -> URL? {
        guard let url = url?.absoluteURL, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    public static func baseURL(for bookURL: String) -> URL? {
        // Do not pass Legado's trailing request options to the renderer.
        let address = bookURL.components(separatedBy: ",").first ?? ""
        return webURL(URL(string: address))
    }

    /// Text renders Markdown inline styles but omits block structure. Restore
    /// paragraph breaks and list markers while retaining the original runs.
    public static func renderMarkdown(_ value: String, baseURL: URL? = nil) -> AttributedString {
        guard let parsed = try? AttributedString(markdown: value, baseURL: webURL(baseURL)) else {
            return AttributedString(value)
        }
        var result = AttributedString()
        var previous: PresentationIntent?
        for run in parsed.runs {
            if let intent = run.presentationIntent, intent != previous {
                if previous != nil { result += AttributedString("\n") }
                for (index, component) in intent.components.enumerated() {
                    guard case .listItem(let ordinal) = component.kind else { continue }
                    let ordered = intent.components.dropFirst(index + 1).first?.kind == .orderedList
                    result += AttributedString(ordered ? "\(ordinal). " : "• ")
                    break
                }
                previous = intent
            }
            if run.inlinePresentationIntent?.contains(.softBreak) == true {
                result += AttributedString("\n")
            } else {
                var fragment = AttributedString(parsed[run.range])
                if let link = run.link { fragment.link = webURL(link) }
                result += fragment
            }
        }
        return result
    }
}

extension Book {
    public var displayIntro: String? {
        if let customIntro, !customIntro.isEmpty { return customIntro }
        return intro
    }
}
