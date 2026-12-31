import SwiftUI
import UIKit

struct ReaderScrollView: UIViewRepresentable {
    let configuration: ReaderTextView
    let chapters: [ReaderScrollChapter]
    let resetID: Int
    let activeIndex: Int
    let loadingAhead: Bool
    let loadingBehind: Bool
    let onNeedChapters: (Int) -> Void
    let onPositionChanged: (Int, Int) -> Void
    let onRetainChapters: (Set<Int>) -> Void
    let onOpenComments: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> ReaderScrollCollectionView {
        context.coordinator.makeView()
    }

    func updateUIView(_ view: ReaderScrollCollectionView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update(view)
    }

    static func dismantleUIView(_ view: ReaderScrollCollectionView, coordinator: Coordinator) {
        coordinator.displayLink?.invalidate()
        view.viewportChanged = nil
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate,
                             UIGestureRecognizerDelegate {
        var parent: ReaderScrollView
        private(set) var blocks: [ReaderScrollBlock] = []
        private var chapterLayouts: [Int: ReaderScrollChapterLayout] = [:]
        private let selectionController = ReaderSelectionController()
        private weak var view: ReaderScrollCollectionView?
        var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var styleKey: (shared: String, highlights: [Int: [ReaderHighlightSpan]])?
        private var viewportHeight: CGFloat = 0
        private var revision: Int?
        private var restored = false
        private var jumpKey: String?
        private var reflowAnchor: (anchor: Anchor, offsetY: CGFloat)?
        private var reporting = false
        private var applying = false
        private var requestedAhead: Int?
        private var requestedBehind: Int?
        private var wasLoadingAhead = false
        private var wasLoadingBehind = false
        private var lastPageKey = ""
        private var reachedEnd = false
        #if DEBUG
        private var decelerationInsertions = 0
        private var continuedDecelerations = 0
        private var interruptedDecelerations = 0
        private var awaitingDecelerationOffset: CGFloat?
        #endif

        init(parent: ReaderScrollView) { self.parent = parent }

        func makeView() -> ReaderScrollCollectionView {
            let collection = ReaderScrollCollectionView(frame: .zero, collectionViewLayout: ReaderContinuousLayout())
            collection.backgroundColor = parent.configuration.backgroundColor
            collection.contentInsetAdjustmentBehavior = .never
            collection.alwaysBounceVertical = true
            collection.showsVerticalScrollIndicator = false
            collection.decelerationRate = .normal
            collection.dataSource = self
            collection.delegate = self
            collection.accessibilityIdentifier = "reader.continuous"
            collection.register(ReaderScrollCell.self, forCellWithReuseIdentifier: "text")
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delegate = self
            collection.addGestureRecognizer(tap)
            selectionController.install(on: collection, tap: tap) { [weak self] in
                self?.selectionFragments() ?? []
            }
            collection.viewportChanged = { [weak self, weak collection] in
                guard let self, let collection else { return }
                self.update(collection)
            }
            let link = CADisplayLink(target: self, selector: #selector(step(_:)))
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
            view = collection
            return collection
        }

        func update(_ view: ReaderScrollCollectionView) {
            let config = parent.configuration
            let shouldAnimate = config.isAutoReading && !config.isAutoReadPaused && !config.holdsDisplayedPage && config.selection == nil
            if displayLink?.isPaused != !shouldAnimate {
                displayLink?.isPaused = !shouldAnimate
                if !shouldAnimate { lastTimestamp = 0 }
            }
            guard !config.holdsDisplayedPage, !applying, view.bounds.width > 0, view.bounds.height > 0 else { return }
            applying = true
            defer { applying = false }
            let overlap = CGFloat(config.headerInset + config.footerInset) + CGFloat(config.fontSize * 2)
            config.hardwareInput?.turn = { [weak self, weak view] direction in
                guard let self, let view, !self.selectionController.isActive else { return }
                let bottom = max(0, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
                let stride = max(1, view.bounds.height - overlap)
                let y = min(max(0, view.contentOffset.y + CGFloat(direction) * stride), bottom)
                view.setContentOffset(CGPoint(x: 0, y: y), animated: true)
            }
            if wasLoadingAhead, !parent.loadingAhead { requestedAhead = nil }
            if wasLoadingBehind, !parent.loadingBehind { requestedBehind = nil }
            wasLoadingAhead = parent.loadingAhead
            wasLoadingBehind = parent.loadingBehind
            let backgroundChanged = view.backgroundColor != config.backgroundColor
            view.backgroundColor = config.backgroundColor
            view.isOpaque = config.backgroundColor != .clear
            let reset = revision != parent.resetID
            if reset {
                revision = parent.resetID
                restored = false
                view.contentInset.bottom = 0
                jumpKey = nil
                reflowAnchor = nil
                requestedAhead = nil
                requestedBehind = nil
                lastPageKey = ""
            }
            // A newly prefetched chapter can bring highlights of its own.
            // Keep the other TextKit layouts alive during deceleration.
            let shared = config.scrollTypographyKey + "|\(config.media.revision)|\(view.bounds.width)|\(config.usesDarkPaper)"
            let highlights = Dictionary(grouping: config.highlights, by: \.chapterIndex)
            let styleChanged = styleKey?.shared != shared
            let changedChapters = Set(parent.chapters.filter {
                chapterLayouts[$0.id]?.chapter != $0 || styleKey?.highlights[$0.id] != highlights[$0.id]
            }.map(\.id))
            let contentChanged = styleChanged || viewportHeight != view.bounds.height || parent.chapters.count != chapterLayouts.count
                || !changedChapters.isEmpty
            if contentChanged {
                let anchor = reset ? nil : captureAnchor()
                let oldIDs = blocks.map(\.id)
                var layouts: [Int: ReaderScrollChapterLayout] = [:]
                for chapter in parent.chapters {
                    if !styleChanged, !changedChapters.contains(chapter.id), let cached = chapterLayouts[chapter.id] {
                        layouts[chapter.id] = cached
                    } else {
                        layouts[chapter.id] = ReaderScrollChapterLayout(
                            chapter: chapter, configuration: config, width: view.bounds.width
                        )
                    }
                }
                let newBlocks = parent.chapters.flatMap { layouts[$0.id]?.blocks ?? [] }
                let layout = view.collectionViewLayout as! ReaderContinuousLayout
                let geometry = ReaderContinuousLayout.geometry(
                    blocks: newBlocks, width: view.bounds.width,
                    top: CGFloat(config.paddingTop), bottom: CGFloat(config.paddingBottom),
                    viewportHeight: view.bounds.height, scale: view.traitCollection.displayScale
                )
                let targetY = anchor.flatMap { offset(for: $0, blocks: newBlocks, frames: geometry.frames) }
                let correction = targetY.map { $0 - view.contentOffset.y } ?? 0
                let newIDs = newBlocks.map(\.id)
                let oldSet = Set(oldIDs), newSet = Set(newIDs)
                let deletions = oldIDs.indices.filter { !newSet.contains(oldIDs[$0]) }.map { IndexPath(item: $0, section: 0) }
                let insertions = newIDs.indices.filter { !oldSet.contains(newIDs[$0]) }.map { IndexPath(item: $0, section: 0) }
                if !deletions.isEmpty { requestedAhead = nil; requestedBehind = nil }
                chapterLayouts = layouts
                styleKey = (shared, highlights)
                viewportHeight = view.bounds.height
                #if DEBUG
                let wasDecelerating = view.isDecelerating
                #endif
                UIView.performWithoutAnimation {
                    view.performBatchUpdates {
                        self.blocks = newBlocks
                        view.deleteItems(at: deletions)
                        view.insertItems(at: insertions)
                        // UIKit applies the geometry and anchor compensation together.
                        // Setting contentOffset here would cancel an in-flight deceleration.
                        layout.install(frames: geometry.frames, size: geometry.size, correction: correction)
                    }
                    view.layoutIfNeeded()
                }
                if view.contentInset.bottom > 0 {
                    let beyondContent = max(view.bounds.maxY - geometry.size.height, 0)
                    view.contentInset.bottom = min(view.contentInset.bottom, beyondContent)
                }
                // The same character may now be in the middle of a wider line.
                // Keep it across further reflows and chapter insertions until scrolling resumes.
                if let anchor, targetY != nil, !changedChapters.contains(anchor.chapter),
                   styleChanged || reflowAnchor != nil {
                    reflowAnchor = (anchor, view.contentOffset.y)
                } else {
                    reflowAnchor = nil
                }
                #if DEBUG
                if wasDecelerating, !insertions.isEmpty {
                    decelerationInsertions += 1
                    if view.isDecelerating { awaitingDecelerationOffset = view.contentOffset.y }
                    else { interruptedDecelerations += 1 }
                }
                #endif
                reachedEnd = false
            }
            var spokenChangedChapters = Set<Int>()
            for (chapterID, layout) in chapterLayouts {
                if layout.updateSpokenHighlight(configuration: config) {
                    spokenChangedChapters.insert(chapterID)
                }
            }
            if styleChanged || backgroundChanged || !changedChapters.isEmpty || !spokenChangedChapters.isEmpty {
                for cell in view.visibleCells {
                    guard let cell = cell as? ReaderScrollCell,
                          let index = view.indexPath(for: cell)?.item, blocks.indices.contains(index) else { continue }
                    let block = blocks[index]
                    if styleChanged || backgroundChanged || changedChapters.contains(block.id.chapter) {
                        configure(cell, with: block)
                    } else if spokenChangedChapters.contains(block.id.chapter) {
                        cell.canvas.setNeedsDisplay()
                    }
                }
            }
            if !restored, let chapter = chapterLayouts[parent.activeIndex] {
                restored = true
                seek(chapter: chapter.chapter.id, position: config.requestedPosition, includeHeading: config.requestedPosition == 0)
            }
            if let position = config.jumpPosition {
                let key = "\(parent.activeIndex):\(position)"
                if jumpKey != key {
                    jumpKey = key
                    seek(chapter: parent.activeIndex, position: position, includeHeading: position == 0)
                }
            } else { jumpKey = nil }
            selectionController.update(config)
            // Never reset the collection view's pan during ordinary scrolling.
            if view.panGestureRecognizer.isEnabled == selectionController.isActive {
                view.panGestureRecognizer.isEnabled = !selectionController.isActive
            }
            scheduleReport()
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { blocks.count }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "text", for: indexPath) as! ReaderScrollCell
            configure(cell, with: blocks[indexPath.item])
            return cell
        }

        private func configure(_ cell: ReaderScrollCell, with block: ReaderScrollBlock) {
            cell.configure(
                block,
                tint: parent.configuration.foregroundColor,
                backgroundColor: parent.configuration.backgroundColor
            ) { [weak self] index in
                guard let self, !self.selectionController.dismiss() else { return }
                self.parent.onOpenComments(index)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !applying else { return }
            #if DEBUG
            if let offset = awaitingDecelerationOffset, scrollView.isDecelerating,
               abs(scrollView.contentOffset.y - offset) > 0.5 {
                continuedDecelerations += 1
                awaitingDecelerationOffset = nil
            }
            #endif
            scheduleReport()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { scheduleReport() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scheduleReport() }

        private func scheduleReport() {
            guard !reporting else { return }
            reporting = true
            let scheduledRevision = parent.resetID
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reporting = false
                guard self.parent.resetID == scheduledRevision else { self.scheduleReport(); return }
                self.reportViewport()
            }
        }

        private func reportViewport() {
            guard !parent.configuration.holdsDisplayedPage, let view, restored, let anchor = captureAnchor(),
                  let chapter = chapterLayouts[anchor.chapter] else { return }
            parent.onPositionChanged(anchor.chapter, anchor.position)
            let config = parent.configuration
            let chapterRows = blocks.indices.filter { blocks[$0].chapter.chapter.id == anchor.chapter }
            let layout = view.collectionViewLayout as! ReaderContinuousLayout
            if let first = chapterRows.first, let last = chapterRows.last {
                let start = layout.frames[first].minY, end = layout.frames[last].maxY
                let height = max(view.bounds.height, 1)
                let total = max(Int(ceil((end - start) / height)), 1)
                let page = min(max(Int(floor((view.contentOffset.y - start) / height)) + 1, 1), total)
                if config.currentPage != page { config.currentPage = page }
                if config.totalPages != total { config.totalPages = total }
                let ranges = chapter.chapter.content.isEmpty ? [] : [NSRange(location: 0, length: chapter.chapter.content.utf16.count)]
                if config.pageRanges != ranges { config.pageRanges = ranges }
                let key = "\(anchor.chapter):\(page)"
                if lastPageKey != key { lastPageKey = key; config.onPageChanged() }
            }
            let runway = view.bounds.height * 3
            if let last = parent.chapters.last, layout.collectionViewContentSize.height - view.bounds.maxY < runway,
               requestedAhead != last.id {
                requestedAhead = last.id
                parent.onNeedChapters(1)
            }
            if let first = parent.chapters.first, view.contentOffset.y < runway, requestedBehind != first.id {
                requestedBehind = first.id
                parent.onNeedChapters(-1)
            }
            if !view.isDragging, !view.isDecelerating, parent.chapters.count > 12 {
                let retainedRect = view.bounds.insetBy(dx: 0, dy: -view.bounds.height * 6)
                let visible = blocks.indices.filter { layout.frames[$0].intersects(retainedRect) }
                let indices = Set(visible.map { blocks[$0].chapter.chapter.id })
                let ordered = parent.chapters.map(\.id)
                if let lo = ordered.firstIndex(where: { indices.contains($0) }),
                   let hi = ordered.lastIndex(where: { indices.contains($0) }) {
                    let keep = Set(ordered[max(lo - 2, 0)...min(hi + 2, ordered.count - 1)])
                    if keep.count < ordered.count { parent.onRetainChapters(keep) }
                }
            }
            #if DEBUG
            view.accessibilityValue = "chapter=\(anchor.chapter) position=\(anchor.position) chapters=\(parent.chapters.count) decelInsertions=\(decelerationInsertions) continued=\(continuedDecelerations) interrupted=\(interruptedDecelerations)"
            #endif
        }

        private struct Anchor {
            let chapter: Int
            let position: Int
            // Progress is always a body offset, even when the viewport starts inside the title.
            let titleOffset: Int?
            let screenY: CGFloat
        }

        private func captureAnchor() -> Anchor? {
            guard let view, !blocks.isEmpty else { return nil }
            let scale = max(view.traitCollection.displayScale, 1)
            if let reflowAnchor, abs(view.contentOffset.y - reflowAnchor.offsetY) <= 1 / scale {
                return reflowAnchor.anchor
            }
            reflowAnchor = nil
            let layout = view.collectionViewLayout as! ReaderContinuousLayout
            // The reading position starts below the configured top padding.
            // Preserve that reference point when earlier chapters are inserted.
            let y = max(view.contentOffset.y + CGFloat(max(parent.configuration.paddingTop, 0)),
                        layout.frames.first?.minY ?? 0)
            guard let row = layout.row(at: (y * scale).rounded() / scale) else { return nil }
            let block = blocks[row], chapter = block.chapter
            let localY = max(y - layout.frames[row].minY, 0) + block.top
            let glyph = chapter.manager.glyphIndex(for: CGPoint(x: 0, y: localY + 0.5), in: chapter.container)
            let safeGlyph = min(glyph, max(chapter.manager.numberOfGlyphs - 1, 0))
            let character = chapter.manager.characterIndexForGlyph(at: safeGlyph)
            let lineY = chapter.manager.lineFragmentRect(forGlyphAt: safeGlyph, effectiveRange: nil).minY
            return Anchor(
                chapter: chapter.chapter.id,
                position: min(chapter.inline.sourceOffset(max(0, character - chapter.bodyStart)), chapter.chapter.content.utf16.count),
                titleOffset: character < chapter.bodyStart ? character : nil,
                screenY: layout.frames[row].minY + lineY - block.top - view.contentOffset.y
            )
        }

        private func offset(for anchor: Anchor, blocks: [ReaderScrollBlock], frames: [CGRect]) -> CGFloat? {
            guard let chapter = blocks.first(where: { $0.chapter.chapter.id == anchor.chapter })?.chapter else { return nil }
            let character: Int
            if let title = anchor.titleOffset, chapter.bodyStart > 0 {
                character = min(title, chapter.bodyStart - 1)
            } else {
                character = ReaderPositionResolver.renderedLocation(
                    position: chapter.inline.displayedOffset(anchor.position), prefixLength: chapter.bodyStart, renderedLength: chapter.storage.length
                )
            }
            let glyph = chapter.manager.glyphIndexForCharacter(at: character)
            guard let row = blocks.firstIndex(where: {
                $0.chapter.chapter.id == anchor.chapter && NSLocationInRange(glyph, $0.glyphRange)
            }) else { return nil }
            let lineY = chapter.manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            return frames[row].minY + lineY - blocks[row].top - anchor.screenY
        }

        private func seek(chapter: Int, position: Int, includeHeading: Bool) {
            guard let view else { return }
            let layout = view.collectionViewLayout as! ReaderContinuousLayout
            let top = includeHeading ? 0 : CGFloat(max(parent.configuration.paddingTop, 0))
            let anchor = Anchor(chapter: chapter, position: max(position, 0), titleOffset: includeHeading ? 0 : nil, screenY: top)
            guard let y = offset(for: anchor, blocks: blocks, frames: layout.frames) else { return }
            reflowAnchor = nil
            // The following chapter may still be loading. Give the requested line
            // room to reach the top until the actual content fills the viewport.
            view.contentInset.bottom = max(y + view.bounds.height - layout.collectionViewContentSize.height, 0)
            view.setContentOffset(CGPoint(x: 0, y: max(y, 0)), animated: false)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UIControl { return false }
                view = current.superview
            }
            return true
        }

        private func selectionFragments() -> [ReaderTextFragment] {
            guard !parent.configuration.holdsDisplayedPage, let view,
                  let layout = view.collectionViewLayout as? ReaderContinuousLayout,
                  let first = layout.row(at: view.bounds.minY), let last = layout.row(at: view.bounds.maxY) else { return [] }
            return (first...last).compactMap { row in
                guard blocks.indices.contains(row) else { return nil }
                let block = blocks[row], layoutFrame = layout.frames[row]
                let chapter = block.chapter
                guard chapter.chapter.error == nil, !chapter.chapter.content.isEmpty else { return nil }
                return ReaderTextFragment(chapterIndex: chapter.chapter.id, text: chapter.chapter.content,
                                          inline: chapter.inline, bodyStart: chapter.bodyStart,
                                          manager: chapter.manager, container: chapter.container,
                                          origin: CGPoint(x: chapter.left, y: layoutFrame.minY - block.top),
                                          frame: layoutFrame.intersection(view.bounds))
            }
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view, !view.isDragging, !view.isDecelerating else { return }
            let point = gesture.location(in: view)
            if let layout = view.collectionViewLayout as? ReaderContinuousLayout, let row = layout.row(at: point.y),
               blocks.indices.contains(row) {
                let block = blocks[row]
                if block.chapter.chapter.error != nil {
                    if !selectionController.dismiss() { parent.configuration.onTapAction(0) }
                    return
                }
                let local = CGPoint(x: point.x - block.chapter.left, y: point.y - layout.frames[row].minY + block.top)
                if parent.configuration.media.activate(at: local, manager: block.chapter.manager, container: block.chapter.container) { return }
            }
            if selectionController.tapped(at: point) { return }
            let action = ReaderTapZone.action(at: point, in: view.bounds, clickActions: parent.configuration.clickActions)
            if action != 1, action != 2, action != -1 { parent.configuration.onTapAction(action) }
        }

        @objc private func step(_ link: CADisplayLink) {
            defer { lastTimestamp = link.timestamp }
            guard !parent.configuration.holdsDisplayedPage, !selectionController.isActive,
                  let view, lastTimestamp > 0, parent.configuration.isAutoReading,
                  !parent.configuration.isAutoReadPaused, !view.isDragging, !view.isDecelerating else { return }
            let elapsed = min(link.timestamp - lastTimestamp, 0.1)
            let maximum = max(view.contentSize.height - view.bounds.height, 0)
            let next = min(view.contentOffset.y + view.bounds.height / CGFloat(max(parent.configuration.secondsPerScreen, 1)) * elapsed, maximum)
            if next > view.contentOffset.y { view.setContentOffset(CGPoint(x: 0, y: next), animated: false) }
            if next >= maximum - 0.5, !reachedEnd {
                reachedEnd = true
                parent.configuration.onReachedEnd(parent.configuration.readerPosition)
            }
        }
    }
}

@MainActor
final class ReaderScrollCollectionView: UICollectionView {
    var viewportChanged: (() -> Void)?
    private var viewportSize = CGSize.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        if viewportSize != bounds.size {
            viewportSize = bounds.size
            viewportChanged?()
        }
    }


}

@MainActor
final class ReaderContinuousLayout: UICollectionViewLayout {
    private(set) var frames: [CGRect] = []
    private var size = CGSize.zero
    override var collectionViewContentSize: CGSize { size }

    static func geometry(blocks: [ReaderScrollBlock], width: CGFloat, top: CGFloat, bottom: CGFloat, viewportHeight: CGFloat, scale: CGFloat) -> (frames: [CGRect], size: CGSize) {
        let scale = max(scale, 1)
        // Keep insertion offsets in whole physical pixels. UIKit rounds scroll
        // offsets, so fractional chapter heights otherwise accumulate drift.
        var pixels = (top * scale).rounded()
        let frames = blocks.map { block -> CGRect in
            let height = ceil(block.height * scale)
            let frame = CGRect(x: 0, y: pixels / scale, width: width, height: height / scale)
            pixels += height
            return frame
        }
        let finalChapter = blocks.last?.chapter.chapter.id
        let finalStart = blocks.indices.first(where: { blocks[$0].chapter.chapter.id == finalChapter })
            .map { frames[$0].minY } ?? top
        return (frames, CGSize(width: width, height: max(pixels / scale, finalStart + viewportHeight) + bottom))
    }

    func install(frames: [CGRect], size: CGSize, correction: CGFloat) {
        let context = UICollectionViewLayoutInvalidationContext()
        context.contentOffsetAdjustment = CGPoint(x: 0, y: correction)
        context.contentSizeAdjustment = CGSize(width: size.width - self.size.width, height: size.height - self.size.height)
        self.frames = frames
        self.size = size
        invalidateLayout(with: context)
    }

    func row(at y: CGFloat) -> Int? {
        guard !frames.isEmpty else { return nil }
        var low = 0, high = frames.count
        while low < high {
            let middle = (low + high) / 2
            if frames[middle].minY <= y { low = middle + 1 } else { high = middle }
        }
        return max(low - 1, 0)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let start = row(at: rect.minY) else { return [] }
        var result: [UICollectionViewLayoutAttributes] = []
        for row in start..<frames.count {
            if frames[row].minY > rect.maxY { break }
            if let attributes = layoutAttributesForItem(at: IndexPath(item: row, section: 0)) { result.append(attributes) }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        // During batch insertion UIKit can still query the previous item count
        // after the geometry for the incoming chapter has been installed.
        guard indexPath.section == 0, frames.indices.contains(indexPath.item),
              let collectionView, collectionView.numberOfSections > 0,
              indexPath.item < collectionView.numberOfItems(inSection: 0) else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = frames[indexPath.item]
        return attributes
    }
}

@MainActor
struct ReaderScrollBlock {
    struct ID: Hashable { let chapter: Int; let firstGlyph: Int }
    let chapter: ReaderScrollChapterLayout
    let glyphRange: NSRange
    let top: CGFloat
    let height: CGFloat
    var endsWithComments: Bool {
        chapter.chapter.hasComments && NSMaxRange(glyphRange) == chapter.manager.numberOfGlyphs
    }
    var id: ID { .init(chapter: chapter.chapter.id, firstGlyph: glyphRange.location) }
}

@MainActor
final class ReaderScrollChapterLayout {
    let chapter: ReaderScrollChapter
    let storage: NSTextStorage
    let manager = NSLayoutManager()
    let container: NSTextContainer
    let inline: ChapterInlineMedia
    let bodyStart: Int
    let left: CGFloat
    static let commentsHeight: CGFloat = 44
    private let headingSpacingDelegate = ReaderHeadingTopSpacingDelegate()
    private var appliedSpokenState: ReaderAppliedSpokenState?
    private var fragments: [(range: NSRange, top: CGFloat, height: CGFloat)] = []
    var blocks: [ReaderScrollBlock] {
        fragments.map { .init(chapter: self, glyphRange: $0.range, top: $0.top, height: $0.height) }
    }

    init(chapter: ReaderScrollChapter, configuration: ReaderTextView, width: CGFloat) {
        self.chapter = chapter
        let typography = ReaderTypography(configuration: configuration)
        left = CGFloat(configuration.paddingLeft) + 4
        let textWidth = max(width - left - CGFloat(configuration.paddingRight) - 4, 1)
        container = NSTextContainer(size: CGSize(width: textWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let attributed = NSMutableAttributedString(string: "")
        let hasHeading = configuration.titleMode != 2 && !chapter.title.isEmpty
        if hasHeading {
            attributed.append(NSAttributedString(string: chapter.title + "\n", attributes: typography.headingAttributes))
        }
        bodyStart = attributed.length
        let body = chapter.error.map { "本章加载失败\n\n\($0)\n\n轻点打开阅读菜单。\n" } ?? (chapter.content.isEmpty ? "本章暂无正文\n" : chapter.content)
        inline = configuration.media.document(body, chapter: chapter.id)
        attributed.append(configuration.media.render(body, inline: inline, attributes: typography.bodyAttributes,
                                                      width: textWidth, chapter: chapter.id))
        if chapter.error == nil, !chapter.content.isEmpty {
            configuration.applyHighlights(to: attributed, chapter: chapter.id, text: body, bodyStart: bodyStart, inline: inline)
            appliedSpokenState = configuration.applySpokenHighlight(
                to: attributed, chapter: chapter.id, text: body, bodyStart: bodyStart, inline: inline
            )
        }
        headingSpacingDelegate.topSpacing = hasHeading ? typography.titleTopSpacing : 0
        manager.delegate = headingSpacingDelegate
        storage = NSTextStorage(attributedString: attributed)
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)
        var startGlyph = 0
        var top: CGFloat = 0
        let count = manager.numberOfGlyphs
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: count)) { rect, _, _, range, _ in
            if rect.minY - top >= 1000, range.location > startGlyph {
                self.fragments.append((NSRange(location: startGlyph, length: range.location - startGlyph),
                                       top, rect.minY - top))
                startGlyph = range.location
                top = rect.minY
            }
        }
        let bottom = manager.usedRect(for: container).maxY + CGFloat(configuration.fontSize * 1.4)
            + (chapter.hasComments ? Self.commentsHeight : 0)
        fragments.append((NSRange(location: startGlyph, length: count - startGlyph), top, max(bottom - top, 1)))
    }

    func updateSpokenHighlight(configuration: ReaderTextView) -> Bool {
        guard chapter.error == nil, !chapter.content.isEmpty else { return false }
        let nextState = configuration.resolvedSpokenState(
            chapter: chapter.id,
            text: chapter.content,
            bodyStart: bodyStart,
            renderedLimit: storage.length,
            inline: inline
        )
        guard nextState != appliedSpokenState else { return false }
        storage.beginEditing()
        if let previous = appliedSpokenState {
            configuration.restoreBaseAttributesAfterSpoken(
                in: storage,
                previous: previous,
                chapter: chapter.id,
                text: chapter.content,
                bodyStart: bodyStart,
                inline: inline
            )
        }
        if let nextState {
            configuration.applySpokenAttributes(to: storage, state: nextState)
        }
        storage.endEditing()
        appliedSpokenState = nextState
        return true
    }
}

@MainActor
private final class ReaderScrollCell: UICollectionViewCell {
    fileprivate let canvas = ReaderScrollCanvas()
    private let comments = UIButton(type: .system)
    private var onOpenComments: ((Int) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        contentView.addSubview(canvas)
        var config = UIButton.Configuration.plain()
        config.title = "本章评论"
        config.image = UIImage(systemName: "text.bubble")
        config.imagePadding = 6
        comments.configuration = config
        comments.accessibilityIdentifier = "reader.chapterEndComments"
        comments.addTarget(self, action: #selector(openComments), for: .touchUpInside)
        contentView.addSubview(comments)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(_ block: ReaderScrollBlock, tint: UIColor, backgroundColor: UIColor, onOpenComments: @escaping (Int) -> Void) {
        let isOpaque = backgroundColor != .clear
        if self.backgroundColor != backgroundColor {
            self.backgroundColor = backgroundColor
            self.isOpaque = isOpaque
            contentView.backgroundColor = backgroundColor
            contentView.isOpaque = isOpaque
        }
        canvas.update(block: block, backgroundColor: backgroundColor)
        self.onOpenComments = onOpenComments
        let shouldHideComments = !block.endsWithComments
        let commentsChanged = comments.isHidden != shouldHideComments
        comments.isHidden = shouldHideComments
        comments.accessibilityValue = block.chapter.chapter.title
        comments.tintColor = tint
        if commentsChanged { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = comments.isHidden ? 0 : ReaderScrollChapterLayout.commentsHeight
        let (buttonRect, textRect) = contentView.bounds.divided(atDistance: height, from: .maxYEdge)
        comments.frame = buttonRect
        canvas.frame = textRect
    }

    @objc private func openComments() {
        if let block = canvas.block, block.endsWithComments { onOpenComments?(block.chapter.chapter.id) }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        canvas.block = nil
        onOpenComments = nil
        comments.isHidden = true
    }
}

@MainActor
private final class ReaderScrollCanvas: UIView {
    var block: ReaderScrollBlock? {
        didSet {
            guard !Self.blocksMatch(oldValue, block) else { return }
            if let block {
                let range = block.chapter.manager.characterRange(forGlyphRange: block.glyphRange, actualGlyphRange: nil)
                accessibilityLabel = block.chapter.storage.attributedSubstring(from: range).string
            } else { accessibilityLabel = nil }
            setNeedsDisplay()
        }
    }

    func update(block newBlock: ReaderScrollBlock, backgroundColor newBackground: UIColor) {
        let backgroundChanged = backgroundColor != newBackground
        if backgroundChanged {
            backgroundColor = newBackground
            isOpaque = newBackground != .clear
        }
        let blockChanged = !Self.blocksMatch(block, newBlock)
        if blockChanged {
            block = newBlock
        } else if backgroundChanged {
            setNeedsDisplay()
        }
    }

    private static func blocksMatch(_ lhs: ReaderScrollBlock?, _ rhs: ReaderScrollBlock?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (l?, r?):
            return l.chapter === r.chapter && l.glyphRange == r.glyphRange && l.top == r.top && l.height == r.height
        default: return false
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        contentMode = .redraw
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ rect: CGRect) {
        guard let block else { return }
        let origin = CGPoint(x: block.chapter.left, y: -block.top)
        block.chapter.manager.drawBackground(forGlyphRange: block.glyphRange, at: origin)
        block.chapter.manager.drawGlyphs(forGlyphRange: block.glyphRange, at: origin)
    }
}

@MainActor
struct ReaderTypography {
    static let defaultTitleBottomSpacing = 16.0
    private static var lastStyle: (key: String, value: Self)?
    let bodyAttributes: [NSAttributedString.Key: Any]
    let headingAttributes: [NSAttributedString.Key: Any]
    let titleTopSpacing: CGFloat

    init(configuration c: ReaderTextView) {
        let key = c.scrollTypographyKey
        if let cached = Self.lastStyle, cached.key == key {
            self = cached.value
            return
        }
        titleTopSpacing = CGFloat(max(0, c.titleTopSpacing))
        let weight: UIFont.Weight = switch c.fontWeight { case 1: .bold; case 2: .light; default: .regular }
        let font = ReaderFontStore.font(at: c.fontPath, size: CGFloat(c.fontSize), weight: c.fontWeight)
            ?? (c.fontWeight == 0 ? (UIFont(name: "STSongti-SC-Regular", size: CGFloat(c.fontSize))
                ?? UIFont.systemFont(ofSize: CGFloat(c.fontSize))) : UIFont.systemFont(ofSize: CGFloat(c.fontSize), weight: weight))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CGFloat(c.lineSpacing)
        paragraph.paragraphSpacing = CGFloat(c.paragraphSpacing)
        paragraph.firstLineHeadIndent = (c.paragraphIndent as NSString).size(withAttributes: [
            .font: font, .kern: CGFloat(c.letterSpacing * c.fontSize)
        ]).width
        paragraph.alignment = c.fullJustify ? .justified : .natural
        var body: [NSAttributedString.Key: Any] = [
            .font: font, .kern: CGFloat(c.letterSpacing * c.fontSize),
            .foregroundColor: c.foregroundColor, .paragraphStyle: paragraph
        ]
        if c.underlineMode != 0 {
            var underline = NSUnderlineStyle.single
            if c.underlineMode == 2 { underline.insert(.patternDash) }
            body[.underlineStyle] = underline.rawValue
            body[.underlineColor] = c.foregroundColor
        }
        bodyAttributes = body
        let headingFont = ReaderFontStore.font(at: c.fontPath, size: CGFloat(max(5, c.fontSize + c.titleSize)), weight: c.fontWeight)
            ?? UIFont.systemFont(ofSize: CGFloat(max(5, c.fontSize + c.titleSize)), weight: weight)
        let heading = NSMutableParagraphStyle()
        heading.alignment = c.titleMode == 1 ? .center : .left
        heading.paragraphSpacingBefore = CGFloat(c.titleTopSpacing)
        heading.paragraphSpacing = CGFloat(c.titleBottomSpacing)
        headingAttributes = [.font: headingFont, .foregroundColor: c.foregroundColor, .paragraphStyle: heading]
        Self.lastStyle = (key, self)
    }
}

/// TextKit 1 ignores `NSParagraphStyle.paragraphSpacingBefore` on paragraph 0
/// of an `NSTextStorage`. Expand the opening heading line fragment's height and
/// baseline offset — matching how `NSATSTypesetter` applies
/// `paragraphSpacingBefore` to subsequent paragraphs — so UTF-16 offsets and
/// contiguous line-fragment geometry stay exact.
final class ReaderHeadingTopSpacingDelegate: NSObject, NSLayoutManagerDelegate {
    var topSpacing: CGFloat = 0

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<CGRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<CGRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard topSpacing > 0, glyphRange.location == 0 else { return false }
        lineFragmentRect.pointee.size.height += topSpacing
        lineFragmentUsedRect.pointee.size.height += topSpacing
        baselineOffset.pointee += topSpacing
        return true
    }
}

extension ReaderTextView {
    var scrollTypographyKey: String {
        "\(fontSize)|\(fontPath)|\(fontRevision)|\(letterSpacing)|\(lineSpacing)|\(paragraphSpacing)|\(paragraphIndent)|\(paddingLeft)|\(paddingRight)|\(paddingTop)|\(paddingBottom)|\(fontWeight)|\(titleMode)|\(titleSize)|\(titleTopSpacing)|\(titleBottomSpacing)|\(underlineMode)|\(fullJustify)|\(foregroundColor.hash)"
    }
}
