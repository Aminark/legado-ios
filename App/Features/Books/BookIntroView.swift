import SwiftUI
@preconcurrency import WebKit

struct BookIntroView: View {
    let content: BookIntroContent
    let bookURL: String
    @State private var height: CGFloat = 80
    @State private var photo: IntroPhoto?

    var body: some View {
        let baseURL = BookIntroContent.baseURL(for: bookURL)
        switch content {
        case .plain(let text):
            Text(text).font(.subheadline).foregroundStyle(.secondary).lineSpacing(5)
        case .markdown(let markdown):
            Text(styledMarkdown(markdown, baseURL: baseURL))
                .font(.subheadline).lineSpacing(5)
                .environment(\.openURL, OpenURLAction { url in
                    guard let safe = BookIntroContent.webURL(url) else { return .discarded }
                    return .systemAction(safe)
                })
        case .html(let html), .web(let html):
            IntroWebView(page: .intro(html, baseURL), height: $height, photo: $photo)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .fullScreenCover(item: $photo) { image in
                    ReadingNavigationStack {
                        IntroWebView(page: .photo(image.url), height: .constant(0), photo: .constant(nil))
                            .navigationTitle("图片预览")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("完成") { photo = nil }
                                }
                            }
                    }
                }
        }
    }

    private func styledMarkdown(_ markdown: String, baseURL: URL?) -> AttributedString {
        var text = BookIntroContent.renderMarkdown(markdown, baseURL: baseURL)
        for (intent, range) in text.runs[\.presentationIntent] {
            if case .header(let level) = intent?.components.first?.kind {
                text[range].font = level == 1 ? Font.title2.bold() : Font.headline
            }
        }
        return text
    }
}

private struct IntroPhoto: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Both HTML formats are read-only. The document has no access to the source
/// runtime, login cookies or app services. Only our isolated client script runs.
private struct IntroWebView: UIViewRepresentable {
    enum Page: Equatable {
        case intro(String, URL?)
        case photo(URL)
    }

    let page: Page
    @Binding var height: CGFloat
    @Binding var photo: IntroPhoto?

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        if case .intro = page {
            let controller = configuration.userContentController
            controller.add(context.coordinator, contentWorld: .defaultClient, name: "intro")
            controller.addUserScript(WKUserScript(
                source: Self.observer, injectionTime: .atDocumentEnd,
                forMainFrameOnly: true, in: .defaultClient
            ))
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = ReadingTheme.canvasColor
        webView.scrollView.backgroundColor = ReadingTheme.canvasColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsLinkPreview = false
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        guard coordinator.loaded != page else { return }
        coordinator.loaded = page
        coordinator.allowInitialLoad = true
        switch page {
        case .intro(let html, let baseURL):
            webView.scrollView.isScrollEnabled = false
            webView.loadHTMLString(Self.head + html + "</body></html>", baseURL: baseURL)
        case .photo(let url):
            let address = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;")
            let image = #"<img style="object-fit:contain;width:100vw;height:100vh" src="\#(address)">"#
            webView.loadHTMLString(Self.head + image + "</body></html>", baseURL: nil)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "intro", contentWorld: .defaultClient)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var owner: IntroWebView
        var loaded: Page?
        var allowInitialLoad = false

        init(owner: IntroWebView) { self.owner = owner }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if allowInitialLoad, action.navigationType == .other, action.targetFrame?.isMainFrame == true {
                allowInitialLoad = false
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, let url = BookIntroContent.webURL(action.request.url) {
                UIApplication.shared.open(url)
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            if let size = message.body as? NSNumber, size.doubleValue.isFinite {
                let measured = ceil(CGFloat(size.doubleValue))
                let limit: CGFloat = 560
                let height = min(limit, max(1, measured))
                message.webView?.scrollView.isScrollEnabled = measured > limit
                if owner.height != height { owner.height = height }
            } else if let address = message.body as? String, let url = URL(string: address),
                      BookIntroContent.webURL(url) != nil || address.hasPrefix("data:image/") {
                owner.photo = IntroPhoto(url: url)
            }
        }
    }

    private static let head = """
    <!doctype html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <meta name="referrer" content="no-referrer">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: http: data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
    <style>
    \(RSSHTMLProcessor.appearanceStyle)
    body { font: -apple-system-subheadline; line-height: 1.55; overflow-wrap: anywhere;
           margin: 0 !important; display: flow-root; height: auto !important; }
    img { max-width: 100% !important; height: auto; cursor: zoom-in; }
    p:first-child { margin-top: 0; } p:last-child { margin-bottom: 0; }
    pre { white-space: pre-wrap; }
    input, button, textarea, select, iframe, object, embed { display: none !important; }
    </style></head><body>
    """

    private static let observer = """
    (() => {
      const report = value => window.webkit.messageHandlers.intro.postMessage(value);
      const body = document.body;
      const resize = () => report(Math.max(body.offsetHeight, body.scrollHeight));
      new ResizeObserver(resize).observe(body);
      resize();
      document.addEventListener('click', event => {
        const image = event.target.closest('img');
        if (!event.isTrusted || !image || !image.src) return;
        event.preventDefault();
        report(image.currentSrc || image.src);
      }, true);
    })();
    """
}
