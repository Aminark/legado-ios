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
