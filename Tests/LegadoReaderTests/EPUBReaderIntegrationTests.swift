import XCTest
import UIKit
import SwiftUI
import ReadiumShared
import ReadiumNavigator
import ZIPFoundation
@testable import Legado

@MainActor
final class EPUBReaderIntegrationTests: XCTestCase {
    func testOriginalEPUBRespectsReadingTimePreferenceAndStillSavesPosition() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeEPUB(at: url)
        let report = try LocalBookService().openFile(at: url)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for recordsTime in [true, false] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if !recordsTime { defaults.set(false, forKey: "enableReadRecord") }
            let activity = ReadingActivityModel.demo()
            let library = BookLibraryModel(repository: InMemoryBookRepository(books: [report.book]), progressDefaults: defaults)
            await library.load()
            let reader = EPUBReaderView(book: report.book, chapters: report.chapters, initialIndex: 0,
                                        restoresSavedLocation: false) { _, _, _ in }
                .environmentObject(activity)
                .environmentObject(library)
                .environment(\.scenePhase, .active)
                .defaultAppStorage(defaults)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: reader)
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            window.layoutIfNeeded()
            for _ in 0..<100 {
                if library.books.first?.readConfig?.epubLocation != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertNotNil(library.books.first?.readConfig?.epubLocation)
            await activity.endReading(report.book)
            XCTAssertEqual(!activity.readRecords.isEmpty, recordsTime)
        }
    }

    func testOriginalEPUBPageDownMovesFromCoverToSavedChapter() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeEPUB(at: url)
        let report = try LocalBookService().openFile(at: url)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "enableReadRecord")
        let library = BookLibraryModel(repository: InMemoryBookRepository(books: [report.book]), progressDefaults: defaults)
        await library.load()
        let reader = EPUBReaderView(book: report.book, chapters: report.chapters, initialIndex: 0,
                                    restoresSavedLocation: false) { _, _, _ in }
            .environmentObject(ReadingActivityModel.demo())
            .environmentObject(library)
            .environment(\.scenePhase, .active)
            .defaultAppStorage(defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        func bridge(in controller: UIViewController) -> ReaderHardwareInputView.Controller? {
            if let input = controller as? ReaderHardwareInputView.Controller { return input }
            for child in controller.children {
                if let input = bridge(in: child) { return input }
            }
            return nil
        }
        func savedPath() throws -> String? {
            guard let json = library.books.first?.readConfig?.epubLocation else { return nil }
            return EPUBReaderModel.path(try Locator(jsonString: json).href.string)
        }

        // Wait for both Readium's initial location and UIKit's responder setup.
        for _ in 0..<100 {
            if try savedPath() == "cover.xhtml", bridge(in: host)?.isFirstResponder == true { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(try savedPath(), "cover.xhtml")
        let input = try XCTUnwrap(bridge(in: host))
        XCTAssertTrue(input.isFirstResponder)
        let command = try XCTUnwrap(input.keyCommands?.first { $0.input == UIKeyCommand.inputPageDown })
        let action = try XCTUnwrap(command.action)
        XCTAssertTrue(UIApplication.shared.sendAction(action, to: nil, from: command, for: nil))

        for _ in 0..<100 {
            if try savedPath() == "Text/chapter.xhtml" { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(try savedPath(), "Text/chapter.xhtml")
    }

    func testOriginalCoverStylesImagesTablesAndRestoredLocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("layout.epub")
        try makeEPUB(at: url)
        let report = try LocalBookService().openFile(at: url)
        XCTAssertNotNil(report.book.coverUrl)
        let model = EPUBReaderModel(book: report.book, chapters: report.chapters, initialIndex: 0)
        await model.open(preferences: .init(publisherStyles: true))
        XCTAssertNil(model.errorMessage)
        let navigator = try XCTUnwrap(model.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await waitForJavaScript("innerWidth > 0 && !!document.querySelector('svg image')", in: navigator)
        try await waitForLocation("cover.xhtml", in: model)
        XCTAssertEqual(model.tableOfContents.map { $0.link.title }, ["封面", "图文正文", "脚注"])
        XCTAssertEqual(model.visibleTableOfContents(collapsing: [1]).map { $0.link.title }, ["封面", "图文正文"])
        await model.go(to: ReadiumShared.Link(href: "Text/chapter.xhtml#body", mediaType: .xhtml))
        try await waitForJavaScript("document.querySelector('#illustration')?.complete && document.querySelector('#illustration').naturalWidth > 0 && getComputedStyle(document.querySelector('table')).borderTopStyle === 'solid' && document.querySelectorAll('td').length === 2", in: navigator)
        try await waitForLocation("Text/chapter.xhtml", in: model)
        let note = try XCTUnwrap(model.tableOfContents.last?.link)
        await model.go(to: note)
        XCTAssertEqual(model.currentChapter?.startFragmentId, "note")
        let locator = try XCTUnwrap(model.location)
        XCTAssertEqual(EPUBReaderModel.path(locator.href.string), "Text/chapter.xhtml")
        var saved = report.book
        var readConfig = saved.readConfig ?? BookReadConfig()
        readConfig.epubLocation = try locator.jsonString()
        saved.readConfig = readConfig
        saved.durChapterIndex = try XCTUnwrap(model.currentChapter).index
        XCTAssertEqual(EPUBReaderModel.path(try XCTUnwrap(model.returnLocation).href.string), "cover.xhtml")
        await model.restoreReadingLocation()
        XCTAssertNil(model.returnLocation)
        try await waitForLocation("cover.xhtml", in: model)
        await model.go(toProgress: 1)
        try await waitForLocation("Text/chapter.xhtml", in: model)
        try await waitForJavaScript("!!document.querySelector('#note')", in: navigator)
        let restored = EPUBReaderModel(book: saved, chapters: report.chapters, initialIndex: saved.durChapterIndex)
        await restored.open(preferences: .init(fontSize: 1.4, publisherStyles: true))
        let reopened = try XCTUnwrap(restored.navigator)
        window.rootViewController = reopened
        window.layoutIfNeeded()
        try await waitForJavaScript("!!document.querySelector('#body') && !!document.querySelector('table')", in: reopened)
        try await waitForLocation("Text/chapter.xhtml", in: restored)
        XCTAssertEqual(EPUBReaderModel.path(try XCTUnwrap(restored.location).href.string), "Text/chapter.xhtml")
        XCTAssertEqual(restored.currentChapter?.startFragmentId, "note")
    }

    func testPagingBackFromNestedTOCAnchorUpdatesTextChapter() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeEPUB(at: url, paragraphsBeforeNote: 80)
        let report = try LocalBookService().openFile(at: url)
        let model = EPUBReaderModel(book: report.book, chapters: report.chapters, initialIndex: 0)
        await model.open(preferences: .init())
        let navigator = try XCTUnwrap(model.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await waitForJavaScript("innerWidth > 0 && !!document.querySelector('svg image')", in: navigator)
        try await waitForLocation("cover.xhtml", in: model)
        await model.go(to: try XCTUnwrap(model.tableOfContents.last?.link))
        try await waitForLocation("Text/chapter.xhtml", in: model)
        try await waitForJavaScript("""
            (() => {
                const rect = document.getElementById('note')?.getBoundingClientRect();
                return innerWidth > 0 && document.documentElement.scrollWidth > innerWidth
                    && !!rect && rect.left < innerWidth && rect.right > 0;
            })()
            """, in: navigator)
        XCTAssertEqual(model.currentChapter?.startFragmentId, "note")
        let textPosition = await model.textReaderPosition()
        XCTAssertEqual(textPosition.index, model.currentChapter?.index)
        XCTAssertEqual(textPosition.progression ?? -1, 0, accuracy: 0.001)
        for _ in 0..<50 {
            if (model.location?.locations.progression ?? 0) > 0 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThan(model.location?.locations.progression ?? 0, 0)
        let moved = await navigator.goBackward(options: .init(animated: false))
        XCTAssertTrue(moved)
        for _ in 0..<50 {
            if model.currentChapter?.startFragmentId == "body" { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(model.currentChapter?.startFragmentId, "body")

    }

    func testEPUBTapZonesTurnPagesWithoutOpeningMenuAndRespectCustomActions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeEPUB(at: url)
        let report = try LocalBookService().openFile(at: url)
        let model = EPUBReaderModel(book: report.book, chapters: report.chapters, initialIndex: 0)
        model.animatedPageTurn = false
        await model.open(preferences: .init())
        let navigator = try XCTUnwrap(model.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await waitForJavaScript("innerWidth > 0 && !!document.querySelector('svg image')", in: navigator)
        try await waitForLocation("cover.xhtml", in: model)
        XCTAssertTrue(model.showsControls)

        // Dismiss initial controls first (first tap hides chrome without turning a page).
        let bounds = navigator.view.bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let dismissedInitial = await model.handleTap(at: center, in: navigator)
        XCTAssertTrue(dismissedInitial)
        XCTAssertFalse(model.showsControls)

        // Tapping the far right edge while reading must advance to the next page WITHOUT opening the menu (#46).
        let rightEdge = CGPoint(x: bounds.maxX - 4, y: bounds.midY)
        let handledRight = await model.handleTap(at: rightEdge, in: navigator)
        XCTAssertTrue(handledRight)
        XCTAssertFalse(model.showsControls, "Right-edge tap in EPUB must not toggle menu controls")
        try await waitForLocation("Text/chapter.xhtml", in: model)

        // Tapping the center opens controls; a subsequent edge tap dismisses controls without turning a page.
        let handledCenter = await model.handleTap(at: center, in: navigator)
        XCTAssertTrue(handledCenter)
        XCTAssertTrue(model.showsControls)
        let handledDismiss = await model.handleTap(at: rightEdge, in: navigator)
        XCTAssertTrue(handledDismiss)
        XCTAssertFalse(model.showsControls)
        XCTAssertEqual(EPUBReaderModel.path(try XCTUnwrap(model.location).href.string), "Text/chapter.xhtml")

        // Custom click actions (e.g. mapping right edge to TOC action 10) apply in EPUB too.
        var triggeredActions: [Int] = []
        model.onTapAction = { triggeredActions.append($0) }
        model.clickActions = [2, 2, 10, 2, 0, 10, 2, 1, 1]
        let handledCustom = await model.handleTap(at: rightEdge, in: navigator)
        XCTAssertTrue(handledCustom)
        XCTAssertEqual(triggeredActions, [10])
        XCTAssertFalse(model.showsControls)

        // Legacy delegate callback must stay a no-op so Readium's observer #0 never toggles controls.
        model.navigator(navigator, didTapAt: rightEdge)
        XCTAssertFalse(model.showsControls)
    }

    func testTextQuoteReturnsToVisibleParagraphWithinSplitSpine() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeEPUB(at: url, paragraphsBeforeNote: 120)
        let report = try LocalBookService().openFile(at: url)
        let body = try XCTUnwrap(report.chapters.first { $0.startFragmentId == "body" })
        let anchor = EPUBTextAnchor(after: "图文正文。第73段还有内容。", progression: 0.1)
        let model = EPUBReaderModel(book: report.book, chapters: report.chapters, initialIndex: body.index,
                                    restoresSavedLocation: false, returnAnchor: anchor)
        await model.open(preferences: .init(fontSize: 1.25))
        let navigator = try XCTUnwrap(model.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = navigator
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await waitForLocation("Text/chapter.xhtml", in: model)
        try await waitForJavaScript("""
            (() => {
                const r = document.getElementById("para73")?.getBoundingClientRect();
                return !!r && r.right > 0 && r.left < innerWidth && r.top < innerHeight && r.bottom > 0;
            })()
            """, in: navigator)
        let position = await model.textReaderPosition()
        XCTAssertEqual(position.index, body.index)
        let quote = try XCTUnwrap(position.anchor)
        XCTAssertGreaterThan(quote.progression, 0.25)
        XCTAssertTrue(quote.after.contains("段还有内容"))
        let chapter = (0..<120).map { "图文正文。第\($0)段还有内容。" }.joined(separator: "\n")
        let mapped = quote.resolve(in: chapter)
        XCTAssertGreaterThan(mapped, chapter.utf16.count / 4)
        XCTAssertLessThanOrEqual(mapped, (chapter as NSString).range(of: "第73段").location)
    }

    private func waitForLocation(_ path: String, in model: EPUBReaderModel) async throws {
        // Readium reports locations after the spread has finished laying out.
        for _ in 0..<100 {
            if let location = model.location, EPUBReaderModel.path(location.href.string) == path { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("EPUB location did not settle on \(path)")
    }

    private func waitForJavaScript(_ expression: String, in navigator: EPUBNavigatorViewController) async throws {
        for _ in 0..<150 {
            if let value = try? await navigator.evaluateJavaScript(expression).get() as? Bool, value { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("EPUB content did not render: \(expression)")
    }

    private func makeEPUB(at url: URL, paragraphsBeforeNote: Int = 0) throws {
        let paragraphs = (0..<paragraphsBeforeNote).map {
            "<p id=\"para\($0)\">图文正文。第\($0)段还有内容。</p>"
        }.joined()
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABgCAIAAAAip+O/AAABxklEQVR4nNXCA3YjAABF0becsW12bNdIGptt7Nq2bXeMjc06/j2XI8UG6RwtMUrnWGmtdI6XmaRzotwsnZMVFumcqrRK53SVTTpnqu3SOVvjkM45g1M6540u6VyodUvnoskjnUtmr3QuW3zSuWL1S+eqLSCda/agdK47QtK54QxL56arTjq33PXSue2JSOeONyqdu76YdO7549K5H0hI50EwKZ2HoZR0isJp6Tyqy0jncX1WOk8iOek8jeal8yxWkM7zeIN0XiQapfMy2SSdV6lm6bxOt0jnTaZVOm+zbdJ5l2uXzvt8h3Q+FDql87GhSzqfGrul87mpRzpfmnulU9zSJ52S1n7plLYNSKesfVA65R1D0qnoHJZOZdeIdKq6R6VT3TMmnZrecekY+iakY+yflE7twJR0TIPT0jEPzUjHMjwrHevInHRso/PSsY8tSMcxvigd58SSdFyTy9JxT61IxzO9Kh3vzJp0fLPr0vHPbUgnML8pneDClnRCi9vSCS/tSKdueVc69St70oms7ksnunYgndj6oXTiG1+lk9j8Jp3k1nfppLZ/SCe981M6md1f0snu/ZZObv+PdPIHf6VTOPwn/T/zbe3/96qaXAAAAABJRU5ErkJggg==")!
        let files: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(##"<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"##.utf8)),
            ("book.opf", Data("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">layout-test</dc:identifier><dc:title>图文回归</dc:title><dc:language>zh</dc:language><meta property="dcterms:modified">2026-10-28T00:00:00Z</meta></metadata>
            <manifest><item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>
            <item id="body" href="Text/chapter.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="image" href="Images/cover.png" media-type="image/png" properties="cover-image"/>
            <item id="css" href="Styles/book.css" media-type="text/css"/></manifest>
            <spine><itemref idref="cover"/><itemref idref="body"/></spine></package>
            """.utf8)),
            ("cover.xhtml", Data(##"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>封面</title></head><body><svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 140"><image xlink:href="Images/cover.png" width="100" height="140"/></svg></body></html>"##.utf8)),
            ("Text/chapter.xhtml", Data(##"<html xmlns="http://www.w3.org/1999/xhtml"><head><title>图文正文</title><link rel="stylesheet" href="../Styles/book.css"/></head><body><h1 id="body">图文正文</h1><p>图片与表格保留在原位置。</p><img id="illustration" src="../Images/cover.png" alt="内嵌插图"/><table><tr><td>项目</td><td>数值</td></tr></table>\##(paragraphs)<p><a href="#note">脚注</a></p><aside id="note">脚注内容</aside></body></html>"##.utf8)),
            ("nav.xhtml", Data(##"<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>目录</title></head><body><nav epub:type="toc"><ol><li><a href="cover.xhtml">封面</a></li><li><a href="Text/chapter.xhtml#body">图文正文</a><ol><li><a href="Text/chapter.xhtml#note">脚注</a></li></ol></li></ol></nav></body></html>"##.utf8)),
            ("Styles/book.css", Data("table { border: 3px solid #123456; } img { max-width: 80%; }".utf8)),
            ("Images/cover.png", png)
        ]
        let archive = try Archive(url: url, accessMode: .create)
        for (name, data) in files {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .none) { offset, size in
                data.subdata(in: Int(offset)..<(Int(offset) + size))
            }
        }
    }
}
