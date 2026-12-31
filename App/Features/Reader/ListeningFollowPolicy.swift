import Foundation

/// Tracks whether the reader viewport is synchronized with active TTS narration
/// or has moved away into free-browse mode, without abruptly pulling the reader back.
public struct ListeningFollowTracker: Equatable, Sendable {
    public enum AnchorDirection: Equatable, Sendable {
        case behind
        case ahead
    }

    public private(set) var isFollowing = true
    public private(set) var spokenChapterIndex = 0
    public private(set) var spokenOffset = 0
    private var recentProgrammaticJump: (chapter: Int, offset: Int, timestamp: TimeInterval)?

    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isFollowing == rhs.isFollowing
            && lhs.spokenChapterIndex == rhs.spokenChapterIndex
            && lhs.spokenOffset == rhs.spokenOffset
    }

    public mutating func beginSession(chapterIndex: Int, offset: Int) {
        spokenChapterIndex = chapterIndex
        spokenOffset = max(0, offset)
        isFollowing = true
        recentProgrammaticJump = nil
    }

    public mutating func reset() {
        isFollowing = true
        recentProgrammaticJump = nil
    }

    public mutating func updateSpokenLocation(chapterIndex: Int, offset: Int) {
        spokenChapterIndex = chapterIndex
        spokenOffset = max(0, offset)
    }

    public mutating func recordProgrammaticJump(chapterIndex: Int, offset: Int, now: TimeInterval) {
        recentProgrammaticJump = (chapterIndex, max(0, offset), now)
    }

    @discardableResult
    public mutating func snapBackToSpeech(now: TimeInterval) -> (chapterIndex: Int, offset: Int) {
        isFollowing = true
        recentProgrammaticJump = (spokenChapterIndex, spokenOffset, now)
        return (spokenChapterIndex, spokenOffset)
    }

    public mutating func resumeSpeechAtViewport(chapterIndex: Int, offset: Int) {
        spokenChapterIndex = chapterIndex
        spokenOffset = max(0, offset)
        isFollowing = true
        recentProgrammaticJump = nil
    }

    /// Evaluates a reader viewport position change.
    /// Returns `true` when the reader is currently browsing away from narration.
    @discardableResult
    public mutating func viewportDidMove(
        chapterIndex: Int,
        offset: Int,
        visiblePageRange: NSRange?,
        now: TimeInterval
    ) -> Bool {
        if let jump = recentProgrammaticJump, now - jump.timestamp < 0.75 {
            if chapterIndex == jump.chapter {
                if let range = visiblePageRange, range.length > 0,
                   jump.offset >= range.location && jump.offset < NSMaxRange(range) {
                    return !isFollowing
                }
                if abs(offset - jump.offset) <= 320 {
                    return !isFollowing
                }
            }
        }

        if chapterIndex != spokenChapterIndex {
            isFollowing = false
            return true
        }

        if let range = visiblePageRange, range.length > 0 {
            let containsSpoken = spokenOffset >= range.location && spokenOffset < NSMaxRange(range)
            isFollowing = containsSpoken
            return !isFollowing
        }

        let distance = abs(offset - spokenOffset)
        if isFollowing {
            if distance > 360 { isFollowing = false }
        } else if distance <= 160 {
            isFollowing = true
        }
        return !isFollowing
    }

    public func anchorDirection(fromChapter chapterIndex: Int, offset: Int) -> AnchorDirection {
        if chapterIndex != spokenChapterIndex {
            return spokenChapterIndex < chapterIndex ? .behind : .ahead
        }
        return spokenOffset <= offset ? .behind : .ahead
    }
}

struct SpeechSegmentUnit: Equatable, Sendable {
    let text: String
    /// Half-open range of non-empty line indices (aligned with `ReaderParagraph`) merged into this unit.
    let paragraphRange: Range<Int>
}

enum SpeechSegmentMerger {
    private static let terminalEndings = Set<Character>("。！？!?;；…—~～”’」』】）》)]\"")
    private static let openingQuoteStarts = Set<Character>("“「『\"")
    private static let chineseProseMarks = Set<Character>("，、：；。！？「」“”『』—…")
    private static let quotePairs: [Character: Character] = ["“": "”", "「": "」", "『": "』"]
    private static let closingQuotes = Set<Character>("”」』")
    private static let headingRegex = try? NSRegularExpression(
        pattern: #"^(?:第\s*[\d零〇一二三四五六七八九十百千万两]+\s*[章节卷回部篇集話话]|卷[\d一二三四五六七八九十]+|(?i:chapter\s+\d+)|(?:序章|楔子|尾声|後記|后记|番外)(?:\s|[：:]|$))"#
    )

    static func merge(
        text: String,
        byPage: Bool,
        startParagraph: Int? = nil
    ) -> (units: [SpeechSegmentUnit], startUnitIndex: Int)? {
        if byPage {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ([SpeechSegmentUnit(text: trimmed, paragraphRange: 0..<1)], 0)
        }
        let rawLines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawLines.isEmpty else { return nil }
        let barrier = startParagraph.map { min(max($0, 0), rawLines.count - 1) }
        guard rawLines.contains(where: hasSpeakableCharacter) else {
            let fallback = rawLines.enumerated().map { SpeechSegmentUnit(text: $1, paragraphRange: $0..<($0 + 1)) }
            return (fallback, barrier ?? 0)
        }

        var units: [SpeechSegmentUnit] = []
        var pendingStart: Int?
        for (index, line) in rawLines.enumerated() {
            if !hasSpeakableCharacter(line) {
                if barrier != index, pendingStart == nil, let last = units.last {
                    units[units.count - 1] = SpeechSegmentUnit(
                        text: last.text,
                        paragraphRange: last.paragraphRange.lowerBound..<(index + 1)
                    )
                } else {
                    pendingStart = pendingStart ?? index
                }
                continue
            }
            if let last = units.last, barrier != index, pendingStart == nil,
               shouldMergeBrokenLine(previous: last.text, next: line) {
                let joiner = needsASCIISpace(between: last.text, and: line) ? " " : ""
                units[units.count - 1] = SpeechSegmentUnit(
                    text: last.text + joiner + line,
                    paragraphRange: last.paragraphRange.lowerBound..<(index + 1)
                )
            } else {
                let start = pendingStart ?? index
                pendingStart = nil
                units.append(SpeechSegmentUnit(text: line, paragraphRange: start..<(index + 1)))
            }
        }
        if let pending = pendingStart {
            if let barrier, pending >= barrier {
                units.append(SpeechSegmentUnit(text: rawLines[pending], paragraphRange: pending..<rawLines.count))
            } else if let last = units.last {
                units[units.count - 1] = SpeechSegmentUnit(
                    text: last.text,
                    paragraphRange: last.paragraphRange.lowerBound..<rawLines.count
                )
            }
        }

        let startIndex: Int
        if let barrier {
            startIndex = units.firstIndex { $0.paragraphRange.contains(barrier) }
                ?? units.firstIndex { $0.paragraphRange.lowerBound >= barrier }
                ?? max(0, units.count - 1)
        } else {
            startIndex = 0
        }
        return (units, startIndex)
    }

    static func shouldMergeBrokenLine(previous: String, next: String) -> Bool {
        guard !previous.isEmpty, !next.isEmpty, previous.count + next.count <= 300,
              let prevLast = previous.last, !terminalEndings.contains(prevLast) else {
            return false
        }
        guard !isHeading(previous), !isHeading(next) else { return false }
        if let nextFirst = next.first, openingQuoteStarts.contains(nextFirst) { return false }
        if hasBrokenQuote(previous, unclosed: true) || hasBrokenQuote(next, unclosed: false) {
            return true
        }
        let hasProseContext = previous.contains(where: chineseProseMarks.contains)
            || (previous.count >= 18 && prevLast.unicodeScalars.first?.properties.isIdeographic == true)
        guard hasProseContext else { return false }
        if next.count <= 8 { return true }
        return next.prefix(16).contains(where: "。！？!?…—".contains)
    }

    private static func hasSpeakableCharacter(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    private static func isHeading(_ text: String) -> Bool {
        guard let regex = headingRegex else { return false }
        let prefix = String(text.prefix(32))
        return regex.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil
    }

    private static func hasBrokenQuote(_ text: String, unclosed: Bool) -> Bool {
        var stack: [Character] = []
        for ch in text {
            if let closer = quotePairs[ch] {
                stack.append(closer)
            } else if closingQuotes.contains(ch) {
                if stack.last == ch {
                    stack.removeLast()
                } else if !unclosed {
                    return true
                }
            }
        }
        return unclosed && !stack.isEmpty
    }

    private static func needsASCIISpace(between lhs: String, and rhs: String) -> Bool {
        guard let left = lhs.last, let right = rhs.first else { return false }
        return left.isASCII && (left.isLetter || left.isNumber)
            && right.isASCII && (right.isLetter || right.isNumber)
    }
}
