import CoreImage
import ImageIO
import SwiftUI
import UIKit
@preconcurrency import WebKit
import XCTest
@testable import Legado

@MainActor
final class ReaderPagingGeometryTests: XCTestCase {
    func testPagesContainWholeLinesAndCoverTheDocumentWithoutGaps() throws {
        for size in [CGSize(width: 430, height: 750), CGSize(width: 844, height: 280)] {
            for fontSize in [28.0, 40.0] {
                let view = UITextView(frame: CGRect(origin: .zero, size: size))
                view.textContainerInset = UIEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 8
                paragraph.paragraphSpacing = 12
                let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 40)
                view.attributedText = NSAttributedString(string: text, attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize), .paragraphStyle: paragraph
                ])
                view.layoutIfNeeded()
                let height = size.height - 32
                let pages = ReaderTextPage.layout(in: view, height: height)
                XCTAssertGreaterThan(pages.count, 1)
                var end = 0
                for page in pages {
                    XCTAssertEqual(page.characterRange.location, end)
                    XCTAssertLessThanOrEqual(page.height, height + 0.01)
                    let glyphs = view.layoutManager.glyphRange(forCharacterRange: page.characterRange, actualCharacterRange: nil)
                    view.layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, lineGlyphs, _ in
                        XCTAssertGreaterThanOrEqual(rect.minY, page.offset - 0.01)
                        XCTAssertLessThanOrEqual(rect.maxY, page.offset + page.height + 0.01)
                        XCTAssertEqual(NSIntersectionRange(glyphs, lineGlyphs), lineGlyphs)
                    }
                    end = NSMaxRange(page.characterRange)
                }
                XCTAssertEqual(end, text.utf16.count)
            }
        }
    }

    func testTurningPagesKeepsMarginsAndReadingRangesInSync() async throws {
        let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 35)
            + "正文插图<img src='https://media.invalid/illustration.png'>结尾。"
        var ranges: [NSRange] = []
        var currentPage = 1
        var totalPages = 1
        let paginated = expectation(description: "The reader published its page ranges")
        let reader = pagedReader(text: text, title: "第一章 分页边界",
                                 ranges: Binding(get: { ranges }, set: { updated in
                                     if ranges.isEmpty, !updated.isEmpty { paginated.fulfill() }
                                     ranges = updated
                                 }),
                                 currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                 totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        await fulfillment(of: [paginated], timeout: 5)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        XCTAssertGreaterThan(pages.count, 2)
        XCTAssertEqual(totalPages, pages.count)
        XCTAssertEqual(reader.speechPageRanges(viewport: view.bounds.size), ranges)
        XCTAssertEqual(ranges.first?.location, 0)
        XCTAssertEqual(ranges.last.map(NSMaxRange), text.utf16.count)
        guard ranges.count == pages.count else { return XCTFail("Missing page ranges") }
        for index in pages.indices {
            coordinator.updateInteractionMode(on: view, isScrollMode: false)
            coordinator.updateLoadingFooter(in: view, visible: false)
            coordinator.reportPage(in: view)
            XCTAssertFalse(view.isPagingEnabled)
            XCTAssertLessThanOrEqual(pages.last!.offset, view.contentSize.height - view.bounds.height + view.contentInset.bottom + 0.5)
            XCTAssertEqual(view.contentOffset.y, pages[index].offset, accuracy: 0.5)
            XCTAssertEqual(currentPage, index + 1)
            let mask = try XCTUnwrap((view.layer.mask as? CAShapeLayer)?.path?.boundingBoxOfPath)
            XCTAssertEqual(mask.minY - view.contentOffset.y, 16, accuracy: 0.5)
            XCTAssertLessThanOrEqual(mask.maxY - view.contentOffset.y, view.bounds.height - 16 + 0.5)
            if index + 1 < pages.count {
                XCTAssertEqual(NSMaxRange(ranges[index]), ranges[index + 1].location)
                coordinator.turnPage(1)
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        coordinator.turnPage(-1)
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(currentPage, pages.count - 1)
        XCTAssertEqual(view.contentOffset.y, pages[pages.count - 2].offset, accuracy: 0.5)
    }

    func testRepeatedPageTurnsKeepOverlayAcrossScrollRounding() throws {
        let text = String(repeating: "连续翻页后，正文的屏幕位置应保持不变。\n", count: 300)
        for style in 0...2 {
            let reader = pagedReader(text: text, title: "连续翻页", animation: style, fontSize: 21)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
            let host = UIHostingController(rootView: reader.padding(.vertical, 30 + 1.0 / 3))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()

            let view = try XCTUnwrap(findTextView(host.view))
            let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
            defer { coordinator.invalidate() }
            coordinator.scroll(to: 0, in: view)
            for page in 1...8 {
                let previousOffset = view.contentOffset.y
                coordinator.turnPage(1)
                XCTAssertGreaterThan(view.contentOffset.y, previousOffset)
                // SwiftUI checks geometry again when the committed page number changes.
                coordinator.cancelTurnIfGeometryChanged(in: view)
                XCTAssertNotNil(findPageTurnView(in: window), "style=\(style), page=\(page)")
                coordinator.cancelTurn()
            }
        }
    }

    func testOnlyCoverAndCurlUseTheWholeReaderCanvasWithoutResizingTextView() throws {
        for size in [CGSize(width: 430, height: 850), CGSize(width: 850, height: 430), CGSize(width: 1024, height: 1366)] {
            for style in [0, 1, 2] {
                let text = String(repeating: "全屏翻页保留正文原有分页，但动画纸张延伸到阅读窗口边缘。\n", count: 180)
                let reader = pagedReader(text: text, title: "全屏动画", animation: style)
                let window = UIWindow(frame: CGRect(origin: .zero, size: size))
                // The synthetic iPad viewport otherwise inherits the test phone's 3x scale.
                if #available(iOS 17.0, *), size.width == 1024 {
                    window.traitOverrides.displayScale = 2
                }
                let host = UIHostingController(rootView: reader.frame(maxWidth: 760).padding(.vertical, 30))
                window.rootViewController = host
                window.makeKeyAndVisible()
                host.view.layoutIfNeeded()
                defer { window.isHidden = true }

                let view = try XCTUnwrap(findTextView(host.view))
                let originalBounds = view.bounds
                let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
                defer { coordinator.invalidate() }
                coordinator.scroll(to: 0, in: view)
                XCTAssertGreaterThan(ReaderTextPage.layout(in: view, height: originalBounds.height - 32).count, 1)

                let expectedHost = try XCTUnwrap(style == 1 ? view.superview : host.view)
                let expectedFrame = style == 1 ? view.convert(view.bounds, to: expectedHost) : expectedHost.bounds
                coordinator.turnPage(1)

                let overlay = try XCTUnwrap(findPageTurnView(in: window))
                XCTAssertTrue(overlay.superview === expectedHost)
                XCTAssertFalse(overlay.superview === window, "Animation must stay below unrelated window siblings and presented UI")
                XCTAssertEqual(overlay.frame, expectedFrame)
                XCTAssertFalse(overlay.isUserInteractionEnabled)
                XCTAssertEqual(view.bounds.size, originalBounds.size, "Full-screen animation must not reflow or resize the text view")
                let pageImage = try XCTUnwrap(findImageView(in: overlay)?.image)
                XCTAssertEqual(pageImage.size, expectedFrame.size, "The moving page itself must match the mode's canvas")
                let bitmap = try XCTUnwrap(pageImage.cgImage)
                XCTAssertLessThanOrEqual(bitmap.width * bitmap.height, 6_000_000)

                let committedOffset = view.contentOffset
                coordinator.cancelTurn()
                XCTAssertNil(findPageTurnView(in: window))
                XCTAssertEqual(view.bounds.size, originalBounds.size)
                XCTAssertEqual(view.contentOffset, committedOffset, "Removing a committed turn must preserve the upstream handoff position")

                if style != 1 {
                    coordinator.turnPage(-1)
                    XCTAssertNotNil(findPageTurnView(in: window))
                    host.view.frame.size = CGSize(width: size.height, height: size.width)
                    coordinator.cancelTurnIfGeometryChanged(in: view)
                    XCTAssertNil(findPageTurnView(in: window), "A rotated or resized reader must discard the old canvas")
                }
            }
        }
    }

    func testPageTurnCanvasUsesTheClosestReadingControllerInsideASharedWindow() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 800))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let reading = UIViewController()
        root.addChild(reading)
        reading.view.frame = CGRect(x: 300, y: 0, width: 724, height: 800)
        root.view.addSubview(reading.view)
        reading.didMove(toParent: root)
        let text = UITextView(frame: CGRect(x: 20, y: 40, width: 684, height: 700))
        reading.view.addSubview(text)
        let unrelated = UIView(frame: window.bounds)
        window.addSubview(unrelated)
        defer { window.isHidden = true }

        XCTAssertTrue(ReaderTextView.Coordinator.pageTurnCanvas(for: text) === reading.view)
        XCTAssertFalse(ReaderTextView.Coordinator.pageTurnCanvas(for: text) === root.view)
        XCTAssertFalse(ReaderTextView.Coordinator.pageTurnCanvas(for: text) === window)
    }

    func testPageChangeSavesTheNewPositionEvenWhenTurningBackImmediately() async throws {
        let text = String(repeating: "翻页后保存当前页的开头🙂。\n", count: 100)
        var position = 0
        var saved: [Int] = []
        let savedBothTurns = expectation(description: "Both page turns reported their progress")
        savedBothTurns.expectedFulfillmentCount = 2
        let reader = pagedReader(
            text: text, title: "",
            position: Binding(get: { position }, set: { position = $0 }),
            onPageChanged: {
                saved.append(position)
                savedBothTurns.fulfill()
            }
        )
        let coordinator = reader.makeCoordinator()
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.text = text
        view.font = .systemFont(ofSize: 22)
        view.layoutIfNeeded()
        let height = view.bounds.height - view.textContainerInset.top - view.textContainerInset.bottom
        let secondPage = try XCTUnwrap(ReaderTextPage.layout(in: view, height: height).dropFirst().first)
        coordinator.scrollViewDidScroll(view)
        view.setContentOffset(CGPoint(x: 0, y: secondPage.offset), animated: false)
        coordinator.scrollViewDidScroll(view)
        view.setContentOffset(.zero, animated: false)
        coordinator.scrollViewDidScroll(view)

        await fulfillment(of: [savedBothTurns], timeout: 2)
        XCTAssertEqual(saved, [secondPage.characterRange.location, 0])
        XCTAssertEqual(position, 0)
    }

    func testSinglePageAutoReadWaitsAFullIntervalAfterRestart() {
        var completions = 0
        let reader = pagedReader(text: "短章", title: "", onReachedEnd: { _ in completions += 1 })
        let coordinator = reader.makeCoordinator()
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.text = reader.text
        coordinator.updateAutoRead(isRunning: true, isPaused: false, secondsPerScreen: 1)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.75)
        XCTAssertEqual(completions, 0)
        coordinator.updateAutoRead(isRunning: false, isPaused: false, secondsPerScreen: 1)
        coordinator.updateAutoRead(isRunning: true, isPaused: false, secondsPerScreen: 1)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.75)
        XCTAssertEqual(completions, 0)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.25)
        coordinator.advancePagedAutoRead(in: view, elapsed: 1)
        XCTAssertEqual(completions, 1)
    }

    func testPagedAutoReadRendersThePaperImageAndDwellsAfterTheLastTurn() throws {
        var completions = 0
        var reader = pagedReader(text: String(repeating: "正文\n", count: 9), title: "",
                                 onReachedEnd: { _ in completions += 1 })
        reader.paperColor = .blue
        let swatch = CGRect(x: 0, y: 0, width: 8, height: 8)
        reader.paperImage = UIGraphicsImageRenderer(bounds: swatch).image { context in
            UIColor.red.setFill()
            context.fill(swatch)
        }
        let coordinator = reader.makeCoordinator()
        defer { coordinator.invalidate() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 160))
        let view = UITextView(frame: CGRect(x: 20, y: 30, width: 160, height: 100))
        window.addSubview(view)
        view.text = reader.text
        view.font = .systemFont(ofSize: 20)
        view.backgroundColor = .clear
        view.layoutIfNeeded()
        let height = view.bounds.height - view.textContainerInset.top - view.textContainerInset.bottom
        let pages = ReaderTextPage.layout(in: view, height: height)
        XCTAssertGreaterThan(pages.count, 1)
        coordinator.updateAutoRead(isRunning: true, isPaused: false, secondsPerScreen: 1)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.25)
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 0.5)
        let preview = try XCTUnwrap(view.subviews.compactMap { ($0 as? UIImageView)?.image }.last)
        XCTAssertEqual(preview.size, view.bounds.size, "Auto-read must retain its text-viewport-sized reveal image")
        let image = try XCTUnwrap(preview.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(CIImage(cgImage: image), toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        XCTAssertEqual(pixel, [255, 0, 0, 255])
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.75)
        for _ in pages.dropFirst(2) { coordinator.advancePagedAutoRead(in: view, elapsed: 1) }
        XCTAssertEqual(view.contentOffset.y, try XCTUnwrap(pages.last).offset, accuracy: 0.5)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.75)
        XCTAssertEqual(completions, 0)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.25)
        XCTAssertEqual(completions, 1)
    }

    func testRemovingASettlingPageTurnReleasesItImmediately() {
        let host = UIView()
        weak var removed: ReaderPageTurnView?
        autoreleasepool {
            let turn = ReaderPageTurnView(frame: .zero, style: .cover, direction: 1,
                                          current: UIImage(), target: UIImage(), paper: .white, touchHeight: 0.5)
            host.addSubview(turn)
            removed = turn
            turn.settle(to: 1, velocity: 0) { XCTFail("Removed turn should have been cancelled") }
            turn.removeFromSuperview()
        }
        XCTAssertNil(removed)
    }

    func testRapidTurnPacerAcceleratesDuringBurstAndResetsAfterPause() {
        var pacer = ReaderRapidTurnPacer()
        let first = pacer.recordTurn(1, at: 10.0)
        XCTAssertEqual(first, 1.0, accuracy: 0.001)
        XCTAssertEqual(pacer.streak, 0)

        var previous = first
        for step in 1...5 {
            let next = pacer.recordTurn(1, at: 10.0 + Double(step) * 0.14)
            XCTAssertGreaterThan(next, previous, "Consecutive rapid taps should monotonically accelerate")
            previous = next
        }
        XCTAssertEqual(previous, 2, accuracy: 0.001)
        XCTAssertEqual(pacer.recordTurn(1, at: 10.8), 2)
        XCTAssertEqual(pacer.currentMultiplier(at: 10.85), 2)
        XCTAssertEqual(pacer.recordTurn(-1, at: 10.9), 1)
        XCTAssertEqual(pacer.recordTurn(-1, at: 11.0), 1.25)
        XCTAssertEqual(pacer.currentMultiplier(at: 11.35), 1)
        XCTAssertEqual(pacer.recordTurn(-1, at: 11.35), 1)
        XCTAssertEqual(pacer.streak, 0)
    }

    func testRapidTurnDurationStaysVisibleEvenWithQueuedTaps() {
        for style in [ReaderPageTurnStyle.cover, .slide, .curl] {
            let full = ReaderPageTurnView.settleDuration(style: style, remaining: 1, boundsWidth: 390,
                                                        velocity: 0, speedMultiplier: 8)
            XCTAssertEqual(full, style == .curl ? 0.25 : 0.17, accuracy: 0.001)
            let tail = ReaderPageTurnView.settleDuration(style: style, remaining: 0.1, boundsWidth: 390,
                                                        velocity: 0, speedMultiplier: 2)
            XCTAssertEqual(tail, 0.12, accuracy: 0.001)
        }
    }

    func testPageTurnViewAccelerateShortensRemainingDurationWithoutGoingBackwards() {
        let swatch = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 200)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 200))
        }
        for style in [ReaderPageTurnStyle.cover, .slide, .curl] {
            let turn = ReaderPageTurnView(
                frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                style: style, direction: 1, current: swatch, target: swatch,
                paper: .white, touchHeight: 0.5
            )
            defer { turn.cancelAnimation() }
            turn.settle(to: 1, velocity: 0, speedMultiplier: 1) {}
            let normalDuration = turn.duration
            XCTAssertTrue(turn.isAnimatingCommit)
            XCTAssertEqual(normalDuration, style == .curl ? 0.50 : 0.34, accuracy: 0.01)

            turn.update(progress: 0.35)
            turn.accelerate(speedMultiplier: 3.0)
            XCTAssertEqual(turn.progress, 0.35, accuracy: 0.001, "Accelerating mid-turn must not jump backwards")
            XCTAssertLessThan(turn.duration, normalDuration * 0.55)

            // Requesting a slower multiplier must never slow down an already-accelerated turn.
            let acceleratedDuration = turn.duration
            turn.accelerate(speedMultiplier: 1.8)
            XCTAssertLessThanOrEqual(turn.duration, acceleratedDuration + 0.001)
        }
    }

    func testRapidTurnPageRequestsAccelerateAndChainAcrossMultiplePages() async throws {
        let text = String(repeating: "快速连续点击翻页时，动画应当平滑加速并连续翻过多个页面而不丢点击。\n", count: 180)
        for style in 0...2 {
            var currentPage = 1
            let reader = pagedReader(
                text: text, title: "快速翻页", animation: style, fontSize: 22,
                currentPage: Binding(get: { currentPage }, set: { currentPage = $0 })
            )
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let host = UIHostingController(rootView: reader)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            await Task.yield()

            let view = try XCTUnwrap(findTextView(host.view))
            let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
            defer { coordinator.invalidate() }
            coordinator.scroll(to: 0, in: view)
            let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
            XCTAssertGreaterThanOrEqual(pages.count, 6)

            // Issue #48: firing 4 rapid taps back-to-back accelerates the active turn and queues the rest.
            let started = CACurrentMediaTime()
            coordinator.turnPage(1)
            let initialTurn = try XCTUnwrap(findPageTurnView(in: window), "style=\(style)")
            let normalDuration = initialTurn.duration
            coordinator.turnPage(1)
            coordinator.turnPage(1)
            coordinator.turnPage(1)
            XCTAssertEqual(coordinator.pendingTurnCount, 3, "Three follow-up taps should queue instead of dropping")
            XCTAssertLessThan(initialTurn.duration, normalDuration, "Active turn must accelerate immediately on rapid tap")

            var finished = false
            for _ in 0..<120 {
                if findPageTurnView(in: window) == nil && coordinator.pendingTurnCount == 0 {
                    finished = true
                    break
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            let elapsed = CACurrentMediaTime() - started
            XCTAssertTrue(finished, "Rapid turn chain should finish cleanly in style=\(style)")
            XCTAssertEqual(view.contentOffset.y, pages[4].offset, accuracy: 0.5, "All 4 rapid turns must advance to page 5 in style=\(style)")
            // Give the main-queue deferred metrics flush a tick to land.
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(currentPage, 5, "Deferred page metric should reconcile after rapid chain in style=\(style)")
            let fourNormalTurns = normalDuration * 4
            XCTAssertLessThan(elapsed, fourNormalTurns, "Chained rapid turns should finish faster than 4 unaccelerated turns in style=\(style)")

            // Opposite tap cancels an unstarted queued turn rather than overshooting.
            coordinator.turnPage(1)
            coordinator.turnPage(1)
            XCTAssertEqual(coordinator.pendingTurnCount, 1)
            coordinator.turnPage(-1)
            XCTAssertEqual(coordinator.pendingTurnCount, 0)
            coordinator.cancelTurn()
        }
    }

    private final class SheetHost<Content: View>: UIHostingController<Content> {
        var onDisappear: (() -> Void)?

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            onDisappear?()
        }
    }

    func testLegacySheetConfiguratorsIgnoreDismissingHierarchy() async throws {
        ReadingCompatibility.legacyUIOverrideForTesting = true
        defer { ReadingCompatibility.legacyUIOverrideForTesting = nil }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 768, height: 1024))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        let sheetView = ReadingNavigationStack {
            ScrollView {
                Text("外观设置")
                    .frame(maxWidth: .infinity, minHeight: 600)
            }
            .navigationTitle("阅读样式")
        }
        .readingPresentationDetents([.medium, .large])
        .readingPresentationDragIndicator()
        .readerSheetAllowsInlineScrolling()

        let presented = SheetHost(rootView: sheetView)
        let ready = expectation(description: "Sheet presentation completed")
        root.present(presented, animated: false) { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 5)
        presented.view.layoutIfNeeded()
        for _ in 0..<20 {
            presented.view.layoutIfNeeded()
            if let sheet = presented.sheetPresentationController,
               sheet.detents.count == 2,
               sheet.prefersGrabberVisible,
               !sheet.prefersScrollingExpandsWhenScrolledToEdge {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let sheet = try XCTUnwrap(presented.sheetPresentationController)
        XCTAssertEqual(sheet.detents.count, 2)
        XCTAssertTrue(sheet.prefersGrabberVisible)
        XCTAssertFalse(sheet.prefersScrollingExpandsWhenScrolledToEdge)

        func collectControllers(_ vc: UIViewController) -> [UIViewController] {
            [vc] + vc.children.flatMap(collectControllers)
        }
        let descendants = collectControllers(presented)
        let leaf = try XCTUnwrap(descendants.last)
        XCTAssertFalse(leaf.isInDismissingHierarchy)
        XCTAssertNotNil(leaf.enclosingSheetPresentation())

        // Issue #47: once animated dismissal starts, enclosingSheetPresentation must return nil
        // and layout callbacks must not re-mutate sheet detents mid-transition.
        let dismissed = expectation(description: "Sheet animated dismissal completed")
        let dismissing = expectation(description: "Sheet began dismissing")
        // UIKit may defer the start of dismissal beyond the return of dismiss().
        presented.onDisappear = {
            XCTAssertTrue(presented.isBeingDismissed)
            XCTAssertTrue(leaf.isInDismissingHierarchy)
            XCTAssertNil(leaf.enclosingSheetPresentation())
            for vc in descendants { vc.viewDidLayoutSubviews() }
            XCTAssertTrue(presented.isBeingDismissed)
            dismissing.fulfill()
        }
        defer { presented.onDisappear = nil }
        presented.dismiss(animated: true) {
            dismissed.fulfill()
        }
        await fulfillment(of: [dismissing, dismissed], timeout: 5, enforceOrder: true)
        XCTAssertNil(root.presentedViewController)
    }

    func testAnimatedPageTurnMatchesLiveTextWeightAndCommitsBeforeRemovingOverlay() async throws {
        let text = String(repeating: "一个红色的光团在他的手心诞生，就在下一刻光明大放。剧烈的强光辐冲四面八方。\n", count: 80)
        let paperSwatch = UIGraphicsImageRenderer(bounds: CGRect(x: 0, y: 0, width: 16, height: 16)).image { ctx in
            UIColor(red: 0.94, green: 0.96, blue: 0.98, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        for (style, usesPaperImage) in [(0, false), (1, false), (2, false), (2, true)] {
            var reader = pagedReader(text: text, title: "第一章", animation: style, fontSize: 22)
            reader.paperColor = .white
            if usesPaperImage {
                reader.paperImage = paperSwatch
            }
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let host = UIHostingController(rootView: reader)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            await Task.yield()

            let view = try XCTUnwrap(findTextView(host.view))
            if usesPaperImage {
                view.backgroundColor = .clear
                view.isOpaque = false
            }
            let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
            defer { coordinator.invalidate() }
            let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
            XCTAssertGreaterThan(pages.count, 2)

            // Snapshot scale must stay at native display scale even for curl.
            let snapshot = coordinator.pageImage(pages[0], in: view, fullCanvas: false)
            let expectedScale = min(max(view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : UIScreen.main.scale, 1), 3)
            XCTAssertEqual(snapshot.scale, expectedScale, accuracy: 0.01)

            // Compare stroke density between live UITextView and rendered snapshot
            // so turning a page does not thicken or thin the font weight.
            let format = UIGraphicsImageRendererFormat(for: view.traitCollection)
            format.opaque = true
            format.preferredRange = .standard
            format.scale = expectedScale
            let live = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { ctx in
                if usesPaperImage {
                    paperSwatch.draw(in: view.bounds)
                } else {
                    UIColor.white.setFill()
                    ctx.fill(view.bounds)
                }
                view.layer.render(in: ctx.cgContext)
            }
            let liveInk = try XCTUnwrap(darkPixelRatio(in: live))
            let snapInk = try XCTUnwrap(darkPixelRatio(in: snapshot))
            XCTAssertGreaterThan(liveInk, 0.01)
            XCTAssertEqual(snapInk, liveInk, accuracy: liveInk * 0.015,
                           "Style \(style) (paperImage=\(usesPaperImage)) snapshot ink density (\(snapInk)) drifted from live UITextView (\(liveInk))")

            // Starting a committed turn must immediately move the live UITextView
            // to the target offset underneath the turn overlay so tiles render before
            // the overlay is dismissed.
            coordinator.turnPage(1)
            XCTAssertEqual(view.contentOffset.y, pages[1].offset, accuracy: 0.5)
            let overlay = try XCTUnwrap(findPageTurnView(in: host.view))
            overlay.update(progress: 0.5)
        }
    }

    private func darkPixelRatio(in image: UIImage) -> Double? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        var dark = 0
        let total = width * height
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let luma = 0.299 * Double(pixels[idx]) + 0.587 * Double(pixels[idx + 1]) + 0.114 * Double(pixels[idx + 2])
            if luma < 128 { dark += 1 }
        }
        return Double(dark) / Double(max(total, 1))
    }

    func testScrollSpeechRangeUsesWholeChapterWithoutAViewport() {
        let reader = pagedReader(text: "新章节🙂", title: "标题", animation: 3)
        XCTAssertEqual(reader.speechPageRanges(viewport: .zero), [NSRange(location: 0, length: reader.text.utf16.count)])
    }

    func testChapterPreviewAndReturnUseForwardPageBreaks() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true }
        func chapter(_ text: String, title: String, position: Int = 0) -> ReaderTextView {
            pagedReader(text: text, title: title, fontSize: 23, lineSpacing: 10, paragraphSpacing: 0,
                        paddingLeft: 16, paddingRight: 16, titleTopSpacing: 0, requestedPosition: position)
        }
        let first = chapter(String(repeating: "翻页后，仍要从同一行开始。🌿 English words。\n", count: 39) + "尾声。", title: "第一章")
        let host = UIHostingController(rootView: first)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        await Task.yield()
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        XCTAssertGreaterThan(pages.count, 1)
        for _ in pages.dropFirst() { coordinator.turnPage(1) }
        let last = try XCTUnwrap(pages.last)
        XCTAssertEqual(view.contentOffset.y, last.offset, accuracy: 0.5)

        var next = chapter("新的正文。", title: "第二章")
        next.chapterGeneration = 1
        host.rootView = next
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await Task.yield()
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 0.5)
        let preview = next.pagedDocument(title: first.title, text: first.text, index: 0, viewport: view.bounds.size)
        XCTAssertEqual(preview.pages.map(\.characterRange), pages.map(\.characterRange))
        XCTAssertEqual(preview.pages.map(\.offset), pages.map(\.offset))

        var loading = next
        loading.chapterGeneration = 2
        loading.holdsDisplayedPage = true
        host.rootView = loading
        host.view.layoutIfNeeded()
        await Task.yield()
        var back = chapter(first.text, title: first.title, position: Int.max)
        back.chapterGeneration = 2
        host.rootView = back
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertEqual(view.contentOffset.y, last.offset, accuracy: 0.5)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(view.contentOffset.y, last.offset, accuracy: 0.5)
        coordinator.turnPage(-1)
        XCTAssertEqual(view.contentOffset.y, pages[pages.count - 2].offset, accuracy: 0.5)
    }

    func testBackwardTapAnimatesTheLastPageBeforeTheLiveViewSettles() async throws {
        let text = String(repeating: "正文第一行，回翻应当显示本章最后一页。\n", count: 70) + "尾声。"
        for delayed in [false, true] {
            // Identical body heights exercise the path without a content-size change.
            var current = pagedReader(text: delayed ? text : "下一章。", title: "第二章", animation: 0,
                                      fontSize: 23, lineSpacing: 10, paragraphSpacing: 0)
            current.chapterIndex = 1
            current.adjacentChapterIndex = { $0 < 0 ? 0 : nil }
            current.confinesTurnToReader = true
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let host = UIHostingController(rootView: current)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            host.view.layoutIfNeeded()
            await Task.yield()
            let view = try XCTUnwrap(findTextView(host.view))
            let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
            defer { coordinator.invalidate() }
            coordinator.turnPage(-1)
            if delayed {
                var loading = current
                loading.chapterGeneration = 1
                loading.holdsDisplayedPage = true
                host.rootView = loading
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                await Task.yield()
            }
            var previous = pagedReader(text: text, title: "第一章", animation: 0, fontSize: 23,
                                       lineSpacing: 10, paragraphSpacing: 0, requestedPosition: Int.max)
            previous.chapterGeneration = 1
            previous.confinesTurnToReader = true
            host.rootView = previous
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let turn = try XCTUnwrap(findPageTurnView(in: window))
            let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
            XCTAssertGreaterThan(pages.count, 1)
            let last = try XCTUnwrap(pages.last)
            let expected = coordinator.pageImage(last, in: view, fullCanvas: false)
            XCTAssertEqual(try XCTUnwrap(turn.targetImage.pngData()), try XCTUnwrap(expected.pngData()))
            for _ in 0..<100 where turn.superview != nil {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertNil(turn.superview)
            XCTAssertEqual(view.contentOffset.y, last.offset, accuracy: 0.5)
        }
    }

    func testShortChapterStartsAtHeadingAfterImmediateOrDeferredReplacement() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        defer { window.isHidden = true }
        for delay in [false, true] {
            let long = pagedReader(text: String(repeating: "山下的雨已经停了。🌿\n", count: 300), title: "长章")
            let host = UIHostingController(rootView: long)
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            await Task.yield()
            let textView = try XCTUnwrap(findTextView(host.view))
            let coordinator = try XCTUnwrap(textView.delegate as? ReaderTextView.Coordinator)
            for _ in 0..<4 { coordinator.turnPage(1) }
            let firstVisible = coordinator.contentCharacter(at: textView.contentOffset, in: textView)
            host.rootView = pagedReader(text: long.text, title: long.title, lineSpacing: 18)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            await Task.yield()
            let reflowed = ReaderTextPage.layout(in: textView, height: textView.bounds.height - 32)
            let visible = try XCTUnwrap(reflowed.last { $0.offset <= textView.contentOffset.y + 0.5 })
            XCTAssertTrue(NSLocationInRange(firstVisible + long.title.utf16.count + 1, visible.characterRange))
            let last = try XCTUnwrap(ReaderTextPage.layout(in: textView, height: textView.bounds.height - 32).last)
            XCTAssertGreaterThan(last.offset, textView.bounds.height)
            textView.setContentOffset(CGPoint(x: 0, y: last.offset), animated: false)
            if delay {
                var loading = long
                loading.holdsDisplayedPage = true
                host.rootView = loading
                host.view.layoutIfNeeded()
                await Task.yield()
            }
            var short = pagedReader(text: String(repeating: "清晨。\n", count: 32), title: "新章")
            short.chapterGeneration = 1
            host.rootView = short
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            await Task.yield()
            XCTAssertTrue(textView.text.hasPrefix("新章"))
            XCTAssertEqual(textView.contentOffset.y, 0, accuracy: 0.5)
            coordinator.turnPage(1)
            XCTAssertGreaterThan(textView.contentOffset.y, 0)
        }
    }

    func testCoverTurnKeepsNewChapterHeadingVisibleDuringReflow() async throws {
        let text = String(repeating: "这是一段用来测试覆盖翻页的正文。\n", count: 100)
        let first = pagedReader(text: text, title: "第一章 雨夜", animation: 0)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: first)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        let last = try XCTUnwrap(pages.last)
        XCTAssertGreaterThan(last.offset, 0)
        view.setContentOffset(CGPoint(x: 0, y: last.offset), animated: false)

        var next = pagedReader(text: text, title: "第二章 灯塔", animation: 0)
        host.rootView = next
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let headingLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in view.text.hasPrefix(next.title) }, object: nil)
        await fulfillment(of: [headingLoaded], timeout: 3)
        // A second layout can arrive in the same run loop as the chapter change.
        next.fontRevision += 1
        host.rootView = next
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 0.5)
        let glyphs = view.layoutManager.glyphRange(forCharacterRange: NSRange(location: 0, length: next.title.utf16.count),
                                                   actualCharacterRange: nil)
        let heading = view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
            .offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
        let mask = try XCTUnwrap((view.layer.mask as? CAShapeLayer)?.path?.boundingBoxOfPath)
        XCTAssertTrue(mask.intersection(view.bounds).contains(heading))
    }

    func testChangingTypographyAndMarginsOnALaterPageKeepsItsTextVisible() async throws {
        let text = String(repeating: "翻页以后调整字号、字距和段距，正文的首尾都应该完整。\n", count: 180)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 900))
        let host = UIHostingController(rootView: pagedReader(text: text, title: "第五章"))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        for _ in 0..<6 { coordinator.turnPage(1) }
        let original = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)[6]
        XCTAssertEqual(view.contentOffset.y, original.offset, accuracy: 0.5)

        host.rootView = pagedReader(text: text, title: "第五章", fontSize: 24, lineSpacing: 15,
                                    paragraphSpacing: 23, paddingLeft: 90, paddingRight: 80)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await Task.yield()
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        let page = try XCTUnwrap(pages.first { NSLocationInRange(original.characterRange.location, $0.characterRange) })
        XCTAssertEqual(view.contentOffset.y, page.offset, accuracy: 0.5)
        let mask = try XCTUnwrap((view.layer.mask as? CAShapeLayer)?.path?.boundingBoxOfPath)
        XCTAssertEqual(mask.minY, view.textContainerInset.top + page.offset, accuracy: 0.5)
        XCTAssertEqual(mask.height, page.height, accuracy: 0.5)
    }

    private func findPageTurnView(in view: UIView) -> ReaderPageTurnView? {
        (view as? ReaderPageTurnView) ?? view.subviews.lazy.compactMap { self.findPageTurnView(in: $0) }.first
    }

    private func findImageView(in view: UIView) -> UIImageView? {
        (view as? UIImageView) ?? view.subviews.lazy.compactMap { self.findImageView(in: $0) }.first
    }

    func testResizeAndFacingPagesKeepTheOriginalPageAfterFolding() async throws {
        let text = String(repeating: "风很轻，天很蓝，海边的小镇里又传来阵阵钟声。脚下的青石路通往远处的灯塔。\n", count: 60)
        var ranges: [NSRange] = []
        var page = 1, position = 0
        var reader = pagedReader(text: text, title: "海边",
                                 ranges: Binding(get: { ranges }, set: { ranges = $0 }),
                                 currentPage: Binding(get: { page }, set: { page = $0 }),
                                 position: Binding(get: { position }, set: { position = $0 }))
        func surface(_ width: CGFloat) -> some View {
            reader.frame(width: width, height: 600).ignoresSafeArea()
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let host = UIHostingController(rootView: surface(390))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await waitForPagination { ranges.count > 8 }
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        for _ in 0..<7 { coordinator.turnPage(1) }
        let anchor = try XCTUnwrap(ranges.dropFirst(7).first).location
        try await waitForPagination { page == 8 && position == anchor }
        let originalOffset = view.contentOffset.y

        // The eighth page becomes the right half of the fourth spread.
        let layouts: [(CGFloat, CGFloat?)] = [(780, nil), (390, nil), (824, 44), (390, nil)]
        for (width, gap) in layouts {
            reader.spreadGap = gap
            host.rootView = surface(width)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let expected = reader.speechPageRanges(viewport: CGSize(width: width, height: 600))
            let index = try XCTUnwrap(expected.firstIndex { NSLocationInRange(anchor, $0) })
            try await waitForPagination { ranges == expected && page == index + 1 }
            XCTAssertEqual(view.bounds.width, width, accuracy: 0.5)
            if gap != nil { XCTAssertEqual(page, 4) }
            if width == 390 {
                XCTAssertEqual(page, 8)
                XCTAssertEqual(view.contentOffset.y, originalOffset, accuracy: 0.5)
            }
        }
    }

    func testFacingPageRangesRightPageJumpAndUnpairedLastPage() async throws {
        let column = CGSize(width: 390, height: 600)
        let text = String(repeating: "海边的灯塔🌊。\n", count: 100)
        let single = pagedReader(text: text, title: "").speechPageRanges(viewport: column)
        guard single.count >= 5 else { return XCTFail("Expected at least five pages") }
        let chapter = (text as NSString).substring(to: NSMaxRange(single[4]))
        let expected = [NSUnionRange(single[0], single[1]), NSUnionRange(single[2], single[3]), single[4]]
        var ranges: [NSRange] = []
        var page = 1, total = 1, position = 0
        var reader = pagedReader(text: chapter, title: "",
                                 ranges: Binding(get: { ranges }, set: { ranges = $0 }),
                                 currentPage: Binding(get: { page }, set: { page = $0 }),
                                 totalPages: Binding(get: { total }, set: { total = $0 }),
                                 position: Binding(get: { position }, set: { position = $0 }))
        reader.spreadGap = 44
        let size = CGSize(width: 2 * column.width + 44, height: column.height)
        XCTAssertEqual(reader.speechPageRanges(viewport: size), expected)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let host = UIHostingController(rootView: reader.frame(width: size.width, height: size.height).ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await waitForPagination { ranges == expected && total == 3 }
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        func hasRightPage(_ node: UIView) -> Bool {
            guard !node.isHidden else { return false }
            return node.accessibilityIdentifier == "reader.text.spread.second" || node.subviews.contains(where: hasRightPage)
        }
        coordinator.scroll(to: single[3].location + 1, in: view)
        try await waitForPagination { page == 2 }
        XCTAssertTrue(hasRightPage(host.view))
        coordinator.turnPage(1)
        try await waitForPagination { page == 3 }
        XCTAssertFalse(hasRightPage(host.view))
        XCTAssertEqual(coordinator.contentCharacter(at: view.contentOffset, in: view), single[4].location)
        coordinator.turnPage(-1)
        try await waitForPagination { page == 2 }
        XCTAssertTrue(hasRightPage(host.view))
        XCTAssertEqual(coordinator.contentCharacter(at: view.contentOffset, in: view), single[2].location)

        // A jump within the same spread has no visible scroll to trigger a progress update.
        coordinator.scroll(to: single[3].location + 1, in: view)
        coordinator.advancePagedAutoRead(in: view, elapsed: 0.1)
        XCTAssertEqual(coordinator.positionForReflow(in: view), single[3].location + 1)
        reader.spreadGap = nil
        host.rootView = reader.frame(width: column.width, height: column.height).ignoresSafeArea()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await waitForPagination { total == 5 && page == 4 && position == single[3].location + 1 }

        coordinator.scroll(to: Int.max, in: view)
        try await waitForPagination { page == 5 && position == chapter.utf16.count - 1 }
    }

    func testHighlightTapOnRightColumnUsesBodyOffsetsAndSuppressesTurns() async throws {
        let text = String(repeating: "海边的灯塔🌊。\n", count: 60)
        let title = "第一章"
        let column = CGSize(width: 390, height: 600)
        let pages = pagedReader(text: text, title: title).speechPageRanges(viewport: column)
        XCTAssertGreaterThan(pages.count, 2)
        let source = (text as NSString).range(of: "灯塔", options: .literal, range: pages[1])
        XCTAssertNotEqual(source.location, NSNotFound)
        var mark = Bookmark(time: 12, bookName: "海边")
        mark.chapterPosition = source.location
        mark.selectionLength = source.length
        mark.bookText = "灯塔"
        mark.highlightColor = .mint
        mark.content = "光"
        var selected: ReaderTextSelection?
        var ranges: [NSRange] = []
        var reader = pagedReader(text: text, title: title, isSelectable: true,
                                 ranges: Binding(get: { ranges }, set: { ranges = $0 }))
        reader.spreadGap = 44
        reader.highlights = [ReaderHighlightSpan(chapterIndex: 0, bookmark: mark)]
        reader.onSelectionChange = { selected = $0 }
        let size = CGSize(width: 824, height: 600)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let host = UIHostingController(rootView: reader.frame(width: size.width, height: size.height).ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await waitForPagination { !ranges.isEmpty }
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        XCTAssertFalse(view.isSelectable)
        let displayed = source.location + title.utf16.count + 1
        XCTAssertNotNil(view.textStorage.attribute(.backgroundColor, at: displayed, effectiveRange: nil))
        XCTAssertNotNil(view.textStorage.attribute(.underlineStyle, at: displayed, effectiveRange: nil))
        let trailing = try XCTUnwrap(ReaderTextPage.layout(in: view, height: 568, paired: true).first?.trailing)
        let glyph = view.layoutManager.glyphIndexForCharacter(at: displayed)
        let rect = view.layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: view.textContainer)
        let point = CGPoint(x: 434 + view.textContainerInset.left + rect.midX,
                            y: view.textContainerInset.top + rect.midY - trailing.offset)
        XCTAssertTrue(coordinator.selectionController.tapped(at: point))
        XCTAssertEqual(selected?.range, source)
        XCTAssertEqual(selected?.existingBookmark, mark)
        XCTAssertTrue(try XCTUnwrap(selected?.anchorRect).contains(point))
        coordinator.turnPage(1)
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 0.5)
        XCTAssertTrue(coordinator.selectionController.tapped(at: .zero))
        XCTAssertNil(selected)
    }

    func testSpokenSpanAppliesDayNightEInkAndUpdatesInPlaceWithoutBreakingLayout() async throws {
        let image = #"<img src="https://media.invalid/icon.png">"#
        let firstLine = "第一段\(image)正在朗读。"
        let secondLine = "第二段准备接续朗读。"
        let text = firstLine + "\n" + secondLine + "\n" + String(repeating: "后续普通正文段落。\n", count: 25)
        let title = "第一章"
        let firstRange = (text as NSString).range(of: firstLine)
        let secondRange = (text as NSString).range(of: secondLine)
        var mark = Bookmark(time: 33, bookName: "朗读")
        mark.chapterPosition = 0
        mark.selectionLength = 3
        mark.bookText = "第一段"
        mark.highlightColor = .amber

        var ranges: [NSRange] = []
        var reader = pagedReader(text: text, title: title, ranges: Binding(get: { ranges }, set: { ranges = $0 }))
        reader.highlights = [ReaderHighlightSpan(chapterIndex: 0, bookmark: mark)]
        reader.spokenSpan = ReaderSpokenSpan(chapterIndex: 0, range: firstRange)
        let size = CGSize(width: 390, height: 700)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let host = UIHostingController(rootView: reader.frame(width: size.width, height: size.height).ignoresSafeArea())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await waitForPagination { !ranges.isEmpty }
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }

        let initialPages = ReaderTextPage.layout(in: view, height: size.height - 32)
        let bodyStart = title.utf16.count + 1
        let inline = ChapterInlineMedia(text)
        let firstChar = bodyStart + inline.displayedOffset(0)
        let attachmentChar = bodyStart + inline.displayedOffset(3)
        let afterImageChar = bodyStart + inline.displayedOffset(3 + image.utf16.count)
        let secondChar = bodyStart + inline.displayedOffset(secondRange.location)

        // Day mode colors spoken text red, skips inline image attachment, and keeps bookmark fill.
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: firstChar, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.dayText)
        XCTAssertNotNil(view.textStorage.attribute(.backgroundColor, at: firstChar, effectiveRange: nil))
        XCTAssertNotNil(view.textStorage.attribute(.attachment, at: attachmentChar, effectiveRange: nil))
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: attachmentChar, effectiveRange: nil) as? UIColor,
                       .black)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: afterImageChar, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.dayText)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: secondChar, effectiveRange: nil) as? UIColor,
                       .black)

        // Moving spokenSpan updates attributes in place without altering pagination.
        reader.spokenSpan = ReaderSpokenSpan(chapterIndex: 0, range: secondRange)
        host.rootView = reader.frame(width: size.width, height: size.height).ignoresSafeArea()
        host.view.layoutIfNeeded()
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: firstChar, effectiveRange: nil) as? UIColor,
                       .black)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: secondChar, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.dayText)
        let updatedPages = ReaderTextPage.layout(in: view, height: size.height - 32)
        XCTAssertEqual(updatedPages.map(\.characterRange), initialPages.map(\.characterRange))

        // Deferred render must not write a pending spokenSpan onto the stale textStorage.
        coordinator.needsDeferredRender = true
        coordinator.parent.spokenSpan = ReaderSpokenSpan(chapterIndex: 0, range: firstRange)
        coordinator.updateSpokenHighlight(in: view)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: firstChar, effectiveRange: nil) as? UIColor,
                       .black)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: secondChar, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.dayText)
        coordinator.needsDeferredRender = false

        // Stopping speech clears spoken highlight back to base foreground color.
        reader.spokenSpan = nil
        host.rootView = reader.frame(width: size.width, height: size.height).ignoresSafeArea()
        host.view.layoutIfNeeded()
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: secondChar, effectiveRange: nil) as? UIColor,
                       .black)

        // Dark paper uses night accent red (#FE4D55).
        var nightReader = pagedReader(text: text, title: title)
        nightReader.paperColor = .black
        nightReader.spokenSpan = ReaderSpokenSpan(chapterIndex: 0, range: secondRange)
        let nightDoc = nightReader.pagedDocument(title: title, text: text, index: 0, viewport: size)
        let nightPos = nightDoc.start + nightDoc.inline.displayedOffset(secondRange.location)
        XCTAssertEqual(nightDoc.view.textStorage.attribute(.foregroundColor, at: nightPos, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.nightText)

        // E-Ink mode keeps black foreground and adds a solid underline.
        let einkReader = ReaderTextView(
            text: text, title: title, previousTitle: nil, previousText: "", isPreviousReady: false,
            continuationTitle: nil, continuationText: "", isContinuationReady: false, isVolume: false,
            fontSize: 24, fontPath: "", letterSpacing: 0, lineSpacing: 8, paragraphSpacing: 12,
            paragraphIndent: "　　", paddingLeft: 18, paddingRight: 18, paddingTop: 16, paddingBottom: 16,
            headerInset: 0, footerInset: 0, fontWeight: 0, titleMode: 0, titleSize: 4,
            titleTopSpacing: 16, titleBottomSpacing: 24, underlineMode: 0, isSelectable: false,
            fullJustify: true, pageAnimation: 4, isEInkMode: true, clickActions: Array(repeating: 0, count: 9),
            backgroundColor: .white, foregroundColor: .black, requestedPosition: 0, jumpPosition: nil,
            renderRevision: 0, readerPosition: .constant(0), pageRanges: .constant([]),
            currentPage: .constant(1), totalPages: .constant(1), isAutoReading: false,
            isAutoReadPaused: false, isLoadingNextChapter: false, secondsPerScreen: 10,
            onReachedEnd: { _ in }, onReachedStart: { _ in }, onEnteredPrevious: { _ in },
            onEnteredContinuation: { _ in }, onDeferredRender: {}, onCancelNextLoading: {},
            onPageChanged: {}, onTapAction: { _ in },
            spokenSpan: ReaderSpokenSpan(chapterIndex: 0, range: secondRange)
        )
        let einkDoc = einkReader.pagedDocument(title: title, text: text, index: 0, viewport: size)
        let einkPos = einkDoc.start + einkDoc.inline.displayedOffset(secondRange.location)
        XCTAssertEqual(einkDoc.view.textStorage.attribute(.foregroundColor, at: einkPos, effectiveRange: nil) as? UIColor,
                       .black)
        XCTAssertEqual(einkDoc.view.textStorage.attribute(.underlineStyle, at: einkPos, effectiveRange: nil) as? Int,
                       NSUnderlineStyle.single.rawValue)
    }

    private func waitForPagination(file: StaticString = #filePath, line: UInt = #line,
                                   _ ready: () -> Bool) async throws {
        for _ in 0..<200 {
            if ready() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Pagination did not reach the expected state", file: file, line: line)
    }

    private func findTextView(_ view: UIView) -> UITextView? {
        (view as? UITextView) ?? view.subviews.lazy.compactMap(findTextView).first
    }

    func testTitleTopSpacingShiftsHeadingDownInPagedAndScrollLayouts() throws {
        let content = "正文第一段内容，用于验证标题上间距在首段时是否生效。"
        let title = "第一章 标题上间距"

        func pagedHeadingMetrics(spacing: Double) throws -> (baselineY: CGFloat, bodyMinY: CGFloat) {
            let reader = pagedReader(text: content, title: title, animation: 0, fontSize: 20, titleTopSpacing: spacing)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
            let host = UIHostingController(rootView: reader)
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            defer { window.isHidden = true }
            let view = try XCTUnwrap(findTextView(host.view))
            view.layoutManager.ensureLayout(for: view.textContainer)
            let text = view.attributedText.string as NSString
            let titleRange = text.range(of: title)
            let bodyRange = text.range(of: "正文第一段")
            XCTAssertEqual(titleRange.location, 0)
            XCTAssertNotEqual(bodyRange.location, NSNotFound)
            let titleGlyph = view.layoutManager.glyphIndexForCharacter(at: titleRange.location)
            let bodyGlyph = view.layoutManager.glyphIndexForCharacter(at: bodyRange.location)
            let baselineY = view.layoutManager.lineFragmentRect(forGlyphAt: titleGlyph, effectiveRange: nil).minY
                + view.layoutManager.location(forGlyphAt: titleGlyph).y
            let bodyMinY = view.layoutManager.lineFragmentRect(forGlyphAt: bodyGlyph, effectiveRange: nil).minY
            return (baselineY, bodyMinY)
        }

        let pagedZero = try pagedHeadingMetrics(spacing: 0)
        let pagedSpaced = try pagedHeadingMetrics(spacing: 36)
        XCTAssertEqual(pagedSpaced.baselineY - pagedZero.baselineY, 36, accuracy: 1, "titleTopSpacing must shift the chapter title baseline downward in paged mode (#44)")
        XCTAssertEqual(pagedSpaced.bodyMinY - pagedZero.bodyMinY, 36, accuracy: 1, "titleTopSpacing must push following body lines down in paged mode (#44)")

        func scrollHeadingMetrics(spacing: Double) throws -> (baselineY: CGFloat, bodyMinY: CGFloat) {
            let config = pagedReader(text: content, title: title, animation: 3, fontSize: 20, titleTopSpacing: spacing)
            let chapter = ReaderScrollChapter(id: 0, title: title, content: content)
            let layout = ReaderScrollChapterLayout(chapter: chapter, configuration: config, width: 350)
            layout.manager.ensureLayout(for: layout.container)
            let text = layout.storage.string as NSString
            let titleRange = text.range(of: title)
            let bodyRange = text.range(of: "正文第一段")
            XCTAssertEqual(titleRange.location, 0)
            XCTAssertNotEqual(bodyRange.location, NSNotFound)
            let titleGlyph = layout.manager.glyphIndexForCharacter(at: titleRange.location)
            let bodyGlyph = layout.manager.glyphIndexForCharacter(at: bodyRange.location)
            let baselineY = layout.manager.lineFragmentRect(forGlyphAt: titleGlyph, effectiveRange: nil).minY
                + layout.manager.location(forGlyphAt: titleGlyph).y
            let bodyMinY = layout.manager.lineFragmentRect(forGlyphAt: bodyGlyph, effectiveRange: nil).minY
            return (baselineY, bodyMinY)
        }

        let scrollZero = try scrollHeadingMetrics(spacing: 0)
        let scrollSpaced = try scrollHeadingMetrics(spacing: 36)
        XCTAssertEqual(scrollSpaced.baselineY - scrollZero.baselineY, 36, accuracy: 1, "titleTopSpacing must shift the chapter title baseline downward in continuous scroll mode (#44)")
        XCTAssertEqual(scrollSpaced.bodyMinY - scrollZero.bodyMinY, 36, accuracy: 1, "titleTopSpacing must push following body lines down in continuous scroll mode (#44)")
    }

    func testPageTurnDefersPageCallbacksDuringOverlayAndFlushesOnCompletion() async throws {
        let text = String(repeating: "横滑翻页时应避免在动画中途触发整个阅读页状态重绘。\n", count: 160)
        var currentPage = 1
        var totalPages = 1
        var position = 0
        var pageChangeCount = 0
        let flushed = expectation(description: "Deferred page turn callback flushed after cancelTurn")
        let reader = pagedReader(
            text: text,
            title: "流畅翻页",
            animation: 0,
            currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
            totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
            position: Binding(get: { position }, set: { position = $0 }),
            onPageChanged: {
                pageChangeCount += 1
                if pageChangeCount == 1 { flushed.fulfill() }
            }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        coordinator.scroll(to: 0, in: view)
        try await Task.sleep(nanoseconds: 50_000_000)
        pageChangeCount = 0

        coordinator.turnPage(1)
        XCTAssertNotNil(findPageTurnView(in: window))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(pageChangeCount, 0)

        coordinator.cancelTurn()
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(pageChangeCount, 1)
        XCTAssertEqual(currentPage, 2)
        XCTAssertGreaterThan(position, 0)
    }

    private func pagedReader(text: String, title: String, animation: Int = 4,
                             fontSize: Double = 32, lineSpacing: Double = 8, paragraphSpacing: Double = 12,
                             paddingLeft: Double = 18, paddingRight: Double = 18,
                             titleTopSpacing: Double = 16,
                             isSelectable: Bool = false, requestedPosition: Int = 0,
                             ranges: Binding<[NSRange]> = .constant([]),
                             currentPage: Binding<Int> = .constant(1),
                             totalPages: Binding<Int> = .constant(1),
                             position: Binding<Int> = .constant(0),
                             onPageChanged: @escaping () -> Void = {},
                             onReachedEnd: @escaping (Int) -> Void = { _ in }) -> ReaderTextView {
        ReaderTextView(
            text: text, title: title, previousTitle: nil, previousText: "", isPreviousReady: false,
            continuationTitle: nil, continuationText: "", isContinuationReady: false, isVolume: false,
            fontSize: fontSize, fontPath: "", letterSpacing: 0, lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing,
            paragraphIndent: "　　", paddingLeft: paddingLeft, paddingRight: paddingRight, paddingTop: 16, paddingBottom: 16,
            headerInset: 0, footerInset: 0, fontWeight: 0, titleMode: 0, titleSize: 4,
            titleTopSpacing: titleTopSpacing, titleBottomSpacing: 24, underlineMode: 0, isSelectable: isSelectable,
            fullJustify: true, pageAnimation: animation, isEInkMode: false, clickActions: Array(repeating: 0, count: 9),
            backgroundColor: .white, foregroundColor: .black, requestedPosition: requestedPosition, jumpPosition: nil,
            renderRevision: 0, readerPosition: position, pageRanges: ranges,
            currentPage: currentPage,
            totalPages: totalPages, isAutoReading: false,
            isAutoReadPaused: false, isLoadingNextChapter: false, secondsPerScreen: 10,
            onReachedEnd: onReachedEnd, onReachedStart: { _ in }, onEnteredPrevious: { _ in },
            onEnteredContinuation: { _ in }, onDeferredRender: {}, onCancelNextLoading: {},
            onPageChanged: onPageChanged, onTapAction: { _ in })
    }
}

private final class BackgroundPhotoProvider: NSItemProvider, @unchecked Sendable {
    let photoData: Data?
    let photoError: (any Error)?

    init(data: Data?, error: (any Error)? = nil) {
        photoData = data
        photoError = error
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var registeredTypeIdentifiers: [String] { ["public.png"] }

    override func loadDataRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void
    ) -> Progress {
        DispatchQueue.global(qos: .userInitiated).async { [photoData, photoError] in
            dispatchPrecondition(condition: .notOnQueue(.main))
            completionHandler(photoData, photoError)
        }
        return Progress(totalUnitCount: 1)
    }
}

@MainActor
final class ReadingPhotoPickerTests: XCTestCase {
    func testPhotoDataReturnedOnBackgroundQueueReachesMainActor() async throws {
        let expected = Data("photo-provider-data".utf8)
        let provider = BackgroundPhotoProvider(data: expected)
        let received = expectation(description: "Photo data delivered on main actor")
        let coordinator = ReadingPhotoPickerController.Coordinator { result in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(try? result?.get(), expected)
            received.fulfill()
        }

        coordinator.loadImage(from: provider)
        await fulfillment(of: [received], timeout: 5)
        withExtendedLifetime(coordinator) {}
    }

    func testPhotoProviderFailureOnBackgroundQueueReachesMainActor() async throws {
        let errors: [(any Error)?] = [CocoaError(.fileReadNoPermission), nil]
        for error in errors {
            let provider = BackgroundPhotoProvider(data: nil, error: error)
            let received = expectation(description: "Photo error delivered on main actor")
            let coordinator = ReadingPhotoPickerController.Coordinator { result in
                XCTAssertTrue(Thread.isMainThread)
                guard case .failure(let failure)? = result else {
                    XCTFail("Expected an import error")
                    received.fulfill()
                    return
                }
                XCTAssertEqual((failure as NSError).domain, NSCocoaErrorDomain)
                XCTAssertEqual((failure as NSError).code, (error as NSError?)?.code ?? NSFileReadCorruptFileError)
                received.fulfill()
            }

            coordinator.loadImage(from: provider)
            await fulfillment(of: [received], timeout: 5)
            withExtendedLifetime(coordinator) {}
        }
    }
}

@MainActor
final class ReaderBackgroundStoreTests: XCTestCase {
    func testLargeBackgroundIsDownsampledOnImportAndLegacyReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("background.jpg")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 4096, height: 3072), format: format).jpegData(withCompressionQuality: 0.9) { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4096, height: 3072))
        }

        for _ in 0..<3 {
            let imported = try ReaderBackgroundStore.save(data, to: target)
            XCTAssertEqual(imported.size.width, CGFloat(ReaderBackgroundStore.maximumPixelSize))
            XCTAssertEqual(imported.size.height / imported.size.width, 0.75, accuracy: 0.001)
            let restored = try XCTUnwrap(ReaderBackgroundStore.load(from: target))
            XCTAssertEqual(restored.size, imported.size)
        }
        try data.write(to: target)
        let legacy = try XCTUnwrap(ReaderBackgroundStore.load(from: target))
        XCTAssertEqual(legacy.size.width, CGFloat(ReaderBackgroundStore.maximumPixelSize))
    }

    func testCorruptReplacementPreservesExistingBackground() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("background.jpg")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        _ = try ReaderBackgroundStore.save(try XCTUnwrap(image.pngData()), to: target)
        let saved = try Data(contentsOf: target)

        XCTAssertThrowsError(try ReaderBackgroundStore.save(Data("not an image".utf8), to: target))
        XCTAssertEqual(try Data(contentsOf: target), saved)
        XCTAssertNotNil(ReaderBackgroundStore.load(from: target))
    }

    func testBackgroundPreservesPhotoOrientation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 60)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let saved = try ReaderBackgroundStore.save(data as Data, to: directory.appendingPathComponent("background.jpg"))
        XCTAssertEqual(saved.imageOrientation, .up)
        XCTAssertEqual(saved.size.height / saved.size.width, 2, accuracy: 0.001)
    }
}

@MainActor
final class ReaderBookmarkPersistenceTests: XCTestCase {
    func testChapterDraftCannotOverwriteAnotherChapterAndCanRecoverAfterFailedReset() async throws {
        struct PartialLoader: ChapterContentLoading {
            func loadContent(book: Book, chapter: BookChapter, source: BookSource, nextChapterURL: String?,
                             maxPages: Int) async -> ChapterContentReport {
                .init(content: "仅第一页", diagnostics: [
                    .init(severity: .error, code: "test", message: "页面加载失败", rule: chapter.url)
                ])
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = BookSource(bookSourceUrl: "source", bookSourceName: "源")
        let book = Book(bookUrl: "book", name: "书", origin: source.id)
        let chapters = (0...1).map { BookChapter(url: "c\($0)", title: "章节\($0)", bookUrl: book.bookUrl, index: $0) }
        let cache = ChapterContentCache(directory: directory)
        let reader = ReaderViewModel(book: book, chapters: chapters, initialIndex: 0, source: source,
                                     service: PartialLoader(), cache: cache)
        await reader.load(rules: [], forceRefresh: true, prefetchNextChapter: false)
        await reader.prepareContinuousReading(rules: [])
        XCTAssertNil(reader.chapterForProgress)
        try await reader.saveEditedContent("完整正文", for: chapters[0])
        XCTAssertEqual(reader.chapterForProgress, chapters[0])
        XCTAssertEqual(reader.scrollChapters.first?.content, "完整正文")
        XCTAssertNil(reader.scrollChapters.first?.error)
        XCTAssertTrue(reader.updateContinuousPosition(chapter: 1))
        do {
            try await reader.saveEditedContent("旧章草稿", for: chapters[0])
            XCTFail("A stale draft should not be saved")
        } catch ReaderViewModel.ChapterEditError.chapterChanged {}
        XCTAssertEqual(reader.content, "仅第一页")
        let entry = try await cache.load(bookURL: book.bookUrl, chapterURL: chapters[1].url)
        XCTAssertNil(entry)
    }

    func testFailedLoadCannotOverwriteReadingProgressBeforeRetry() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        var book = Book(bookUrl: file.absoluteString, name: "断点续读")
        book.charset = "UTF-8"
        book.durChapterPos = 12
        let chapter = BookChapter(url: "local:0", title: "第一章", bookUrl: book.bookUrl, index: 0)
        let next = BookChapter(url: "local:1", title: "第二章", bookUrl: book.bookUrl, index: 1)
        let reader = ReaderViewModel(book: book, chapters: [chapter, next], initialIndex: 0)
        XCTAssertNil(reader.chapterForProgress)
        await reader.load(rules: [])
        XCTAssertTrue(reader.hasLoadedCurrentChapter)
        XCTAssertNotNil(reader.currentChapterError)
        XCTAssertNil(reader.chapterForProgress)
        await reader.prepareContinuousReading(rules: [])
        XCTAssertNil(reader.chapterForProgress)

        try String(repeating: "恢复后的正文", count: 20).write(to: file, atomically: true, encoding: .utf8)
        await reader.retryContinuousChapter(index: 0, rules: [])
        XCTAssertEqual(reader.chapterForProgress, chapter)
        XCTAssertEqual(reader.requestedPosition, 12)
        XCTAssertTrue(reader.updateContinuousPosition(chapter: 1))
        XCTAssertNil(reader.chapterForProgress)
        XCTAssertEqual(reader.requestedPosition, 0)
    }

    func testBookmarkSurvivesNewActivityAndReaderInstances() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = FileReadingActivityRepository(
            bookmarksURL: directory.appendingPathComponent("bookmarks.json"),
            recordsURL: directory.appendingPathComponent("records.json")
        )
        let book = Book(bookUrl: "demo://saved-bookmark", name: "书", author: "作者")
        let chapters = [BookChapter(url: "demo://chapter", title: "第一章", bookUrl: book.bookUrl, index: 0)]
        let original = ReadingActivityModel(repository: repository, deviceID: "test")
        await original.load()
        await original.addBookmark(book: book, chapter: chapters[0], position: 40, content: String(repeating: "正文", count: 100))
        XCTAssertNil(original.errorMessage)

        let restored = ReadingActivityModel(repository: repository, deviceID: "test")
        await restored.load()
        let reader = ReaderViewModel(demoBook: book, chapters: chapters, initialIndex: 0, content: "正文")
        XCTAssertEqual(reader.bookmarks(at: 40, in: restored.bookmarks).count, 1)
        XCTAssertTrue(reader.bookmarks(at: 80, in: restored.bookmarks).isEmpty)
        await restored.removeBookmark(try XCTUnwrap(restored.bookmarks.first))
        XCTAssertTrue(reader.bookmarks(at: 40, in: restored.bookmarks).isEmpty)
    }
}

@MainActor
final class ReaderScrollGeometryTests: XCTestCase {
    func testSelectionAcrossInlineMediaUsesSourceRangeAndVisibleText() throws {
        let text = "风起<img src='https://media.invalid/image.png'>👨‍👩‍👧‍👦 春天"
        let chapter = ReaderScrollChapter(id: 7, title: "第一章", content: text)
        let family = (text as NSString).range(of: "👨‍👩‍👧‍👦")
        var mark = Bookmark(time: 1, bookName: "春")
        mark.highlightColor = .amber
        mark.selectionLength = NSMaxRange(family)
        mark.bookText = "风起👨‍👩‍👧‍👦"
        var config = configuration()
        let signature = config.highlightSignature
        config.highlights = [.init(chapterIndex: 7, bookmark: mark)]
        XCTAssertNotEqual(config.highlightSignature, signature)
        let layout = ReaderScrollChapterLayout(chapter: chapter, configuration: config, width: 390)
        let origin = CGPoint(x: layout.left, y: 1530)
        let fragment = ReaderTextFragment(chapterIndex: chapter.id, text: text, inline: layout.inline, bodyStart: layout.bodyStart,
                                          manager: layout.manager, container: layout.container, origin: origin,
                                          frame: CGRect(x: 0, y: origin.y, width: 390, height: 844))
        func point(_ index: Int) -> CGPoint {
            let glyph = layout.manager.glyphIndexForCharacter(at: index)
            let rect = layout.manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: layout.container)
            return CGPoint(x: origin.x + rect.midX, y: origin.y + rect.midY)
        }
        XCTAssertNil(fragment.hit(at: point(0)), "Headings must never become body selections")
        XCTAssertNil(fragment.hit(at: point(layout.bodyStart + 2)), "The inline image keeps its own action")
        let rendered = layout.bodyStart + layout.inline.displayedOffset(family.location)
        let hit = try XCTUnwrap(fragment.hit(at: point(rendered)))
        XCTAssertEqual(hit.source, family)
        let value = try XCTUnwrap(fragment.selection(at: hit, existingOnly: true))
        XCTAssertEqual(value.chapterIndex, chapter.id)
        XCTAssertEqual(value.range, NSRange(location: 0, length: NSMaxRange(family)))
        XCTAssertEqual(value.text, mark.bookText)
        XCTAssertTrue(fragment.rectangles(for: value.range).contains { $0.contains(point(rendered)) })
    }

    func testChapterCommentButtonAddsSpaceOnlyAfterTheLastTextBlock() throws {
        var text = chapter(3)
        let plain = ReaderScrollChapterLayout(chapter: text, configuration: configuration(), width: 390)
        text.hasComments = true
        let withComments = ReaderScrollChapterLayout(chapter: text, configuration: configuration(), width: 390)
        XCTAssertGreaterThan(plain.blocks.count, 1)
        XCTAssertEqual(plain.blocks.map(\.glyphRange), withComments.blocks.map(\.glyphRange))
        XCTAssertEqual(plain.blocks.map(\.top), withComments.blocks.map(\.top))
        XCTAssertEqual(plain.blocks.dropLast().map(\.height), withComments.blocks.dropLast().map(\.height))
        XCTAssertFalse(plain.blocks.contains(where: \.endsWithComments))
        XCTAssertFalse(withComments.blocks.dropLast().contains(where: \.endsWithComments))
        let last = try XCTUnwrap(withComments.blocks.last)
        XCTAssertTrue(last.endsWithComments)
        let plainLast = try XCTUnwrap(plain.blocks.last)
        XCTAssertEqual(last.height - plainLast.height, ReaderScrollChapterLayout.commentsHeight, accuracy: 0.01)
    }

    func testSpokenHighlightUpdatesInPlaceAcrossContinuousScrollLayout() throws {
        let first = "连续滚动第一段朗读文本。"
        let second = "连续滚动第二段朗读文本。"
        let body = first + "\n" + second
        let chapter = ReaderScrollChapter(id: 3, title: "第三章", content: body)
        let firstRange = (body as NSString).range(of: first)
        let secondRange = (body as NSString).range(of: second)

        var config = configuration()
        config.spokenSpan = ReaderSpokenSpan(chapterIndex: 3, range: firstRange)
        let layout = ReaderScrollChapterLayout(chapter: chapter, configuration: config, width: 390)
        let originalGlyphs = layout.blocks.map(\.glyphRange)
        let firstPos = layout.bodyStart + layout.inline.displayedOffset(firstRange.location)
        let secondPos = layout.bodyStart + layout.inline.displayedOffset(secondRange.location)

        XCTAssertEqual(layout.storage.attribute(.foregroundColor, at: firstPos, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.dayText)
        XCTAssertEqual(layout.storage.attribute(.foregroundColor, at: secondPos, effectiveRange: nil) as? UIColor,
                       .black)
        XCTAssertFalse(layout.updateSpokenHighlight(configuration: config))

        config.spokenSpan = ReaderSpokenSpan(chapterIndex: 3, range: secondRange)
        XCTAssertTrue(layout.updateSpokenHighlight(configuration: config))
        XCTAssertEqual(layout.storage.attribute(.foregroundColor, at: firstPos, effectiveRange: nil) as? UIColor,
                       .black)
        XCTAssertEqual(layout.storage.attribute(.foregroundColor, at: secondPos, effectiveRange: nil) as? UIColor,
                       ReaderSpokenHighlightPalette.dayText)
        XCTAssertEqual(layout.blocks.map(\.glyphRange), originalGlyphs)

        config.spokenSpan = nil
        XCTAssertTrue(layout.updateSpokenHighlight(configuration: config))
        XCTAssertEqual(layout.storage.attribute(.foregroundColor, at: secondPos, effectiveRange: nil) as? UIColor,
                       .black)
    }

    func testVisibleScrollBlockRefreshesAfterRetryAndEditWithTheSameID() throws {
        let failed = ReaderScrollChapter(id: 0, title: "第一章", content: "", error: "断网")
        let fixture = host(chapters: [failed], active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let path = IndexPath(item: 0, section: 0)
        func visibleText() throws -> String {
            let cell = try XCTUnwrap(fixture.view.cellForItem(at: path))
            return try XCTUnwrap(cell.contentView.subviews.first(where: { $0.accessibilityTraits.contains(.staticText) })?.accessibilityLabel)
        }
        XCTAssertTrue(try visibleText().contains("本章加载失败"))
        for text in ["重试成功的正文", "编辑后的正文"] {
            let chapter = ReaderScrollChapter(id: failed.id, title: failed.title, content: text)
            fixture.coordinator.parent = surface(chapters: [chapter], active: 0)
            fixture.coordinator.update(fixture.view)
            XCTAssertEqual(try visibleText(), failed.title + "\n" + text)
        }
    }

    func testVisibleNeighborCommentButtonUsesItsOwnChapterAfterReload() throws {
        var chapters = [0, 1].map { ReaderScrollChapter(id: $0, title: "第\($0)章", content: "相同正文") }
        let fixture = host(chapters: chapters, active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        var selected: [Int] = []
        let cellPath = IndexPath(item: 1, section: 0)
        func update(available: Bool) {
            chapters[1].hasComments = available
            fixture.coordinator.parent = surface(chapters: chapters, active: 0, onOpenComments: { selected.append($0) })
            fixture.coordinator.update(fixture.view)
            fixture.view.layoutIfNeeded()
        }

        update(available: true)
        let cell = try XCTUnwrap(fixture.view.cellForItem(at: cellPath))
        let button = try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? UIButton }.first)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.accessibilityValue, chapters[1].title)
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(selected, [1])
        update(available: false)
        XCTAssertTrue(button.isHidden)
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(selected, [1])
    }

    func testPrependingKeepsSecondLineOfWrappedHeadingInPlace() throws {
        let long = ReaderScrollChapter(id: 1, title: String(repeating: "海边的灯塔🌊", count: 10), content: chapter(1).content)
        let fixture = host(chapters: [long], active: 1)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let layout = try XCTUnwrap(view.collectionViewLayout as? ReaderContinuousLayout)
        let first = try XCTUnwrap(coordinator.blocks.first)
        let manager = first.chapter.manager
        var firstLine = NSRange()
        _ = manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: &firstLine)
        let second = NSMaxRange(firstLine)
        XCTAssertLessThan(manager.characterIndexForGlyph(at: second), first.chapter.bodyStart)
        let y = manager.lineFragmentRect(forGlyphAt: second, effectiveRange: nil).midY
        view.setContentOffset(CGPoint(x: 0, y: layout.frames[0].minY + y - 16), animated: false)
        let before = layout.frames[0].minY - view.contentOffset.y
        coordinator.parent = surface(chapters: [chapter(0), long], active: 1)
        coordinator.update(view)
        let row = try XCTUnwrap(coordinator.blocks.firstIndex { $0.id == first.id })
        XCTAssertEqual(layout.frames[row].minY - view.contentOffset.y, before, accuracy: 1 / fixture.window.screen.scale)
    }

    func testPrependingAndRecyclingStayWithinOnePhysicalPixel() async throws {
        let chapters = (4...6).map { chapter($0) }
        let fixture = host(chapters: chapters, active: 5)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let layout = view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(coordinator.blocks.firstIndex { $0.chapter.chapter.id == 5 })
        let id = coordinator.blocks[row].id
        view.setContentOffset(CGPoint(x: 0, y: layout.frames[row].minY + 71.25), animated: false)
        let screenY = layout.frames[row].minY - view.contentOffset.y
        let chapterLayout = coordinator.blocks[row].chapter

        coordinator.parent = surface(chapters: [chapter(2), chapter(3)] + chapters, active: 5)
        coordinator.update(view)
        let insertedRow = try XCTUnwrap(coordinator.blocks.firstIndex { $0.id == id })
        XCTAssertEqual(layout.frames[insertedRow].minY - view.contentOffset.y, screenY, accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(coordinator.blocks[insertedRow].chapter === chapterLayout)

        coordinator.parent = surface(chapters: [chapter(5), chapter(6), chapter(7)], active: 5)
        coordinator.update(view)
        let recycledRow = try XCTUnwrap(coordinator.blocks.firstIndex { $0.id == id })
        XCTAssertEqual(layout.frames[recycledRow].minY - view.contentOffset.y, screenY, accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(coordinator.blocks[recycledRow].chapter === chapterLayout)
    }

    func testAppendingAndNaturalChapterChangesDoNotRebuildVisibleText() async throws {
        let chapters = (0...2).map { chapter($0) }
        let fixture = host(chapters: chapters, active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let original = try XCTUnwrap(coordinator.blocks.first?.chapter)
        view.setContentOffset(CGPoint(x: 0, y: 123.75), animated: false)
        let offset = view.contentOffset
        coordinator.parent = surface(chapters: chapters + [chapter(3), chapter(4)], active: 1)
        coordinator.update(view)
        XCTAssertEqual(view.contentOffset.y, offset.y, accuracy: 0.01)
        XCTAssertTrue(coordinator.blocks[0].chapter === original)
        XCTAssertEqual(Set(coordinator.blocks.map { $0.chapter.chapter.id }), Set(0...4))
    }

    func testReflowKeepsTheSameTextLineAtTheSameScreenPosition() async throws {
        let fixture = host(chapters: [chapter(0), chapter(1)], active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let old = try XCTUnwrap(coordinator.blocks.first?.chapter)
        let glyph = old.manager.glyphIndexForCharacter(at: old.bodyStart + 200)
        let lineY = old.manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        let startOfLine = old.manager.characterIndexForGlyph(at: old.manager.glyphIndex(
            for: CGPoint(x: 0, y: lineY + 0.5), in: old.container))
        let layout = view.collectionViewLayout as! ReaderContinuousLayout
        let chapterY = layout.frames[0].minY
        view.setContentOffset(CGPoint(x: 0, y: chapterY + lineY + 3.25), animated: false)
        let previousScreenY = chapterY + lineY - view.contentOffset.y
        coordinator.parent = surface(chapters: [chapter(0), chapter(1)], active: 0, fontSize: 25)
        coordinator.update(view)
        let new = try XCTUnwrap(coordinator.blocks.first?.chapter)
        let newGlyph = new.manager.glyphIndexForCharacter(at: startOfLine)
        let newLineY = new.manager.lineFragmentRect(forGlyphAt: newGlyph, effectiveRange: nil).minY
        XCTAssertEqual(layout.frames[0].minY + newLineY - view.contentOffset.y, previousScreenY, accuracy: 1 / fixture.window.screen.scale)
    }

    func testWidthChangesPreserveTheReadingAnchorUntilTheNextScroll() async throws {
        let chapters = [chapter(0), chapter(1)]
        let fixture = host(chapters: chapters, active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let layout = try XCTUnwrap(view.collectionViewLayout as? ReaderContinuousLayout)
        let pixel = 1 / max(view.traitCollection.displayScale, 1)
        func resize(_ width: CGFloat) async {
            view.frame.size.width = width
            view.setNeedsLayout()
            view.layoutIfNeeded()
            await Task.yield()
            XCTAssertEqual(layout.frames[0].width, width, accuracy: pixel)
        }

        let chapterLayout = try XCTUnwrap(coordinator.blocks.first?.chapter)
        let glyph = chapterLayout.manager.glyphIndexForCharacter(at: chapterLayout.bodyStart + 1000)
        let lineY = chapterLayout.manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        view.setContentOffset(CGPoint(x: 0, y: layout.frames[0].minY + lineY + 3), animated: false)
        let narrowOffset = view.contentOffset.y
        await resize(780)
        XCTAssertLessThan(view.contentOffset.y, narrowOffset)
        coordinator.parent = surface(chapters: chapters + [chapter(2)], active: 0)
        coordinator.update(view)
        await resize(390)
        XCTAssertEqual(view.contentOffset.y, narrowOffset, accuracy: pixel)

        await resize(780)
        view.setContentOffset(CGPoint(x: 0, y: view.contentOffset.y + 350), animated: false)
        let scrolledOffset = view.contentOffset.y
        await resize(390)
        XCTAssertGreaterThan(view.contentOffset.y, narrowOffset)
        await resize(780)
        XCTAssertEqual(view.contentOffset.y, scrolledOffset, accuracy: pixel)
    }

    func testChunksCoverAllGlyphsAndDoNotRetainTheirChapter() async {
        weak var released: ReaderScrollChapterLayout?
        autoreleasepool {
            let layout = ReaderScrollChapterLayout(chapter: chapter(0), configuration: configuration(), width: 390)
            released = layout
            XCTAssertGreaterThan(layout.blocks.count, 2)
            var nextGlyph = 0
            for block in layout.blocks {
                XCTAssertEqual(block.glyphRange.location, nextGlyph)
                XCTAssertGreaterThan(block.height, 0)
                nextGlyph = NSMaxRange(block.glyphRange)
            }
            XCTAssertEqual(nextGlyph, layout.manager.numberOfGlyphs)
            XCTAssertTrue(layout.storage.string.contains("👨‍👩‍👧‍👦"))
        }
        XCTAssertNil(released, "Recycled TextKit chapter layouts must be released")
    }

    func testShortLastChapterCanReachTheTopWithoutChangingTheRequestedChapter() async throws {
        let short = ReaderScrollChapter(id: 8, title: "短章", content: "仅一行正文")
        let fixture = host(chapters: [chapter(7), short], active: 8)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let layout = fixture.view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(fixture.coordinator.blocks.firstIndex { $0.chapter.chapter.id == 8 })
        XCTAssertEqual(fixture.view.contentOffset.y, layout.frames[row].minY, accuracy: 1 / fixture.window.screen.scale)
    }

    func testRepeatedShortChapterPrependingDoesNotAccumulateOffsetDrift() async throws {
        func short(_ index: Int) -> ReaderScrollChapter {
            .init(id: index, title: "第\(index + 1)章 · 连续阅读", content: "短章正文，继续向下可以自然读到下一章。")
        }
        let fixture = host(chapters: (20...22).map(short), active: 20)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        for first in stride(from: 19, through: 0, by: -1) {
            fixture.coordinator.parent = surface(chapters: (first...22).map(short), active: 20)
            fixture.coordinator.update(fixture.view)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let layout = fixture.view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(fixture.coordinator.blocks.firstIndex { $0.chapter.chapter.id == 20 })
        XCTAssertEqual(fixture.view.contentOffset.y, layout.frames[row].minY,
                       accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(fixture.view.accessibilityValue?.contains("chapter=20 ") == true,
                      fixture.view.accessibilityValue ?? "Missing viewport report")
    }

    func testLayoutWithPendingFramesOnlyReturnsCommittedRows() throws {
        let fixture = host(chapters: [chapter(0)], active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let layout = try XCTUnwrap(fixture.view.collectionViewLayout as? ReaderContinuousLayout)
        let committed = fixture.view.numberOfItems(inSection: 0)
        XCTAssertEqual(layout.frames.count, committed)
        let last = try XCTUnwrap(layout.frames.last)
        let pending = last.offsetBy(dx: 0, dy: last.height)
        // During a batch insert the new geometry can precede UIKit's item count.
        layout.install(frames: layout.frames + [pending], size: CGSize(width: last.width, height: pending.maxY), correction: 0)
        let attributes = try XCTUnwrap(layout.layoutAttributesForElements(in: last.union(pending)))
        XCTAssertEqual(attributes.map(\.indexPath.item), [committed - 1])
        XCTAssertNil(layout.layoutAttributesForItem(at: IndexPath(item: committed, section: 0)))
        XCTAssertNil(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 1)))
    }

    func testFractionalPixelBoundariesBelongToTheFollowingRow() {
        let layout = ReaderContinuousLayout()
        let frames = (0..<100).map { CGRect(x: 0, y: CGFloat($0 * 5) / 3, width: 390, height: 5.0 / 3) }
        layout.install(frames: frames, size: CGSize(width: 390, height: 500.0 / 3), correction: 0)
        for index in frames.indices {
            XCTAssertEqual(layout.row(at: frames[index].minY), index)
        }
    }

    func testPrependingPreservesTheChapterBelowTopPadding() async throws {
        func short(_ index: Int) -> ReaderScrollChapter {
            .init(id: index, title: "短章\(index)", content: "短章正文")
        }
        let fixture = host(chapters: [short(20)], active: 20)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        // A short initial chapter can settle at offset zero with its heading
        // still below the reading area's top padding.
        fixture.view.setContentOffset(.zero, animated: false)
        fixture.coordinator.parent = surface(chapters: (19...21).map(short), active: 20)
        fixture.coordinator.update(fixture.view)
        try await Task.sleep(nanoseconds: 10_000_000)
        let layout = fixture.view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(fixture.coordinator.blocks.firstIndex { $0.chapter.chapter.id == 20 })
        XCTAssertEqual(layout.frames[row].minY - fixture.view.contentOffset.y, 16,
                       accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(fixture.view.accessibilityValue?.contains("chapter=20 ") == true,
                      fixture.view.accessibilityValue ?? "Missing viewport report")
    }

    private func chapter(_ index: Int) -> ReaderScrollChapter {
        .init(id: index, title: "第\(index)章", content: String(repeating: "正文包含中文、英文 words 与家庭表情👨‍👩‍👧‍👦，用于验证连续阅读的排版和位置。\n", count: 100))
    }

    private func host(chapters: [ReaderScrollChapter], active: Int) -> (window: UIWindow, view: ReaderScrollCollectionView, coordinator: ReaderScrollView.Coordinator) {
        let parent = surface(chapters: chapters, active: active)
        let coordinator = parent.makeCoordinator()
        let view = coordinator.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        controller.view.addSubview(view)
        view.frame = window.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        coordinator.update(view)
        view.layoutIfNeeded()
        return (window, view, coordinator)
    }

    private func surface(chapters: [ReaderScrollChapter], active: Int, fontSize: Double = 20,
                         onOpenComments: @escaping (Int) -> Void = { _ in }) -> ReaderScrollView {
        .init(configuration: configuration(fontSize: fontSize), chapters: chapters,
              resetID: 0, activeIndex: active, loadingAhead: false, loadingBehind: false,
              onNeedChapters: { _ in }, onPositionChanged: { _, _ in },
              onRetainChapters: { _ in }, onOpenComments: onOpenComments)
    }

    private func configuration(fontSize: Double = 20) -> ReaderTextView {
        .init(text: "", title: "", previousTitle: nil, previousText: "", isPreviousReady: false,
              continuationTitle: nil, continuationText: "", isContinuationReady: false, isVolume: false,
              fontSize: fontSize, fontPath: "", letterSpacing: 0, lineSpacing: 8, paragraphSpacing: 12,
              paragraphIndent: "　　", paddingLeft: 20, paddingRight: 20, paddingTop: 16, paddingBottom: 16,
              headerInset: 0, footerInset: 0, fontWeight: 0, titleMode: 0, titleSize: 4,
              titleTopSpacing: 16, titleBottomSpacing: 24, underlineMode: 0, isSelectable: false,
              fullJustify: true, pageAnimation: 3, isEInkMode: false, clickActions: Array(repeating: 0, count: 9),
              backgroundColor: .white, foregroundColor: .black, requestedPosition: 0, jumpPosition: nil,
              renderRevision: 0, readerPosition: .constant(0), pageRanges: .constant([]),
              currentPage: .constant(1), totalPages: .constant(1), isAutoReading: false,
              isAutoReadPaused: false, isLoadingNextChapter: false, secondsPerScreen: 10,
              onReachedEnd: { _ in }, onReachedStart: { _ in }, onEnteredPrevious: { _ in },
              onEnteredContinuation: { _ in }, onDeferredRender: {}, onCancelNextLoading: {},
              onPageChanged: {}, onTapAction: { _ in })
    }
}

@MainActor
final class ReaderComicGeometryTests: XCTestCase {
    func testRestoresImageOffsetAndKeepsAspectRatioAfterWidthChange() async throws {
        let data = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 240)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 240))
        }.pngData()!
        let address = "data:image/png;base64," + data.base64EncodedString()
        let content = Array(repeating: "<img src=\"\(address)\">", count: 4).joined(separator: "\n")
        let blocks = ChapterImageParser().blocks(in: content, baseURL: nil)
        let requested = blocks[1].range.location + blocks[1].range.length / 2
        var lastPosition = 0
        var lastPage = 0
        let book = Book(bookUrl: "comic", name: "漫画", origin: "https://comic.invalid")
        let chapter = BookChapter(url: "https://comic.invalid/chapter", title: "第一话", bookUrl: book.bookUrl, index: 0)
        let reader = ReaderComicView(blocks: blocks,
            source: BookSource(bookSourceUrl: book.origin, bookSourceName: "测试源"), book: book, chapter: chapter,
            background: .white, foreground: .black, fontSize: 20, requestedPosition: requested, jumpPosition: nil,
            onPosition: { position, page, count in lastPosition = position; lastPage = page; XCTAssertEqual(count, 4) }, onTap: {})
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        func table(in view: UIView) -> UITableView? {
            if let table = view as? UITableView { return table }
            return view.subviews.compactMap { table(in: $0) }.first
        }
        let view = try XCTUnwrap(table(in: host.view))
        for _ in 0..<60 {
            if abs(view.rectForRow(at: IndexPath(row: 1, section: 0)).height - view.bounds.width * 2) < 1 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(view.rectForRow(at: IndexPath(row: 1, section: 0)).height, view.bounds.width * 2, accuracy: 1)
        XCTAssertEqual(lastPage, 2)
        XCTAssertEqual(lastPosition, requested, accuracy: 2)
        host.view.frame.size.width = 600
        host.view.layoutIfNeeded()
        for _ in 0..<30 {
            if abs(view.rectForRow(at: IndexPath(row: 1, section: 0)).height - view.bounds.width * 2) < 1 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(view.rectForRow(at: IndexPath(row: 1, section: 0)).height, view.bounds.width * 2, accuracy: 1)
        XCTAssertEqual(lastPosition, requested, accuracy: 2)
        view.delegate?.scrollViewWillBeginDragging?(view)
        view.setContentOffset(CGPoint(x: 0, y: view.rectForRow(at: IndexPath(row: 2, section: 0)).minY + 40), animated: false)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(lastPage, 3)
        XCTAssertGreaterThan(lastPosition, blocks[2].range.location)
    }

    func testHorizontalHardwareTurnsPreserveLogicalPagesInBothDirections() async throws {
        for mode in [ComicReadingMode.leftToRight, .rightToLeft] {
            var page = 0
            var chapters: [Int] = []
            let (window, view, input) = try presentComic(mode, page: 2, onPage: { page = $0 },
                                                        onChapter: { chapters.append($0) })
            defer { window.isHidden = true }
            let collection = try XCTUnwrap(view as? UICollectionView)
            try await waitForComic { collection.bounds.width > 0 && input.turn != nil }
            let pages = mode == .leftToRight ? [2, 1, 2, 3, 4] : [2, 3, 2, 1]
            for (index, expected) in pages.enumerated() {
                if index > 0 { input.turn?(expected - pages[index - 1]) }
                let physical = mode == .leftToRight ? expected - 1 : 4 - expected
                let offset = CGFloat(physical) * collection.bounds.width
                try await waitForComic { page == expected && abs(collection.contentOffset.x - offset) < 0.5 }
                XCTAssertTrue(chapters.isEmpty)
            }
            let boundary = mode == .leftToRight ? 1 : -1
            input.turn?(boundary)
            try await waitForComic { chapters == [boundary] }
        }
    }

    func testVerticalHardwareTurnsByScreenAndCrossesChapterEdges() async throws {
        for boundary in [-1, 1] {
            var chapters: [Int] = []
            var page = 0
            let (window, view, input) = try presentComic(.vertical, onPage: { page = $0 },
                                                        onChapter: { chapters.append($0) })
            defer { window.isHidden = true }
            let table = try XCTUnwrap(view as? UITableView)
            try await waitForComic { page == 1 && input.turn != nil }
            if boundary < 0 {
                input.turn?(1)
                try await waitForComic { abs(table.contentOffset.y - table.bounds.height) < 0.5 }
                input.turn?(-1)
                try await waitForComic { abs(table.contentOffset.y) < 0.5 }
            } else {
                table.contentOffset.y = table.contentSize.height - table.bounds.height
            }
            XCTAssertTrue(chapters.isEmpty)
            input.turn?(boundary)
            try await waitForComic { chapters == [boundary] }
        }
    }

    func testSwitchingLayoutsKeepsTheLastShortImageAfterManualPaging() async throws {
        var page = 0
        let (window, view, input) = try presentComic(.leftToRight, page: 3, onPage: { page = $0 })
        defer { window.isHidden = true }
        let host = try XCTUnwrap(window.rootViewController as? UIHostingController<ReaderComicView>)
        let pager = try XCTUnwrap(view as? UICollectionView)
        try await waitForComic { page == 3 }
        input.turn?(1)
        try await waitForComic { page == 4 && abs(pager.contentOffset.x - 3 * pager.bounds.width) < 0.5 }
        host.rootView.mode = .vertical
        try await waitForComic {
            guard let table = self.comicScroll(in: window) as? UITableView else { return false }
            return table.contentSize.height > 0 &&
                abs(table.contentOffset.y + table.bounds.height - table.contentSize.height) < 0.5
        }
        host.rootView.mode = .rightToLeft
        try await waitForComic {
            guard let pages = self.comicScroll(in: window) as? UICollectionView else { return false }
            return pages.bounds.width > 0 && pages.contentOffset.x == 0 && page == 4
        }
        input.turn?(-1)
        try await waitForComic { page == 3 }
    }

    func testVerticalComicSupportsZoomAndDraggingPausesAutoPaging() async throws {
        var paused = false
        let (window, view, _) = try presentComic(.vertical, onPause: { paused = true })
        defer { window.isHidden = true }
        let table = try XCTUnwrap(view as? UITableView)
        var ancestor = table.superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        let zoom = try XCTUnwrap(ancestor as? UIScrollView)
        XCTAssertEqual(zoom.minimumZoomScale, 1)
        XCTAssertEqual(zoom.maximumZoomScale, 3)
        XCTAssertFalse(paused)
        table.delegate?.scrollViewWillBeginDragging?(table)
        try await waitForComic { paused }
        zoom.setZoomScale(2, animated: false)
        XCTAssertEqual(zoom.zoomScale, 2)
        zoom.setZoomScale(1, animated: false)
        XCTAssertEqual(zoom.zoomScale, 1)
        XCTAssertTrue(table.isScrollEnabled)
    }

    func testMangaAutoPagingContinuesInSourceOrderAndStopsForZoom() async throws {
        var page = 0
        var paused = false
        let (window, view, _) = try presentComic(.rightToLeft, page: 2, onPage: { page = $0 },
                                                onPause: { paused = true })
        defer { window.isHidden = true }
        let pager = try XCTUnwrap(view as? UICollectionView)
        let path = IndexPath(item: 1, section: 0)
        try await waitForComic {
            page == 3 && abs(pager.contentOffset.x - pager.bounds.width) < 0.5 && pager.cellForItem(at: path) != nil
        }
        let cell = try XCTUnwrap(pager.cellForItem(at: path))
        let zoom = try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? UIScrollView }.first)
        zoom.setZoomScale(2, animated: false)
        XCTAssertTrue(paused)
        XCTAssertFalse(pager.isScrollEnabled)
        zoom.setZoomScale(1, animated: false)
        XCTAssertTrue(pager.isScrollEnabled)
    }

    func testAutomaticTurnAtLastImageRequestsNextChapter() async throws {
        var chapters: [Int] = []
        let (window, _, _) = try presentComic(.leftToRight, page: 4, onChapter: { chapters.append($0) }, onPause: {})
        defer { window.isHidden = true }
        try await waitForComic { chapters == [1] }
    }

    private func presentComic(_ mode: ComicReadingMode, page: Int = 1,
                              onPage: @escaping (Int) -> Void = { _ in },
                              onChapter: @escaping (Int) -> Void = { _ in },
                              onPause: (() -> Void)? = nil) throws -> (UIWindow, UIScrollView, ReaderPageInput) {
        let png = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 14)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 10, height: 14))
        }
        let tag = "<img src='data:image/png;base64," + png.base64EncodedString() + "'>"
        let blocks = ChapterImageParser().blocks(in: String(repeating: tag, count: 4), baseURL: nil)
        let book = Book(bookUrl: "comic", name: "漫画", origin: "https://comic.invalid")
        let input = ReaderPageInput()
        let reader = ReaderComicView(blocks: blocks,
            source: BookSource(bookSourceUrl: book.origin, bookSourceName: "测试源"), book: book,
            chapter: BookChapter(url: book.origin + "/1", title: "第一话", bookUrl: book.bookUrl, index: 0),
            background: .white, foreground: .black, fontSize: 20,
            requestedPosition: blocks[page - 1].range.location, jumpPosition: nil,
            onPosition: { _, page, total in XCTAssertEqual(total, 4); onPage(page) }, onTap: {},
            mode: mode, hardwareInput: input, autoPaging: onPause != nil, secondsPerScreen: 1,
            onPauseAutoPaging: onPause ?? {}, onChapter: onChapter)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: reader)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return (window, try XCTUnwrap(comicScroll(in: window)), input)
    }

    private func comicScroll(in view: UIView) -> UIScrollView? {
        if view.accessibilityIdentifier == "reader.comic" { return view as? UIScrollView }
        return view.subviews.lazy.compactMap(comicScroll(in:)).first
    }

    private func waitForComic(file: StaticString = #filePath, line: UInt = #line,
                              _ ready: () -> Bool) async throws {
        for _ in 0..<150 {
            if ready() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Comic did not reach the expected state", file: file, line: line)
    }
}

@MainActor
final class ReaderInlineInteractionTests: XCTestCase {
    func testRemoteIllustrationAndVectorActionShareOneTextLayout() async throws {
        struct Transport: HTTPTransport {
            let png: Data
            func data(for request: URLRequest) async throws -> HTTPResponse {
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(url.lastPathComponent, "illustration.png")
                return .init(data: png, statusCode: 200, headers: [:], finalURL: url)
            }
        }

        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="30"><rect width="120" height="30" fill="red"/></svg>"#
        let body = "开头🌱<img src='data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()
            + #",{"click":"showDiscussion()","style":"TEXT"}'>插图<img src="https://media.invalid/illustration.png">结尾"#
        let source = BookSource(bookSourceUrl: "https://media.invalid", bookSourceName: "图文")
        let book = Book(bookUrl: "https://media.invalid/novel", name: "插画集", author: "", origin: source.id)
        let chapter = BookChapter(url: book.bookUrl + "/1", title: "春日", bookUrl: book.bookUrl, index: 0)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 60)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 30, height: 60))
        }
        let library = ReaderMediaLibrary(loader: .init(transport: Transport(png: png)))
        await library.prepare([.init(id: 0, title: chapter.title, content: body)], directory: [chapter], book: book, source: source)
        var tapped: String?
        let display = library.presentation { index, item in
            XCTAssertEqual(index, 0)
            tapped = item.action
        }
        let doc = display.document(body, chapter: 0)
        let rich = display.render(body, inline: doc, attributes: [.font: UIFont.systemFont(ofSize: 18)],
                                  width: 300, chapter: 0)
        XCTAssertEqual(rich.string, "开头🌱\u{fffc}插图\u{fffc}结尾")
        let storage = NSTextStorage(attributedString: rich)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 300, height: 900))
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        manager.ensureLayout(for: container)
        let items = doc.items
        XCTAssertEqual(items.count, 2)
        for (index, item) in items.enumerated() {
            let location = doc.displayedOffset(item.range.location)
            let token = try XCTUnwrap(rich.attribute(.attachment, at: location, effectiveRange: nil) as? NSTextAttachment)
            let image = try XCTUnwrap(token.image)
            XCTAssertEqual(image.size.width / image.size.height, index == 0 ? 4 : 0.5, accuracy: 0.1)
            let glyph = manager.glyphIndexForCharacter(at: location)
            let frame = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            XCTAssertEqual(display.activate(at: CGPoint(x: frame.midX, y: frame.midY), manager: manager, container: container),
                           index == 0)
        }
        XCTAssertEqual(tapped, "showDiscussion()")
    }
}

extension ReaderInlineInteractionTests {
    func testAuthenticatedScriptBrowserFinishesOnDismissal() async throws {
        let session = SourceInteractionSession()
        let source = BookSource(bookSourceUrl: "https://reader.invalid", bookSourceName: "表单测试")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: Text("账户").sourceInteraction(session, source: source))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        await Task.yield()
        let page = Data("<html><body>account-ready</body></html>".utf8).base64EncodedString()
        let job = Task {
            try await session.evaluator.evaluateAsync(script: "java.startBrowserAwait(result, '账户').body()",
                                                      result: .string("data:text/html;base64," + page),
                                                      executionContext: .init(source: source))
        }
        defer { job.cancel() }
        func browser(in controller: UIViewController) -> UINavigationController? {
            if let nav = controller as? UINavigationController, nav.topViewController?.view is WKWebView { return nav }
            return controller.children.lazy.compactMap(browser(in:)).first
        }
        var presented: UINavigationController?
        for _ in 0..<120 {
            if let sheet = host.presentedViewController, let nav = browser(in: sheet),
               let web = nav.topViewController?.view as? WKWebView,
               (try? await web.evaluateJavaScript("document.body.textContent") as? String) == "account-ready" {
                presented = nav
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let done = try XCTUnwrap(presented?.topViewController?.navigationItem.rightBarButtonItem)
        let selector = try XCTUnwrap(done.action)
        XCTAssertTrue(UIApplication.shared.sendAction(selector, to: done.target, from: done, for: nil))
        let reply = try await job.value
        XCTAssertTrue(reply.value.stringValue.contains("account-ready"))
        XCTAssertFalse(session.isPresenting)
    }

    func testScriptToastDoesNotBlockStartBrowserAwait() async throws {
        let session = SourceInteractionSession()
        let source = BookSource(bookSourceUrl: "https://reader.invalid", bookSourceName: "验证码弹窗测试")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: Text("登录").sourceInteraction(session, source: source))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        await Task.yield()
        let page = Data("<html><body>captcha-page</body></html>".utf8).base64EncodedString()
        let job = Task {
            try await session.evaluator.evaluateAsync(
                script: "java.toast('获取验证码中'); java.startBrowserAwait(result, '登录验证').body()",
                result: .string("data:text/html;base64," + page),
                executionContext: .init(source: source)
            )
        }
        defer { job.cancel() }
        func browser(in controller: UIViewController) -> UINavigationController? {
            if let nav = controller as? UINavigationController, nav.topViewController?.view is WKWebView { return nav }
            return controller.children.lazy.compactMap(browser(in:)).first
        }
        var presented: UINavigationController?
        for _ in 0..<120 {
            if let sheet = host.presentedViewController, let nav = browser(in: sheet),
               let web = nav.topViewController?.view as? WKWebView,
               (try? await web.evaluateJavaScript("document.body.textContent") as? String) == "captcha-page" {
                presented = nav
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let nav = try XCTUnwrap(presented, "java.toast before java.startBrowserAwait must not block sheet presentation (#45)")
        let done = try XCTUnwrap(nav.topViewController?.navigationItem.rightBarButtonItem)
        let selector = try XCTUnwrap(done.action)
        XCTAssertTrue(UIApplication.shared.sendAction(selector, to: done.target, from: done, for: nil))
        let reply = try await job.value
        XCTAssertTrue(reply.value.stringValue.contains("captcha-page"))
        XCTAssertFalse(session.isPresenting)
    }

    func testScriptToastAndVerificationCodeSheetResolvesEnteredCode() async throws {
        let session = SourceInteractionSession()
        let source = BookSource(bookSourceUrl: "https://captcha.invalid", bookSourceName: "图形验证码测试")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: Text("登录").sourceInteraction(session, source: source))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        await Task.yield()

        let png = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 32)).pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 32))
        }
        let dataURL = "data:image/png;base64," + png.base64EncodedString()
        let job = Task {
            try await session.evaluator.evaluateAsync(
                script: "java.toast('获取验证码中'); java.getVerificationCode(result)",
                result: .string(dataURL),
                executionContext: .init(source: source)
            )
        }
        defer { job.cancel() }

        func findTextField(in view: UIView) -> UITextField? {
            if let field = view as? UITextField { return field }
            return view.subviews.lazy.compactMap(findTextField(in:)).first
        }
        func findImageView(in view: UIView) -> UIImageView? {
            if let imageView = view as? UIImageView, imageView.image != nil { return imageView }
            return view.subviews.lazy.compactMap(findImageView(in:)).first
        }

        var field: UITextField?
        var decodedImage = false
        for _ in 0..<120 {
            if let sheetView = host.presentedViewController?.view {
                sheetView.layoutIfNeeded()
                field = findTextField(in: sheetView)
                decodedImage = findImageView(in: sheetView) != nil
                if field != nil && decodedImage { break }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let input = try XCTUnwrap(field, "SourceVerificationCodeSheet text field should present after java.toast (#45)")
        XCTAssertTrue(decodedImage, "Captcha data URL image should decode and render")
        input.becomeFirstResponder()
        input.text = "7391"
        input.sendActions(for: .editingChanged)
        NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: input)
        try await Task.sleep(nanoseconds: 100_000_000)

        // Trigger SwiftUI .onSubmit via editingDidEndOnExit / delegate, or tap the 确定 toolbar button.
        input.sendActions(for: .editingDidEndOnExit)
        _ = input.delegate?.textFieldShouldReturn?(input)
        try await Task.sleep(nanoseconds: 150_000_000)
        if session.isPresenting, let presented = host.presentedViewController {
            func findNavigationController(in controller: UIViewController) -> UINavigationController? {
                if let nav = controller as? UINavigationController { return nav }
                return controller.children.lazy.compactMap(findNavigationController(in:)).first
            }
            func findButton(titled title: String, in view: UIView) -> UIButton? {
                if let button = view as? UIButton,
                   button.currentTitle == title || button.titleLabel?.text == title || button.accessibilityLabel == title {
                    return button
                }
                return view.subviews.lazy.compactMap { findButton(titled: title, in: $0) }.first
            }
            if let button = findButton(titled: "确定", in: presented.view) {
                button.sendActions(for: .touchUpInside)
            } else if let done = findNavigationController(in: presented)?.topViewController?.navigationItem.rightBarButtonItem,
                      let action = done.action {
                _ = UIApplication.shared.sendAction(action, to: done.target, from: done, for: nil)
            }
        }

        var settled = false
        for _ in 0..<80 {
            if !session.isPresenting { settled = true; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(settled, "Verification code sheet should dismiss after submission")
        guard settled else { return }
        let reply = try await job.value
        XCTAssertEqual(reply.value.stringValue, "7391")
        XCTAssertFalse(session.isPresenting)
    }

    func testSourceCredentialsFormSkipsInitialFieldActionAndSupportsResultMap() async throws {
        let sourceID = "https://\(UUID().uuidString.lowercased()).invalid"
        let sourceJSON = """
        {
          "bookSourceUrl": "\(sourceID)",
          "bookSourceName": "表单登录测试",
          "loginUi": [
            {"name": "账号", "type": "text", "default": "demo", "action": "onFieldChange()"}
          ],
          "loginUrl": "@js:function onFieldChange(){ source.setVariable('yes'); var user = result.get('账号'); result.put('tag', 'ok'); source.putLoginHeader(JSON.stringify({'X-User': user + '-' + result.get('tag')})); }"
        }
        """
        let source = try JSONDecoder().decode(BookSource.self, from: Data(sourceJSON.utf8))
        let store = BookSourceRuntimeStore.shared
        defer {
            store.put(sourceID: source.id, key: "sourceVariable", value: "")
            store.put(sourceID: source.id, key: "loginHeader", value: "")
            store.put(sourceID: source.id, key: "loginInfo", value: "")
        }

        let form = ReadingNavigationStack {
            SourceCredentialsForm(source: source) { _ in }
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: form)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()

        func findTextField(in view: UIView) -> UITextField? {
            if let field = view as? UITextField { return field }
            return view.subviews.lazy.compactMap(findTextField(in:)).first
        }

        var loadedField: UITextField?
        for _ in 0..<80 {
            host.view.layoutIfNeeded()
            if let field = findTextField(in: host.view), field.text == "demo" {
                loadedField = field
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let field = try XCTUnwrap(loadedField, "Form text field should populate default value")
        // Initial default population must NOT trigger the 600ms debounced field action.
        try await Task.sleep(nanoseconds: 750_000_000)
        XCTAssertEqual(store.get(sourceID: source.id, key: "sourceVariable"), "")

        // User edit triggers field action with Rhino result.get/put compatibility.
        field.becomeFirstResponder()
        field.text = "alice"
        field.sendActions(for: .editingChanged)
        NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: field)
        for _ in 0..<80 {
            if !store.get(sourceID: source.id, key: "loginHeader").isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(store.get(sourceID: source.id, key: "sourceVariable"), "yes")
        XCTAssertTrue(store.get(sourceID: source.id, key: "loginHeader").contains("alice-ok"))
    }
}

final class ReaderWindowLayoutTests: XCTestCase {
    private func layout(_ width: CGFloat, _ height: CGFloat, hinge: CGRect? = nil,
                        mode: ReaderPageLayoutMode = .automatic, allowsSpread: Bool = true,
                        minimum: CGFloat = 240) -> ReaderWindowLayout {
        ReaderWindowLayout(size: CGSize(width: width, height: height), hinge: hinge, mode: mode,
                           allowsSpread: allowsSpread, minimumPageWidth: minimum)
    }

    func testAutomaticAndManualSpreadsRespectAvailableSpace() {
        XCTAssertNotNil(layout(700, 450).spreadGap)
        XCTAssertNil(layout(699, 600).spreadGap)
        XCTAssertNil(layout(844, 390).spreadGap)
        XCTAssertNotNil(layout(610, 390, mode: .double).spreadGap)
        XCTAssertNil(layout(500, 700, mode: .double, minimum: 200).spreadGap)
        XCTAssertNil(layout(610, 700, mode: .double, minimum: 320).spreadGap)
        XCTAssertNil(layout(900, 700, mode: .double, allowsSpread: false).spreadGap)
        XCTAssertEqual(layout(900, 700, mode: .single).reading, CGRect(x: 70, y: 0, width: 760, height: 700))
    }

    func testVerticalFoldCentersGutterOrKeepsSinglePageOnLargerSide() throws {
        let fold = CGRect(x: 380, y: -20, width: 12, height: 740)
        let spread = layout(900, 700, hinge: fold)
        XCTAssertEqual(spread.reading.midX, fold.midX)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(spread.spreadGap), fold.width)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 900, height: 700).contains(spread.reading))
        let single = layout(900, 700, hinge: fold, minimum: 400)
        XCTAssertNil(single.spreadGap)
        XCTAssertEqual(single.reading, CGRect(x: 392, y: 0, width: 508, height: 700))
        XCTAssertEqual(layout(360, 700, hinge: fold).reading.width, 360)
    }

    func testOpeningFlatKeepsTheGutterButReleasesTheControlsAndSinglePage() {
        let size = CGSize(width: 900, height: 620)
        let fold = CGRect(x: 400, y: 0, width: 40, height: 620)
        func opened(_ mode: ReaderPageLayoutMode, _ hinge: CGRect) -> ReaderWindowLayout {
            ReaderWindowLayout(size: size, hinge: hinge, hingeActive: false, mode: mode,
                               allowsSpread: true, minimumPageWidth: 250)
        }
        let active = layout(900, 620, hinge: fold)
        let open = opened(.automatic, fold)
        XCTAssertEqual(open.reading, active.reading)
        XCTAssertEqual(open.spreadGap, active.spreadGap)
        XCTAssertLessThanOrEqual(active.controls.maxX, fold.minX)
        XCTAssertEqual(open.controls.size, size)
        XCTAssertEqual(opened(.single, fold).reading.midX, size.width / 2)
        let horizontal = opened(.automatic, CGRect(x: 0, y: 290, width: 900, height: 40))
        XCTAssertNil(horizontal.lowerPanel)
        XCTAssertEqual(horizontal.reading.height, size.height)
    }

    func testHorizontalFoldSeparatesReadingAndControls() {
        let fold = CGRect(x: 0, y: 320, width: 720, height: 20)
        let result = layout(720, 700, hinge: fold, mode: .double)
        XCTAssertNil(result.spreadGap)
        XCTAssertEqual(result.reading, CGRect(x: 0, y: 0, width: 720, height: 320))
        XCTAssertEqual(result.lowerPanel, CGRect(x: 0, y: 340, width: 720, height: 360))
    }
}
