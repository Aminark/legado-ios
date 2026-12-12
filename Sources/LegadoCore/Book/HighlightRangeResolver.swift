import Foundation

/// Bookmark locations refer to the chapter body before TextKit replaces images with attachments.
public struct HighlightRangeResolver: Sendable {
    public static func resolve(_ bookmark: Bookmark, in text: String) -> NSRange? {
        let position = bookmark.chapterPosition
        guard bookmark.isHighlight, let length = bookmark.selectionLength,
              position >= 0, length < NSNotFound, length <= Int.max - position else { return nil }
        let source = text as NSString
        let sourceLength = source.length
        let saved = NSRange(location: position, length: length)
        let quote = bookmark.bookText
        if NSMaxRange(saved) <= sourceLength, source.rangeOfComposedCharacterSequences(for: saved) == saved {
            let candidate = source.substring(with: saved)
            if quote.isEmpty || candidate == quote { return saved }
            // Quotes exclude image markup, but the saved length includes it.
            if length > quote.utf16.count, candidate.contains("<") {
                let media = ChapterInlineMedia(candidate)
                if media.textForReading(candidate as NSString, range: NSRange(location: 0, length: length)) == quote {
                    return saved
                }
            }
        }
        guard !quote.isEmpty else { return nil }

        let media = ChapterInlineMedia(text)
        let images = media.items.map(\.range)
        let fullRange = NSRange(location: 0, length: sourceLength)
        let visible = media.items.isEmpty ? source : media.textForReading(source, range: fullRange) as NSString
        let size = quote.utf16.count
        guard size <= visible.length else { return nil }

        func visibleOffset(_ offset: Int) -> Int {
            let prefix = NSRange(location: 0, length: offset)
            return images.reduce(offset) { $0 - NSIntersectionRange(prefix, $1).length }
        }

        // Search by possible start offsets so overlapping occurrences are considered too.
        func find(from lower: Int, through upper: Int, backwards: Bool) -> NSRange? {
            var first = lower
            var last = min(upper, visible.length - size)
            while first <= last {
                let range = NSRange(location: first, length: last - first + size)
                let match = visible.range(of: quote, options: backwards ? [.literal, .backwards] : .literal, range: range)
                guard match.location != NSNotFound else { break }
                let candidate = ChapterInlineMedia.sourceRange(forReadingRange: match, excluding: images)
                if source.rangeOfComposedCharacterSequences(for: candidate) == candidate { return candidate }
                // Never return a partial composed character, even for an imported quote.
                if backwards { last = match.location - 1 } else { first = match.location + 1 }
            }
            return nil
        }

        let center = min(position, sourceLength)
        let anchor = visibleOffset(center)
        func nearest(in window: NSRange) -> NSRange? {
            let before = find(from: visibleOffset(window.location), through: anchor - 1, backwards: true)
            let after = find(from: anchor, through: visibleOffset(NSMaxRange(window)), backwards: false)
            // The upper bound may be inside an image, at the same visible offset as text far beyond it.
            if let after, after.location > NSMaxRange(window) { return before }
            guard let before, let after else { return before ?? after }
            return abs(before.location - position) <= abs(after.location - position) ? before : after
        }

        let lower = max(0, center - 256)
        let local = NSRange(location: lower, length: min(sourceLength, center + 256) - lower)
        return nearest(in: local) ?? (local == fullRange ? nil : nearest(in: fullRange))
    }
}
