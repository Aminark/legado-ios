import SwiftUI
import UIKit

struct ReaderTextPage {
    // One navigation step, bookmark range and speech unit per visible screen.
    // Both columns share TextKit's document and its original character offsets.
    struct Column {
        let offset: CGFloat
        let height: CGFloat
        let characterRange: NSRange

        @MainActor func draw(in context: CGContext, manager: NSLayoutManager, frame: CGRect, left: CGFloat,
                             scrollScale: CGFloat? = nil) {
            guard NSMaxRange(characterRange) <= (manager.textStorage?.length ?? 0) else { return }
            let glyphs = manager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
            // UIScrollView snaps its content offset to the display pixel grid.
            // Snap the leading page before TextKit rounds individual baselines.
            // The facing column is drawn manually in both views.
            let top = scrollScale.map { (offset * $0).rounded() / $0 } ?? offset
            let origin = CGPoint(x: frame.minX + left, y: frame.minY - top)
            context.saveGState()
            context.clip(to: CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: min(height, frame.height))))
            manager.drawBackground(forGlyphRange: glyphs, at: origin)
            manager.drawGlyphs(forGlyphRange: glyphs, at: origin)
            context.restoreGState()
        }
    }

    let leading: Column
    var trailing: Column?
    var offset: CGFloat { leading.offset }
    var height: CGFloat { leading.height }
    var characterRange: NSRange {
        guard let trailing else { return leading.characterRange }
        return NSUnionRange(leading.characterRange, trailing.characterRange)
    }

    /// TextKit line fragments include line/paragraph spacing and mixed fonts.
    /// A page break must fall between these fragments, never through a glyph.
    @MainActor static func layout(in view: UITextView, height: CGFloat, paired: Bool = false) -> [ReaderTextPage] {
        layout(manager: view.layoutManager, container: view.textContainer, height: height, paired: paired)
    }

    @MainActor static func layout(manager: NSLayoutManager, container: NSTextContainer, height: CGFloat,
                                  paired: Bool = false) -> [ReaderTextPage] {
        manager.ensureLayout(for: container)
        var pages: [ReaderTextPage] = []
        var startY: CGFloat = 0
        var endY: CGFloat = 0
        var startGlyph = 0
        var endGlyph = 0
        func appendPage() {
            guard endGlyph > startGlyph else { return }
            let glyphs = NSRange(location: startGlyph, length: endGlyph - startGlyph)
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let column = Column(offset: startY, height: endY - startY, characterRange: characters)
            if paired, let previous = pages.last, previous.trailing == nil {
                pages[pages.count - 1].trailing = column
            } else {
                pages.append(.init(leading: column))
            }
        }
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
            rect, _, _, glyphs, _ in
            if endGlyph > startGlyph, rect.maxY - startY > height + 0.01 {
                appendPage()
                startY = rect.minY
                startGlyph = glyphs.location
            }
            endY = rect.maxY
            endGlyph = NSMaxRange(glyphs)
        }
        appendPage()
        return pages
    }
}

private final class ReaderFacingPageView: UIView {
    weak var reader: UITextView?
    var column: ReaderTextPage.Column?

    override func draw(_ rect: CGRect) {
        guard let reader, let column, let context = UIGraphicsGetCurrentContext() else { return }
        column.draw(in: context, manager: reader.layoutManager, frame: bounds, left: reader.textContainerInset.left)
    }
}

private final class ReaderLayoutTextView: UITextView {
    private var margins = UIEdgeInsets.zero
    private var spreadGap: CGFloat?
    // Keep all stored properties zero-initialized: UITextView(usingTextLayoutManager:)
    // can allocate via UIKit's factory path without running non-zero Swift defaults.
    private var headingSpacingDelegate: ReaderHeadingTopSpacingDelegate?

    func configure(margins: UIEdgeInsets, spreadGap: CGFloat?, headingTopSpacing: CGFloat? = nil) {
        self.margins = margins
        self.spreadGap = spreadGap
        if let headingTopSpacing {
            let delegate = headingSpacingDelegate ?? ReaderHeadingTopSpacingDelegate()
            headingSpacingDelegate = delegate
            delegate.topSpacing = headingTopSpacing
            if layoutManager.delegate !== delegate {
                layoutManager.delegate = delegate
            }
        }
        updateColumnWidth()
    }

    // Keep a full-width hit target, but let TextKit wrap at the first column.
    private func updateColumnWidth() {
        var insets = margins
        if let spreadGap, bounds.width > spreadGap {
            insets.right += (bounds.width + spreadGap) / 2
        }
        if textContainerInset != insets { textContainerInset = insets }
    }

    var onLayout: ((UITextView) -> Void)?
    private var reportedSize = CGSize.zero
    private var reportedContentSize = CGSize.zero
    private var pendingLayoutFlush = false

    override func layoutSubviews() {
        updateColumnWidth()
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0,
              bounds.size != reportedSize || contentSize != reportedContentSize else { return }
        reportedSize = bounds.size
        reportedContentSize = contentSize
        scheduleLayoutNotification()
    }

    /// Coalesces layout notifications onto the next main run-loop turn so
    /// pagination (`ensureLayout`) and `contentInset` updates never re-enter
    /// UIKit's active `layoutSubviews` stack frame.
    private func scheduleLayoutNotification() {
        guard !pendingLayoutFlush else { return }
        pendingLayoutFlush = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingLayoutFlush = false
            guard self.window != nil || self.bounds.width > 0 else { return }
            self.onLayout?(self)
        }
    }
}

struct ReaderTextView: UIViewRepresentable {
    let text: String
    let title: String
    let previousTitle: String?
    let previousText: String
    let isPreviousReady: Bool
    let continuationTitle: String?
    let continuationText: String
    let isContinuationReady: Bool
    let isVolume: Bool
    let fontSize: Double
    let fontPath: String
    var fontRevision = 0
    let letterSpacing: Double
    let lineSpacing: Double
    let paragraphSpacing: Double
    let paragraphIndent: String
    let paddingLeft: Double
    let paddingRight: Double
    let paddingTop: Double
    let paddingBottom: Double
    let headerInset: Double
    let footerInset: Double
    let fontWeight: Int
    let titleMode: Int
    let titleSize: Double
    let titleTopSpacing: Double
    let titleBottomSpacing: Double
    let underlineMode: Int
    let isSelectable: Bool
    let fullJustify: Bool
    let pageAnimation: Int
    let isEInkMode: Bool
    let clickActions: [Int]
    let backgroundColor: UIColor
    let foregroundColor: UIColor
    let requestedPosition: Int
    let jumpPosition: Int?
    let renderRevision: Int
    @Binding var readerPosition: Int
    @Binding var pageRanges: [NSRange]
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    let isAutoReading: Bool
    let isAutoReadPaused: Bool
    let isLoadingNextChapter: Bool
    let secondsPerScreen: Double
    let onReachedEnd: (Int) -> Void
    let onReachedStart: (Int) -> Void
    let onEnteredPrevious: (Int) -> Void
    let onEnteredContinuation: (Int) -> Void
    let onDeferredRender: () -> Void
    let onCancelNextLoading: () -> Void
    let onPageChanged: () -> Void
    let onTapAction: (Int) -> Void
    var holdsDisplayedPage = false
    var chapterGeneration = 0
    var spreadGap: CGFloat?
    var confinesTurnToReader = false

    private func columnWidth(_ width: CGFloat) -> CGFloat {
        guard let spreadGap else { return width }
        return max(1, (width - spreadGap) / 2)
    }

    var media = ReaderMediaPresentation()
    var chapterIndex = 0
    var hardwareInput: ReaderPageInput?
    var paperColor: UIColor?
    var paperImage: UIImage?
    var adjacentChapterIndex: (Int) -> Int? = { _ in nil }
    var chapterPreview: (Int) async -> ReaderScrollChapter? = { _ in nil }
    var highlights: [ReaderHighlightSpan] = []
    var spokenSpan: ReaderSpokenSpan?
    var selection: ReaderTextSelection?
    var onSelectionChange: (ReaderTextSelection?) -> Void = { _ in }

    private var effectivePageAnimation: Int {
        isEInkMode ? 4 : pageAnimation
    }

    var isScrollMode: Bool {
        effectivePageAnimation == 3
    }

    private var turnStyle: ReaderPageTurnStyle? {
        isEInkMode ? nil : ReaderPageTurnStyle(rawValue: pageAnimation)
    }

    private var textInsets: UIEdgeInsets {
        .init(top: CGFloat(paddingTop + headerInset), left: CGFloat(paddingLeft),
              bottom: CGFloat(paddingBottom + footerInset), right: CGFloat(paddingRight))
    }

    /// Speech can turn the chapter while the reader is offscreen. Paginate
    /// its new document using the most recent reading surface dimensions.
    func speechPageRanges(viewport: CGSize) -> [NSRange] {
        guard !text.isEmpty else { return [] }
        if isScrollMode { return [NSRange(location: 0, length: text.utf16.count)] }
        guard viewport.width > 0, viewport.height > 0 else { return [] }
        let document = pagedDocument(title: title, text: text, index: chapterIndex, viewport: viewport, volume: isVolume)
        return sourcePageRanges(document.pages, inline: document.inline, bodyStart: document.start)
    }

    // Previews and speech use the same TextKit 1 view, insets, line padding and
    // heading delegate as the live page. Keep the view alive through drawing.
    func pagedDocument(title: String, text: String, index: Int, viewport: CGSize, volume: Bool = false)
        -> (view: UITextView, pages: [ReaderTextPage], inline: ChapterInlineMedia, start: Int) {
        let view = Self.makeLayoutView()
        view.frame.size = viewport
        let typography = ReaderTypography(configuration: self)
        let hasHeading = (titleMode != 2 || volume) && !title.isEmpty
        view.configure(margins: textInsets, spreadGap: spreadGap, headingTopSpacing: hasHeading ? typography.titleTopSpacing : 0)
        let rendered = NSMutableAttributedString(string: "")
        let body = appendChapter(title: title, text: text, chapterIndex: index, isVolume: volume,
                                 to: rendered, typography: typography, width: columnWidth(viewport.width))
        view.textStorage.setAttributedString(rendered)
        view.layoutIfNeeded()
        let height = max(viewport.height - textInsets.top - textInsets.bottom, 1)
        let pages = ReaderTextPage.layout(in: view, height: height, paired: spreadGap != nil)
        return (view, pages, body.inline, body.start)
    }

    private func appendChapter(title: String, text: String, chapterIndex: Int, isVolume: Bool,
                               to rendered: NSMutableAttributedString, typography: ReaderTypography,
                               width: CGFloat) -> (start: Int, inline: ChapterInlineMedia) {
        if (titleMode != 2 || isVolume), !title.isEmpty {
            rendered.append(NSAttributedString(string: title + "\n", attributes: typography.headingAttributes))
        }
        let start = rendered.length
        let inline = media.document(text, chapter: chapterIndex)
        rendered.append(media.render(text, inline: inline, attributes: typography.bodyAttributes,
                                     width: width - CGFloat(paddingLeft + paddingRight + 8), chapter: chapterIndex))
        applyHighlights(to: rendered, chapter: chapterIndex, text: text, bodyStart: start, inline: inline)
        applySpokenHighlight(to: rendered, chapter: chapterIndex, text: text, bodyStart: start, inline: inline)
        return (start, inline)
    }

    private func sourcePageRanges(_ pages: [ReaderTextPage], inline: ChapterInlineMedia, bodyStart: Int) -> [NSRange] {
        let length = text.utf16.count
        return pages.map { page in
            let start = min(inline.sourceOffset(page.characterRange.location - bodyStart), length)
            let end = min(inline.sourceOffset(NSMaxRange(page.characterRange) - bodyStart), length)
            return NSRange(location: start, length: end - start)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    private static func makeLayoutView() -> ReaderLayoutTextView {
        // Pagination uses NSLayoutManager. Start in TextKit 1 rather than
        // switching a TextKit 2 view after its content size has been computed.
        let view: ReaderLayoutTextView
        if #available(iOS 16.0, *) {
            view = ReaderLayoutTextView(usingTextLayoutManager: false)
        } else {
            view = ReaderLayoutTextView(frame: .zero)
        }
        view.isEditable = false
        view.isSelectable = false
        view.textContainer.lineFragmentPadding = 4
        view.contentInsetAdjustmentBehavior = .never
        return view
    }

    func makeUIView(context: Context) -> UITextView {
        let view = Self.makeLayoutView()
        view.onLayout = { [weak coordinator = context.coordinator] view in
            guard let coordinator else { return }
            coordinator.cancelTurnIfGeometryChanged(in: view)
            guard !coordinator.parent.holdsDisplayedPage, !coordinator.isApplyingContent else { return }
            if coordinator.needsMediaLayout(in: view) {
                coordinator.parent.onDeferredRender()
            }
            coordinator.restoreLayoutAnchor(in: view)
            coordinator.reportPage(in: view)
            coordinator.reportPageRanges(in: view)
        }
        view.accessibilityIdentifier = "reader.text"
        let effectivePageAnimation = isEInkMode ? 4 : pageAnimation
        view.backgroundColor = backgroundColor
        view.isOpaque = backgroundColor != .clear
        view.delegate = context.coordinator
        view.alwaysBounceVertical = effectivePageAnimation == 3
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = effectivePageAnimation == 3
        view.showsVerticalScrollIndicator = false
        view.isPagingEnabled = false
        view.decelerationRate = effectivePageAnimation == 3 ? .normal : .fast
        context.coordinator.installDisplayLink(for: view)
        context.coordinator.installGestures(on: view)
        context.coordinator.updateInteractionMode(on: view, isScrollMode: effectivePageAnimation == 3)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.cancelTurnIfGeometryChanged(in: view)
        hardwareInput?.turn = { [weak coordinator = context.coordinator] direction in coordinator?.turnPage(direction) }
        let wasHoldingPage = context.coordinator.parent.holdsDisplayedPage
        let chapterChanged = wasHoldingPage || context.coordinator.parent.chapterGeneration != chapterGeneration
        let paperChanged = context.coordinator.parent.paperColor != paperColor || context.coordinator.parent.paperImage !== paperImage
        if paperChanged || context.coordinator.parent.turnStyle != turnStyle
            || context.coordinator.parent.confinesTurnToReader != confinesTurnToReader {
            context.coordinator.cancelTurn()
            context.coordinator.chapterTurn = nil
            context.coordinator.invalidatePaperBackdropCache()
        }
        context.coordinator.parent = self
        if holdsDisplayedPage {
            if !wasHoldingPage { context.coordinator.holdDisplayedPage() }
            return
        }
        let viewportSizeChanged = view.bounds.size != .zero
            && context.coordinator.lastViewportSize != view.bounds.size
        if viewportSizeChanged {
            context.coordinator.viewportDidChange(in: view)
        }
        let effectivePageAnimation = isEInkMode ? 4 : pageAnimation
        view.isSelectable = false
        view.alwaysBounceVertical = effectivePageAnimation == 3
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = effectivePageAnimation == 3
        view.showsVerticalScrollIndicator = false
        view.isPagingEnabled = false
        view.decelerationRate = effectivePageAnimation == 3 ? .normal : .fast
        context.coordinator.updateInteractionMode(on: view, isScrollMode: effectivePageAnimation == 3)
        view.backgroundColor = backgroundColor
        view.isOpaque = backgroundColor != .clear
        if view.selectedRange.length > 0 {
            view.selectedRange = NSRange(location: 0, length: 0)
        }
        if view.isFirstResponder {
            view.resignFirstResponder()
        }
        let contentKey = text.hashValue
        var primaryHasher = Hasher()
        primaryHasher.combine(title)
        primaryHasher.combine(contentKey)
        let primaryContentKey = primaryHasher.finalize()
        let showsContinuation = effectivePageAnimation == 3 && isContinuationReady && continuationTitle != nil
        let showsPrevious = showsContinuation && isPreviousReady && previousTitle != nil
        var adjacentHasher = Hasher()
        adjacentHasher.combine(showsPrevious)
        if showsPrevious {
            adjacentHasher.combine(previousTitle)
            adjacentHasher.combine(previousText)
        }
        adjacentHasher.combine(showsContinuation)
        if showsContinuation {
            adjacentHasher.combine(continuationTitle)
            adjacentHasher.combine(continuationText)
        }
        let adjacentContentKey = adjacentHasher.finalize()
        let displaysTitle = titleMode != 2 || isVolume
        let styleKey = "\(contentKey)|\(adjacentContentKey)|\(title)|\(isVolume)|\(fontSize)|\(fontPath)|\(fontRevision)|\(letterSpacing)|\(lineSpacing)|\(paragraphSpacing)|\(paragraphIndent)|\(paddingLeft)|\(paddingRight)|\(paddingTop)|\(paddingBottom)|\(headerInset)|\(footerInset)|\(fontWeight)|\(titleMode)|\(titleSize)|\(titleTopSpacing)|\(titleBottomSpacing)|\(underlineMode)|\(isSelectable)|\(fullJustify)|\(effectivePageAnimation)|\(spreadGap ?? -1)|\(foregroundColor.hash)|\(highlightSignature)"
        if chapterChanged || context.coordinator.styleKey != styleKey || context.coordinator.mediaRevision != media.revision
            || context.coordinator.needsMediaLayout(in: view) {
            if context.coordinator.shouldDeferRender(in: view) {
                context.coordinator.needsDeferredRender = true
                return
            }
            let primaryContentChanged = chapterChanged || context.coordinator.primaryContentKey != primaryContentKey
            let position = primaryContentChanged ? requestedPosition : context.coordinator.positionForReflow(in: view)
            context.coordinator.resetAutoReadForPageChange()
            context.coordinator.resetPageRangeRetry()
            context.coordinator.contentKey = contentKey
            context.coordinator.primaryContentKey = primaryContentKey
            context.coordinator.styleKey = styleKey
            context.coordinator.mediaRevision = media.revision
            let typography = ReaderTypography(configuration: self)
            let bodyAttributes = typography.bodyAttributes
            let rendered = NSMutableAttributedString(string: "")
            context.coordinator.previousBodyStart = nil
            context.coordinator.previousBodyEnd = nil
            context.coordinator.continuationSectionStart = nil
            context.coordinator.continuationBodyStart = nil
            if showsPrevious {
                if displaysTitle, let previousTitle, !previousTitle.isEmpty {
                    rendered.append(NSAttributedString(string: previousTitle + "\n", attributes: typography.headingAttributes))
                }
                context.coordinator.previousBodyStart = rendered.length
                rendered.append(NSAttributedString(
                    string: previousText.isEmpty ? String(repeating: "\n", count: 80) : previousText,
                    attributes: bodyAttributes
                ))
                context.coordinator.previousBodyEnd = rendered.length
                rendered.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
            }
            context.coordinator.currentSectionStart = rendered.length
            let width = columnWidth(view.bounds.width)
            let body = appendChapter(title: title, text: text, chapterIndex: chapterIndex, isVolume: isVolume,
                                     to: rendered, typography: typography, width: width)
            context.coordinator.renderedColumnWidth = width
            context.coordinator.renderedPrefixLength = body.start
            context.coordinator.inline = body.inline
            context.coordinator.currentBodyEnd = rendered.length
            if showsContinuation {
                rendered.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
                context.coordinator.continuationSectionStart = rendered.length
                if displaysTitle, let continuationTitle, !continuationTitle.isEmpty {
                    rendered.append(NSAttributedString(string: continuationTitle + "\n", attributes: typography.headingAttributes))
                }
                context.coordinator.continuationBodyStart = rendered.length
                rendered.append(NSAttributedString(
                    string: continuationText.isEmpty ? String(repeating: "\n", count: 80) : continuationText,
                    attributes: bodyAttributes
                ))
            }
            let startsWithHeading: Bool
            if showsPrevious {
                startsWithHeading = displaysTitle && !(previousTitle?.isEmpty ?? true)
            } else {
                startsWithHeading = displaysTitle && !title.isEmpty
            }
            context.coordinator.isApplyingContent = true
            // Changing the margins rewraps the old text immediately. Apply them
            // after capturing the visible character, together with the new text.
            (view as? ReaderLayoutTextView)?.configure(
                margins: textInsets,
                spreadGap: spreadGap,
                headingTopSpacing: startsWithHeading ? typography.titleTopSpacing : 0
            )
            view.textStorage.setAttributedString(rendered)
            context.coordinator.appliedSpokenState = resolvedSpokenState(
                chapter: chapterIndex,
                text: text,
                bodyStart: body.start,
                renderedLimit: context.coordinator.currentBodyEnd,
                inline: body.inline
            )
            // Finish UITextView's offset adjustments before restoring the target.
            // Equal-height chapters may never trigger another size notification.
            if chapterChanged, effectivePageAnimation != 3 { view.layoutIfNeeded() }
            context.coordinator.isApplyingContent = false
            context.coordinator.scroll(to: position, in: view)
            let generation = context.coordinator.layoutGeneration
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard coordinator?.layoutGeneration == generation else { return }
                coordinator?.reportPage(in: view)
                coordinator?.reportPageRanges(in: view)
            }
        } else if viewportSizeChanged {
            context.coordinator.scroll(to: context.coordinator.positionForReflow(in: view), in: view)
            let generation = context.coordinator.layoutGeneration
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard coordinator?.layoutGeneration == generation else { return }
                coordinator?.reportPage(in: view)
                coordinator?.reportPageRanges(in: view)
            }
        }
        context.coordinator.updateSpokenHighlight(in: view)
        if let jumpPosition, context.coordinator.lastJumpPosition != jumpPosition {
            context.coordinator.lastJumpPosition = jumpPosition
            context.coordinator.scroll(to: jumpPosition, in: view)
        } else if jumpPosition == nil {
            context.coordinator.lastJumpPosition = nil
        }
        if chapterChanged { context.coordinator.animateLoadedChapter(in: view) }
        context.coordinator.updateLoadingFooter(in: view, visible: isLoadingNextChapter)
        context.coordinator.updateAutoRead(
            isRunning: isAutoReading,
            isPaused: isAutoReadPaused,
            secondsPerScreen: secondsPerScreen
        )
        // SwiftUI can reset the bindings after the chapter's TextKit layout has
        // already completed. Reconcile them even when the text/style is unchanged.
        if view.bounds.width > 0, view.bounds.height > 0 {
            context.coordinator.reportPage(in: view)
            if pageRanges.isEmpty { context.coordinator.reportPageRanges(in: view) }
        }
        context.coordinator.selectionController.update(self)
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ReaderTextView
        var contentKey = 0
        var primaryContentKey = 0
        var mediaRevision = -1
        var inline = ChapterInlineMedia()
        var renderedColumnWidth: CGFloat = 0

        func needsMediaLayout(in view: UITextView) -> Bool {
            !inline.items.isEmpty && view.bounds.width > 0 && renderedColumnWidth != parent.columnWidth(view.bounds.width)
        }

        var styleKey = ""
        var appliedSpokenState: ReaderAppliedSpokenState?
        var renderedPrefixLength = 0
        var currentSectionStart = 0
        var currentBodyEnd = 0
        var previousBodyStart: Int?
        var previousBodyEnd: Int?
        var continuationSectionStart: Int?
        var continuationBodyStart: Int?
        private var layoutAnchor: Int?
        var lastJumpPosition: Int?
        private(set) var pendingPagePosition: Int?
        private(set) var layoutGeneration = 0
        var lastViewportSize = CGSize.zero
        private var isAutoReading = false
        private var isAutoReadPaused = false
        private var secondsPerScreen = 10.0
        private weak var textView: UITextView?
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var isUserDragging = false
        private var lastDragOffsetY: CGFloat = 0
        private var dragDirection = 0
        private var didReachEnd = false
        private var didReachStart = false
        private var didEnterPrevious = false
        private var didEnterContinuation = false
        private var pendingPreviousPosition: Int?
        private var pendingContinuationPosition: Int?
        var needsDeferredRender = false
        var isApplyingContent = false
        private var isTurningPage = false
        private weak var pagePan: UIPanGestureRecognizer?
        private var turnView: ReaderPageTurnView?
        private var turnTextFrame: CGRect?
        private var turnOffset: CGFloat?
        private var panDirection: Int?
        private var previewTask: Task<Void, Never>?
        private var previewChapter: Int?
        private var awaitingPreviewChapter = false
        private var isFinishingTurn = false
        private static let maxQueuedTurns = 3
        private var turnDismissLink: CADisplayLink?
        private var turnDismissFrames = 0
        private var rapidPacer = ReaderRapidTurnPacer()
        private var queuedTurns: [(direction: Int, touchHeight: CGFloat, speed: Double)] = []
        private var deferredTurnMetrics: (current: Int, total: Int)?
        private var deferredTurnPosition: (position: Int, pageChanged: Bool)?

        var pendingTurnCount: Int { queuedTurns.count }
        private var cachedPaperBackdrop: (imageID: ObjectIdentifier, canvasSize: CGSize, paperRect: CGRect, scale: CGFloat, image: UIImage)?
        var chapterTurn: (index: Int, direction: Int, image: UIImage, touchHeight: CGFloat)?
        private var lastReportedPage: Int?
        private var autoPageProgress: CGFloat = 0
        private var pageDwellElapsed: CFTimeInterval = 0
        private var eInkPageInterval: CFTimeInterval = 10
        private var autoPageTarget: CGFloat?
        private weak var autoPageOverlay: UIImageView?
        private var pageRangeRetryCount = 0
        private weak var nextSwipe: UISwipeGestureRecognizer?
        private weak var previousSwipe: UISwipeGestureRecognizer?
        private weak var readerTap: UITapGestureRecognizer?
        private weak var loadingFooter: UIView?
        private var didRequestLoadingCancellation = false
        private var cachedPages: [ReaderTextPage] = []
        private var paginationKey = ""
        private let pageMask = CAShapeLayer()
        private weak var facingPage: ReaderFacingPageView?
        let selectionController = ReaderSelectionController()

        init(parent: ReaderTextView) { self.parent = parent }

        func installDisplayLink(for view: UITextView) {
            textView = view
            let link = CADisplayLink(target: self, selector: #selector(step(_:)))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func syncDisplayLinkPaused() {
            let shouldRun = isAutoReading && !isAutoReadPaused && !parent.holdsDisplayedPage
            displayLink?.isPaused = !shouldRun
            if !shouldRun { lastTimestamp = 0 }
        }

        func installGestures(on view: UITextView) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delaysTouchesBegan = false
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
            readerTap = tap
            let next = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            next.direction = .left
            next.delegate = self
            view.addGestureRecognizer(next)
            let previous = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            previous.direction = .right
            previous.delegate = self
            view.addGestureRecognizer(previous)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            view.addGestureRecognizer(pan)
            tap.require(toFail: pan)
            pagePan = pan
            nextSwipe = next
            previousSwipe = previous
            selectionController.install(on: view, tap: tap) { [weak self] in
                self?.selectionFragments() ?? []
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === readerTap || otherGestureRecognizer === readerTap else { return false }
            return !selectionController.owns(gestureRecognizer) && !selectionController.owns(otherGestureRecognizer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (gestureRecognizer === previousSwipe || gestureRecognizer === pagePan)
                && (otherGestureRecognizer as? UIScreenEdgePanGestureRecognizer)?.edges.contains(.left) == true
        }

        func updateInteractionMode(on view: UITextView, isScrollMode: Bool) {
            // The scroll reader owns the vertical pan gesture. Horizontal
            // swipe recognizers must be disabled there or UIKit can cancel the
            // pan before the user reaches the end of a long chapter.
            let mayTurn = !isScrollMode && parent.selection == nil
            let interactive = mayTurn && parent.turnStyle != nil
            pagePan?.isEnabled = interactive
            nextSwipe?.isEnabled = mayTurn && !interactive
            previousSwipe?.isEnabled = mayTurn && !interactive
            view.panGestureRecognizer.isEnabled = isScrollMode && parent.selection == nil
            view.alwaysBounceVertical = isScrollMode
            view.isPagingEnabled = false
            view.showsVerticalScrollIndicator = false
        }

        func updateLoadingFooter(in view: UITextView, visible: Bool) {
            if !parent.isScrollMode {
                loadingFooter?.removeFromSuperview()
                loadingFooter = nil
                return
            }
            if !visible {
                loadingFooter?.removeFromSuperview()
                loadingFooter = nil
                view.contentInset.bottom = 0
                didRequestLoadingCancellation = false
                return
            }
            let footer: UIView
            if let loadingFooter {
                footer = loadingFooter
            } else {
                let container = UIView()
                container.isUserInteractionEnabled = false
                let indicator = UIActivityIndicatorView(style: .medium)
                indicator.color = parent.foregroundColor.withAlphaComponent(0.65)
                indicator.startAnimating()
                let label = UILabel()
                label.text = "正在加载下一章…"
                label.textColor = parent.foregroundColor.withAlphaComponent(0.65)
                label.font = .systemFont(ofSize: 13)
                let stack = UIStackView(arrangedSubviews: [indicator, label])
                stack.axis = .horizontal
                stack.spacing = 8
                stack.alignment = .center
                stack.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(stack)
                NSLayoutConstraint.activate([
                    stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                    stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
                ])
                view.addSubview(container)
                loadingFooter = container
                footer = container
            }
            view.contentInset.bottom = 64
            footer.frame = CGRect(x: 0, y: view.contentSize.height, width: view.bounds.width, height: 52)
        }

        func shouldDeferRender(in view: UITextView) -> Bool {
            parent.isScrollMode && (isUserDragging || view.isDragging || view.isDecelerating)
        }

        func holdDisplayedPage() {
            if !awaitingPreviewChapter { cancelTurn() }
            layoutAnchor = nil
            layoutGeneration &+= 1
            isAutoReadPaused = true
            syncDisplayLinkPaused()
        }

        func invalidate() {
            cancelTurn()
            rapidPacer.reset()
            chapterTurn = nil
            invalidatePaperBackdropCache()
            layoutGeneration &+= 1
            resetAutoPage()
            displayLink?.invalidate()
            displayLink = nil
        }

        func invalidatePaperBackdropCache() {
            cachedPaperBackdrop = nil
        }

        func updateSpokenHighlight(in view: UITextView) {
            guard !needsDeferredRender else { return }
            let renderedLimit = min(currentBodyEnd, view.textStorage.length)
            let nextState = parent.resolvedSpokenState(
                chapter: parent.chapterIndex,
                text: parent.text,
                bodyStart: renderedPrefixLength,
                renderedLimit: renderedLimit,
                inline: inline
            )
            guard nextState != appliedSpokenState else { return }
            let storage = view.textStorage
            let wasApplying = isApplyingContent
            isApplyingContent = true
            defer { isApplyingContent = wasApplying }
            storage.beginEditing()
            if let previous = appliedSpokenState {
                parent.restoreBaseAttributesAfterSpoken(
                    in: storage,
                    previous: previous,
                    chapter: parent.chapterIndex,
                    text: parent.text,
                    bodyStart: renderedPrefixLength,
                    inline: inline
                )
            }
            if let nextState {
                parent.applySpokenAttributes(to: storage, state: nextState)
            }
            storage.endEditing()
            appliedSpokenState = nextState
            view.setNeedsDisplay()
            if let facingPage, !facingPage.isHidden {
                facingPage.setNeedsDisplay()
            }
        }

        func updateAutoRead(isRunning: Bool, isPaused: Bool, secondsPerScreen: Double) {
            let wasRunning = isAutoReading
            let wasPaused = isAutoReadPaused
            self.isAutoReading = isRunning
            isAutoReadPaused = isPaused
            self.secondsPerScreen = max(1, secondsPerScreen)
            if (wasRunning && !isRunning) || (parent.selection != nil && autoPageOverlay != nil) {
                resetAutoPage()
            } else if !wasRunning && isRunning {
                didReachEnd = false
                lastTimestamp = 0
                eInkPageInterval = self.secondsPerScreen
            } else if isPaused || wasPaused != isPaused {
                lastTimestamp = 0
            }
            syncDisplayLinkPaused()
        }

        func resetAutoReadForPageChange() {
            didReachEnd = false
            didReachStart = false
            lastReportedPage = nil
            didEnterPrevious = false
            didEnterContinuation = false
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            resetAutoPage()
        }

        func scroll(to characterPosition: Int, in view: UITextView) {
            let preserveTurnHandoff = awaitingPreviewChapter && turnView != nil
            if !preserveTurnHandoff { cancelTurn() }
            guard !view.text.isEmpty else {
                if preserveTurnHandoff { cancelTurn() }
                return
            }
            layoutGeneration &+= 1
            if !parent.isScrollMode {
                // Another layout pass may already be reading the visible page when
                // this update returns. Apply the chapter position before that pass.
                // Previous-chapter navigation can request the end with Int.max.
                let anchor = min(max(0, characterPosition), max(0, parent.text.utf16.count - 1))
                layoutAnchor = anchor
                pendingPagePosition = anchor
                restorePendingPage(in: view)
                if preserveTurnHandoff {
                    awaitingPreviewChapter = false
                    previewChapter = nil
                    view.layoutIfNeeded()
                    dismissTurnAfterRender()
                }
                return
            }
            if preserveTurnHandoff { cancelTurn() }
            let generation = layoutGeneration
            let prefix = characterPosition == 0 ? currentSectionStart : renderedPrefixLength
            let location = ReaderPositionResolver.renderedLocation(
                position: inline.displayedOffset(characterPosition),
                prefixLength: prefix,
                renderedLength: view.text.utf16.count
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                view.layoutManager.ensureLayout(for: view.textContainer)
                let glyph = view.layoutManager.glyphIndexForCharacter(at: location)
                var point = view.layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: glyph, length: 1),
                    in: view.textContainer
                ).origin
                point.y += view.textContainerInset.top
                let limits = self.scrollLimits(for: view)
                let target = min(
                    max(point.y - view.adjustedContentInset.top, limits.minimum),
                    limits.maximum
                )
                view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            }
        }

        func positionForReflow(in view: UITextView) -> Int {
            pendingPagePosition ?? layoutAnchor ?? contentCharacter(at: view.contentOffset, in: view)
        }

        func viewportDidChange(in view: UITextView) {
            lastViewportSize = view.bounds.size
            cancelTurn()
            rapidPacer.reset()
            resetAutoPage()
            chapterTurn = nil
            lastReportedPage = nil
        }

        func restoreLayoutAnchor(in view: UITextView) {
            guard !parent.isScrollMode else { return }
            if lastViewportSize != view.bounds.size { viewportDidChange(in: view) }
            guard let layoutAnchor else { return }
            pendingPagePosition = layoutAnchor
            restorePendingPage(in: view)
        }

        func restorePendingPage(in view: UITextView) {
            guard let position = pendingPagePosition, !isApplyingContent,
                  view.bounds.width > 0, view.bounds.height > 0 else { return }
            isApplyingContent = true
            defer {
                isApplyingContent = false
                if pendingPagePosition == nil { scrollViewDidScroll(view) }
            }
            let pages = pages(in: view)
            guard !pages.isEmpty else { return }
            let location = ReaderPositionResolver.renderedLocation(
                position: inline.displayedOffset(position), prefixLength: renderedPrefixLength, renderedLength: view.textStorage.length
            )
            // Chapter start includes the heading, even when it fills a page of its own.
            let index = position == 0 ? 0 : pages.firstIndex { NSLocationInRange(location, $0.characterRange) } ?? pages.count - 1
            let page = pages[index]
            lastViewportSize = view.bounds.size
            if isAutoReading, abs(view.contentOffset.y - page.offset) > 0.5 {
                resetAutoPage()
                didReachEnd = false
            }
            view.setContentOffset(CGPoint(x: 0, y: page.offset), animated: false)
            pendingPagePosition = nil
        }

        private func readingViewportHeight(for view: UITextView) -> CGFloat {
            if !parent.isScrollMode {
                return max(view.bounds.height - view.textContainerInset.top - view.textContainerInset.bottom, 1)
            }
            return max(
                view.bounds.height
                    - view.adjustedContentInset.top
                    - view.adjustedContentInset.bottom
                    - view.textContainerInset.top
                    - view.textContainerInset.bottom,
                1
            )
        }

        private func scrollLimits(for view: UITextView) -> (minimum: CGFloat, maximum: CGFloat) {
            if !parent.isScrollMode {
                return (0, pages(in: view).last?.offset ?? 0)
            }
            let minimum = -view.adjustedContentInset.top
            let maximum = max(
                view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom,
                minimum
            )
            return (minimum, maximum)
        }

        private func pageMetrics(for view: UITextView) -> (current: Int, total: Int) {
            if !parent.isScrollMode {
                let pages = pages(in: view)
                return (pageIndex(in: view, pages: pages) + 1, max(pages.count, 1))
            }
            let pageHeight = readingViewportHeight(for: view)
            if parent.isScrollMode, currentBodyEnd > currentSectionStart {
                view.layoutManager.ensureLayout(for: view.textContainer)
                let glyphCount = view.layoutManager.numberOfGlyphs
                if glyphCount > 0 {
                    let first = min(view.layoutManager.glyphIndexForCharacter(at: currentSectionStart), glyphCount - 1)
                    let last = min(view.layoutManager.glyphIndexForCharacter(at: currentBodyEnd - 1), glyphCount - 1)
                    let start = view.layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: first, length: 1), in: view.textContainer
                    ).minY + view.textContainerInset.top - view.adjustedContentInset.top
                    let end = view.layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: last, length: 1), in: view.textContainer
                    ).maxY + view.textContainerInset.top - view.adjustedContentInset.top
                    let total = max(Int(ceil((end - start) / pageHeight)), 1)
                    let position = max(view.contentOffset.y - start, 0)
                    return (min(Int(floor(position / pageHeight)) + 1, total), total)
                }
            }
            let limits = scrollLimits(for: view)
            let scrollRange = max(limits.maximum - limits.minimum, 0)
            let total = max(Int(ceil(scrollRange / pageHeight)) + 1, 1)
            guard total > 1 else { return (1, 1) }
            let position = min(max(view.contentOffset.y - limits.minimum, 0), scrollRange)
            let current = position >= scrollRange - 0.5
                ? total
                : min(Int(floor(position / pageHeight)) + 1, total)
            return (current, total)
        }

        private func pages(in view: UITextView) -> [ReaderTextPage] {
            let key = "\(mediaRevision)|\(styleKey)|\(view.bounds.size)|\(view.textContainerInset)|\(view.textContainer.size.width)"
            if paginationKey != key || cachedPages.isEmpty {
                cachedPages = ReaderTextPage.layout(in: view, height: readingViewportHeight(for: view), paired: parent.spreadGap != nil)
                paginationKey = key
            }
            // The last page also starts at a complete line, even when it
            // contains less than a screen of text. Keep this after relayouts.
            let bottom = max(0, (cachedPages.last?.offset ?? 0) + view.bounds.height - view.contentSize.height)
            if abs(view.contentInset.bottom - bottom) > 0.01 { view.contentInset.bottom = bottom }
            return cachedPages
        }

        private func pageIndex(in view: UITextView, pages: [ReaderTextPage]) -> Int {
            pages.lastIndex { $0.offset <= view.contentOffset.y + 0.5 } ?? 0
        }

        private func nextPageOffset(in view: UITextView, direction: Int = 1) -> CGFloat {
            let pages = pages(in: view)
            guard !pages.isEmpty else { return 0 }
            return pages[min(max(pageIndex(in: view, pages: pages) + direction, 0), pages.count - 1)].offset
        }

        private func updatePageMask(in view: UITextView) {
            guard !parent.isScrollMode else {
                view.layer.mask = nil
                facingPage?.isHidden = true
                return
            }
            let pages = pages(in: view)
            guard !pages.isEmpty else {
                facingPage?.isHidden = true
                return
            }
            let page = pages[pageIndex(in: view, pages: pages)]
            let width = parent.columnWidth(view.bounds.width)
            let viewport = readingViewportHeight(for: view)
            let y = page.offset + view.textContainerInset.top
            // Crop the two columns independently so a taller right page cannot
            // reveal an extra line below the left page.
            let path = UIBezierPath(rect: CGRect(x: view.bounds.minX, y: y, width: width, height: min(page.height, viewport)))
            if let trailing = page.trailing, let gap = parent.spreadGap {
                let column = facingPage ?? ReaderFacingPageView()
                if column.superview == nil {
                    column.reader = view
                    column.backgroundColor = .clear
                    column.isOpaque = false
                    column.isUserInteractionEnabled = false
                    column.accessibilityIdentifier = "reader.text.spread.second"
                    view.addSubview(column)
                    facingPage = column
                }
                column.isHidden = false
                column.column = trailing
                column.frame = CGRect(x: width + gap, y: y, width: width, height: min(trailing.height, viewport))
                column.setNeedsDisplay()
                path.append(UIBezierPath(rect: column.frame))
            } else {
                facingPage?.isHidden = true
            }
            if let overlay = autoPageOverlay, overlay.frame.height > 0 {
                let revealedRect = CGRect(
                    x: view.bounds.minX,
                    y: y,
                    width: view.bounds.width,
                    height: min(max(0, overlay.frame.maxY - y), viewport)
                )
                if revealedRect.height > 0 {
                    path.append(UIBezierPath(rect: revealedRect))
                }
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pageMask.path = path.cgPath
            view.layer.mask = pageMask
            CATransaction.commit()
        }

        private func renderedCharacter(at offset: CGPoint, in view: UITextView) -> Int {
            guard !view.text.isEmpty else { return 0 }
            if !parent.isScrollMode {
                let pages = pages(in: view)
                return pages.isEmpty ? 0 : pages[pageIndex(in: view, pages: pages)].characterRange.location
            }
            let point = CGPoint(
                x: view.textContainerInset.left + 1,
                y: offset.y + view.textContainerInset.top + 1
            )
            let glyphCount = view.layoutManager.numberOfGlyphs
            guard glyphCount > 0 else { return 0 }
            let glyph = min(view.layoutManager.glyphIndex(for: point, in: view.textContainer), glyphCount - 1)
            let character = view.layoutManager.characterIndexForGlyph(at: glyph)
            return min(max(character, 0), view.text.utf16.count)
        }

        func contentCharacter(at offset: CGPoint, in view: UITextView) -> Int {
            let character = renderedCharacter(at: offset, in: view)
            return min(inline.sourceOffset(character - renderedPrefixLength), parent.text.utf16.count)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !parent.holdsDisplayedPage, !isApplyingContent, pendingPagePosition == nil else { return }
            guard let view = scrollView as? UITextView, !view.text.isEmpty else { return }
            if parent.isLoadingNextChapter, !didRequestLoadingCancellation {
                let textBottom = max(
                    view.contentSize.height - view.bounds.height
                        + view.adjustedContentInset.bottom - view.contentInset.bottom,
                    -view.adjustedContentInset.top
                )
                if view.contentOffset.y < textBottom - 44 {
                    didRequestLoadingCancellation = true
                    DispatchQueue.main.async { [weak self] in self?.parent.onCancelNextLoading() }
                }
            }
            if isUserDragging {
                let delta = scrollView.contentOffset.y - lastDragOffsetY
                if abs(delta) > 0.5 { dragDirection = delta > 0 ? 1 : -1 }
                lastDragOffsetY = scrollView.contentOffset.y
            }
            let metrics = pageMetrics(for: view)
            reportPage(in: view)
            let pageChanged = lastReportedPage.map { $0 != metrics.current } ?? false
            lastReportedPage = metrics.current
            let visibleStart = contentCharacter(at: scrollView.contentOffset, in: view)
            // A resize can move the original character to the right column.
            // Never replace it with the start of the reflowed screen.
            if !parent.isScrollMode, layoutAnchor == nil, textView === view {
                layoutAnchor = visibleStart
            }
            let contentCharacter = layoutAnchor ?? visibleStart
            let renderedCharacter = renderedCharacter(at: scrollView.contentOffset, in: view)
            if let previousBodyStart,
               let previousBodyEnd,
               renderedCharacter < currentSectionStart {
                pendingContinuationPosition = nil
                let position = min(max(renderedCharacter - previousBodyStart, 0), max(previousBodyEnd - previousBodyStart - 1, 0))
                if isUserDragging || view.isDecelerating {
                    pendingPreviousPosition = position
                    return
                }
                guard !didEnterPrevious else { return }
                didEnterPrevious = true
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredPrevious(position)
                }
                return
            }
            if let continuationSectionStart,
               let continuationBodyStart,
               renderedCharacter >= continuationSectionStart {
                pendingPreviousPosition = nil
                let position = max(renderedCharacter - continuationBodyStart, 0)
                if isUserDragging || view.isDecelerating {
                    pendingContinuationPosition = position
                    return
                }
                guard !didEnterContinuation else { return }
                didEnterContinuation = true
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredContinuation(position)
                }
                return
            }
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            guard pageChanged || contentCharacter != parent.readerPosition else { return }
            if turnView != nil {
                let mergedPageChanged = (deferredTurnPosition?.pageChanged ?? false) || pageChanged
                deferredTurnPosition = (contentCharacter, mergedPageChanged)
                return
            }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                // The progress callback snapshots the binding before it queues a save.
                if self.parent.readerPosition != contentCharacter {
                    self.parent.readerPosition = contentCharacter
                }
                if pageChanged { self.parent.onPageChanged() }
            }
        }

        func reportPage(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            updatePageMask(in: view)
            let metrics = pageMetrics(for: view)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-uiPagingDiagnostics") {
                view.accessibilityLabel = "bounds=\(view.bounds.size) frame=\(view.convert(view.bounds, to: nil)) offset=\(view.contentOffset) clip=\(view.clipsToBounds) mask=\(pageMask.path?.boundingBoxOfPath ?? .zero) content=\(view.contentSize) used=\(view.layoutManager.usedRect(for: view.textContainer)) mode=\(parent.pageAnimation) pages=\(metrics.total) columns=\(parent.spreadGap == nil ? 1 : 2)"
            }
            #endif
            guard metrics.current != parent.currentPage || metrics.total != parent.totalPages else { return }
            if turnView != nil {
                deferredTurnMetrics = metrics
                return
            }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.currentPage = metrics.current
                self.parent.totalPages = metrics.total
            }
        }

        func reportPageRanges(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            if parent.isScrollMode {
                let ranges = parent.speechPageRanges(viewport: view.bounds.size)
                guard ranges != parent.pageRanges else { return }
                DispatchQueue.main.async { [weak self] in self?.parent.pageRanges = ranges }
                return
            }
            guard !view.text.isEmpty else { return }
            let ranges = parent.sourcePageRanges(pages(in: view), inline: inline, bodyStart: renderedPrefixLength)
            if ranges.isEmpty {
                guard pageRangeRetryCount < 10 else { return }
                pageRangeRetryCount += 1
                let generation = layoutGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.reportPageRanges(in: view)
                }
                return
            }
            pageRangeRetryCount = 0
            guard ranges != parent.pageRanges else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.pageRanges = ranges
            }
        }

        func resetPageRangeRetry() {
            pageRangeRetryCount = 0
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            layoutAnchor = nil
            isUserDragging = true
            lastDragOffsetY = scrollView.contentOffset.y
            dragDirection = 0
            didReachEnd = false
            didReachStart = false
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if parent.isScrollMode, let view = scrollView as? UITextView {
                triggerChapterBoundaryIfNeeded(in: view)
            }
            if !decelerate {
                isUserDragging = false
                flushPendingChapterTransition()
                requestDeferredRenderIfNeeded()
            }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if parent.isScrollMode, let view = scrollView as? UITextView {
                triggerChapterBoundaryIfNeeded(in: view)
            }
            isUserDragging = false
            flushPendingChapterTransition()
            requestDeferredRenderIfNeeded()
        }

        private func requestDeferredRenderIfNeeded() {
            guard needsDeferredRender else { return }
            needsDeferredRender = false
            DispatchQueue.main.async { [weak self] in self?.parent.onDeferredRender() }
        }

        private func flushPendingChapterTransition() {
            let previous = pendingPreviousPosition
            let continuation = pendingContinuationPosition
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            let generation = layoutGeneration
            if let previous, !didEnterPrevious {
                didEnterPrevious = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredPrevious(previous)
                }
            } else if let continuation, !didEnterContinuation {
                didEnterContinuation = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredContinuation(continuation)
                }
            }
        }

        private func triggerChapterBoundaryIfNeeded(in view: UITextView) {
            let (minimum, maximum) = scrollLimits(for: view)
            let atEnd = view.contentOffset.y >= maximum - 0.5
            let atStart = view.contentOffset.y <= minimum + 0.5
            if atEnd, dragDirection > 0, continuationSectionStart == nil, !didReachEnd {
                didReachEnd = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
            } else if atStart, dragDirection < 0, previousBodyStart == nil, !didReachStart {
                didReachStart = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onReachedStart(contentCharacter(at: view.contentOffset, in: view))
            }
        }

        private func selectionFragments() -> [ReaderTextFragment] {
            guard let view = textView, !parent.holdsDisplayedPage, !isApplyingContent, !isTurningPage,
                  turnView == nil, !parent.text.isEmpty else { return [] }
            let inset = view.textContainerInset
            func fragment(origin: CGPoint, frame: CGRect) -> ReaderTextFragment {
                .init(chapterIndex: parent.chapterIndex, text: parent.text, inline: inline, bodyStart: renderedPrefixLength,
                      manager: view.layoutManager, container: view.textContainer, origin: origin, frame: frame.intersection(view.bounds))
            }
            var leading = view.bounds
            if !parent.isScrollMode {
                let pages = pages(in: view)
                guard !pages.isEmpty else { return [] }
                let page = pages[pageIndex(in: view, pages: pages)]
                leading = CGRect(x: view.bounds.minX, y: page.offset + inset.top, width: parent.columnWidth(view.bounds.width),
                                 height: min(page.height, readingViewportHeight(for: view)))
            }
            var result = [fragment(origin: CGPoint(x: inset.left, y: inset.top), frame: leading)]
            if let facingPage, !facingPage.isHidden, let column = facingPage.column {
                let origin = CGPoint(x: facingPage.frame.minX + inset.left, y: facingPage.frame.minY - column.offset)
                result.append(fragment(origin: origin, frame: facingPage.frame))
            }
            return result
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            if isFinishingTurn { cancelTurn() }
            guard let view = textView, gesture.state == .ended else { return }
            let point = gesture.location(in: view)
            if turnView != nil {
                guard panDirection == nil, !awaitingPreviewChapter, !selectionController.isActive,
                      !parent.holdsDisplayedPage, !parent.isScrollMode else { return }
                let viewportY = point.y - view.bounds.minY
                let action = ReaderTapZone.action(at: point, in: view.bounds, clickActions: parent.clickActions)
                if action == 1 {
                    turnPage(1, touchHeight: viewportY / view.bounds.height)
                } else if action == 2 {
                    turnPage(-1, touchHeight: viewportY / view.bounds.height)
                }
                return
            }
            var local = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
            if let facingPage, !facingPage.isHidden, let column = facingPage.column, facingPage.frame.contains(point) {
                local.x -= facingPage.frame.minX
                local.y = point.y - facingPage.frame.minY + column.offset
            }
            if parent.media.activate(at: local, manager: view.layoutManager, container: view.textContainer) { return }
            if selectionController.tapped(at: point) { return }
            let viewportY = point.y - view.bounds.minY
            let action = ReaderTapZone.action(at: point, in: view.bounds, clickActions: parent.clickActions)

            if parent.isScrollMode, action == 1 || action == 2 {
                return
            }
            switch action {
            case 1: turnPage(1, touchHeight: viewportY / view.bounds.height)
            case 2: turnPage(-1, touchHeight: viewportY / view.bounds.height)
            case -1: break
            default: parent.onTapAction(action)
            }
        }

        @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
            turnPage(gesture.direction == .left ? 1 : -1)
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            if selectionController.isActive, gesture !== readerTap { return false }
            guard gesture === pagePan, let pan = pagePan else { return true }
            let velocity = pan.velocity(in: textView)
            return !parent.holdsDisplayedPage && (turnView == nil || isFinishingTurn) && abs(velocity.x) > abs(velocity.y)
        }

        @objc private func panned(_ gesture: UIPanGestureRecognizer) {
            guard let view = textView, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let translation = gesture.translation(in: view)
            let touchHeight = (gesture.location(in: view).y - view.bounds.minY) / view.bounds.height
            switch gesture.state {
            case .began:
                beginPageDrag(direction: gesture.velocity(in: view).x < 0 ? 1 : -1, touchHeight: touchHeight)
                fallthrough
            case .changed:
                guard let direction = panDirection else { return }
                let canvasWidth = max(turnView?.bounds.width ?? view.bounds.width, 1)
                turnView?.update(progress: -CGFloat(direction) * translation.x / canvasWidth,
                                 touchHeight: canvasTouchHeight(touchHeight, in: view))
            case .ended, .cancelled, .failed:
                guard let direction = panDirection else { return }
                panDirection = nil
                previewTask?.cancel()
                previewTask = nil
                let velocity = gesture.velocity(in: view).x
                let distance = -CGFloat(direction) * translation.x
                let canvasWidth = max(turnView?.bounds.width ?? view.bounds.width, 1)
                let projected = distance - CGFloat(direction) * velocity * 0.16
                let complete = gesture.state == .ended && distance > 6 && projected > canvasWidth * 0.32
                if turnView != nil {
                    settleTurn(commit: complete, velocity: velocity)
                } else if complete {
                    turnPage(direction, touchHeight: touchHeight)
                }
            default: break
            }
        }

        private func beginPageDrag(direction: Int, touchHeight: CGFloat) {
            if isFinishingTurn { cancelTurn() }
            guard !parent.holdsDisplayedPage, turnView == nil, let view = textView, let style = parent.turnStyle else { return }
            rapidPacer.reset()
            queuedTurns.removeAll()
            panDirection = direction
            if isAutoReading { resetAutoReadForPageChange() }
            prepareTurn(in: view, direction: direction, style: style, touchHeight: touchHeight)
        }

        func turnPage(_ direction: Int, touchHeight: CGFloat = 0.84) {
            guard !selectionController.isActive else { return }
            if isFinishingTurn { cancelTurn() }
            guard !isTurningPage, !parent.holdsDisplayedPage, let view = textView else { return }
            if let activeTurn = turnView {
                guard panDirection == nil, !awaitingPreviewChapter, activeTurn.isAnimatingCommit else { return }
                if isAutoReading { resetAutoReadForPageChange() }
                let speed = rapidPacer.recordTurn(direction, at: CACurrentMediaTime())
                if queuedTurns.last?.direction == -direction {
                    queuedTurns.removeLast()
                } else if queuedTurns.count < Self.maxQueuedTurns {
                    queuedTurns.append((direction, touchHeight, speed))
                }
                if activeTurn.direction == direction { activeTurn.accelerate(speedMultiplier: speed) }
                return
            }
            if isAutoReading { resetAutoReadForPageChange() }
            let speed = rapidPacer.recordTurn(direction, at: CACurrentMediaTime())
            let (minimum, maximum) = scrollLimits(for: view)
            if (direction < 0 && view.contentOffset.y <= minimum + 0.5) ||
                (direction > 0 && view.contentOffset.y >= maximum - 0.5) {
                if parent.turnStyle != nil, let index = parent.adjacentChapterIndex(direction) {
                    let pages = pages(in: view)
                    if !pages.isEmpty {
                        let image = pageImage(pages[pageIndex(in: view, pages: pages)], in: view)
                        chapterTurn = (index, direction, image, touchHeight)
                    }
                }
                navigateToAdjacentChapter(direction: direction, in: view)
                return
            }
            if let style = parent.turnStyle {
                prepareTurn(in: view, direction: direction, style: style, touchHeight: touchHeight)
                if turnView != nil {
                    settleTurn(commit: true, velocity: 0, speedMultiplier: speed)
                    return
                }
            }
            let target = CGPoint(x: 0, y: nextPageOffset(in: view, direction: direction))
            let animated = !parent.isEInkMode && parent.pageAnimation != 4 && parent.turnStyle == nil
            layoutAnchor = nil
            view.setContentOffset(target, animated: animated)
            if animated {
                isTurningPage = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in self?.isTurningPage = false }
            }
        }

        private func prepareTurn(in view: UITextView, direction: Int, style: ReaderPageTurnStyle, touchHeight: CGFloat,
                                 carriedImage: UIImage? = nil) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            let pages = pages(in: view)
            let index = pageIndex(in: view, pages: pages)
            let next = index + direction
            guard pages.indices.contains(next) else {
                if panDirection != nil, !pages.isEmpty, let neighbor = parent.adjacentChapterIndex(direction) {
                    previewTask = Task { [weak self, weak view] in
                        guard let chapter = await self?.parent.chapterPreview(neighbor), !Task.isCancelled,
                              let self, let view, self.panDirection == direction, let pan = self.pagePan else { return }
                        let layout = self.parent.pagedDocument(title: chapter.title, text: chapter.content,
                                                               index: chapter.id, viewport: view.bounds.size)
                        guard let target = direction > 0 ? layout.pages.first : layout.pages.last else { return }
                        let currentImage = self.pageImage(pages[index], in: view)
                        let image = self.pageImage(target, in: view, manager: layout.view.layoutManager,
                                                   left: layout.view.textContainerInset.left, chromeSource: currentImage)
                        self.showTurn(in: view, style: style, direction: direction, touchHeight: touchHeight,
                                      current: currentImage, target: image)
                        self.previewChapter = neighbor
                        self.turnView?.update(progress: -CGFloat(direction) * pan.translation(in: view).x / max(self.turnView?.bounds.width ?? view.bounds.width, 1),
                                              touchHeight: self.canvasTouchHeight((pan.location(in: view).y - view.bounds.minY) / view.bounds.height, in: view))
                    }
                }
                return
            }
            let expectedCanvasSize = turnsInsideReader
                ? view.bounds.size
                : (Self.pageTurnCanvas(for: view)?.bounds.size ?? view.bounds.size)
            let currentImage: UIImage
            if let carriedImage, carriedImage.size == expectedCanvasSize {
                currentImage = carriedImage
            } else {
                currentImage = pageImage(pages[index], in: view)
            }
            let targetImage = pageImage(pages[next], in: view, chromeSource: currentImage)
            showTurn(in: view, style: style, direction: direction, touchHeight: touchHeight,
                     current: currentImage, target: targetImage)
            turnOffset = pages[next].offset
        }

        private var turnsInsideReader: Bool {
            parent.confinesTurnToReader || parent.turnStyle == .slide
        }

        func animateLoadedChapter(in view: UITextView) {
            guard let pending = chapterTurn else { return }
            chapterTurn = nil
            guard let style = parent.turnStyle, pending.index == parent.chapterIndex,
                  (turnsInsideReader ? view.bounds.size : Self.pageTurnCanvas(for: view)?.bounds.size) == pending.image.size else { return }
            let pages = pages(in: view)
            // A tap can arrive before UITextView has applied the new chapter's
            // scroll offset. Use the same boundary as the interactive preview.
            guard let target = pending.direction > 0 ? pages.first : pages.last else { return }
            showTurn(in: view, style: style, direction: pending.direction, touchHeight: pending.touchHeight,
                     current: pending.image, target: pageImage(target, in: view))
            settleTurn(commit: true, velocity: 0, speedMultiplier: rapidPacer.currentMultiplier(at: CACurrentMediaTime()))
        }

        /// Capture and animate only the reading presentation. Window siblings
        /// (sheets, alerts and other columns) must never become page textures.
        static func pageTurnCanvas(for view: UIView) -> UIView? {
            guard view.window != nil else { return nil }
            var responder = view.next
            while let current = responder {
                if let controller = current as? UIViewController,
                   let canvas = controller.viewIfLoaded, view.isDescendant(of: canvas) {
                    return canvas
                }
                responder = current.next
            }
            return nil
        }

        private func canvasTouchHeight(_ height: CGFloat, in view: UITextView) -> CGFloat {
            guard !turnsInsideReader, let canvas = Self.pageTurnCanvas(for: view) else { return height }
            let point = CGPoint(x: view.bounds.midX, y: view.bounds.minY + height * view.bounds.height)
            return (view.convert(point, to: canvas).y - canvas.bounds.minY) / max(canvas.bounds.height, 1)
        }

        private func showTurn(in view: UITextView, style: ReaderPageTurnStyle, direction: Int, touchHeight: CGFloat,
                              current: UIImage, target: UIImage) {
            guard let host = turnsInsideReader ? view.superview : Self.pageTurnCanvas(for: view) else { return }
            let frame = turnsInsideReader ? view.convert(view.bounds, to: host) : host.bounds
            let overlay = ReaderPageTurnView(frame: frame, style: style, direction: direction,
                                             current: current, target: target, paper: parent.paperColor ?? parent.backgroundColor,
                                             touchHeight: canvasTouchHeight(touchHeight, in: view))
            if turnsInsideReader { host.insertSubview(overlay, aboveSubview: view) }
            else { host.addSubview(overlay) }
            turnView = overlay
            turnTextFrame = view.convert(view.bounds, to: host)
        }

        func cancelTurnIfGeometryChanged(in view: UITextView) {
            guard let turnView else { return }
            let host = turnsInsideReader ? view.superview : Self.pageTurnCanvas(for: view)
            if let host, turnView.superview === host, let turnTextFrame {
                let textFrame = view.convert(view.bounds, to: host)
                let canvasFrame = turnsInsideReader ? textFrame : host.bounds
                if Self.matchesFrame(turnView.frame, canvasFrame), Self.matchesFrame(turnTextFrame, textFrame) {
                    return
                }
            }
            cancelTurn()
            chapterTurn = nil
        }

        // Converting scrolled bounds to the host can introduce rounding noise
        // even when the viewport hasn't moved.
        private static func matchesFrame(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            let tolerance: CGFloat = 0.001
            return abs(lhs.minX - rhs.minX) < tolerance && abs(lhs.minY - rhs.minY) < tolerance
                && abs(lhs.width - rhs.width) < tolerance && abs(lhs.height - rhs.height) < tolerance
        }

        private func navigateToAdjacentChapter(direction: Int, in view: UITextView) {
            let position = positionForReflow(in: view)
            if parent.adjacentChapterIndex(direction) != nil {
                // Cancel any deferred callbacks from the outgoing chapter before
                // the model switches chapters so they cannot overwrite the new
                // chapter's readerPosition or cancel its boundary progress save.
                deferredTurnMetrics = nil
                deferredTurnPosition = nil
                layoutGeneration &+= 1
            }
            if direction < 0 { parent.onReachedStart(position) } else { parent.onReachedEnd(position) }
        }

        private func settleTurn(commit: Bool, velocity: CGFloat, speedMultiplier: Double = 1) {
            guard let turnView else { return }
            var committedAtStart = false
            if commit, previewChapter == nil, let offset = turnOffset, let view = textView {
                // Scroll the live UITextView while the opaque turn overlay covers it
                // so TextKit 1 renders any newly exposed tiles during the animation.
                turnOffset = nil
                layoutAnchor = nil
                view.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                view.layoutIfNeeded()
                committedAtStart = true
            }
            turnView.settle(to: commit ? 1 : 0, velocity: velocity, speedMultiplier: speedMultiplier) { [weak self] in
                guard let self else { return }
                if commit, let neighbor = self.previewChapter, let view = self.textView,
                   self.parent.adjacentChapterIndex(turnView.direction) == neighbor {
                    // Keep the final preview on top until TextKit installs the new chapter.
                    self.queuedTurns.removeAll()
                    self.awaitingPreviewChapter = true
                    self.navigateToAdjacentChapter(direction: turnView.direction, in: view)
                    return
                }
                if commit, let offset = self.turnOffset, let view = self.textView {
                    self.turnOffset = nil
                    self.layoutAnchor = nil
                    view.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                    view.layoutIfNeeded()
                    if !self.queuedTurns.isEmpty {
                        self.advanceQueuedTurn(in: view, finishedTurn: turnView)
                        return
                    }
                    self.dismissTurnAfterRender()
                    return
                }
                if commit, !self.queuedTurns.isEmpty, let view = self.textView {
                    self.advanceQueuedTurn(in: view, finishedTurn: turnView)
                    return
                }
                if committedAtStart {
                    self.dismissTurnAfterRender(frames: 1)
                    return
                }
                self.cancelTurn()
            }
        }

        private func advanceQueuedTurn(in view: UITextView, finishedTurn: ReaderPageTurnView) {
            guard turnView === finishedTurn, !queuedTurns.isEmpty else {
                cancelTurn()
                return
            }
            let nextTurn = queuedTurns.removeFirst()
            guard !selectionController.isActive, !isTurningPage, !parent.holdsDisplayedPage,
                  let style = parent.turnStyle else {
                cancelTurn()
                return
            }
            let carried = finishedTurn.targetImage
            let (minimum, maximum) = scrollLimits(for: view)
            if (nextTurn.direction < 0 && view.contentOffset.y <= minimum + 0.5) ||
                (nextTurn.direction > 0 && view.contentOffset.y >= maximum - 0.5) {
                if let index = parent.adjacentChapterIndex(nextTurn.direction) {
                    let expectedCanvasSize = turnsInsideReader
                        ? view.bounds.size
                        : (Self.pageTurnCanvas(for: view)?.bounds.size ?? view.bounds.size)
                    let pages = pages(in: view)
                    let image: UIImage?
                    if carried.size == expectedCanvasSize {
                        image = carried
                    } else if !pages.isEmpty {
                        image = pageImage(pages[pageIndex(in: view, pages: pages)], in: view)
                    } else {
                        image = nil
                    }
                    if let image {
                        chapterTurn = (index, nextTurn.direction, image, nextTurn.touchHeight)
                    }
                }
                cancelTurn(discardDeferred: true)
                navigateToAdjacentChapter(direction: nextTurn.direction, in: view)
                return
            }
            finishedTurn.cancelAnimation()
            finishedTurn.removeFromSuperview()
            turnView = nil
            turnTextFrame = nil
            turnOffset = nil
            prepareTurn(in: view, direction: nextTurn.direction, style: style,
                        touchHeight: nextTurn.touchHeight, carriedImage: carried)
            if turnView != nil {
                // Honor the tap cadence even if rendering outlasts the burst window.
                settleTurn(commit: true, velocity: 0, speedMultiplier: nextTurn.speed)
            } else {
                cancelTurn()
            }
        }

        /// Keep the settled page snapshot visible across the next Core Animation
        /// commits so TextKit 1's tiled backing store finishes painting newly
        /// exposed tiles before the overlay is removed.
        private func dismissTurnAfterRender(frames: Int = 2) {
            guard turnView != nil else { cancelTurn(); return }
            isFinishingTurn = true
            turnDismissLink?.invalidate()
            turnDismissFrames = max(frames, 1)
            let link = CADisplayLink(target: self, selector: #selector(advanceTurnDismiss(_:)))
            turnDismissLink = link
            link.add(to: .main, forMode: .common)
        }

        @objc private func advanceTurnDismiss(_ link: CADisplayLink) {
            turnDismissFrames -= 1
            if turnDismissFrames <= 0 {
                cancelTurn()
            }
        }

        func cancelTurn(discardDeferred: Bool = false) {
            previewTask?.cancel()
            previewTask = nil
            previewChapter = nil
            awaitingPreviewChapter = false
            isFinishingTurn = false
            queuedTurns.removeAll()
            turnDismissLink?.invalidate()
            turnDismissLink = nil
            turnDismissFrames = 0
            turnView?.cancelAnimation()
            turnView?.removeFromSuperview()
            turnView = nil
            turnTextFrame = nil
            turnOffset = nil
            panDirection = nil
            if discardDeferred {
                deferredTurnMetrics = nil
                deferredTurnPosition = nil
            } else {
                flushDeferredTurnUpdates()
            }
        }

        private func flushDeferredTurnUpdates() {
            let metrics = deferredTurnMetrics
            let position = deferredTurnPosition
            deferredTurnMetrics = nil
            deferredTurnPosition = nil
            guard metrics != nil || position != nil else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                if let metrics {
                    if self.parent.currentPage != metrics.current { self.parent.currentPage = metrics.current }
                    if self.parent.totalPages != metrics.total { self.parent.totalPages = metrics.total }
                }
                if let position {
                    if self.parent.readerPosition != position.position {
                        self.parent.readerPosition = position.position
                    }
                    if position.pageChanged { self.parent.onPageChanged() }
                }
            }
        }

        private func scaledPaperBackdrop(
            image: UIImage,
            canvasSize: CGSize,
            paperRect: CGRect,
            format: UIGraphicsImageRendererFormat
        ) -> UIImage {
            let imageID = ObjectIdentifier(image)
            if let cached = cachedPaperBackdrop,
               cached.imageID == imageID,
               cached.canvasSize == canvasSize,
               cached.paperRect == paperRect,
               cached.scale == format.scale {
                return cached.image
            }
            let rect = CGRect(origin: .zero, size: canvasSize)
            let rendered = UIGraphicsImageRenderer(bounds: rect, format: format).image { context in
                (parent.paperColor ?? parent.backgroundColor).setFill()
                context.fill(rect)
                let scale = max(paperRect.width / max(image.size.width, 1), paperRect.height / max(image.size.height, 1))
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                image.draw(in: CGRect(x: paperRect.midX - size.width / 2, y: paperRect.midY - size.height / 2,
                                      width: size.width, height: size.height))
            }
            cachedPaperBackdrop = (imageID, canvasSize, paperRect, format.scale, rendered)
            return rendered
        }

        /// Render the exact TextKit page without scrolling the live document.
        /// A partial or cancelled drag must never publish a new reading position.
        func pageImage(_ page: ReaderTextPage, in view: UITextView, manager: NSLayoutManager? = nil,
                       left: CGFloat? = nil, fullCanvas: Bool = true, chromeSource: UIImage? = nil) -> UIImage {
            let manager = manager ?? view.layoutManager
            let usesFullCanvas = fullCanvas && !turnsInsideReader
            let canvas = usesFullCanvas ? Self.pageTurnCanvas(for: view) : nil
            let canvasSize = canvas?.bounds.size ?? view.bounds.size
            let rect = CGRect(origin: .zero, size: canvasSize)
            let viewRect: CGRect
            if let canvas {
                viewRect = view.convert(view.bounds, to: canvas)
                    .offsetBy(dx: -canvas.bounds.minX, dy: -canvas.bounds.minY)
            } else {
                viewRect = view.bounds.offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
            }
            let format = UIGraphicsImageRendererFormat(for: view.traitCollection)
            format.opaque = true
            format.preferredRange = .standard
            let displayScale = view.traitCollection.displayScale > 0
                ? view.traitCollection.displayScale
                : view.window?.windowScene?.screen.scale ?? 1
            format.scale = min(max(displayScale, 1), 3)
            if usesFullCanvas {
                let maximumPixels: CGFloat = 6_000_000
                let pixelBudgetScale = sqrt(maximumPixels / max(canvasSize.width * canvasSize.height, 1))
                format.scale = max(1, min(format.scale, floor(pixelBudgetScale)))
            }
            let paperRect = !usesFullCanvas ? view.window.map {
                view.convert($0.bounds, from: $0).offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
            } ?? rect : rect
            let paperBackdrop = parent.paperImage.map {
                scaledPaperBackdrop(image: $0, canvasSize: canvasSize, paperRect: paperRect, format: format)
            }
            return UIGraphicsImageRenderer(bounds: rect, format: format).image { context in
                let clippedTextRect = viewRect.intersection(rect)
                if let chromeSource, canvas != nil, chromeSource.size == canvasSize {
                    // Reuse the already-captured header/footer/gutter chrome so
                    // starting a swipe only invokes drawHierarchy once per turn.
                    chromeSource.draw(in: rect)
                    context.cgContext.saveGState()
                    context.cgContext.clip(to: clippedTextRect)
                    if let paperBackdrop {
                        paperBackdrop.draw(at: .zero)
                    } else {
                        (parent.paperColor ?? parent.backgroundColor).setFill()
                        context.fill(clippedTextRect)
                    }
                    context.cgContext.restoreGState()
                } else {
                    if let paperBackdrop {
                        paperBackdrop.draw(at: .zero)
                    } else {
                        (parent.paperColor ?? parent.backgroundColor).setFill()
                        context.fill(rect)
                    }
                    if let canvas, !clippedTextRect.equalTo(rect) {
                        // Keep the existing tips, safe-area background and iPad gutters
                        // on the moving sheet; only the TextKit page is replaced below.
                        context.cgContext.saveGState()
                        context.cgContext.addRect(rect)
                        context.cgContext.addRect(clippedTextRect)
                        context.cgContext.clip(using: .evenOdd)
                        canvas.drawHierarchy(in: rect, afterScreenUpdates: false)
                        context.cgContext.restoreGState()
                    }
                }
                let cg = context.cgContext
                // Preserve the upstream TextKit stroke weight after drawing chrome.
                cg.setAllowsFontSmoothing(false)
                cg.setShouldSmoothFonts(false)
                let inset = view.textContainerInset
                let width = parent.columnWidth(view.bounds.width)
                let frame = CGRect(x: viewRect.minX, y: viewRect.minY + inset.top,
                                   width: width, height: readingViewportHeight(for: view))
                page.leading.draw(in: cg, manager: manager, frame: frame, left: left ?? inset.left,
                                  scrollScale: max(displayScale, 1))
                if let gap = parent.spreadGap, let trailing = page.trailing {
                    trailing.draw(in: cg, manager: manager, frame: frame.offsetBy(dx: width + gap, dy: 0), left: left ?? inset.left)
                }
            }
        }

        private func resetAutoPage() {
            autoPageProgress = 0
            pageDwellElapsed = 0
            eInkPageInterval = secondsPerScreen
            autoPageTarget = nil
            autoPageOverlay?.removeFromSuperview()
            autoPageOverlay = nil
            lastTimestamp = 0
        }

        private func prepareAutoPage(in view: UITextView) -> Bool {
            let pages = pages(in: view)
            let next = pageIndex(in: view, pages: pages) + 1
            guard pages.indices.contains(next) else { return false }
            let target = pages[next]
            let overlay = UIImageView(image: pageImage(target, in: view, fullCanvas: false))
            overlay.isUserInteractionEnabled = false
            overlay.contentMode = .top
            overlay.clipsToBounds = true
            overlay.layer.borderColor = view.tintColor.cgColor
            overlay.layer.borderWidth = 0
            overlay.frame = CGRect(x: 0, y: view.contentOffset.y, width: view.bounds.width, height: 0)
            view.addSubview(overlay)
            autoPageOverlay = overlay
            autoPageTarget = target.offset
            return true
        }

        func advancePagedAutoRead(in view: UITextView, elapsed: CFTimeInterval) {
            if autoPageOverlay == nil, !prepareAutoPage(in: view) {
                guard !didReachEnd else { return }
                pageDwellElapsed += elapsed
                guard pageDwellElapsed >= secondsPerScreen else { return }
                didReachEnd = true
                parent.onReachedEnd(positionForReflow(in: view))
                return
            }
            didReachEnd = false
            pageDwellElapsed = 0
            let pageHeight = readingViewportHeight(for: view)
            autoPageProgress += pageHeight / CGFloat(secondsPerScreen) * CGFloat(elapsed)
            let revealedHeight = min(autoPageProgress, pageHeight)
            if let overlay = autoPageOverlay {
                let topInset = view.textContainerInset.top
                overlay.frame = CGRect(
                    x: 0,
                    y: view.contentOffset.y,
                    width: view.bounds.width,
                    height: revealedHeight > 0 ? topInset + revealedHeight : 0
                )
                overlay.layer.borderWidth = revealedHeight > 0 ? 0.5 : 0
                updatePageMask(in: view)
            }
            guard autoPageProgress >= pageHeight, let target = autoPageTarget else { return }
            autoPageOverlay?.removeFromSuperview()
            autoPageOverlay = nil
            autoPageTarget = nil
            autoPageProgress = 0
            layoutAnchor = nil
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            updatePageMask(in: view)
        }

        private func advanceEInkAutoRead(in view: UITextView, elapsed: CFTimeInterval) {
            pageDwellElapsed += elapsed
            guard pageDwellElapsed >= eInkPageInterval else { return }
            pageDwellElapsed = 0
            eInkPageInterval = secondsPerScreen
            let maximum = scrollLimits(for: view).maximum
            guard view.contentOffset.y < maximum - 0.5 else {
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(positionForReflow(in: view))
                return
            }
            didReachEnd = false
            let target = nextPageOffset(in: view)
            layoutAnchor = nil
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }

        @objc private func step(_ link: CADisplayLink) {
            guard isAutoReading, !isAutoReadPaused, !selectionController.isActive,
                  !isUserDragging, turnView == nil, panDirection == nil, let view = textView else {
                lastTimestamp = link.timestamp
                return
            }
            guard lastTimestamp > 0 else {
                lastTimestamp = link.timestamp
                return
            }
            let elapsed = link.timestamp - lastTimestamp
            lastTimestamp = link.timestamp
            if parent.isEInkMode {
                advanceEInkAutoRead(in: view, elapsed: elapsed)
                return
            }
            if !parent.isScrollMode {
                advancePagedAutoRead(in: view, elapsed: elapsed)
                return
            }
            let maximum = scrollLimits(for: view).maximum
            let next = view.contentOffset.y
                + readingViewportHeight(for: view) / CGFloat(secondsPerScreen) * CGFloat(elapsed)
            if next >= maximum - 0.5 {
                view.setContentOffset(CGPoint(x: 0, y: maximum), animated: false)
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
            } else {
                didReachEnd = false
                view.setContentOffset(CGPoint(x: 0, y: next), animated: false)
            }
        }
    }
}
