import Foundation
#if SWIFT_PACKAGE
import LegadoCore
#endif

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

public struct ReaderSpokenSpan: Equatable, Hashable, Sendable {
    public let chapterIndex: Int
    /// UTF-16 source range in the chapter body before replacing inline media.
    public let range: NSRange

    public init(chapterIndex: Int, range: NSRange) {
        self.chapterIndex = chapterIndex
        self.range = range
    }
}

extension ReaderSpokenSpan {
    static func resolve(
        isActive: Bool,
        chapterIndex: Int,
        content: String,
        paragraphs: [ReaderParagraph],
        segmentIndex: Int,
        speechStartPoint: (segment: Int, position: Int)?,
        castRange: NSRange?,
        readByPage: Bool,
        pageRanges: [NSRange],
        pageIndex: Int,
        spokenOffset: Int
    ) -> ReaderSpokenSpan? {
        guard isActive, !content.isEmpty else { return nil }
        let rawRange: NSRange
        if let castRange {
            rawRange = castRange
        } else if readByPage {
            guard pageRanges.indices.contains(pageIndex) else { return nil }
            let page = pageRanges[pageIndex]
            let pageEnd = page.location + max(0, page.length)
            let start = min(max(spokenOffset, page.location), pageEnd)
            rawRange = NSRange(location: start, length: max(0, pageEnd - start))
        } else {
            guard paragraphs.indices.contains(segmentIndex) else { return nil }
            let paragraph = paragraphs[segmentIndex].sourceRange
            let paragraphEnd = paragraph.location + max(0, paragraph.length)
            if let startPoint = speechStartPoint,
               startPoint.segment == segmentIndex,
               startPoint.position > paragraph.location,
               startPoint.position < paragraphEnd {
                let tailRange = NSRange(location: startPoint.position, length: paragraphEnd - startPoint.position)
                if let trimmedTail = trimmedSourceRange(tailRange, in: content) {
                    return ReaderSpokenSpan(chapterIndex: chapterIndex, range: trimmedTail)
                }
            }
            rawRange = paragraph
        }
        guard let trimmed = trimmedSourceRange(rawRange, in: content) else { return nil }
        return ReaderSpokenSpan(chapterIndex: chapterIndex, range: trimmed)
    }

    private static func trimmedSourceRange(_ raw: NSRange, in content: String) -> NSRange? {
        let body = content as NSString
        let total = body.length
        guard total > 0, raw.location != NSNotFound, raw.location >= 0, raw.length > 0, raw.location < total else {
            return nil
        }
        let initialEnd = raw.location + min(raw.length, total - raw.location)
        let aligned = body.rangeOfComposedCharacterSequences(for: NSRange(location: raw.location, length: initialEnd - raw.location))
        var start = aligned.location
        var end = min(NSMaxRange(aligned), total)

        let whitespace = CharacterSet.whitespacesAndNewlines
        let nonWhitespace = whitespace.inverted
        let rawSlice = body.substring(with: NSRange(location: start, length: end - start))
        let media = (rawSlice.contains("<") || rawSlice.contains(">")) ? ChapterInlineMedia(content) : ChapterInlineMedia()
        var changed = true
        while changed && start < end {
            changed = false
            let first = body.rangeOfCharacter(from: nonWhitespace, options: [], range: NSRange(location: start, length: end - start))
            guard first.location != NSNotFound else { return nil }
            if first.location > start {
                start = first.location
                changed = true
            }
            let last = body.rangeOfCharacter(from: nonWhitespace, options: .backwards, range: NSRange(location: start, length: end - start))
            if last.location != NSNotFound, NSMaxRange(last) < end {
                end = NSMaxRange(last)
                changed = true
            }
            for item in media.items where item.range.location <= start && NSMaxRange(item.range) > start {
                start = min(NSMaxRange(item.range), end)
                changed = true
            }
            for item in media.items.reversed() where item.range.location < end && NSMaxRange(item.range) >= end {
                end = max(item.range.location, start)
                changed = true
            }
        }
        guard end > start else { return nil }
        let finalRange = body.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        let candidate = NSRange(location: finalRange.location, length: max(0, min(NSMaxRange(finalRange), total) - finalRange.location))
        guard candidate.length > 0 else { return nil }
        if !media.items.isEmpty {
            let readable = media.textForReading(body, range: candidate)
            guard !readable.trimmingCharacters(in: whitespace).isEmpty else { return nil }
        }
        return candidate
    }
}
