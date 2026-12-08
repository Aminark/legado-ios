import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Legado

@MainActor
final class ReaderFontStoreTests: XCTestCase {
    func testSameFilenameUsesNewFontAndLegacyContainerPathStillLoads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent(UUID().uuidString + ".ttf")
        let file = ReaderFontStore.directory.appendingPathComponent(source.lastPathComponent)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: file)
        }
        let bundle = try XCTUnwrap(Bundle.main.url(forResource: "Readium_ReadiumNavigator", withExtension: "bundle"))
        let assets = bundle.appendingPathComponent("Assets/Static")
        let oldPath = "/previous-container/Library/Application Support/Legado/fonts/" + source.lastPathComponent
        var names: [String] = []
        for sample in ["readium-css/fonts/iAWriterDuospace-Regular.ttf", "fonts/OpenDyslexic-Regular.otf"] {
            try Data(contentsOf: assets.appendingPathComponent(sample)).write(to: source)
            let key = try ReaderFontStore.install(from: source)
            let font = try XCTUnwrap(ReaderFontStore.font(at: key, size: 20, weight: 0))
            names.append(font.fontName)
            XCTAssertEqual(ReaderFontStore.font(at: oldPath, size: 20, weight: 0)?.fontName, font.fontName)
        }
        XCTAssertNotEqual(names.first, names.last)
    }

    func testInvalidFontDoesNotOverwriteExistingFileOrLeaveNewFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ReaderFontStore.directory, withIntermediateDirectories: true)
        let source = root.appendingPathComponent(UUID().uuidString + ".ttf")
        let target = ReaderFontStore.directory.appendingPathComponent(source.lastPathComponent)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: target)
        }
        let previous = Data("previous font bytes".utf8)
        try Data("invalid font".utf8).write(to: source)
        try previous.write(to: target)

        XCTAssertThrowsError(try ReaderFontStore.install(from: source))
        XCTAssertEqual(try Data(contentsOf: target), previous)

        try FileManager.default.removeItem(at: target)
        XCTAssertThrowsError(try ReaderFontStore.install(from: source)) { error in
            XCTAssertEqual(error as? ReaderFontError, .invalidFontFile)
            XCTAssertEqual(error.localizedDescription, ReaderFontError.invalidFontFile.errorDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testDirectoryIsRejectedAndFontCollectionLoadsWhenAvailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try ReaderFontStore.install(from: root)) { error in
            XCTAssertEqual(error as? ReaderFontError, .invalidFontFile)
        }

        // Verify TrueType Collection (.ttc) support using a system collection font when present in the simulator runtime.
        let candidates = [
            "/System/Library/Fonts/Core/Avenir.ttc",
            "/System/Library/Fonts/Core/HelveticaNeue.ttc",
            "/System/Library/Fonts/LanguageSupport/PingFang.ttc"
        ]
        if let systemPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            let source = root.appendingPathComponent(UUID().uuidString + ".ttc")
            let installedFile = ReaderFontStore.directory.appendingPathComponent(source.lastPathComponent)
            defer { try? FileManager.default.removeItem(at: installedFile) }
            try Data(contentsOf: URL(fileURLWithPath: systemPath)).write(to: source)
            let key = try ReaderFontStore.install(from: source)
            let font = try XCTUnwrap(ReaderFontStore.font(at: key, size: 20, weight: 0))
            XCTAssertFalse(font.fontName.isEmpty)
        }
    }
}

@MainActor
final class AppearanceContrastTests: XCTestCase {
    func testLoginWebViewUsesAdaptiveBackgroundBeforeContentArrives() async throws {
        var source = BookSource(bookSourceUrl: "https://appearance.invalid", bookSourceName: "外观测试")
        source.loginUrl = "about:blank"
        let controller = UIHostingController(rootView: SourceLoginView(source: source))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func webView(in view: UIView) -> WKWebView? {
            if let view = view as? WKWebView { return view }
            return view.subviews.lazy.compactMap { webView(in: $0) }.first
        }
        window.layoutIfNeeded()
        for _ in 0..<20 {
            if webView(in: controller.view) != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let web = try XCTUnwrap(webView(in: controller.view))
        XCTAssertFalse(web.isOpaque)
        for style in [UIUserInterfaceStyle.dark, .light] {
            window.overrideUserInterfaceStyle = style
            window.layoutIfNeeded()
            let traits = UITraitCollection(userInterfaceStyle: style)
            let background = try XCTUnwrap(web.backgroundColor).resolvedColor(with: traits)
            let scroll = try XCTUnwrap(web.scrollView.backgroundColor).resolvedColor(with: traits)
            if style == .dark {
                XCTAssertLessThan(luminance(background), 0.15)
                XCTAssertLessThan(luminance(scroll), 0.15)
            } else {
                XCTAssertGreaterThan(luminance(background), 0.6)
                XCTAssertGreaterThan(luminance(scroll), 0.6)
            }
        }
    }

    func testSyntaxTokensHaveReadableContrastInBaseAndElevatedAppearances() {
        let samples: [(SyntaxCodeEditor.Language, String)] = [
            (.json, #"{"title":"正文","count":12,"enabled":true,"empty":null}"#),
            (.rule, "@css:div && $.title {{key}} ##"),
            (.regex, #"\d+.*(word){2,4}"#),
            (.javascript, "// comment\nconst value = 'text'; return 123; /* comment */")
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for level in [UIUserInterfaceLevel.base, .elevated] {
                let traits = UITraitCollection(traitsFrom: [
                    UITraitCollection(userInterfaceStyle: style),
                    UITraitCollection(userInterfaceLevel: level)
                ])
                for (language, text) in samples {
                    let editor = SyntaxCodeEditor(text: .constant(text), language: language)
                    let view = UITextView()
                    view.overrideUserInterfaceStyle = style
                    view.text = text
                    editor.makeCoordinator().highlight(view)
                    let background = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
                    view.textStorage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: view.textStorage.length)) { color, _, _ in
                        guard let color = color as? UIColor else { return XCTFail("Missing syntax color") }
                        let foreground = color.resolvedColor(with: traits)
                        let values = [luminance(foreground), luminance(background)].sorted()
                        XCTAssertGreaterThanOrEqual((values[1] + 0.05) / (values[0] + 0.05), 4.5,
                                                    "Low contrast for \(language), \(style), \(level)")
                    }
                }
            }
        }
    }

    private func luminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(color.getRed(&r, green: &g, blue: &b, alpha: &a))
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}

@MainActor
final class LegacyTabBarRestorationTests: XCTestCase {
    private func activeWindowScene() throws -> UIWindowScene {
        try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    private func findTabBar(in controller: UIViewController) -> UITabBar? {
        if let tabs = controller as? UITabBarController { return tabs.tabBar }
        for child in controller.children {
            if let found = findTabBar(in: child) { return found }
        }
        return nil
    }

    private func findNavigationController(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let found = findNavigationController(in: child) { return found }
        }
        return nil
    }

    func testOverlappingHiddenTabBarHandoffRestoresTabBarOnPopAndRepeat() async throws {
        struct HandoffView: View {
            @State private var stage = 0
            var body: some View {
                ZStack {
                    if stage == 0 {
                        ProgressView("正在打开…")
                            .background(ReadingHiddenTabBar())
                    } else {
                        ZStack {
                            Text("Reader")
                                .background(ReadingHiddenTabBar())
                            if stage == 2 {
                                Text("Nested EPUB")
                                    .background(ReadingHiddenTabBar())
                            }
                        }
                    }
                }
                .task {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    stage = 1
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    stage = 2
                }
            }
        }

        let scene = try activeWindowScene()
        let rootVC = UIViewController()
        let nav = UINavigationController(rootViewController: rootVC)
        let tabs = UITabBarController()
        tabs.viewControllers = [nav]
        let window = UIWindow(windowScene: scene)
        window.rootViewController = tabs
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(tabs.tabBar.isHidden)

        for cycle in 0..<2 {
            let pushed = UIHostingController(rootView: HandoffView())
            nav.pushViewController(pushed, animated: false)
            try await Task.sleep(nanoseconds: 450_000_000)
            XCTAssertTrue(tabs.tabBar.isHidden, "Cycle \(cycle): tab bar should stay hidden across loading/reader/nested handoffs")

            nav.popViewController(animated: false)
            try await Task.sleep(nanoseconds: 250_000_000)
            XCTAssertFalse(tabs.tabBar.isHidden, "Cycle \(cycle): tab bar must reappear after exiting reader")
        }
    }

    func testLocalBookBookshelfReadViewHandoffRestoresTabBarAfterExit() async throws {
        let previousOverride = ReadingCompatibility.legacyUIOverrideForTesting
        ReadingCompatibility.legacyUIOverrideForTesting = true
        defer { ReadingCompatibility.legacyUIOverrideForTesting = previousOverride }

        let scene = try activeWindowScene()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let txtURL = tempDir.appendingPathComponent("本地回归测试书.txt")
        let content = "前言\n测试书籍\n\n第一章 开始\n" + String(repeating: "正文内容段落。\n", count: 80)
        try Data(content.utf8).write(to: txtURL)

        let bookLibrary = BookLibraryModel.demo(books: [])
        let sourceLibrary = SourceLibraryModel.demo(sources: [])
        let replaceRules = ReplaceRuleLibraryModel.demo()
        let readingActivity = ReadingActivityModel.demo(bookmarks: [], records: [])
        let rssLibrary = RSSLibraryModel.live()
        let ruleSubs = RuleSubscriptionModel()

        await bookLibrary.importLocalFiles([txtURL])
        let importedBook = try XCTUnwrap(bookLibrary.books.first)

        let root = RootTabView()
            .environmentObject(sourceLibrary)
            .environmentObject(bookLibrary)
            .environmentObject(replaceRules)
            .environmentObject(readingActivity)
            .environmentObject(rssLibrary)
            .environmentObject(ruleSubs)

        let host = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await Task.sleep(nanoseconds: 400_000_000)
        let tabBar = try XCTUnwrap(findTabBar(in: host))
        let nav = try XCTUnwrap(findNavigationController(in: host))
        XCTAssertFalse(tabBar.isHidden)

        let readerHost = UIHostingController(rootView:
            BookshelfReadView(book: importedBook, source: nil, coordinator: bookLibrary.updateCoordinator)
                .environmentObject(sourceLibrary)
                .environmentObject(bookLibrary)
                .environmentObject(replaceRules)
                .environmentObject(readingActivity)
        )
        nav.pushViewController(readerHost, animated: true)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertTrue(tabBar.isHidden, "Tab bar should be hidden while reading in legacy compatibility mode")

        nav.popViewController(animated: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertFalse(tabBar.isHidden, "Tab bar must be visible after exiting a local book")
    }
}
