import UIKit

struct ReaderTextSelection: Equatable, Sendable {
    let chapterIndex: Int
    /// UTF-16 offsets in the chapter source, before replacing inline media.
    let range: NSRange
    let text: String
    /// Visible selection bounds relative to the reading surface's top left.
    var anchorRect: CGRect
    let existingBookmark: Bookmark?
    var isDragging = false
}

struct ReaderHighlightSpan: Hashable, Sendable {
    let chapterIndex: Int
    let bookmark: Bookmark
}

struct ReaderAppliedSpokenState: Equatable {
    let renderedRange: NSRange
    let foregroundColor: UIColor
    let isEInkMode: Bool
    let underlineMode: Int
    let usesDarkPaper: Bool
}

enum ReaderSpokenHighlightPalette {
    // 对齐上游日间 #E53935 与夜间 #FE4D55 朗读强调色
    static let dayText = UIColor(red: 0xE5 / 255.0, green: 0x39 / 255.0, blue: 0x35 / 255.0, alpha: 1)
    static let nightText = UIColor(red: 0xFE / 255.0, green: 0x4D / 255.0, blue: 0x55 / 255.0, alpha: 1)
}

/// Keep the resolved source range on the rendered characters so taps use
/// exactly the match the reader sees, even after a purification rule moved it.
private final class ReaderRenderedHighlight: NSObject {
    static let key = NSAttributedString.Key("ReaderRenderedHighlight")
    let bookmark: Bookmark
    let range: NSRange

    init(bookmark: Bookmark, range: NSRange) {
        self.bookmark = bookmark
        self.range = range
    }
}

extension ReaderTextView {
    var usesDarkPaper: Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        guard (paperColor ?? backgroundColor).getRed(&red, green: &green, blue: &blue, alpha: nil) else { return false }
        return red * 0.2126 + green * 0.7152 + blue * 0.0722 < 0.45
    }

    var highlightSignature: Int {
        var hasher = Hasher()
        hasher.combine(usesDarkPaper)
        hasher.combine(highlights)
        return hasher.finalize()
    }

    func applyHighlights(to rendered: NSMutableAttributedString, chapter: Int, text: String,
                         bodyStart: Int, inline: ChapterInlineMedia) {
        for span in highlights where span.chapterIndex == chapter {
            let bookmark = span.bookmark
            guard let tint = bookmark.highlightColor?.uiColor,
                  let source = HighlightRangeResolver.resolve(bookmark, in: text) else { continue }
            let range = inline.renderedRange(source, bodyStart: bodyStart)
            guard range.length > 0, NSMaxRange(range) <= rendered.length else { continue }
            var attributes: [NSAttributedString.Key: Any] = [
                ReaderRenderedHighlight.key: ReaderRenderedHighlight(bookmark: bookmark, range: source),
                .backgroundColor: tint.withAlphaComponent(usesDarkPaper ? 0.24 : 0.36)
            ]
            if !bookmark.content.isEmpty {
                attributes[.underlineStyle] = NSUnderlineStyle.single.union(.patternDash).rawValue
                attributes[.underlineColor] = tint.withAlphaComponent(0.85)
            }
            rendered.addAttributes(attributes, range: range)
        }
    }

    func resolvedSpokenState(
        chapter: Int,
        text: String,
        bodyStart: Int,
        renderedLimit: Int,
        inline: ChapterInlineMedia
    ) -> ReaderAppliedSpokenState? {
        guard let span = spokenSpan, span.chapterIndex == chapter else { return nil }
        let sourceLength = (text as NSString).length
        guard sourceLength > 0, span.range.location != NSNotFound,
              span.range.location >= 0, span.range.length > 0, span.range.location < sourceLength else { return nil }
        let clamped = NSRange(location: span.range.location, length: min(span.range.length, sourceLength - span.range.location))
        let range = inline.renderedRange(clamped, bodyStart: bodyStart)
        guard range.location >= bodyStart, range.length > 0, NSMaxRange(range) <= renderedLimit else { return nil }
        return ReaderAppliedSpokenState(
            renderedRange: range,
            foregroundColor: foregroundColor,
            isEInkMode: isEInkMode,
            underlineMode: underlineMode,
            usesDarkPaper: usesDarkPaper
        )
    }

    func applySpokenAttributes(to rendered: NSMutableAttributedString, state: ReaderAppliedSpokenState) {
        guard state.renderedRange.length > 0, NSMaxRange(state.renderedRange) <= rendered.length else { return }
        let attributes: [NSAttributedString.Key: Any]
        if state.isEInkMode {
            let style: NSUnderlineStyle = state.underlineMode == 0 ? .single : .thick
            attributes = [.underlineStyle: style.rawValue, .underlineColor: state.foregroundColor]
        } else {
            attributes = [.foregroundColor: state.usesDarkPaper ? ReaderSpokenHighlightPalette.nightText : ReaderSpokenHighlightPalette.dayText]
        }
        rendered.enumerateAttribute(.attachment, in: state.renderedRange, options: []) { value, subrange, _ in
            guard value == nil else { return }
            rendered.addAttributes(attributes, range: subrange)
        }
    }

    @discardableResult
    func applySpokenHighlight(
        to rendered: NSMutableAttributedString,
        chapter: Int,
        text: String,
        bodyStart: Int,
        inline: ChapterInlineMedia
    ) -> ReaderAppliedSpokenState? {
        guard let state = resolvedSpokenState(
            chapter: chapter, text: text, bodyStart: bodyStart, renderedLimit: rendered.length, inline: inline
        ) else { return nil }
        applySpokenAttributes(to: rendered, state: state)
        return state
    }

    func restoreBaseAttributesAfterSpoken(
        in rendered: NSMutableAttributedString,
        previous: ReaderAppliedSpokenState,
        chapter: Int,
        text: String,
        bodyStart: Int,
        inline: ChapterInlineMedia
    ) {
        guard previous.renderedRange.location >= 0, previous.renderedRange.location < rendered.length else { return }
        let restoreRange = NSRange(
            location: previous.renderedRange.location,
            length: min(previous.renderedRange.length, rendered.length - previous.renderedRange.location)
        )
        guard restoreRange.length > 0 else { return }
        rendered.enumerateAttribute(.attachment, in: restoreRange, options: []) { value, subrange, _ in
            guard value == nil else { return }
            rendered.addAttribute(.foregroundColor, value: foregroundColor, range: subrange)
            guard previous.isEInkMode else { return }
            if underlineMode != 0 {
                var underline = NSUnderlineStyle.single
                if underlineMode == 2 { underline.insert(.patternDash) }
                rendered.addAttributes([.underlineStyle: underline.rawValue, .underlineColor: foregroundColor], range: subrange)
            } else {
                rendered.removeAttribute(.underlineStyle, range: subrange)
                rendered.removeAttribute(.underlineColor, range: subrange)
            }
        }
        if previous.isEInkMode, highlights.contains(where: { $0.chapterIndex == chapter && !$0.bookmark.content.isEmpty }) {
            applyHighlights(to: rendered, chapter: chapter, text: text, bodyStart: bodyStart, inline: inline)
        }
    }
}

private extension ChapterInlineMedia {
    func renderedRange(_ source: NSRange, bodyStart: Int) -> NSRange {
        let start = displayedOffset(source.location)
        return NSRange(location: bodyStart + start, length: displayedOffset(NSMaxRange(source)) - start)
    }
}

/// One visible column or continuous-reading block. Its origin translates
/// TextKit container coordinates to the scroll view's content coordinates.
@MainActor
struct ReaderTextFragment {
    let chapterIndex: Int
    let text: String
    let inline: ChapterInlineMedia
    let bodyStart: Int
    let manager: NSLayoutManager
    let container: NSTextContainer
    let origin: CGPoint
    let frame: CGRect

    struct Hit {
        let character: Int
        let source: NSRange
        let insertion: Int
    }

    func hit(at point: CGPoint, dragging: Bool = false) -> Hit? {
        guard frame.contains(point), let storage = manager.textStorage, manager.numberOfGlyphs > 0 else { return nil }
        let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = manager.glyphIndex(for: local, in: container)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard dragging || rect.contains(local) else { return nil }
        var fraction: CGFloat = 0
        var index = manager.characterIndex(for: local, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        if dragging, !rect.contains(local) {
            // TextKit can return the end of the document in the trailing
            // margin. Snap to the visible glyph's edge instead.
            index = manager.characterIndexForGlyph(at: glyph)
            fraction = local.x < rect.midX ? 0 : 1
        }
        guard index >= bodyStart, index < storage.length,
              storage.attribute(.attachment, at: index, effectiveRange: nil) == nil else { return nil }
        let offset = inline.sourceOffset(index - bodyStart)
        let body = text as NSString
        guard offset < body.length else { return nil }
        let source = body.rangeOfComposedCharacterSequence(at: offset)
        guard dragging || !body.substring(with: source).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Hit(character: index, source: source, insertion: fraction < 0.5 ? source.location : NSMaxRange(source))
    }

    func word(at hit: Hit) -> NSRange {
        guard let storage = manager.textStorage else { return hit.source }
        let rendered = storage.string as NSString
        // Tokenize only the surrounding text, never a full chapter or image URL.
        let start = max(bodyStart, hit.character - 64)
        let end = min(rendered.length, hit.character + 65)
        let window = rendered.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
        var result = hit.source
        rendered.enumerateSubstrings(in: window, options: [.byWords, .localized, .substringNotRequired]) { _, range, _, stop in
            if NSLocationInRange(hit.character, range) {
                let lower = inline.sourceOffset(range.location - bodyStart)
                let upper = inline.sourceOffset(NSMaxRange(range) - bodyStart)
                if upper <= text.utf16.count {
                    result = NSRange(location: lower, length: upper - lower)
                }
            }
            if NSMaxRange(range) > hit.character { stop.pointee = true }
        }
        return result
    }

    func selection(at hit: Hit, existingOnly: Bool) -> ReaderTextSelection? {
        let mark = manager.textStorage?.attribute(ReaderRenderedHighlight.key, at: hit.character,
                                                  effectiveRange: nil) as? ReaderRenderedHighlight
        guard !existingOnly || mark != nil else { return nil }
        return selection(range: mark?.range ?? word(at: hit), bookmark: mark?.bookmark)
    }

    func selection(range: NSRange, bookmark: Bookmark?) -> ReaderTextSelection? {
        guard range.length > 0, range.location >= 0, range.location <= text.utf16.count - range.length else { return nil }
        let quote = inline.textForReading(text as NSString, range: range)
        guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ReaderTextSelection(chapterIndex: chapterIndex, range: range, text: quote,
                                   anchorRect: .zero, existingBookmark: bookmark)
    }

    func rectangles(for source: NSRange) -> [CGRect] {
        guard let storage = manager.textStorage, source.location >= 0, source.length > 0,
              source.location <= text.utf16.count - source.length else { return [] }
        let range = inline.renderedRange(source, bodyStart: bodyStart)
        guard range.length > 0, NSMaxRange(range) <= storage.length else { return [] }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rects: [CGRect] = []
        manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                        in: container) { rect, _ in
            let visible = rect.offsetBy(dx: origin.x, dy: origin.y).intersection(frame)
            if !visible.isEmpty { rects.append(visible) }
        }
        return rects
    }
}

@MainActor
final class ReaderSelectionController: NSObject, UIGestureRecognizerDelegate {
    private weak var view: UIScrollView?
    private var fragments: () -> [ReaderTextFragment] = { [] }
    private var onChange: (ReaderTextSelection?) -> Void = { _ in }
    private var selection: ReaderTextSelection?
    private let fill = CAShapeLayer()
    private let handles = CAShapeLayer()
    private var start = CGPoint.zero
    private var end = CGPoint.zero
    private var drag: (fixed: Int, offset: CGPoint)?
    private var initialWord: NSRange?
    private lazy var press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))

    var isActive: Bool { selection != nil }

    func owns(_ gesture: UIGestureRecognizer) -> Bool { gesture === press || gesture === pan }

    func install(on view: UIScrollView, tap: UITapGestureRecognizer, fragments: @escaping () -> [ReaderTextFragment]) {
        self.view = view
        self.fragments = fragments
        press.minimumPressDuration = 0.35
        pan.maximumNumberOfTouches = 1
        for gesture in [press as UIGestureRecognizer, pan] {
            gesture.delegate = self
            view.addGestureRecognizer(gesture)
            tap.require(toFail: gesture)
        }
    }

    func update(_ configuration: ReaderTextView) {
        onChange = configuration.onSelectionChange
        press.isEnabled = configuration.isSelectable && !configuration.holdsDisplayedPage
        handles.fillColor = (configuration.usesDarkPaper ? UIColor.systemOrange : UIColor(red: 0.72, green: 0.35, blue: 0.12, alpha: 1)).cgColor
        fill.fillColor = BookmarkHighlightColor.sky.uiColor.withAlphaComponent(configuration.usesDarkPaper ? 0.27 : 0.32).cgColor
        guard press.isEnabled, let requested = configuration.selection else {
            clear()
            return
        }
        // Layout can change on image arrival, rotation or chapter insertion.
        // Publish corrected toolbar coordinates outside updateUIView.
        let updated = draw(requested)
        if updated != requested {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selection == updated else { return }
                self.onChange(updated)
            }
        }
    }

    private func clear() {
        selection = nil
        drag = nil
        initialWord = nil
        fill.removeFromSuperlayer()
        handles.removeFromSuperlayer()
    }

    private func draw(_ value: ReaderTextSelection) -> ReaderTextSelection? {
        guard let view else { return nil }
        let visible = fragments().filter { $0.chapterIndex == value.chapterIndex }
        guard visible.first?.selection(range: value.range, bookmark: nil)?.text == value.text else {
            clear()
            return nil
        }
        let rects = visible.flatMap { $0.rectangles(for: value.range) }
        guard let first = rects.first, let last = rects.last else { clear(); return nil }
        var updated = value
        let bounds = rects.reduce(CGRect.null) { $0.union($1) }
        updated.anchorRect = bounds.offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
        selection = updated
        let path = UIBezierPath()
        for rect in rects { path.append(UIBezierPath(roundedRect: rect, cornerRadius: 3)) }
        let dots = UIBezierPath()
        let radius: CGFloat = 5.5
        func handle(at x: CGFloat, rect: CGRect, top: Bool) -> CGPoint {
            // The paginated view masks each column independently. Inset the
            // knobs into the line so neither can be clipped at a page break.
            let y = top ? rect.minY + radius : rect.maxY - radius
            dots.append(UIBezierPath(rect: CGRect(x: x - 1, y: rect.minY, width: 2, height: rect.height)))
            dots.append(UIBezierPath(arcCenter: CGPoint(x: x, y: y), radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true))
            return CGPoint(x: x, y: y)
        }
        start = handle(at: first.minX, rect: first, top: true)
        end = handle(at: last.maxX, rect: last, top: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [fill, handles] {
            layer.bounds = view.bounds
            layer.position = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            layer.zPosition = 1
            if layer.superlayer == nil { view.layer.addSublayer(layer) }
        }
        fill.path = path.cgPath
        handles.path = dots.cgPath
        CATransaction.commit()
        return updated
    }

    @discardableResult
    func dismiss() -> Bool {
        guard isActive else { return false }
        clear()
        onChange(nil)
        return true
    }

    func tapped(at point: CGPoint) -> Bool {
        guard press.isEnabled else { return false }
        for fragment in fragments() {
            guard let hit = fragment.hit(at: point) else { continue }
            if let selection, selection.chapterIndex == fragment.chapterIndex,
               NSLocationInRange(hit.source.location, selection.range) { return true }
            if let mark = fragment.selection(at: hit, existingOnly: true) {
                onChange(draw(mark))
                return true
            }
        }
        return dismiss()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var target = touch.view
        while let current = target {
            if current is UIControl { return false }
            target = current.superview
        }
        guard let view, !view.isDragging, !view.isDecelerating else { return false }
        guard let selection else { return gestureRecognizer === press }
        let point = touch.location(in: view)
        let first = hypot(start.x - point.x, start.y - point.y)
        let last = hypot(end.x - point.x, end.y - point.y)
        guard min(first, last) <= 24 else { return gestureRecognizer === press }
        guard gestureRecognizer === pan else { return false }
        let knob = first < last ? start : end
        drag = (first < last ? NSMaxRange(selection.range) : selection.range.location,
                CGPoint(x: knob.x - point.x, y: knob.y - point.y))
        return true
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard let view else { return }
        let point = gesture.location(in: view)
        switch gesture.state {
        case .began:
            for fragment in fragments() {
                guard let hit = fragment.hit(at: point),
                      let value = fragment.selection(at: hit, existingOnly: false) else { continue }
                initialWord = value.range
                onChange(draw(value))
                break
            }
        case .changed:
            if let initialWord { extend(to: point, from: initialWord) }
        default:
            initialWord = nil
            finishDrag()
        }
    }

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard let view, let drag else { return }
        switch gesture.state {
        case .began, .changed:
            let point = gesture.location(in: view)
            extend(to: CGPoint(x: point.x + drag.offset.x, y: point.y + drag.offset.y),
                   from: NSRange(location: drag.fixed, length: 0))
        default:
            self.drag = nil
            finishDrag()
        }
    }

    private func extend(to point: CGPoint, from fixed: NSRange) {
        guard let selection else { return }
        for fragment in fragments() where fragment.chapterIndex == selection.chapterIndex {
            guard let hit = fragment.hit(at: point, dragging: true) else { continue }
            // Holding the opposite endpoint fixed naturally swaps handles
            // when a finger moves through the beginning or end of the range.
            let lower = min(fixed.location, hit.insertion)
            let upper = max(NSMaxRange(fixed), hit.insertion)
            let range = NSRange(location: lower, length: upper - lower)
            guard range != selection.range,
                  var value = fragment.selection(range: range, bookmark: selection.existingBookmark) else { return }
            value.isDragging = true
            onChange(draw(value))
            return
        }
    }

    private func finishDrag() {
        guard var value = selection, value.isDragging else { return }
        value.isDragging = false
        selection = value
        onChange(value)
    }
}
