import Foundation

public struct BookSourceHeaderResolver: Sendable {
    public init() {}

    public func resolve(_ source: BookSource, includeLoginHeader: Bool = true) throws -> [String: String] {
        try resolve(
            source,
            includeLoginHeader: includeLoginHeader,
            cancellation: nil,
            requestTimeout: nil,
            maximumResponseBytes: nil
        )
    }

    func resolve(
        _ source: BookSource,
        includeLoginHeader: Bool = true,
        cancellation: RuleExecutionCancellation?,
        requestTimeout: TimeInterval?,
        maximumResponseBytes: Int? = nil,
        variables: [String: String] = [:],
        explore: ExploreScriptState? = nil
    ) throws -> [String: String] {
        var headers: [String: String] = [:]
        if let raw = source.header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let script: String?
            if raw.lowercased().hasPrefix("@js:") {
                script = String(raw.dropFirst(4))
            } else if raw.lowercased().hasPrefix("<js>"), raw.lowercased().hasSuffix("</js>") {
                script = String(raw.dropFirst(4).dropLast(5))
            } else {
                script = nil
            }
            let json: String
            if let script {
                var context = RuleExecutionContext(variables: variables, source: source)
                context.explore = explore
                context.cancellation = cancellation
                context.requestTimeout = requestTimeout
                context.maximumResponseBytes = maximumResponseBytes
                json = try JavaScriptRuleEvaluator().evaluate(
                    script: script,
                    result: .null,
                    executionContext: context
                ).value.stringValue
            } else {
                json = raw
            }
            if case .object(let object) = try LegadoURLBuilder.decodeLenientJSON(json) {
                headers = object.mapValues(\.stringValue)
            }
        }
        if includeLoginHeader {
            headers.merge(BookSourceRuntimeStore.shared.loginHeaders(sourceID: source.id)) { _, login in login }
        }
        return headers
    }
}
