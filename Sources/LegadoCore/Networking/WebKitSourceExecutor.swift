#if canImport(WebKit)
import Foundation
@preconcurrency import WebKit

/// Background `WKWebView` request executor living inside `LegadoCore`.
///
/// Key guarantees compared to naive `didFinish` snapshots:
/// - Tracks HTTP status/headers exclusively on the main frame so third-party
///   captcha/ad iframes cannot poison the page status.
/// - Waits through anti-bot challenge pages (202/403/429/503, Cloudflare,
///   Qidian probe, meta-refresh) until the real document commits and settles.
/// - Observes `DOMContentLoaded` and applies a bounded subresource grace
///   period so slow embeds or analytics scripts do not stall an already-parsed page.
/// - Evaluates scripts via callback bridge with `undefined` normalization so
///   `WKError.javaScriptResultTypeIsUnsupported` never aborts a valid script.
public final class WebKitSourceExecutor: NSObject, SourceWebViewRequestExecuting, @unchecked Sendable {
    public override init() {
        super.init()
    }

    @MainActor
    public func execute(_ prepared: PreparedRequest, source: BookSource, timeout: TimeInterval) async throws -> HTTPResponse {
        let settings = ApplicationSettingsStore.shared.settings
        let effectiveTimeout = settings.timeoutSeconds > 0 ? Double(settings.timeoutSeconds) : timeout
        let resolvedUA = WebViewChallengePolicy.resolveUserAgent(
            requestHeaders: prepared.headers,
            applicationDefault: settings.userAgent
        )
        return try await WebKitRequestSession(
            prepared: prepared,
            source: source,
            timeout: effectiveTimeout,
            userAgent: resolvedUA
        ).run()
    }
}

public typealias WKSourceWebViewExecutor = WebKitSourceExecutor

@MainActor
private final class WebKitRequestSession: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private static let resourceMessageName = "legadoResource"
    private static let domReadyMessageName = "legadoDOMReady"
    private static let defaultSubresourceGraceSeconds: TimeInterval = 8

    private let prepared: PreparedRequest
    private let source: BookSource
    private let timeout: TimeInterval
    private let webView: WKWebView
    private var installedCookies: [HTTPCookie] = []
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var mainFrameStatus = 200
    private var mainFrameHeaders: [String: String] = [:]
    private var navigationEpoch = 0
    private var challenge = WebViewChallengePolicy.ChallengeState.unobserved
    private var pendingResource: String?
    private var readyForResources = false
    private var completed = false
    private var collectingResponse = false
    private var timeoutTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var domGraceTask: Task<Void, Never>?
    private var sourcePattern: NSRegularExpression?

    init(prepared: PreparedRequest, source: BookSource, timeout: TimeInterval, userAgent: String) {
        self.prepared = prepared
        self.source = source
        self.timeout = min(max(timeout, 3), 300)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.domReadyObserverScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        if prepared.sourceRegex != nil {
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.resourceObserverScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        view.customUserAgent = userAgent
        self.webView = view
        super.init()
        view.navigationDelegate = self
    }

    func run() async throws -> HTTPResponse {
        try Task.checkCancellation()
        if let pattern = prepared.sourceRegex {
            sourcePattern = try NSRegularExpression(pattern: pattern)
            webView.configuration.userContentController.add(self, name: Self.resourceMessageName)
        }
        webView.configuration.userContentController.add(self, name: Self.domReadyMessageName)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if self.completed {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                if Task.isCancelled {
                    self.finish(.failure(CancellationError()))
                    return
                }
                installRequestCookies { [weak self] in
                    self?.beginLoading()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(.failure(CancellationError()))
            }
        }
    }

    private func beginLoading() {
        guard !completed else { return }
        timeoutTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.timeout * 1_000_000_000))
            guard !Task.isCancelled, !self.completed else { return }
            if let pattern = self.prepared.sourceRegex {
                self.finish(.failure(RuleEngineError.invalidInput(
                    rule: pattern,
                    expected: "WebView 在超时前未找到匹配的可观察资源地址"
                )))
            } else {
                self.finish(.failure(URLError(.timedOut)))
            }
        }

        if let html = prepared.webViewHTML {
            webView.loadHTMLString(html, baseURL: prepared.url)
        } else {
            webView.load(prepared.urlRequest(timeout: timeout, handleCookies: true))
        }
    }

    private func installRequestCookies(completion: @escaping () -> Void) {
        guard let header = prepared.headers.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value,
              let host = prepared.url.host, !header.isEmpty else {
            completion()
            return
        }
        let cookies = header.split(separator: ";").compactMap { part -> HTTPCookie? in
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard pair.count == 2 else { return nil }
            let name = pair[0].trimmingCharacters(in: .whitespaces)
            if let stored = prepared.webViewCookies.first(where: {
                $0.name == name && $0.value == pair[1]
            }) { return stored }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: pair[1],
                .domain: host,
                .path: "/"
            ]
            if prepared.url.scheme == "https" { properties[.secure] = "TRUE" }
            return HTTPCookie(properties: properties)
        }
        guard !cookies.isEmpty else { completion(); return }
        installedCookies = cookies
        let group = DispatchGroup()
        for cookie in cookies {
            group.enter()
            webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { group.leave() }
        }
        group.notify(queue: .main, execute: completion)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        navigationEpoch &+= 1
        challenge = .unobserved
        mainFrameStatus = 200
        mainFrameHeaders = [:]
        collectingResponse = false
        pendingResource = nil
        readyForResources = false
        settleTask?.cancel()
        domGraceTask?.cancel()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        if prepared.webViewHTML == nil, let address = webView.url?.absoluteString {
            observeResource(address)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse {
            mainFrameStatus = response.statusCode
            mainFrameHeaders = response.allHeaderFields.reduce(into: [:]) { result, entry in
                result[String(describing: entry.key)] = String(describing: entry.value)
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        domGraceTask?.cancel()
        scheduleCapture(epoch: navigationEpoch, triggeredByDOMGrace: false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        handleNavigationFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        handleNavigationFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(URLError(.networkConnectionLost)))
    }

    private func handleNavigationFailure(_ error: Error) {
        let nsError = error as NSError
        // Ignore superseded navigations caused by challenge/meta/JS redirects.
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 { return }
        finish(.failure(error))
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == Self.resourceMessageName {
            if let address = message.body as? String {
                observeResource(address)
            }
            return
        }
        if message.name == Self.domReadyMessageName, message.frameInfo.isMainFrame,
           message.frameInfo.request.url == webView.url {
            // Capture markers now: the page can replace its DOM before didFinish.
            observeChallenge(message.body)
            armDOMSubresourceGraceTimer(epoch: navigationEpoch)
        }
    }

    private func armDOMSubresourceGraceTimer(epoch: Int) {
        domGraceTask?.cancel()
        let grace = min(Self.defaultSubresourceGraceSeconds, max(timeout * 0.45, 2.5))
        domGraceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.completed, self.navigationEpoch == epoch else { return }
            self.scheduleCapture(epoch: epoch, triggeredByDOMGrace: true)
        }
    }

    // MARK: - Capture & Challenge Handling

    private func scheduleCapture(epoch: Int, triggeredByDOMGrace: Bool) {
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            guard let self else { return }
            do {
                if !triggeredByDOMGrace {
                    let defaultDelay = prepared.webJavaScript == nil ? 650 : 0
                    let delay = 100 + min(max(prepared.webViewDelayMilliseconds, defaultDelay), 300_000)
                    try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                }
                guard !Task.isCancelled, !completed, navigationEpoch == epoch else { return }

                try await waitIfChallengePage(epoch: epoch)
                guard !Task.isCancelled, !completed, navigationEpoch == epoch else { return }
                if challenge.shouldReturnDocument(mainFrameStatus) {
                    let document = await evaluateScriptSafely(WebViewChallengePolicy.wrappedEvaluationScript(""))
                    await deliver(document.value ?? "", epoch: epoch)
                    return
                }

                if sourcePattern != nil {
                    readyForResources = true
                    if let pendingResource {
                        await deliver(pendingResource, epoch: epoch)
                        return
                    }
                    if let script = prepared.webJavaScript, !script.isEmpty {
                        _ = await evaluateScriptSafely(WebViewChallengePolicy.wrappedEvaluationScript(script))
                    }
                    return
                }

                let wrapped = WebViewChallengePolicy.wrappedEvaluationScript(prepared.webJavaScript ?? "")
                for attempt in 0..<24 {
                    try Task.checkCancellation()
                    guard !completed, navigationEpoch == epoch else { return }
                    let outcome = await evaluateScriptSafely(wrapped)
                    if let body = outcome.value {
                        await deliver(body, epoch: epoch)
                        return
                    }
                    if let scriptError = outcome.error, prepared.webJavaScript?.isEmpty == false {
                        throw scriptError
                    }
                    let waitMs = min(attempt + 1, 5) * 200
                    try await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                }
                throw URLError(.timedOut)
            } catch {
                guard !Task.isCancelled else { return }
                finish(.failure(error))
            }
        }
    }

    private func waitIfChallengePage(epoch: Int) async throws {
        for attempt in 0...18 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 500_000_000) }
            let (snapshot, _) = await evaluateJavaScript(Self.challengeDocumentScript) { raw -> (String, String, Bool)? in
                guard let dictionary = raw as? [String: Any],
                      let title = dictionary["title"] as? String,
                      let html = dictionary["html"] as? String,
                      let hasBody = dictionary["hasBody"] as? Bool else { return nil }
                return (title, html, hasBody)
            }
            try Task.checkCancellation()
            guard !completed, navigationEpoch == epoch else { throw CancellationError() }
            if let (title, html, hasBody) = snapshot {
                challenge.observe(statusCode: mainFrameStatus, title: title, html: html, hasBody: hasBody)
            }
            if challenge != .waiting { return }
        }
        // An unresolved interstitial is still a response. Return its actual
        // document and status once polling expires, even for a resource rule.
    }

    private func observeChallenge(_ value: Any) {
        guard let snapshot = value as? [String: Any], let title = snapshot["title"] as? String,
              let html = snapshot["html"] as? String, let hasBody = snapshot["hasBody"] as? Bool else { return }
        challenge.observe(statusCode: mainFrameStatus, title: title, html: html, hasBody: hasBody)
    }

    private func evaluateJavaScript<T: Sendable>(
        _ script: String,
        transform: @escaping @MainActor (Any) -> T?
    ) async -> (value: T?, error: Error?) {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == WKError.errorDomain,
                       nsError.code == WKError.javaScriptResultTypeIsUnsupported.rawValue {
                        continuation.resume(returning: (nil, nil))
                        return
                    }
                    continuation.resume(returning: (nil, error))
                    return
                }
                guard let result, !(result is NSNull) else {
                    continuation.resume(returning: (nil, nil))
                    return
                }
                continuation.resume(returning: (transform(result), nil))
            }
        }
    }

    private func evaluateScriptSafely(_ script: String) async -> (value: String?, error: Error?) {
        await evaluateJavaScript(script) { result in
            if let string = result as? String {
                return string
            }
            if JSONSerialization.isValidJSONObject(result),
               let data = try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed]) {
                return String(decoding: data, as: UTF8.self)
            }
            return String(describing: result)
        }
    }

    private func observeResource(_ address: String) {
        guard !completed, !collectingResponse, let pattern = sourcePattern else { return }
        let range = NSRange(address.startIndex..., in: address)
        guard pattern.firstMatch(in: address, range: range)?.range == range else { return }
        if !readyForResources, WebViewChallengePolicy.isChallengeStatus(mainFrameStatus) || challenge.shouldReturnDocument(mainFrameStatus) {
            if pendingResource == nil { pendingResource = address }
            return
        }
        collectingResponse = true
        let epoch = navigationEpoch
        Task { [weak self] in await self?.deliver(address, epoch: epoch) }
    }

    private func deliver(_ body: String, epoch: Int) async {
        guard !Task.isCancelled, !completed, epoch == navigationEpoch else { return }
        let targetURL = webView.url ?? prepared.url
        var response = HTTPResponse(
            data: Data(body.utf8),
            statusCode: challenge.effectiveStatus(mainFrameStatus),
            headers: mainFrameHeaders,
            finalURL: targetURL,
            requestedCharset: "utf-8"
        )
        if source.enabledCookieJar == true {
            let cookies = await allWebViewCookies()
            response.webViewCookies = SourceBrowserCookies(cookies, for: [targetURL], replacing: installedCookies)
        }
        guard !Task.isCancelled, !completed, epoch == navigationEpoch else { return }
        finish(.success(response))
    }

    private func allWebViewCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    private func finish(_ result: Result<HTTPResponse, Error>) {
        guard !completed else { return }
        completed = true
        timeoutTask?.cancel()
        settleTask?.cancel()
        domGraceTask?.cancel()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.domReadyMessageName)
        if sourcePattern != nil {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.resourceMessageName)
        }
        webView.configuration.userContentController.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.stopLoading()
        continuation?.resume(with: result)
        continuation = nil
    }

    private static let challengeDocumentScript = """
    ({
        title: document.title || '',
        html: document.documentElement ? document.documentElement.outerHTML.slice(0, 16384) : '',
        hasBody: !!(document.body && document.body.innerHTML.trim())
    })
    """

    private static let domReadyObserverScript = #"""
    (() => {
        const notify = () => {
            try { window.webkit.messageHandlers.legadoDOMReady.postMessage(\#(challengeDocumentScript)); } catch (_) {}
        };
        if (document.readyState === 'interactive' || document.readyState === 'complete') {
            notify();
        } else {
            document.addEventListener('DOMContentLoaded', notify, { once: true });
        }
    })();
    """#

    private static let resourceObserverScript = #"""
    (() => {
        const send = value => {
            try { if (value) window.webkit.messageHandlers.legadoResource.postMessage(new URL(String(value), document.baseURI).href); } catch (_) {}
        };
        try {
            new PerformanceObserver(list => list.getEntries().forEach(entry => send(entry.name))).observe({type:'resource', buffered:true});
        } catch (_) {}
        const originalFetch = window.fetch;
        if (originalFetch) window.fetch = function(input, init) {
            const result = originalFetch.apply(this, arguments);
            send(typeof input === 'string' || input instanceof URL ? input : input.url);
            return result;
        };
        const open = XMLHttpRequest.prototype.open, transmit = XMLHttpRequest.prototype.send;
        const addresses = new WeakMap();
        XMLHttpRequest.prototype.open = function(method, url) { const result = open.apply(this, arguments); addresses.set(this, url); return result; };
        XMLHttpRequest.prototype.send = function() { const result = transmit.apply(this, arguments); send(addresses.get(this)); return result; };
        document.addEventListener('loadstart', event => {
            if (event.target instanceof HTMLMediaElement) send(event.target.currentSrc || event.target.src);
        }, true);
        window.addEventListener('load', () => performance.getEntriesByType('resource').forEach(entry => send(entry.name)));
    })();
    """#
}
#endif
