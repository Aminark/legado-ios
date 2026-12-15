import SafariServices
@preconcurrency import WebKit
import SwiftUI
import UIKit

struct ReadingWebBrowser: UIViewControllerRepresentable {
    let url: URL
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(close: close) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let close: () -> Void
        init(close: @escaping () -> Void) { self.close = close }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { close() }
    }
}

struct SourceLoginView: View {
    let source: BookSource
    @State private var reloadID = UUID()
    @State private var status = "打开登录页后，Cookie 会自动同步给搜索与阅读请求。"
    @State private var isChecking = false
    @State private var invalidLoginURL = false
    @State private var canGoBack = false
    @State private var goBackTrigger = UUID()

    private var hasLoginUI: Bool {
        source.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    @ViewBuilder var body: some View {
        if hasLoginUI || source.loginScript != nil {
            SourceCredentialsForm(source: source) { _ in
                NotificationCenter.default.post(name: .sourceLoginUpdated, object: source.id)
            }
        } else {
            webLogin
        }
    }

    private var webLogin: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield.fill").foregroundStyle(ReadingTheme.accent)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if isChecking { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color(uiColor: .secondarySystemBackground))

            if source.loginUrl != nil, !invalidLoginURL {
                SourceLoginWebView(
                    source: source,
                    reloadID: reloadID,
                    goBackTrigger: goBackTrigger,
                    status: $status,
                    isChecking: $isChecking,
                    invalidLoginURL: $invalidLoginURL,
                    canGoBack: $canGoBack
                )
            } else {
                ReadingUnavailableView("登录地址无效", systemImage: "link.badge.plus", description: Text(source.loginUrl ?? "书源没有配置登录地址"))
            }
        }
        .navigationTitle("登录 · \(source.bookSourceName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if canGoBack {
                    Button("上一页", systemImage: "chevron.backward") { goBackTrigger = UUID() }
                }
                Button("重新载入", systemImage: "arrow.clockwise") { reloadID = UUID() }
            }
        }
    }
}

@MainActor
enum SourceWebViewSupport {
    static var mobileSafariUserAgent: String {
        let version = UIDevice.current.systemVersion
        let osToken = version.replacingOccurrences(of: ".", with: "_")
        let majorMinor = version.split(separator: ".").prefix(2).joined(separator: ".")
        let safariVersion = majorMinor.isEmpty ? "16.0" : majorMinor
        if UIDevice.current.userInterfaceIdiom == .pad {
            return "Mozilla/5.0 (iPad; CPU OS \(osToken) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Mobile/15E148 Safari/604.1"
        }
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osToken) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Mobile/15E148 Safari/604.1"
    }

    static func makeInteractiveConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.allowsInlineMediaPlayback = true
        return configuration
    }

    static func topPresenter(from view: UIView?) -> UIViewController? {
        let root = view?.window?.rootViewController
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)?.rootViewController
        guard var current = root else { return nil }
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }

    static func presentAlert(from view: UIView?, message: String, completion: @escaping @MainActor () -> Void) {
        guard let presenter = topPresenter(from: view) else { completion(); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completion() })
        presenter.present(alert, animated: true)
    }

    static func presentConfirm(from view: UIView?, message: String, completion: @escaping @MainActor (Bool) -> Void) {
        guard let presenter = topPresenter(from: view) else { completion(false); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completion(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completion(true) })
        presenter.present(alert, animated: true)
    }

    static func presentPrompt(
        from view: UIView?,
        prompt: String,
        defaultText: String?,
        completion: @escaping @MainActor (String?) -> Void
    ) {
        guard let presenter = topPresenter(from: view) else { completion(nil); return }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completion(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completion(alert.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }
}

private struct SourceLoginWebView: UIViewRepresentable {
    let source: BookSource
    let reloadID: UUID
    let goBackTrigger: UUID
    @Binding var status: String
    @Binding var isChecking: Bool
    @Binding var invalidLoginURL: Bool
    @Binding var canGoBack: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: SourceWebViewSupport.makeInteractiveConfiguration())
        webView.isOpaque = false
        webView.backgroundColor = ReadingTheme.canvasColor
        webView.scrollView.backgroundColor = ReadingTheme.canvasColor
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.openLoginPage(in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastGoBackTrigger != goBackTrigger {
            context.coordinator.lastGoBackTrigger = goBackTrigger
            if webView.canGoBack { webView.goBack() }
        }
        guard context.coordinator.lastReloadID != reloadID else { return }
        context.coordinator.lastReloadID = reloadID
        webView.reload()
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.finishLogin()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
        var parent: SourceLoginWebView
        var lastReloadID: UUID
        var lastGoBackTrigger: UUID
        private var loadingTask: Task<Void, Never>?
        private var cookieSyncTask: Task<Void, Never>?
        private weak var webView: WKWebView?
        private var previousCookies: [HTTPCookie] = []

        init(parent: SourceLoginWebView) {
            self.parent = parent
            lastReloadID = parent.reloadID
            lastGoBackTrigger = parent.goBackTrigger
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
            parent.status = "正在打开登录页…"
            parent.canGoBack = webView.canGoBack
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
            parent.canGoBack = webView.canGoBack
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
            parent.canGoBack = webView.canGoBack
            syncCookies(from: webView)
            guard let script = parent.source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !script.isEmpty else {
                parent.status = "页面已载入；登录后 Cookie 会自动同步。"
                return
            }
            // Legado's loginCheckJs often targets the Legado JS runtime (java/source/result)
            // rather than the page DOM; avoid failing the login status bar on those scripts.
            if script.contains("java.") || script.contains("source.") || script.contains("result.") {
                parent.status = "页面已载入；登录后 Cookie 会自动同步。"
                return
            }
            parent.isChecking = true
            webView.evaluateJavaScript(script) { [weak self] value, error in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.parent.isChecking = false
                    if let error {
                        self.parent.status = "登录检测脚本失败：\(error.localizedDescription)"
                    } else {
                        self.parent.status = Self.truthy(value) ? "书源登录检测已通过" : "页面已载入，尚未检测到登录状态"
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
            if (error as NSError).code == NSURLErrorCancelled { return }
            parent.status = "登录页加载失败：\(error.localizedDescription)"
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
            if (error as NSError).code == NSURLErrorCancelled { return }
            parent.status = "登录页加载失败：\(error.localizedDescription)"
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor () -> Void
        ) {
            SourceWebViewSupport.presentAlert(from: webView, message: message, completion: completionHandler)
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor (Bool) -> Void
        ) {
            SourceWebViewSupport.presentConfirm(from: webView, message: message, completion: completionHandler)
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor (String?) -> Void
        ) {
            SourceWebViewSupport.presentPrompt(from: webView, prompt: prompt, defaultText: defaultText, completion: completionHandler)
        }

        func openLoginPage(in webView: WKWebView) {
            loadingTask = Task {
                var request = try? await LegadoURLBuilder().loginRequest(for: parent.source)
                guard !Task.isCancelled else { return }
                guard var resolved = request else { parent.invalidLoginURL = true; return }
                let webUA = LegadoURLBuilder.interactiveWebViewUserAgent(
                    requestUserAgent: resolved.value(forHTTPHeaderField: "User-Agent"),
                    mobileFallback: SourceWebViewSupport.mobileSafariUserAgent
                )
                webView.customUserAgent = webUA
                resolved.setValue(webUA, forHTTPHeaderField: "User-Agent")
                let urls = [URL(string: parent.source.bookSourceUrl), resolved.url].compactMap { $0 }
                previousCookies = SourceBrowserCookies(HTTPCookieStorage.shared.cookies ?? [], for: urls).current
                let store = webView.configuration.websiteDataStore.httpCookieStore
                for cookie in previousCookies { await store.setCookie(cookie) }
                guard !Task.isCancelled else { return }
                self.webView = webView
                store.add(self)
                webView.load(resolved)
                request = nil
            }
        }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            if let webView { syncCookies(from: webView) }
        }

        func finishLogin() {
            loadingTask?.cancel()
            guard let webView else { return }
            self.webView = nil
            webView.configuration.websiteDataStore.httpCookieStore.remove(self)
            syncCookies(from: webView)
            let finalSync = cookieSyncTask
            let sourceID = parent.source.id
            Task {
                await finalSync?.value
                NotificationCenter.default.post(name: .sourceLoginUpdated, object: sourceID)
            }
        }

        private func syncCookies(from webView: WKWebView) {
            let urls = [URL(string: parent.source.bookSourceUrl), webView.url].compactMap { $0 }
            let sourceID = parent.source.id
            let previousSync = cookieSyncTask
            cookieSyncTask = Task {
                await previousSync?.value
                let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                let snapshot = SourceBrowserCookies(cookies, for: urls, replacing: previousCookies)
                previousCookies = cookies
                await SourceNetworkPolicy.shared.syncWebLoginCookies(snapshot, sourceID: sourceID)
            }
        }

        private static func truthy(_ value: Any?) -> Bool {
            if let value = value as? Bool { return value }
            if let value = value as? NSNumber { return value.boolValue }
            guard let text = value.map(String.init(describing:))?.lowercased() else { return false }
            return !text.isEmpty && !["false", "0", "null", "undefined"].contains(text)
        }
    }
}
