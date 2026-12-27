import SwiftUI

@main
struct LegadoApp: App {
    @UIApplicationDelegateAdaptor(LegadoAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var sourceLibrary: SourceLibraryModel
    @StateObject private var bookLibrary: BookLibraryModel
    @StateObject private var replaceRuleLibrary: ReplaceRuleLibraryModel
    @StateObject private var readingActivity: ReadingActivityModel
    @StateObject private var rssLibrary: RSSLibraryModel
    @StateObject private var ruleSubscriptions: RuleSubscriptionModel
    @State private var incomingBackupURL: URL?
    @AppStorage("cacheShelfUpdates") private var cacheUpdates = false
    @AppStorage("cacheShelfUpdatesOnWiFi") private var wifiOnly = true

    init() {
        AppDiagnostics.shared.start()
        SourceWebViewExecutorRegistry.shared.register(WKSourceWebViewExecutor())
        let demo = ProcessInfo.processInfo.arguments.contains("-uiDemo")
        _sourceLibrary = StateObject(wrappedValue: demo
            ? SourceLibraryModel.demo(sources: DemoContent.sources)
            : SourceLibraryModel.live())
        _bookLibrary = StateObject(wrappedValue: demo
            ? BookLibraryModel.demo(books: DemoContent.books)
            : BookLibraryModel.live())
        _replaceRuleLibrary = StateObject(wrappedValue: demo
            ? ReplaceRuleLibraryModel.demo()
            : ReplaceRuleLibraryModel.live())
        _readingActivity = StateObject(wrappedValue: demo
            ? ReadingActivityModel.demo(bookmarks: DemoContent.bookmarks, records: DemoContent.readRecords)
            : ReadingActivityModel.live())
        _rssLibrary = StateObject(wrappedValue: RSSLibraryModel.live())
        _ruleSubscriptions = StateObject(wrappedValue: RuleSubscriptionModel())
    }

    var body: some Scene {
        WindowGroup {
            RootTabView(incomingBackupURL: $incomingBackupURL)
                .environmentObject(sourceLibrary)
                .environmentObject(bookLibrary)
                .environmentObject(replaceRuleLibrary)
                .environmentObject(readingActivity)
                .environmentObject(rssLibrary)
                .environmentObject(ruleSubscriptions)
                .task {
                    // Load books and sources in parallel so the bookshelf renders immediately.
                    async let initialBooks: Void = bookLibrary.load()
                    async let initialSources: Void = sourceLibrary.load()
                    _ = await (initialBooks, initialSources)

                    if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-uiAutomationImportURL"),
                       ProcessInfo.processInfo.arguments.indices.contains(index + 1),
                       let url = URL(string: ProcessInfo.processInfo.arguments[index + 1]) {
                        await sourceLibrary.handleDeepLink(url)
                        if ProcessInfo.processInfo.arguments.contains("-uiAutomation") {
                            sourceLibrary.notice = nil
                        }
                    }
                    if !ProcessInfo.processInfo.arguments.contains("-uiDemo") {
                        do {
                            let db = try LegadoDatabase.shared()
                            try await db.applyImportedPreferences()
                            await OfflineEditions.shared.configureAutomaticCaching(enabled: cacheUpdates, wifiOnly: wifiOnly)
                            try await OfflineEditions.shared.activate(sources: sourceLibrary.sources)
                        } catch {
                            sourceLibrary.notice = .init(kind: .error, title: "书库恢复失败", detail: error.localizedDescription)
                        }
                    }
                    async let loadRules: Void = replaceRuleLibrary.load()
                    async let loadActivity: Void = readingActivity.load()
                    async let loadRSS: Void = rssLibrary.load()
                    async let loadSubs: Void = ruleSubscriptions.load()
                    _ = await (loadRules, loadActivity, loadRSS, loadSubs)
                    if UserDefaults.standard.bool(forKey: "auto_refresh") {
                        await bookLibrary.checkForUpdates(sourceLibrary: sourceLibrary, onlyRead: UserDefaults.standard.bool(forKey: "onlyUpdateRead"))
                    }
                    await ruleSubscriptions.checkAutomaticUpdates(bookSources: sourceLibrary, rssSources: rssLibrary, replaceRules: replaceRuleLibrary)
                    if !ProcessInfo.processInfo.arguments.contains("-uiDemo") {
                        WebDAVBackupCoordinator.shared.runAutomaticBackupIfDue {
                            await bookLibrary.waitForLibraryWrites()
                            await sourceLibrary.waitForLibraryWrites()
                            await replaceRuleLibrary.waitForLibraryWrites()
                            await readingActivity.waitForLibraryWrites()
                            await rssLibrary.waitForLibraryWrites()
                            await ruleSubscriptions.waitForLibraryWrites()
                        }
                    }
                }
                .onChange(of: sourceLibrary.catalogRevision) { _ in
                    guard !ProcessInfo.processInfo.arguments.contains("-uiDemo") else { return }
                    let snapshot = sourceLibrary.sources
                    let origins = Set(bookLibrary.books.map(\.origin))
                    Task { try? await OfflineEditions.shared.activate(sources: snapshot, shelfOrigins: origins) }
                }
                .onChange(of: cacheUpdates) { value in
                    Task { await OfflineEditions.shared.configureAutomaticCaching(enabled: value, wifiOnly: wifiOnly) }
                }
                .onChange(of: wifiOnly) { value in
                    Task { await OfflineEditions.shared.configureAutomaticCaching(enabled: cacheUpdates, wifiOnly: value) }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    Task { await OfflineSpeechSynthesizer.releaseIdleModel() }
                }
                .onReceive(bookLibrary.bookURLChanges) { change in
                    ReaderCast.transfer(from: change.from, to: change.to)
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .background {
                        AppDiagnostics.shared.flushBeforeSuspension()
                        Task { await sourceLibrary.inspections.flush() }
                    } else if phase == .active {
                        sourceLibrary.inspections.expireIfNeeded()
                    }
                    LocalServerController.shared.handleScenePhase(phase)
                }
                .onOpenURL { url in
                    Task {
                        await IncomingURLHandler.handle(
                            url,
                            bookLibrary: bookLibrary,
                            sourceLibrary: sourceLibrary,
                            replaceRuleLibrary: replaceRuleLibrary,
                            rssLibrary: rssLibrary
                        ) { incomingBackupURL = $0 }
                    }
                }
        }
    }
}

final class LegadoAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ReaderScreenOrientation.supportedOrientations
    }
}
