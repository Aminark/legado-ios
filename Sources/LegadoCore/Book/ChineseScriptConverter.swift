import Foundation

public enum ChineseConverterMode: Int, Codable, CaseIterable, Identifiable, Sendable {
    case off = 0
    case simplified = 1
    case traditional = 2

    public static let preferenceKey = "chineseConverterType"

    public init(rawPreference: Int) {
        self = Self(rawValue: rawPreference) ?? .off
    }

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .off: "关闭"
        case .simplified: "繁转简"
        case .traditional: "简转繁"
        }
    }
}

public struct ChineseScriptConverter: Sendable {
    public init() {}

    public func convert(_ text: String, mode: ChineseConverterMode) -> String {
        guard !text.isEmpty else { return text }
        let transform: StringTransform
        switch mode {
        case .off: return text
        case .simplified: transform = StringTransform(rawValue: "Traditional-Simplified")
        case .traditional: transform = StringTransform(rawValue: "Simplified-Traditional")
        }
        return text.applyingTransform(transform, reverse: false) ?? text
    }

    public func convertChapterContent(_ content: String, mode: ChineseConverterMode) -> String {
        guard mode != .off, !content.isEmpty else { return content }
        // Text slices already contain any line breaks surrounding inline images.
        return ChapterImageMarkup.mapText(in: content, separator: "") { text, _ in
            convert(text, mode: mode)
        }
    }
}
