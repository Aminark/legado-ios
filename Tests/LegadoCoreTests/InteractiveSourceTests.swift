import Foundation
import Testing
@testable import LegadoCore

private struct FormBrowser: SourceScriptInteraction {
    var verificationReply = "9527"
    func browse(_ address: String, title: String, waitsForDismissal: Bool) -> [String: String] {
        ["status": "201", "url": address, "body": title, "headers": #"{"X-Form":"complete"}"#]
    }
    func requestVerificationCode(_ imageURL: String) -> String {
        imageURL.isEmpty ? "" : verificationReply
    }
    func showMessage(_ message: String) {}
    func refreshDiscovery() {}
}

struct InteractiveSourceTests {
    @Test func formAcceptsStructuredFieldsAndBrowserReply() async throws {
        let input = #"{"bookSourceUrl":"https://forms.invalid","bookSourceName":"表单","loginUi":[{"name":"站点","type":"select"}],"loginUrl":"@js:function login(){}"}"#
        let source = try JSONDecoder().decode(BookSource.self, from: Data(input.utf8))
        #expect(source.offersLogin)
        #expect(source.loginScript == "function login(){}")
        var engine = JavaScriptRuleEvaluator()
        engine.interaction = FormBrowser()
        let result = try await engine.evaluateAsync(script: """
            var label = JSON.parse(source.loginUi)[0].name;
            var page = java.startBrowserAwait(source.getKey(), label);
            [page.statusCode(), page.body(), page.header('x-form')].join('/');
            """, result: .null, executionContext: .init(source: source))
        #expect(result.value.stringValue == "201/站点/complete")
    }

    @Test func blankConfigurationTakesTheJavaScriptFallback() throws {
        let result = try JavaScriptRuleEvaluator().evaluate(script: """
            try { JSON.parse('  '); 'parsed'; } catch (e) { e.name; }
            """, result: .null, executionContext: .init())
        #expect(result.value.stringValue == "SyntaxError")
    }

    @Test func scriptCookiePairsReachTheNativeJar() throws {
        let store = LegadoCookieStore.shared
        let url = try #require(URL(string: "https://\(UUID().uuidString).invalid"))
        defer { store.removeCookies(for: url.absoluteString) }
        store.setScriptCookies("sid=one; device=two", for: url.absoluteString)
        let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        #expect(Set(cookies.map(\.name)) == ["sid", "device"])
    }

    @Test(arguments: [
        "{'X-Source':'dynamic'}",
        "@js:\"{'X-Source':'dynamic'}\"",
        "<js>\"{'X-Source':'dynamic'}\"</js>"
    ])
    func webLoginRequestResolvesSourceAndLoginHeaders(_ header: String) async throws {
        var source = BookSource(bookSourceUrl: "https://\(UUID()).invalid", bookSourceName: "Login")
        source.header = header
        source.loginUrl = "/signin"
        BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "loginHeader", value: #"{"Authorization":"session"}"#)
        defer { BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "loginHeader", value: "") }

        let request = try #require(try await LegadoURLBuilder().loginRequest(for: source))
        #expect(request.url?.path == "/signin")
        #expect(request.value(forHTTPHeaderField: "X-Source") == "dynamic")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "session")
    }

    @Test func browserCookiesKeepTheirScopeAcrossLoginRedirects() async throws {
        let domain = UUID().uuidString.lowercased() + ".invalid"
        let origin = try #require(URL(string: "https://www.\(domain)"))
        let login = try #require(URL(string: "https://passport.\(domain)/login/check"))
        let ad = try #require(URL(string: "https://ad.\(domain)"))
        let cookies = [
            ("source=1; Path=/", origin), ("sid=abc; Secure; Path=/login", login),
            ("device=xyz; Path=/; Domain=\(domain)", login), ("tracking=3; Path=/", ad),
            ("admin=4; Path=/admin", login), ("expired=5; Max-Age=0; Path=/", login)
        ].flatMap { header, url in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url) }
        defer { cookies.forEach(HTTPCookieStorage.shared.deleteCookie) }
        let policy = SourceNetworkPolicy()
        let runtime = BookSourceRuntimeStore.shared
        let sourceID = origin.absoluteString
        let initial = runtime.loginRevision(for: sourceID)

        let snapshot = SourceBrowserCookies(cookies, for: [origin, login])
        await policy.syncWebLoginCookies(snapshot, sourceID: sourceID)
        #expect(runtime.loginRevision(for: sourceID) == initial + 1)
        await policy.syncWebLoginCookies(SourceBrowserCookies(cookies.reversed(), for: [origin, login]), sourceID: sourceID)
        #expect(runtime.loginRevision(for: sourceID) == initial + 1)
        let loginHeader = await policy.cookieHeader(sourceID: sourceID, url: login)
        #expect(Set(loginHeader.components(separatedBy: "; ")) == ["sid=abc", "device=xyz"])
        #expect(LegadoCookieStore.shared.cookie(for: login.absoluteString, key: "sid") == "abc")
        #expect(LegadoCookieStore.shared.cookie(for: login.absoluteString, key: "device") == "xyz")
        #expect(await policy.cookieHeader(sourceID: sourceID, url: origin).contains("source=1"))
        #expect(await policy.cookieHeader(sourceID: sourceID, url: ad) == "device=xyz")
        #expect(LegadoCookieStore.shared.cookie(for: ad.absoluteString, key: "tracking").isEmpty)
        for address in ["http://passport.\(domain)/login", "https://passport.\(domain)/login2",
                        "https://sub.passport.\(domain)/login", "https://passport.\(domain)/admin"] {
            let url = try #require(URL(string: address))
            #expect(await policy.cookieHeader(sourceID: sourceID, url: url) == "device=xyz")
        }
        let replacement = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": "sid=renewed; Secure; Path=/login"], for: login)
        await policy.syncWebLoginCookies(SourceBrowserCookies(replacement, for: [login]), sourceID: sourceID)
        #expect(runtime.loginRevision(for: sourceID) == initial + 2)
        let unchangedBrowser = SourceBrowserCookies(cookies, for: [login], replacing: cookies)
        await policy.syncWebLoginCookies(unchangedBrowser, sourceID: sourceID)
        #expect(runtime.loginRevision(for: sourceID) == initial + 2)
        #expect(LegadoCookieStore.shared.cookie(for: login.absoluteString, key: "sid") == "renewed")
        let logout = SourceBrowserCookies([], for: [login], replacing: replacement)
        await policy.syncWebLoginCookies(logout, sourceID: sourceID)
        #expect(runtime.loginRevision(for: sourceID) == initial + 3)
        #expect(await policy.cookieHeader(sourceID: sourceID, url: login) == "device=xyz")
        #expect(LegadoCookieStore.shared.cookie(for: login.absoluteString, key: "sid").isEmpty)
        await policy.syncWebLoginCookies(logout, sourceID: sourceID)
        #expect(runtime.loginRevision(for: sourceID) == initial + 3)
    }

    @Test func webLoginRetiresSupersededAndDeletedLegacyCookiePairs() async throws {
        let domain = UUID().uuidString.lowercased() + ".invalid"
        let login = try #require(URL(string: "https://passport.\(domain)/login"))
        let sibling = try #require(URL(string: "https://www.\(domain)/other"))
        let store = LegadoCookieStore.shared
        defer {
            store.removeCookies(for: login.absoluteString)
            store.removeCookies(for: sibling.absoluteString)
            PersistentRuntimeCache.shared.remove("webLoginGeneration_\(login.absoluteString)")
        }
        store.setCookie("sid=old; Path=/login", for: login.absoluteString)
        store.setCookie("loggedOut=previous; Path=/login", for: login.absoluteString)
        store.setCookie("unrelated=keep; Path=/other", for: sibling.absoluteString)
        let installed = HTTPCookieStorage.shared.cookies(for: login) ?? []
        let updated = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": "sid=new; Secure; Path=/login"], for: login)

        await SourceNetworkPolicy().syncWebLoginCookies(SourceBrowserCookies(updated, for: [login], replacing: installed),
                                                       sourceID: login.absoluteString)
        #expect(store.cookie(for: login.absoluteString, key: "sid") == "new")
        #expect(store.cookie(for: sibling.absoluteString, key: "sid").isEmpty)
        #expect(store.cookie(for: login.absoluteString, key: "loggedOut").isEmpty)
        #expect(PersistentRuntimeCache.shared.cookie(for: domain) == "unrelated=keep")
    }

    @Test func settingWebCookieHeaderOnlyInvalidatesChangedLoginValues() async throws {
        let url = try #require(URL(string: "https://\(UUID()).invalid"))
        let policy = SourceNetworkPolicy()
        let sourceID = url.absoluteString
        let runtime = BookSourceRuntimeStore.shared
        let initial = runtime.loginRevision(for: sourceID)
        await policy.setCookieHeader("token=a=b; device=one", sourceID: sourceID, url: url)
        #expect(runtime.loginRevision(for: sourceID) == initial + 1)
        await policy.setCookieHeader("device=one; token=a=b", sourceID: sourceID, url: url)
        #expect(runtime.loginRevision(for: sourceID) == initial + 1)
        await policy.setCookieHeader("token=c", sourceID: sourceID, url: url)
        #expect(runtime.loginRevision(for: sourceID) == initial + 2)
    }
}

extension InteractiveSourceTests {
    @Test func formTokensAreScopedAndRoundTripAsBytes() throws {
        let evaluator = JavaScriptRuleEvaluator()
        let source = BookSource(bookSourceUrl: UUID().uuidString, bookSourceName: "第一组")
        let other = BookSource(bookSourceUrl: UUID().uuidString, bookSourceName: "第二组")
        let result = try evaluator.evaluate(script: """
            var box = java.createSymmetricCrypto('AES', '0123456789abcdef');
            cache.putMemory('value', box.encryptBase64('阅读🌙'));
            box.decryptStr(cache.getFromMemory('value'));
            """, result: .null, executionContext: .init(source: source))
        #expect(result.value.stringValue == "阅读🌙")
        let isolated = try evaluator.evaluate(script: "cache.getFromMemory('value') == null", result: .null,
                                              executionContext: .init(source: other))
        #expect(isolated.value == .bool(true))
    }

    @Test func verificationCodeAndLoginHeaderHelpersBridgeToJavaScript() async throws {
        let source = BookSource(bookSourceUrl: "https://\(UUID()).invalid", bookSourceName: "验证码书源")
        defer {
            BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "loginHeader", value: "")
            BookSourceRuntimeStore.shared.put(sourceID: source.id, key: "loginInfo", value: "")
        }
        var engine = JavaScriptRuleEvaluator()
        engine.interaction = FormBrowser(verificationReply: "8421")
        let result = try await engine.evaluateAsync(script: """
            source.putLoginHeader(JSON.stringify({"X-Token": "abc"}));
            source.putLoginInfo(JSON.stringify({"user": "demo"}));
            var tokenBefore = source.getLoginHeaderMap()["X-Token"];
            var code = java.getVerificationCode("https://example.invalid/captcha.png");
            source.removeLoginHeader();
            source.removeLoginInfo();
            [tokenBefore, code, source.getLoginHeader(), source.getLoginInfo()].join("|");
            """, result: .null, executionContext: .init(source: source))
        #expect(result.value.stringValue == "abc|8421||")
    }

    @Test func interactiveWebViewUserAgentAvoidsDefaultDesktopChromeSpoof() {
        let mobileFallback = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"
        #expect(
            LegadoURLBuilder.interactiveWebViewUserAgent(
                requestUserAgent: LegadoURLBuilder.defaultUserAgent,
                mobileFallback: mobileFallback
            ) == mobileFallback
        )
        #expect(
            LegadoURLBuilder.interactiveWebViewUserAgent(
                requestUserAgent: nil,
                mobileFallback: mobileFallback
            ) == mobileFallback
        )
        #expect(
            LegadoURLBuilder.interactiveWebViewUserAgent(
                requestUserAgent: "CustomSourceAgent/2.0",
                mobileFallback: mobileFallback
            ) == "CustomSourceAgent/2.0"
        )
    }
}
