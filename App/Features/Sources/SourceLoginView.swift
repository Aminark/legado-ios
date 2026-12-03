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

    @ViewBuilder var body: some View {
        if source.loginUi?.isEmpty == false || source.loginScript != nil {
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
                    status: $status,
                    isChecking: $isChecking,
                    invalidLoginURL: $invalidLoginURL
                )
            } else {
                ReadingUnavailableView("登录地址无效", systemImage: "link.badge.plus", description: Text(source.loginUrl ?? "书源没有配置登录地址"))
            }
        }
        .navigationTitle("登录 · \(source.bookSourceName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("重新载入", systemImage: "arrow.clockwise") { reloadID = UUID() }
            }
        }
    }
}

private struct SourceLoginWebView: UIViewRepresentable {
    let source: BookSource
    let reloadID: UUID
    @Binding var status: String
    @Binding var isChecking: Bool
    @Binding var invalidLoginURL: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = ReadingTheme.canvasColor
        webView.scrollView.backgroundColor = ReadingTheme.canvasColor
        webView.navigationDelegate = context.coordinator
        context.coordinator.openLoginPage(in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.lastReloadID != reloadID else { return }
        context.coordinator.lastReloadID = reloadID
        webView.reload()
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.finishLogin()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        var parent: SourceLoginWebView
        var lastReloadID: UUID
        private var loadingTask: Task<Void, Never>?
        private var cookieSyncTask: Task<Void, Never>?
        private weak var webView: WKWebView?
        private var previousCookies: [HTTPCookie] = []

        init(parent: SourceLoginWebView) {
            self.parent = parent
            lastReloadID = parent.reloadID
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
            parent.status = "正在打开登录页…"
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
            syncCookies(from: webView)
            guard let script = parent.source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !script.isEmpty else {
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
            parent.status = "登录页加载失败：\(error.localizedDescription)"
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
            parent.status = "登录页加载失败：\(error.localizedDescription)"
        }

        func openLoginPage(in webView: WKWebView) {
            loadingTask = Task {
                let request = try? await LegadoURLBuilder().loginRequest(for: parent.source)
                guard !Task.isCancelled else { return }
                guard let request else { parent.invalidLoginURL = true; return }
                if let userAgent = request.value(forHTTPHeaderField: "User-Agent"), !userAgent.isEmpty {
                    webView.customUserAgent = userAgent
                }
                let urls = [URL(string: parent.source.bookSourceUrl), request.url].compactMap { $0 }
                previousCookies = SourceBrowserCookies(HTTPCookieStorage.shared.cookies ?? [], for: urls).current
                let store = webView.configuration.websiteDataStore.httpCookieStore
                for cookie in previousCookies { await store.setCookie(cookie) }
                guard !Task.isCancelled else { return }
                self.webView = webView
                store.add(self)
                webView.load(request)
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
