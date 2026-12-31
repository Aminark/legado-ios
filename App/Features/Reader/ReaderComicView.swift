import SwiftUI
import UIKit
import ImageIO

/// Both layouts save UTF-16 positions in the chapter, independent of visual page order.
struct ReaderComicView: UIViewRepresentable {
    let blocks: [ChapterContentBlock]
    let source: BookSource
    let book: Book
    let chapter: BookChapter
    let background: UIColor
    let foreground: UIColor
    let fontSize: CGFloat
    let requestedPosition: Int
    let jumpPosition: Int?
    let onPosition: (Int, Int, Int) -> Void
    let onTap: () -> Void
    var mode: ComicReadingMode = .vertical
    var hardwareInput: ReaderPageInput?
    var autoPaging = false
    var secondsPerScreen: Double = 8
    var onToggleAutoPaging: () -> Void = {}
    var onPauseAutoPaging: () -> Void = {}
    var onChapter: (Int) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComicViewport {
        let viewport = ComicViewport()
        let coordinator = context.coordinator
        viewport.onResize = { [weak coordinator] content, bounds in coordinator?.resize(content, to: bounds) }
        let single = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped(_:)))
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.55
        for gesture in [single, double, hold] {
            gesture.delegate = coordinator
            viewport.addGestureRecognizer(gesture)
        }
        return viewport
    }

    func updateUIView(_ view: ComicViewport, context: Context) {
        context.coordinator.update(self, in: view)
    }

    static func dismantleUIView(_ view: ComicViewport, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate,
                             UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        private var owner: ReaderComicView
        private weak var table: UITableView?
        private weak var tableZoom: ComicZoomView?
        private weak var pager: UICollectionView?
        private var imageRows: [Int] = []
        private var pageByRow: [Int] = []
        private var ratios: [Int: CGFloat] = [:]
        private var restorePosition: Int?
        private var lastJump: Int?
        private struct Progress: Equatable {
            let position: Int
            let page: Int
            let count: Int
        }
        private var lastPublished: Progress?
        private var dragStart: CGFloat?
        private var displayLink: CADisplayLink?
        private var timestamp: CFTimeInterval = 0
        private var elapsed: TimeInterval = 0
        private var remainder: CGFloat = 0
        private let images = NSCache<NSString, UIImage>()

        init(_ owner: ReaderComicView) {
            self.owner = owner
            super.init()
            images.totalCostLimit = 48 * 1024 * 1024
        }

        func update(_ next: ReaderComicView, in viewport: ComicViewport) {
            let chapterChanged = owner.chapter.id != next.chapter.id || owner.chapter.index != next.chapter.index
            let changed = chapterChanged || owner.blocks != next.blocks || viewport.content == nil
            let layoutChanged = owner.mode != next.mode || viewport.content == nil
            let styleChanged = owner.fontSize != next.fontSize || owner.foreground != next.foreground ||
                owner.background != next.background
            let newJump = (chapterChanged || next.jumpPosition != lastJump) && next.jumpPosition != nil
            let reload = changed || layoutChanged || styleChanged
            owner = next
            if changed {
                imageRows = []
                pageByRow = next.blocks.indices.map { row in
                    if case .image = next.blocks[row].content { imageRows.append(row) }
                    return max(1, imageRows.count)
                }
                ratios = [:]
                if chapterChanged { lastPublished = nil }
            }
            if reload || newJump {
                restorePosition = newJump ? next.jumpPosition : lastPublished?.position ?? next.requestedPosition
                dragStart = nil
                resetClock()
                currentZoom?.reset()
            }
            lastJump = next.jumpPosition
            if layoutChanged { install(in: viewport) }
            if reload {
                table?.backgroundColor = next.background
                pager?.backgroundColor = next.background
                table?.reloadData()
                pager?.reloadData()
            }
            if reload || newJump {
                DispatchQueue.main.async { [weak self] in self?.restore() }
            }
            next.hardwareInput?.turn = { [weak self] direction in
                self?.pause()
                self?.turn(direction)
            }
            if next.autoPaging, displayLink == nil {
                currentZoom?.reset()
                let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                link.preferHighFrameRate()
                link.add(to: .main, forMode: .common)
                displayLink = link
            } else if !next.autoPaging {
                stopClock()
            }
        }

        private func install(in viewport: ComicViewport) {
            table = nil
            tableZoom = nil
            pager = nil
            if owner.mode == .vertical {
                let list = UITableView(frame: .zero, style: .plain)
                list.separatorStyle = .none
                list.register(ComicRowCell.self, forCellReuseIdentifier: "comic")
                list.estimatedRowHeight = 0
                list.isPrefetchingEnabled = false
                list.dataSource = self
                list.delegate = self
                let zoom = ComicZoomView(content: list)
                configure(zoom, pairedWith: list)
                table = list
                tableZoom = zoom
                viewport.content = zoom
            } else {
                let layout = UICollectionViewFlowLayout()
                layout.scrollDirection = .horizontal
                layout.minimumLineSpacing = 0
                layout.minimumInteritemSpacing = 0
                let pages = UICollectionView(frame: .zero, collectionViewLayout: layout)
                pages.semanticContentAttribute = .forceLeftToRight
                pages.isPagingEnabled = true
                pages.alwaysBounceHorizontal = true
                pages.showsHorizontalScrollIndicator = false
                pages.isPrefetchingEnabled = false
                pages.register(ComicPageCell.self, forCellWithReuseIdentifier: "comic")
                pages.delegate = self
                pages.dataSource = self
                pager = pages
                viewport.content = pages
            }
            let scroll: UIScrollView? = table ?? pager
            scroll?.accessibilityIdentifier = "reader.comic"
            scroll?.contentInsetAdjustmentBehavior = .never
        }

        func stop() {
            stopClock()
            table?.delegate = nil
            table?.dataSource = nil
            pager?.delegate = nil
            pager?.dataSource = nil
        }

        private var currentZoom: ComicZoomView? {
            if let tableZoom { return tableZoom }
            guard let pager, let item = currentItem else { return nil }
            return (pager.cellForItem(at: IndexPath(item: item, section: 0)) as? ComicPageCell)?.zoom
        }

        private func configure(_ zoom: ComicZoomView, pairedWith scroll: UIScrollView) {
            zoom.pairedScroll = scroll
            zoom.onZoom = { [weak self] in self?.pause() }
        }

        @objc func tapped(_ tap: UITapGestureRecognizer) {
            guard let view = tap.view, view.bounds.width > 0 else { return }
            let x = tap.location(in: view).x / view.bounds.width
            if pager != nil, x < 1 / 3 || x > 2 / 3 {
                turn(owner.mode.horizontalStep(forVisualDirection: x < 0.5 ? -1 : 1))
            } else {
                owner.onTap()
            }
        }

        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard let zoom = currentZoom else { return }
            pause()
            zoom.toggle(at: tap.location(in: zoom))
        }

        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            owner.onToggleAutoPaging()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UIControl { return false }
                view = current.superview
            }
            return true
        }

        // MARK: - Reusable strip rows and horizontal pages

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { owner.blocks.count }

        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            switch owner.blocks[indexPath.row].content {
            case .image:
                return max(100, tableView.bounds.width * (ratios[indexPath.row] ?? 1.4))
            case .text(let text):
                let rect = (text as NSString).boundingRect(with: CGSize(width: max(1, tableView.bounds.width - 32), height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: UIFont.systemFont(ofSize: owner.fontSize)], context: nil)
                return ceil(rect.height) + 24
            }
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "comic", for: indexPath) as! ComicRowCell
            cell.backgroundColor = owner.background
            configure(cell.artwork, row: indexPath.row)
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            imageRows.count
        }

        /// Reversing the indices is its own inverse. The chapter and saved image numbers stay in source order.
        private func mappedIndex(_ index: Int) -> Int {
            owner.mode == .rightToLeft ? imageRows.count - 1 - index : index
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "comic", for: indexPath) as! ComicPageCell
            configure(cell.zoom, pairedWith: collectionView)
            let index = mappedIndex(indexPath.item)
            let row = imageRows[index]
            configure(cell.artwork, row: row)
            // Include any prose between pictures without introducing phantom image pages.
            let start = index == 0 ? 0 : row
            let end = index + 1 < imageRows.count ? imageRows[index + 1] : owner.blocks.count
            if end - start > 1 {
                cell.artwork.setNotes(owner.blocks[start..<end].compactMap {
                    if case .text(let text) = $0.content { return text }
                    return nil
                }.joined(separator: "\n"))
            }
            return cell
        }

        private func configure(_ artwork: ComicArtwork, row: Int) {
            artwork.reset()
            artwork.caption.textColor = owner.foreground
            artwork.caption.font = .systemFont(ofSize: owner.fontSize)
            switch owner.blocks[row].content {
            case .text(let text): artwork.caption.text = text
            case .image(let address):
                let page = pageByRow[row]
                artwork.picture.accessibilityLabel = "漫画第\(page)张"
                artwork.picture.accessibilityIdentifier = "reader.comic.image.\(page)"
                artwork.retryIdentifier = "reader.comic.retry.\(page)"
                artwork.onRetry = { [weak self, weak artwork] in
                    guard let self, let artwork else { return }
                    self.load(address, row: row, artwork: artwork)
                }
                artwork.onRetry?()
            }
        }

        private func load(_ address: String, row: Int, artwork: ComicArtwork) {
            artwork.task?.cancel()
            artwork.setRetryVisible(false)
            artwork.caption.text = nil
            let source = owner.source, book = owner.book, chapter = owner.chapter
            let key = "\(source.id)|\(chapter.url)|\(address)" as NSString
            if let image = images.object(forKey: key) {
                artwork.show(image)
                updateSize(image, row: row)
                return
            }
            artwork.spinner.startAnimating()
            artwork.task = Task { [weak self, weak artwork] in
                do {
                    let data = try await ChapterImageLoader().load(address, source: source, book: book, chapter: chapter)
                    let image = try await Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                              let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                                kCGImageSourceCreateThumbnailFromImageAlways: true,
                                kCGImageSourceCreateThumbnailWithTransform: true,
                                kCGImageSourceThumbnailMaxPixelSize: 4096,
                                kCGImageSourceShouldCacheImmediately: true
                              ] as CFDictionary) else { throw ChapterImageError.emptyImage }
                        return UIImage(cgImage: decoded)
                    }.value
                    try Task.checkCancellation()
                    guard let self, let artwork, self.owner.chapter.id == chapter.id else { return }
                    self.images.setObject(image, forKey: key, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
                    artwork.show(image)
                    self.updateSize(image, row: row)
                } catch {
                    guard !Task.isCancelled, let artwork else { return }
                    artwork.spinner.stopAnimating()
                    artwork.caption.text = "图片加载失败\n\(error.localizedDescription)"
                    artwork.setRetryVisible(true)
                }
            }
        }

        private func updateSize(_ image: UIImage, row: Int) {
            let ratio = image.size.height / max(image.size.width, 1)
            guard (ratios[row] ?? 1.4) != ratio else { return }
            ratios[row] = ratio
            // Do not update table geometry from cellForRowAt.
            guard let table else { return }
            DispatchQueue.main.async { [weak self, weak table] in
                guard let self, let table, table === self.table else { return }
                let anchor = table.indexPathsForVisibleRows?.first
                let offset = anchor.map { table.contentOffset.y - table.rectForRow(at: $0).minY } ?? 0
                UIView.performWithoutAnimation {
                    table.beginUpdates()
                    table.endUpdates()
                    if let anchor, anchor.row < self.owner.blocks.count, self.restorePosition == nil {
                        table.contentOffset.y = max(0, min(table.rectForRow(at: anchor).minY + offset,
                            max(0, table.contentSize.height - table.bounds.height)))
                    }
                }
                self.restore()
                self.publishPosition()
            }
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            (cell as? ComicRowCell)?.artwork.resumeIfCancelled()
        }

        func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            (cell as? ComicRowCell)?.artwork.task?.cancel()
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            (cell as? ComicPageCell)?.artwork.resumeIfCancelled()
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
            (cell as? ComicPageCell)?.artwork.task?.cancel()
        }

        // MARK: - Position and navigation

        func resize(_ content: UIView, to bounds: CGRect) {
            // Capture the anchor before changing the scroll view's width or laying out any pages.
            restorePosition = restorePosition ?? lastPublished?.position ?? owner.requestedPosition
            if let pager, let layout = pager.collectionViewLayout as? UICollectionViewFlowLayout {
                layout.itemSize = bounds.size
                layout.invalidateLayout()
            }
            content.frame = bounds
            content.layoutIfNeeded()
            table?.reloadData()
            restore()
        }

        private var currentItem: Int? {
            guard let pager, pager.bounds.width > 0, !imageRows.isEmpty else { return nil }
            let item = Int((pager.contentOffset.x / pager.bounds.width).rounded())
            return min(max(0, item), imageRows.count - 1)
        }

        private func restore() {
            guard let position = restorePosition, !imageRows.isEmpty else { return }
            let row = owner.blocks.lastIndex(where: { $0.range.location <= position }) ?? 0
            if let table, table.bounds.width > 0, table.bounds.height > 0 {
                table.layoutIfNeeded()
                let range = owner.blocks[row].range
                let fraction = min(max(CGFloat(position - range.location) / CGFloat(max(range.length, 1)), 0), 0.999)
                let rect = table.rectForRow(at: IndexPath(row: row, section: 0))
                table.setContentOffset(CGPoint(x: 0, y: min(rect.minY + rect.height * fraction,
                    max(0, table.contentSize.height - table.bounds.height))), animated: false)
                // Keep the anchor while decoded images replace their estimated heights.
            } else if let pager, pager.bounds.width > 0, pager.bounds.height > 0 {
                pager.layoutIfNeeded()
                let item = mappedIndex(pageByRow[row] - 1)
                pager.setContentOffset(CGPoint(x: CGFloat(item) * pager.bounds.width, y: 0), animated: false)
                restorePosition = nil
            } else { return }
            publishPosition()
        }

        private func publishPosition() {
            let position: Int
            let page: Int
            if table != nil, let restorePosition, !owner.blocks.isEmpty {
                // A short last image cannot be aligned with the top of the viewport.
                let row = owner.blocks.lastIndex(where: { $0.range.location <= restorePosition }) ?? 0
                let range = owner.blocks[row].range
                position = max(range.location, min(restorePosition, NSMaxRange(range) - 1))
                page = pageByRow[row]
            } else if let table, let row = table.indexPathForRow(at: CGPoint(x: 1, y: max(0, table.contentOffset.y) + 1))?.row,
               owner.blocks.indices.contains(row) {
                let rect = table.rectForRow(at: IndexPath(row: row, section: 0))
                let range = owner.blocks[row].range
                let fraction = min(max((table.contentOffset.y - rect.minY) / max(rect.height, 1), 0), 0.999)
                let atBottom = table.contentOffset.y > 0 && table.contentOffset.y + table.bounds.height >= table.contentSize.height - 0.5
                if atBottom, let last = imageRows.last, row < last {
                    position = owner.blocks[last].range.location
                    page = imageRows.count
                } else {
                    position = range.location + Int(CGFloat(range.length) * fraction)
                    page = pageByRow[row]
                }
            } else if let item = currentItem {
                let index = mappedIndex(item)
                position = owner.blocks[imageRows[index]].range.location
                page = index + 1
            } else { return }
            let values = Progress(position: position, page: page, count: imageRows.count)
            guard lastPublished != values else { return }
            lastPublished = values
            let chapter = owner.chapter.id
            DispatchQueue.main.async { [weak self] in
                guard let self, self.owner.chapter.id == chapter, self.lastPublished == values else { return }
                self.owner.onPosition(position, page, values.count)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if restorePosition == nil { publishPosition() }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            restorePosition = nil
            if scrollView === pager { dragStart = scrollView.contentOffset.x }
            pause()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            guard scrollView === pager, let start = dragStart else { return }
            dragStart = nil
            let x = scrollView.contentOffset.x
            let end = max(0, scrollView.contentSize.width - scrollView.bounds.width)
            // Only a new swipe starting on a boundary may leave this chapter.
            if (start <= 1 && x < -24) || (start >= end - 1 && x > end + 24) {
                owner.onChapter(owner.mode.horizontalStep(forSwipeDirection: x < 0 ? 1 : -1))
            }
        }

        private func turn(_ direction: Int) {
            guard direction == -1 || direction == 1 else { return }
            currentZoom?.reset()
            resetClock()
            restorePosition = nil
            if let table, table.bounds.height > 0 {
                let bottom = max(0, table.contentSize.height - table.bounds.height)
                let y = table.contentOffset.y
                if direction > 0 ? y >= bottom - 0.5 : y <= 0.5 {
                    owner.onChapter(direction)
                } else {
                    let target = min(max(0, y + CGFloat(direction) * table.bounds.height), bottom)
                    table.setContentOffset(CGPoint(x: 0, y: target), animated: true)
                }
            } else if let pager, let item = currentItem {
                let next = mappedIndex(item) + direction
                guard imageRows.indices.contains(next) else { owner.onChapter(direction); return }
                let x = CGFloat(mappedIndex(next)) * pager.bounds.width
                pager.setContentOffset(CGPoint(x: x, y: 0), animated: true)
            }
        }

        // MARK: - Automatic paging

        private func resetClock() {
            timestamp = 0
            elapsed = 0
            remainder = 0
        }

        private func stopClock() {
            displayLink?.invalidate()
            displayLink = nil
            resetClock()
        }

        private func pause() {
            guard owner.autoPaging, displayLink != nil else { return }
            stopClock()
            owner.onPauseAutoPaging()
        }

        @objc private func tick(_ link: CADisplayLink) {
            let delta = timestamp == 0 ? 0 : min(0.1, link.timestamp - timestamp)
            timestamp = link.timestamp
            guard delta > 0 else { return }
            let seconds = max(1, owner.secondsPerScreen)
            if let table, table.bounds.height > 0, table.window != nil {
                let visible = table.visibleCells.compactMap { ($0 as? ComicRowCell)?.artwork }
                guard !visible.isEmpty, !visible.contains(where: { $0.spinner.isAnimating }) else { return }
                if visible.contains(where: { !$0.retry.isHidden }) { pause(); return }
                elapsed += delta
                let bottom = max(0, table.contentSize.height - table.bounds.height)
                if table.contentOffset.y >= bottom - 0.5 {
                    if elapsed >= seconds { turn(1) }
                    return
                }
                restorePosition = nil
                // Carry fractional points across frames even on a pixel-aligned scroll view.
                let target = min(bottom, table.contentOffset.y + table.bounds.height * delta / seconds + remainder)
                table.contentOffset.y = target
                remainder = target - table.contentOffset.y
            } else if let pager, pager.window != nil, let item = currentItem,
                      let cell = pager.cellForItem(at: IndexPath(item: item, section: 0)) as? ComicPageCell {
                guard !cell.artwork.spinner.isAnimating else { return }
                if !cell.artwork.retry.isHidden { pause(); return }
                elapsed += delta
                if elapsed >= seconds { turn(1) }
            }
        }
    }
}

final class ComicViewport: UIView {
    var onResize: ((UIView, CGRect) -> Void)?
    var content: UIView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content { addSubview(content) }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let content, content.frame != bounds, bounds.width > 0, bounds.height > 0 else { return }
        onResize?(content, bounds)
    }
}

/// At 1× the table or collection owns all one-finger pans. Once zoomed, the
/// viewport takes over both axes until a pinch or double tap restores 1×.
private final class ComicZoomView: UIScrollView, UIScrollViewDelegate {
    private let canvas = UIView()
    weak var pairedScroll: UIScrollView?
    var onZoom: (() -> Void)?

    init(content: UIView) {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 3
        bouncesZoom = false
        bounces = false
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        panGestureRecognizer.isEnabled = false
        addSubview(canvas)
        canvas.addSubview(content)
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard canvas.bounds.size != bounds.size else { return }
        reset()
        canvas.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
    }

    func reset() {
        guard zoomScale != 1 else { return }
        setZoomScale(1, animated: false)
    }

    func toggle(at point: CGPoint) {
        if zoomScale > 1 {
            setZoomScale(1, animated: true)
        } else {
            let size = CGSize(width: bounds.width / 2, height: bounds.height / 2)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let zoomed = zoomScale > 1
        if zoomed { onZoom?() }
        if panGestureRecognizer.isEnabled != zoomed { panGestureRecognizer.isEnabled = zoomed }
        if pairedScroll?.isScrollEnabled == zoomed { pairedScroll?.isScrollEnabled = !zoomed }
    }
}

private final class ComicRowCell: UITableViewCell {
    let artwork = ComicArtwork()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = false
        artwork.rowCell = self
        contentView.addSubview(artwork)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        artwork.frame = contentView.bounds
    }
}

private final class ComicPageCell: UICollectionViewCell {
    let artwork = ComicArtwork()
    lazy var zoom = ComicZoomView(content: artwork)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(zoom)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        zoom.frame = contentView.bounds
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        zoom.reset()
    }
}

private final class ComicArtwork: UIView {
    weak var rowCell: UITableViewCell?
    let picture = UIImageView()
    let caption = UILabel()
    let spinner = UIActivityIndicatorView(style: .medium)
    let retry = UIButton(type: .system)
    var task: Task<Void, Never>?
    var onRetry: (() -> Void)?
    var retryIdentifier: String?
    private var notes: UITextView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        picture.contentMode = .scaleAspectFit
        picture.isAccessibilityElement = true
        caption.numberOfLines = 0
        caption.textAlignment = .center
        retry.setTitle("重试图片", for: .normal)
        retry.addTarget(self, action: #selector(retryImage), for: .touchUpInside)
        for view in [picture, caption, spinner, retry] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let noteHeight = min(bounds.height / 4, notes?.sizeThatFits(bounds.size).height ?? 0)
        notes?.frame = CGRect(x: 0, y: bounds.height - noteHeight, width: bounds.width, height: noteHeight)
        let area = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - noteHeight)
        picture.frame = area
        caption.frame = area.insetBy(dx: 16, dy: 12)
        spinner.center = CGPoint(x: area.midX, y: area.midY)
        retry.frame = CGRect(x: 20, y: max(0, area.height - 56), width: max(0, area.width - 40), height: 44)
    }

    func setNotes(_ text: String) {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = false
        view.font = caption.font
        view.textColor = caption.textColor
        view.backgroundColor = .clear
        view.text = text
        notes = view
        addSubview(view)
        setNeedsLayout()
    }

    func reset() {
        task?.cancel()
        task = nil
        onRetry = nil
        picture.image = nil
        picture.isHidden = true
        caption.text = nil
        notes?.removeFromSuperview()
        notes = nil
        setRetryVisible(false)
        spinner.stopAnimating()
        setNeedsLayout()
    }

    func resumeIfCancelled() {
        if task?.isCancelled == true, picture.image == nil, retry.isHidden { onRetry?() }
    }

    func show(_ image: UIImage) {
        picture.image = image
        picture.isHidden = false
        caption.text = nil
        setRetryVisible(false)
        spinner.stopAnimating()
    }

    func setRetryVisible(_ visible: Bool) {
        retry.isHidden = !visible
        retry.isAccessibilityElement = visible
        retry.accessibilityElementsHidden = !visible
        retry.accessibilityIdentifier = visible ? retryIdentifier : nil
        // UITableView caches the accessibility children of nested content. Replace
        // the failed row's label and button when an asynchronous retry succeeds.
        if let rowCell {
            if visible { rowCell.accessibilityElements = [caption, retry] }
            else if picture.isHidden { rowCell.accessibilityElements = [caption] }
            else { rowCell.accessibilityElements = [picture] }
        }
    }

    @objc private func retryImage() { onRetry?() }
}
