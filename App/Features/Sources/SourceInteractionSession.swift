import SwiftUI
@preconcurrency import WebKit

extension Notification.Name {
    static let sourceLoginUpdated = Notification.Name("Legado.sourceLoginUpdated")
}

/// A synchronous script can wait on its own worker. The view completes this
/// ticket on dismissal, including cancellation when its owning reader closes.
private final class InteractionTicket<Value: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var reply: Value?

    func finish(_ value: Value) {
        condition.lock()
        defer { condition.unlock() }
        guard reply == nil else { return }
        reply = value
        condition.broadcast()
    }

    func result(fallback: Value) -> Value {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: 300)
        while reply == nil {
            if !condition.wait(until: deadline) { break }
        }
        return reply ?? fallback
    }
}

@MainActor
final class SourceInteractionSession: ObservableObject, SourceScriptInteraction {
    fileprivate struct Page: Identifiable {
        let id = UUID()
        let url: URL
        let title: String
        let source: BookSource
    }

    fileprivate struct Verification: Identifiable {
        let id = UUID()
        let imageAddress: String
        let source: BookSource
    }

    fileprivate enum Modal: Identifiable {
        case browser(Page)
        case verification(Verification)

        var id: UUID {
            switch self {
            case .browser(let page): page.id
            case .verification(let verification): verification.id
            }
        }
    }

    @Published fileprivate var modal: Modal?
    @Published var message: String?
    @Published fileprivate var messageToken = UUID()
    fileprivate var source: BookSource?
    private var browserTicket: InteractionTicket<[String: String]>?
    private var verificationTicket: InteractionTicket<String>?
    private var pageResult: [String: String] = [:]
    private var pendingCookieSync: Task<Void, Never>?
    private var verificationResult = ""

    var isPresenting: Bool { modal != nil }

    var evaluator: JavaScriptRuleEvaluator {
        var evaluator = JavaScriptRuleEvaluator()
        evaluator.interaction = self
        return evaluator
    }

    nonisolated func browse(_ address: String, title: String, waitsForDismissal: Bool) -> [String: String] {
        guard !Thread.isMainThread else { return [:] }
        let request = InteractionTicket<[String: String]>()
        Task { @MainActor in
            guard modal == nil, browserTicket == nil, verificationTicket == nil, let source,
                  let url = Self.destination(address, relativeTo: source.bookSourceUrl) else {
                request.finish([:])
                return
            }
            if waitsForDismissal { browserTicket = request }
            modal = .browser(Page(url: url, title: title, source: source))
        }
        return waitsForDismissal ? request.result(fallback: [:]) : [:]
    }

    nonisolated func requestVerificationCode(_ imageURL: String) -> String {
        guard !Thread.isMainThread else { return "" }
        let request = InteractionTicket<String>()
        Task { @MainActor in
            let trimmed = imageURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, modal == nil, browserTicket == nil, verificationTicket == nil, let source else {
                request.finish("")
                return
            }
            verificationTicket = request
            verificationResult = ""
            modal = .verification(Verification(imageAddress: trimmed, source: source))
        }
        return request.result(fallback: "")
    }

    private static func destination(_ address: String, relativeTo source: String) -> URL? {
        if address.prefix(15).lowercased().hasPrefix("data:text/html"), let comma = address.firstIndex(of: ",") {
            let meta = address[..<comma].lowercased()
            let body = String(address[address.index(after: comma)...])
            let data = meta.contains(";base64") ? Data(base64Encoded: body, options: .ignoreUnknownCharacters)
                                                : Data((body.removingPercentEncoding ?? body).utf8)
            return data.flatMap { URL(string: "data:text/html;base64," + $0.base64EncodedString()) }
        }
        guard let url = URL(string: address, relativeTo: URL(string: source))?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    nonisolated func refreshDiscovery() {
        Task { @MainActor in
            guard let source else { return }
            NotificationCenter.default.post(name: .sourceLoginUpdated, object: source.id)
        }
    }

    nonisolated func showMessage(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor in
            self.message = trimmed
            self.messageToken = UUID()
        }
    }

    fileprivate func accept(_ result: [String: String], from id: UUID) {
        guard modal?.id == id else { return }
        pageResult = result
        pendingCookieSync = nil
        modal = nil
    }

    fileprivate func prepareDismiss(_ result: [String: String], syncTask: Task<Void, Never>?, from id: UUID) {
        guard modal?.id == id else { return }
        if pageResult.isEmpty { pageResult = result }
        if let syncTask { pendingCookieSync = syncTask }
    }

    fileprivate func acceptVerification(_ code: String, from id: UUID) {
        guard modal?.id == id else { return }
        verificationResult = code
        modal = nil
    }

    fileprivate func close() {
        let completedBrowser = browserTicket
        let browserResult = pageResult
        let syncTask = pendingCookieSync
        browserTicket = nil
        pageResult = [:]
        pendingCookieSync = nil
        if let completedBrowser {
            if let syncTask {
                Task { @MainActor in
                    await syncTask.value
                    completedBrowser.finish(browserResult)
                }
            } else {
                completedBrowser.finish(browserResult)
            }
        }

        let completedVerification = verificationTicket
        verificationTicket = nil
        completedVerification?.finish(verificationResult)
        verificationResult = ""

        modal = nil
    }
}

extension View {
    func sourceInteraction(_ session: SourceInteractionSession, source: BookSource) -> some View {
        modifier(SourceInteractionPresentation(session: session, source: source))
    }
}

private struct SourceInteractionPresentation: ViewModifier {
    @ObservedObject var session: SourceInteractionSession
    let source: BookSource

    func body(content: Content) -> some View {
        content
            .onAppear { session.source = source }
            .onChange(of: source.id) { _ in session.close(); session.source = source }
            .onDisappear { session.source = nil; session.close() }
            .sheet(item: $session.modal, onDismiss: session.close) { modal in
                switch modal {
                case .browser(let page):
                    ScriptBrowser(
                        page: page,
                        onDismissPrepare: { result, syncTask in
                            session.prepareDismiss(result, syncTask: syncTask, from: page.id)
                        },
                        close: { session.accept($0, from: page.id) }
                    )
                        .readingPresentationDetents([.medium, .large])
                case .verification(let verification):
                    SourceVerificationCodeSheet(verification: verification) { code in
                        session.acceptVerification(code, from: verification.id)
                    }
                    .readingPresentationDetents([.medium])
                }
            }
            // Render script toasts as a non-blocking banner instead of a modal
            // UIAlertController so `java.toast("获取验证码中")` followed by
            // `java.startBrowserAwait` or `java.getVerificationCode` never
            // collides with sheet presentation on iOS 16+.
            .overlay(alignment: .bottom) {
                if let text = session.message {
                    Text(text)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        }
                        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                        .onTapGesture { session.message = nil }
                        .transition(.opacity)
                        .task(id: session.messageToken) {
                            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                            if session.message == text { session.message = nil }
                        }
                }
            }
            .animation(.easeOut(duration: 0.2), value: session.message)
    }
}

private struct SourceVerificationCodeSheet: View {
    let verification: SourceInteractionSession.Verification
    let onComplete: (String) -> Void

    @State private var code = ""
    @State private var image: UIImage?
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var reloadToken = UUID()

    var body: some View {
        ReadingNavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground))
                        .frame(height: 110)
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 96)
                            .padding(6)
                    } else if isLoading {
                        ProgressView("正在加载验证码…")
                    } else {
                        Text(loadError ?? "验证码加载失败")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }
                }
                .onTapGesture { reloadToken = UUID() }

                TextField("请输入图形验证码", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { submit() }

                HStack {
                    Button("刷新验证码", systemImage: "arrow.clockwise") {
                        reloadToken = UUID()
                    }
                    .disabled(isLoading)
                    Spacer()
                    Text("点击图片也可刷新")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("输入验证码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onComplete("") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") { submit() }
                        .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .task(id: reloadToken) { await loadImage() }
    }

    private func submit() {
        onComplete(code.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func loadImage() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        let address = verification.imageAddress
        if address.lowercased().hasPrefix("data:"), let comma = address.firstIndex(of: ",") {
            let meta = address[..<comma].lowercased()
            let body = String(address[address.index(after: comma)...])
            let data = meta.contains(";base64")
                ? Data(base64Encoded: body, options: .ignoreUnknownCharacters)
                : Data((body.removingPercentEncoding ?? body).utf8)
            if let data, let decoded = UIImage(data: data) {
                image = decoded
                return
            }
            loadError = "验证码图片数据无效"
            return
        }
        do {
            var request = try await LegadoURLBuilder().coverRequest(
                address,
                source: verification.source,
                bookURL: verification.source.bookSourceUrl
            )
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let response = try await URLSessionHTTPTransport.shared.data(for: request)
            if let setCookie = response.headers.first(where: { $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame })?.value {
                LegadoCookieStore.shared.setCookie(setCookie, for: response.finalURL.absoluteString)
                if verification.source.enabledCookieJar != false {
                    SourceNetworkPolicy.shared.enqueueScriptCookies(
                        setCookie,
                        sourceID: verification.source.id,
                        url: response.finalURL,
                        isSetCookie: true
                    )
                }
            }
            guard !Task.isCancelled else { return }
            if let decoded = UIImage(data: response.data) {
                image = decoded
            } else {
                loadError = "无法解析验证码图片"
            }
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private struct ScriptBrowser: UIViewControllerRepresentable {
    let page: SourceInteractionSession.Page
    let onDismissPrepare: ([String: String], Task<Void, Never>?) -> Void
    let close: ([String: String]) -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = BrowserController(page: page, onDismissPrepare: onDismissPrepare, close: close)
        return UINavigationController(rootViewController: controller)
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class BrowserController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
        private let page: SourceInteractionSession.Page
        private let onDismissPrepare: ([String: String], Task<Void, Never>?) -> Void
        private let close: ([String: String]) -> Void
        private let browser: WKWebView
        private var response: HTTPURLResponse?
        private var installedCookies: [HTTPCookie] = []
        private var cookieSyncTask: Task<Void, Never>?
        private var didFinishExplicitly = false

        init(
            page: SourceInteractionSession.Page,
            onDismissPrepare: @escaping ([String: String], Task<Void, Never>?) -> Void,
            close: @escaping ([String: String]) -> Void
        ) {
            self.page = page
            self.onDismissPrepare = onDismissPrepare
            self.close = close
            browser = WKWebView(frame: .zero, configuration: SourceWebViewSupport.makeInteractiveConfiguration())
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { nil }

        override func loadView() { view = browser }
        override func viewDidLoad() {
            super.viewDidLoad()
            title = page.title
            navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self,
                                                                action: #selector(done))
            browser.isOpaque = false
            browser.backgroundColor = ReadingTheme.canvasColor
            browser.scrollView.backgroundColor = ReadingTheme.canvasColor
            browser.navigationDelegate = self
            browser.uiDelegate = self
            browser.allowsBackForwardNavigationGestures = true
            Task {
                var request = URLRequest(url: page.url)
                let source = page.source
                let headers = (try? await RuleExecutionWorker.run {
                    try BookSourceHeaderResolver().resolve(source)
                }) ?? [:]
                for (name, value) in headers {
                    request.setValue(value, forHTTPHeaderField: name)
                }
                let webUA = LegadoURLBuilder.interactiveWebViewUserAgent(
                    requestUserAgent: request.value(forHTTPHeaderField: "User-Agent"),
                    mobileFallback: SourceWebViewSupport.mobileSafariUserAgent
                )
                browser.customUserAgent = webUA
                request.setValue(webUA, forHTTPHeaderField: "User-Agent")
                if page.source.enabledCookieJar != false {
                    let urls = [URL(string: page.source.bookSourceUrl), page.url].compactMap { $0 }
                    installedCookies = SourceBrowserCookies(HTTPCookieStorage.shared.cookies ?? [], for: urls).current
                    let store = browser.configuration.websiteDataStore.httpCookieStore
                    for cookie in installedCookies {
                        await store.setCookie(cookie)
                    }
                    store.add(self)
                }
                browser.load(request)
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if !didFinishExplicitly, (isBeingDismissed || navigationController?.isBeingDismissed == true) {
                browser.configuration.websiteDataStore.httpCookieStore.remove(self)
                syncCookies()
                let headers = response?.allHeaderFields as? [String: String] ?? [:]
                let encoded = (try? JSONEncoder().encode(headers)) ?? Data()
                let status = response?.statusCode ?? (browser.url?.scheme == "data" ? 200 : 0)
                let result: [String: String] = status > 0 ? [
                    "body": "",
                    "url": browser.url?.absoluteString ?? "",
                    "status": String(status),
                    "headers": String(decoding: encoded, as: UTF8.self)
                ] : [:]
                onDismissPrepare(result, cookieSyncTask)
            }
        }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            syncCookies()
        }

        private func syncCookies() {
            guard page.source.enabledCookieJar != false else { return }
            let urls = [URL(string: page.source.bookSourceUrl), browser.url, page.url].compactMap { $0 }
            let sourceID = page.source.id
            let previousSync = cookieSyncTask
            cookieSyncTask = Task {
                await previousSync?.value
                let cookies = await browser.configuration.websiteDataStore.httpCookieStore.allCookies()
                let snapshot = SourceBrowserCookies(cookies, for: urls, replacing: installedCookies)
                installedCookies = cookies
                await SourceNetworkPolicy.shared.syncWebLoginCookies(snapshot, sourceID: sourceID)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
            if navigationResponse.isForMainFrame { response = navigationResponse.response as? HTTPURLResponse }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            syncCookies()
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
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

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code == NSURLErrorCancelled { return }
            navigationItem.prompt = error.localizedDescription
            response = nil
        }

        @objc private func done() {
            didFinishExplicitly = true
            navigationItem.rightBarButtonItem?.isEnabled = false
            Task {
                let body = await captureOuterHTML()
                browser.configuration.websiteDataStore.httpCookieStore.remove(self)
                syncCookies()
                await cookieSyncTask?.value
                let headers = response?.allHeaderFields as? [String: String] ?? [:]
                let encoded = (try? JSONEncoder().encode(headers)) ?? Data()
                close(["body": body, "url": browser.url?.absoluteString ?? "",
                                    "status": String(response?.statusCode ?? (browser.url?.scheme == "data" ? 200 : 0)),
                                    "headers": String(decoding: encoded, as: UTF8.self)])
            }
        }

        private func captureOuterHTML() async -> String {
            await withCheckedContinuation { continuation in
                browser.evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''") { value, _ in
                    continuation.resume(returning: value as? String ?? "")
                }
            }
        }
    }
}
