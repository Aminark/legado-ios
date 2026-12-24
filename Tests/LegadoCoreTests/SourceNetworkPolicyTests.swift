import Foundation
import Testing
@testable import LegadoCore

struct SourceNetworkPolicyTests {
    @Test func boundedDelegateImplementsTaskAuthenticationSelector() {
        let delegate = BoundedDataTaskDelegate(maxBytes: 1_024, settingsStore: .shared, interceptHostsRedirects: true)
        #expect(delegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))))
    }

    @Test func persistentCookieDomainGroupsSubdomains() {
        #expect(LegadoCookieStore.persistenceDomain(for: "www.example.com") == "example.com")
        #expect(LegadoCookieStore.persistenceDomain(for: "www.content.example.com") == "example.com")
        #expect(LegadoCookieStore.persistenceDomain(for: "www.biquge.com.cn") == "biquge.com.cn")
        #expect(LegadoCookieStore.persistenceDomain(for: "1.2.3.4") == "1.2.3.4")
        #expect(LegadoCookieStore.persistenceDomain(for: "localhost") == "localhost")
    }

    @Test func parsesConcurrentRateFormats() {
        let burst = SourceRateLimit(rawValue: "3/1000")
        let serial = SourceRateLimit(rawValue: "250")
        #expect(burst?.accessLimit == 3)
        #expect(burst?.intervalMilliseconds == 1_000)
        #expect(serial?.accessLimit == 1)
        #expect(serial?.intervalMilliseconds == 250)
        #expect(SourceRateLimit(rawValue: "0") == nil)
        #expect(SourceRateLimit(rawValue: "broken") == nil)
    }

    @Test func requestLimitsAlsoApplyToProgrammaticChanges() throws {
        var prepared = try LegadoURLBuilder().prepare(#"https://reader.example/page,{"retry":300}"#)
        #expect(prepared.retry == 10)
        prepared.retry = .min
        #expect(prepared.retry == 0)
        prepared.retry = .max
        #expect(prepared.retry == 10)
        for rate in ["\(Int64.max)", "1/\(Int64.max)"] {
            let limit = try #require(SourceRateLimit(rawValue: rate))
            var window = SourceRateWindow()
            #expect(window.reserve(now: .max - 5, limit: limit) == 0)
            #expect(window.reserve(now: .max, limit: limit) == 3_599_995)
        }
    }

    @Test func imageHeaderPrecedenceAndOriginScope() async throws {
        var source = BookSource(bookSourceUrl: "https://books.example/library", bookSourceName: "源")
        source.header = #"{"Referer":"https://books.example/","Authorization":"source credential","X-Book-Token":"private","User-Agent":"reader"}"#
        let builder = LegadoURLBuilder()
        let own = try await builder.coverRequest(#"/img,{"headers":{"referer":"https://books.example/book"}}"#,
                                                 source: source, bookURL: "https://books.example/title")
        #expect(own.url?.absoluteString == "https://books.example/img")
        #expect(own.value(forHTTPHeaderField: "Referer") == "https://books.example/book")
        #expect(own.value(forHTTPHeaderField: "Authorization") == "source credential")
        #expect(!ReviewPageAddress.permitsRedirect(for: own, to: URL(string: "https://other.example/img")))
        let cdn = try await builder.coverRequest(#"https://img.example/a,{"headers":{"X-Image-Key":"specific"}}"#,
                                                 source: source, bookURL: nil)
        #expect(cdn.value(forHTTPHeaderField: "X-Image-Key") == "specific")
        #expect(cdn.value(forHTTPHeaderField: "User-Agent") == "reader")
        #expect(cdn.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(cdn.value(forHTTPHeaderField: "X-Book-Token") == nil)
        #expect(!cdn.httpShouldHandleCookies)
    }

    @Test func fixedWindowReservesAndReportsWait() {
        let limit = SourceRateLimit(rawValue: "2/100")!
        var window = SourceRateWindow()

        #expect(window.reserve(now: 1_000, limit: limit) == 0)
        #expect(window.reserve(now: 1_010, limit: limit) == 0)
        #expect(window.reserve(now: 1_020, limit: limit) == 80)
        #expect(window.reserve(now: 1_100, limit: limit) == 0)
    }

    @Test func cookiesAreIsolatedBySourceAndExplicitValuesWin() async throws {
        let policy = SourceNetworkPolicy()
        let url = URL(string: "https://same.example/path")!
        await policy.setCookieHeader("token=A; shared=stored", sourceID: "source-a", url: url)
        await policy.setCookieHeader("token=B", sourceID: "source-b", url: url)

        #expect(await policy.cookieHeader(sourceID: "source-a", url: url).contains("token=A"))
        #expect(await policy.cookieHeader(sourceID: "source-b", url: url) == "token=B")

        var source = BookSource(bookSourceUrl: "source-a", bookSourceName: "A")
        source.enabledCookieJar = true
        let prepared = try LegadoURLBuilder().prepare(#"https://same.example/path, {"headers":{"Cookie":"shared=explicit"}}"#)
        let transport = RecordingPolicyTransport(results: [.success(.init(data: Data(), statusCode: 200, headers: [:], finalURL: url))])
        _ = try await policy.execute(prepared, source: source, transport: transport, timeout: 1)
        let cookie = await transport.requests().first?.value(forHTTPHeaderField: "Cookie") ?? ""
        #expect(cookie.contains("token=A"))
        #expect(cookie.contains("shared=explicit"))
        #expect(!cookie.contains("shared=stored"))
    }

    @Test func retriesFailedHTTPResponsesConfiguredNumberAndHonorsDisabledCookieJar() async throws {
        let policy = SourceNetworkPolicy()
        let url = URL(string: "https://retry.example/data")!
        await policy.setCookieHeader("session=secret", sourceID: "source", url: url)
        var source = BookSource(bookSourceUrl: "source", bookSourceName: "源")
        source.enabledCookieJar = false
        let prepared = try LegadoURLBuilder().prepare(#"https://retry.example/data, {"retry":2}"#)
        let response = HTTPResponse(data: Data("ok".utf8), statusCode: 200, headers: [:], finalURL: url)
        let failed500 = HTTPResponse(data: Data(), statusCode: 500, headers: [:], finalURL: url)
        let failed502 = HTTPResponse(data: Data(), statusCode: 502, headers: [:], finalURL: url)
        let transport = RecordingPolicyTransport(results: [
            .failure(HTTPClientError.statusResponse(failed500)),
            .failure(HTTPClientError.statusResponse(failed502)),
            .success(response)
        ])

        let result = try await policy.execute(prepared, source: source, transport: transport, timeout: 1)

        #expect(String(decoding: result.data, as: UTF8.self) == "ok")
        #expect(await transport.requests().count == 3)
        #expect(await transport.requests().allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    }

    @Test func doesNotRetryTransportFailures() async throws {
        let prepared = try LegadoURLBuilder().prepare(#"https://retry.example/data, {"retry":3}"#)
        let transport = RecordingPolicyTransport(results: [.failure(URLError(.timedOut))])

        await #expect(throws: URLError.self) {
            _ = try await SourceNetworkPolicy().execute(
                prepared,
                source: .init(bookSourceUrl: "retry", bookSourceName: "重试源"),
                transport: transport,
                timeout: 1
            )
        }

        #expect(await transport.requests().count == 1)
    }

    @Test func capturesCookiesWhileRetryingFailedHTTPResponse() async throws {
        let policy = SourceNetworkPolicy()
        let url = URL(string: "https://auth.example/data")!
        let failed = HTTPResponse(
            data: Data(),
            statusCode: 429,
            headers: ["Set-Cookie": "session=renewed; Path=/; Secure"],
            finalURL: url
        )
        let success = HTTPResponse(data: Data("ok".utf8), statusCode: 200, headers: [:], finalURL: url)
        let transport = RecordingPolicyTransport(results: [
            .failure(HTTPClientError.statusResponse(failed)),
            .success(success)
        ])
        let source = BookSource(bookSourceUrl: "auth-source", bookSourceName: "登录源")
        let prepared = try LegadoURLBuilder().prepare(#"https://auth.example/data, {"retry":1}"#)

        _ = try await policy.execute(prepared, source: source, transport: transport, timeout: 1)

        #expect(await policy.cookieHeader(sourceID: source.id, url: url).contains("session=renewed"))
        #expect(await transport.requests().count == 2)
        #expect(await transport.requests().last?.value(forHTTPHeaderField: "Cookie") == "session=renewed")
    }

    @Test func capturesRedirectCookieBeforeFollowingAndKeepsItForLaterRequests() async throws {
        let server = try HostsLoopbackServer()
        let port = try await server.start()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(port)"
        let builder = LegadoURLBuilder()
        let login = try builder.prepare(base + "/login")
        let chapter = try builder.prepare(base + "/chapter")
        let policy = SourceNetworkPolicy()
        var source = BookSource(bookSourceUrl: base, bookSourceName: "登录源")
        source.enabledCookieJar = true
        let suite = "legado.redirect-cookie.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = URLSessionHTTPTransport(settingsStore: ApplicationSettingsStore(defaults: defaults))

        let redirected = try await policy.execute(login, source: source, transport: transport, timeout: 5)
        #expect(redirected.finalURL == chapter.url)
        #expect(redirected.decodedText.contains("session=renewed"))
        #expect(await policy.cookieHeader(sourceID: source.id, url: chapter.url) == "session=renewed")
        #expect(await policy.cookieHeader(sourceID: source.id, url: login.url).isEmpty)
        let subsequent = try await policy.execute(chapter, source: source, transport: transport, timeout: 5)
        #expect(subsequent.decodedText.contains("session=renewed"))
    }

    @Test(arguments: [301, 302, 303, 307, 308])
    func redirectMergesOnlyDestinationCookiesAndPreservesMethodSemantics(status: Int) async throws {
        let policy = SourceNetworkPolicy()
        let prepared = try LegadoURLBuilder().prepare(
            #"https://login.redirect.test/session,{"method":"POST","body":"login=1","headers":{"Cookie":"private=1","Authorization":"secret"}}"#
        )
        let target = try #require(URL(string: "https://books.redirect.test/home"))
        let source = BookSource(bookSourceUrl: prepared.url.absoluteString, bookSourceName: "登录源")
        await policy.setCookieHeader("target=1", sourceID: source.id, url: target)
        let transport = RecordingPolicyTransport(results: [
            .success(.init(data: Data(), statusCode: status, headers: [
                "Location": target.absoluteString, "Set-Cookie": "session=new; Domain=redirect.test; Path=/; Secure"
            ], finalURL: prepared.url)),
            .success(.init(data: Data(), statusCode: 200, headers: [:], finalURL: target))
        ])

        _ = try await policy.execute(prepared, source: source, transport: transport, timeout: 1)
        let hop = try #require(await transport.requests().last)
        let pairs = Set((hop.value(forHTTPHeaderField: "Cookie") ?? "").components(separatedBy: "; "))
        #expect(hop.url == target)
        #expect(pairs == ["target=1", "session=new"])
        #expect(hop.value(forHTTPHeaderField: "Authorization") == nil)
        let keepsBody = status == 307 || status == 308
        #expect(hop.httpMethod == (keepsBody ? "POST" : "GET"))
        #expect(hop.httpBody == (keepsBody ? prepared.body : nil))
    }

    @Test func decodesExplicitLegacyCharsetAndHeaderCharset() throws {
        let gb18030 = try #require(HTTPTextDecoder.encoding(named: "GB18030"))
        let chinese = "旧编码正文"
        let legacyData = try #require(chinese.data(using: gb18030))
        let url = try #require(URL(string: "https://encoding.example"))

        let explicit = HTTPResponse(data: legacyData, statusCode: 200, headers: [:], finalURL: url, requestedCharset: "gbk")
        let header = HTTPResponse(data: legacyData, statusCode: 200, headers: ["Content-Type": "text/html; charset=GB18030"], finalURL: url)

        #expect(explicit.decodedText == chinese)
        #expect(header.decodedText == chinese)
    }

    @Test func removesUnicodeBOMBeforeDecoding() throws {
        let url = try #require(URL(string: "https://encoding.example"))
        let text = "目录正文"
        var data = Data([0xFF, 0xFE])
        data.append(try #require(text.data(using: .utf16LittleEndian)))

        #expect(HTTPResponse(data: data, statusCode: 200, headers: [:], finalURL: url).decodedText == text)
    }

    @Test func appliesResponseBodyJavaScriptAndCarriesVariables() async throws {
        let url = try #require(URL(string: "https://script.example/content"))
        let prepared = try LegadoURLBuilder().prepare(
            #"https://script.example/content, {"bodyJs":"java.put('bodyChanged', 'yes'); result.replace('旧正文', '新正文')"}"#
        )
        let transport = RecordingPolicyTransport(results: [.success(.init(
            data: Data("旧正文".utf8),
            statusCode: 200,
            headers: [:],
            finalURL: url
        ))])

        let response = try await SourceNetworkPolicy().execute(
            prepared,
            source: .init(bookSourceUrl: "script", bookSourceName: "脚本源"),
            transport: transport,
            timeout: 1
        )

        #expect(response.decodedText == "新正文")
        #expect(response.requestVariables["bodyChanged"] == "yes")
    }

    @Test(arguments: [false, true]) func webScriptAloneDoesNotEnableWebViewAndBodyScriptStillRuns(explicitlyDisabled: Bool) async throws {
        let url = try #require(URL(string: "https://plain-http.test/content"))
        let options = explicitlyDisabled ? #"{"webView":false,"webJs":"throw new Error('must not run')","bodyJs":"result + '-body'"}"#
            : #"{"webJs":"throw new Error('must not run')","bodyJs":"result + '-body'"}"#
        let prepared = try LegadoURLBuilder().prepare(url.absoluteString + "," + options)
        let transport = RecordingPolicyTransport(results: [.success(.init(data: Data("HTTP".utf8), statusCode: 200, headers: [:], finalURL: url))])
        let executor = await RecordingWebViewExecutor(response: .init(data: Data("wrong".utf8), statusCode: 200, headers: [:], finalURL: url))
        let result = try await SourceNetworkPolicy().execute(prepared, source: .init(bookSourceUrl: "source", bookSourceName: "源"),
            transport: transport, timeout: 1, webViewExecutor: executor)
        #expect(result.decodedText == "HTTP-body")
        #expect(await transport.requests().count == 1)
        #expect(await executor.callCount == 0)
    }

    @Test func inactiveWebScriptDoesNotBlockDataURIOrStreamingHTTP() async throws {
        let source = BookSource(bookSourceUrl: "source", bookSourceName: "源")
        let data = try LegadoURLBuilder().prepare(#"data:text/plain,fixture,{"webJs":"throw new Error('ignored')","bodyJs":"result + '-body'"}"#)
        let policy = SourceNetworkPolicy()
        let result = try await policy.execute(data, source: source, transport: RecordingPolicyTransport(results: []), timeout: 1)
        #expect(result.decodedText == "fixture-body")
        let url = try #require(URL(string: "https://plain-http.test/stream"))
        let stream = try LegadoURLBuilder().prepare(url.absoluteString + #",{"webJs":"throw new Error('ignored')"}"#)
        let transport = RecordingStreamingTransport(url: url, chunks: [Data("a".utf8), Data("b".utf8)])
        let streamed = try await policy.executeStream(stream, source: source, transport: transport, timeout: 1)
        var received = Data()
        for try await chunk in streamed.chunks { received.append(chunk) }
        #expect(received == Data("ab".utf8))
    }

    @Test func webViewResponseKeepsOriginalHeadersAndStoresFinalBrowserCookies() async throws {
        let url = try #require(URL(string: "https://\(UUID().uuidString).invalid/page"))
        let cookies = ["session=afterJS", "device=two"].flatMap { value in
            HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value + "; Path=/"], for: url)
        }
        defer { cookies.forEach(HTTPCookieStorage.shared.deleteCookie) }
        let header = "session=beforeJS; Path=/"
        var page = HTTPResponse(data: Data(), statusCode: 200, headers: ["Set-Cookie": header], finalURL: url)
        page.webViewCookies = SourceBrowserCookies(cookies, for: [url])
        let executor = await RecordingWebViewExecutor(response: page)
        let source = BookSource(bookSourceUrl: url.absoluteString, bookSourceName: "Browser")
        let prepared = try LegadoURLBuilder().prepare(url.absoluteString + #",{"webView":true}"#)
        let policy = SourceNetworkPolicy()
        let revision = BookSourceRuntimeStore.shared.loginRevision(for: source.id)

        let response = try await policy.execute(prepared, source: source, transport: RecordingPolicyTransport(results: []),
                                                timeout: 2, webViewExecutor: executor)
        #expect(response.headers["Set-Cookie"] == header)
        let stored = await policy.cookieHeader(sourceID: source.id, url: url)
        #expect(Set(stored.components(separatedBy: "; ")) == ["session=afterJS", "device=two"])
        #expect(BookSourceRuntimeStore.shared.loginRevision(for: source.id) == revision)
    }

    @Test func routesWebViewRequestsThroughExecutorAndStillAppliesBodyJS() async throws {
        let url = try #require(URL(string: "https://web.example/rendered"))
        let prepared = try LegadoURLBuilder().prepare(
            #"https://web.example/page, {"webView":true,"webJs":"document.body.dataset.ready='1'","webViewDelayTime":250,"bodyJs":"result.replace('原始', '渲染')"}"#
        )
        let executor = await MainActor.run { RecordingWebViewExecutor(response: .init(
            data: Data("<html>原始正文</html>".utf8),
            statusCode: 200,
            headers: [:],
            finalURL: url
        )) }

        let response = try await SourceNetworkPolicy().execute(
            prepared,
            source: .init(bookSourceUrl: "web", bookSourceName: "网页源"),
            transport: RecordingPolicyTransport(results: []),
            timeout: 2,
            webViewExecutor: executor
        )

        #expect(response.decodedText == "<html>渲染正文</html>")
        #expect(await executor.callCount == 1)
        #expect(await executor.lastPrepared?.webJavaScript?.contains("dataset.ready") == true)
        #expect(await executor.lastPrepared?.webViewDelayMilliseconds == 250)
    }

    @Test func recordsRealPreparedRequestAndFinalResponseForDifferentialTesting() async throws {
        let url = try #require(URL(string: "https://snapshot.example/final"))
        let prepared = try LegadoURLBuilder().prepare(
            #"https://snapshot.example/search?q={{key}}, {"headers":{"Cookie":"session=secret","X-Test":"yes"},"retry":2}"#,
            context: .init(key: "测试")
        )
        let response = HTTPResponse(
            data: Data("正文".utf8),
            statusCode: 200,
            headers: ["Content-Type": "text/plain; charset=utf-8", "Set-Cookie": "token=private; Path=/"],
            finalURL: url
        )
        let recorder = MemoryDifferentialSnapshotRecorder(caseID: "html-001")

        _ = try await SourceNetworkPolicy().execute(
            prepared,
            source: .init(bookSourceUrl: "snapshot-source", bookSourceName: "快照源"),
            transport: RecordingPolicyTransport(results: [.success(response)]),
            timeout: 12,
            snapshotRecorder: recorder,
            snapshotStage: .search
        )

        let snapshots = await recorder.snapshots
        let snapshot = try #require(snapshots.first)
        #expect(snapshot.caseID == "html-001")
        #expect(snapshot.stage == .search)
        #expect(snapshot.request.ruleURL.contains("{{key}}"))
        #expect(snapshot.request.renderedURL.contains("%E6%B5%8B%E8%AF%95"))
        #expect(snapshot.request.headers["x-test"] == "yes")
        #expect(snapshot.request.headers["cookie"]?.contains("secret") == false)
        #expect(snapshot.response.finalURL == url.absoluteString)
        #expect(snapshot.response.bodySHA256.count == 64)
        #expect(snapshot.response.setCookies["token"]?.contains("private") == false)
    }

    @Test func emitsBusinessSnapshotFromContentReport() throws {
        let report = ChapterContentReport(
            title: "第一章",
            content: "正文",
            supplementalContent: "副正文",
            diagnostics: [],
            pagesVisited: 2
        )
        let snapshot = DifferentialBusinessSnapshot.content(caseID: "json-001", report: report)
        let object = try JSONSerialization.jsonObject(with: snapshot.encoded()) as? [String: Any]
        let result = object?["result"] as? [String: Any]
        let content = result?["content"] as? [String: Any]

        #expect(object?["platform"] as? String == "ios")
        #expect(object?["flow"] as? String == "content")
        #expect(content?["text"] as? String == "正文")
        #expect(content?["pagesVisited"] as? Int == 2)
    }

    @Test func typeOptionReturnsLowercaseHex() async throws {
        let url = try #require(URL(string: "https://binary.example/image"))
        let prepared = try LegadoURLBuilder().prepare(#"https://binary.example/image, {"type":"image"}"#)
        let transport = RecordingPolicyTransport(results: [.success(.init(
            data: Data([0x00, 0x7F, 0xA5, 0xFF]), statusCode: 200, headers: [:], finalURL: url
        ))])

        let response = try await SourceNetworkPolicy().execute(
            prepared,
            source: .init(bookSourceUrl: "binary", bookSourceName: "二进制源"),
            transport: transport,
            timeout: 1
        )

        #expect(response.decodedText == "007fa5ff")
    }

    @Test func readsBase64DataURIWithoutCallingNetworkTransport() async throws {
        let prepared = try LegadoURLBuilder().prepare(
            #"data:application/octet-stream;base64,AP+l, {"type":"image"}"#
        )
        let transport = RecordingPolicyTransport(results: [])

        let response = try await SourceNetworkPolicy().execute(
            prepared,
            source: .init(bookSourceUrl: "data-uri", bookSourceName: "内嵌数据源"),
            transport: transport,
            timeout: 1
        )

        #expect(response.decodedText == "00ffa5")
        #expect(response.headers["Content-Type"] == "application/octet-stream")
        #expect(await transport.requests().isEmpty)
    }

    @Test func sourceProxyHeaderIsRemovedAndRoutedThroughProxyTransport() async throws {
        let url = try #require(URL(string: "https://proxy.example/data"))
        let prepared = try LegadoURLBuilder().prepare(
            "https://proxy.example/data",
            defaultHeaders: ["proxy": "socks5://127.0.0.1:1080"]
        )
        let transport = ProxyRecordingPolicyTransport(response: .init(
            data: Data("ok".utf8), statusCode: 200, headers: [:], finalURL: url
        ))

        _ = try await SourceNetworkPolicy().execute(
            prepared,
            source: .init(bookSourceUrl: "proxy", bookSourceName: "代理源"),
            transport: transport,
            timeout: 1
        )

        #expect(await transport.proxy == "socks5://127.0.0.1:1080")
        #expect(await transport.request?.value(forHTTPHeaderField: "proxy") == nil)
    }

    @Test func recordsFinalHTTPFailureAndErrorBodyForDifferentialTesting() async throws {
        let url = try #require(URL(string: "https://failure.example/data"))
        let failed = HTTPResponse(
            data: Data("temporary unavailable".utf8),
            statusCode: 503,
            headers: ["Retry-After": "0"],
            finalURL: url
        )
        let recorder = MemoryDifferentialSnapshotRecorder(caseID: "html-002")
        let prepared = try LegadoURLBuilder().prepare("https://failure.example/data")

        await #expect(throws: HTTPClientError.self) {
            _ = try await SourceNetworkPolicy().execute(
                prepared,
                source: .init(bookSourceUrl: "failure", bookSourceName: "失败源"),
                transport: RecordingPolicyTransport(results: [.failure(HTTPClientError.statusResponse(failed))]),
                timeout: 1,
                snapshotRecorder: recorder,
                snapshotStage: .detail
            )
        }

        let snapshots = await recorder.snapshots
        let snapshot = try #require(snapshots.first)
        #expect(snapshot.response.statusCode == 503)
        #expect(snapshot.response.bodySHA256.count == 64)
        #expect(snapshot.response.error?.code == "http.503")
        #expect(snapshot.response.error?.legadoCode == -7)
    }

    @Test func httpTTSRendersSpeakVariablesAndReturnsBinaryAudio() async throws {
        let url = try #require(URL(string: "https://tts.example/audio"))
        let audio = Data([0x52, 0x49, 0x46, 0x46])
        let transport = RecordingPolicyTransport(results: [.success(.init(
            data: audio,
            statusCode: 200,
            headers: ["Content-Type": "audio/wav; charset=binary"],
            finalURL: url
        ))])
        var engine = HttpTTS(id: 9, name: "测试", url: #"https://tts.example/audio, {"method":"POST","body":"text={{speakText}}&speed={{speakSpeed}}"}"#)
        engine.contentType = #"audio/.*"#
        engine.header = #"{"X-Engine":"legado"}"#
        engine.loginCheckJs = #"if (result.headers().get('Content-Type').indexOf('audio/') !== 0) throw 'bad content'; result"#
        let cache = HttpTTSAudioCache(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))

        let service = HttpTTSService(
            networkPolicy: .init(),
            transport: transport,
            cache: cache
        )
        let result = try await service.audio(engine: engine, text: "第一段", speechRate: 7)
        let cached = try await service.audio(engine: engine, text: "第一段", speechRate: 7)

        #expect(result.data == audio)
        #expect(cached.data == audio)
        #expect(result.contentType == "audio/wav")
        let requests = await transport.requests()
        let request = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("speed=7"))
        #expect(request.value(forHTTPHeaderField: "X-Engine") == "legado")
        #expect(requests.count == 1)
    }

    @Test(arguments: [10, 15])
    func httpTTSEvaluatesSpeechExpressionsInJSONRequests(rate: Int) async throws {
        let url = try #require(URL(string: "https://tts.example/synthesize"))
        let transport = RecordingPolicyTransport(results: [.success(.init(
            data: Data([1, 2, 3]), statusCode: 200, headers: ["Content-Type": "audio/mpeg"], finalURL: url
        ))])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = HttpTTSService(networkPolicy: .init(), transport: transport, cache: .init(directory: directory))
        let engine = HttpTTS(id: 13, name: "语速表达式", url: #"""
        https://tts.example/synthesize,{"method":"POST","body":{
            "text":{{JSON.stringify(speakText)}},
            "rate":{{speakSpeed}},
            "scale":{{speakSpeed / 10}},
            "legacy":{{java.get('speakSpeed') / 10}},
            "next":{{speakSpeed + 1}}
        }}
        """#)
        let text = "他说：\"继续。\"\n第二段\\结尾"
        _ = try await service.audio(engine: engine, text: text, speechRate: rate)
        let requests = await transport.requests()
        let data = try #require(requests.first?.httpBody)
        let body = try JSONValue.decode(data: data)
        #expect(body["text"] == .string(text))
        #expect(body["rate"] == .number(Double(rate)))
        #expect(body["scale"] == .number(Double(rate) / 10))
        #expect(body["legacy"] == body["scale"])
        #expect(body["next"] == .number(Double(rate + 1)))
    }

    @Test func httpTTSStreamsChunksAndStoresCompletedResponseInCache() async throws {
        let url = try #require(URL(string: "https://tts.example/stream"))
        let first = Data(repeating: 0x41, count: 4)
        let second = Data(repeating: 0x42, count: 3)
        let transport = RecordingStreamingTransport(url: url, chunks: [first, second])
        var engine = HttpTTS(id: 12, name: "流式", url: url.absoluteString + "?rate={{speakSpeed / 10}}&length={{speakText.length}}")
        engine.contentType = #"audio/.*"#
        let cache = HttpTTSAudioCache(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let service = HttpTTSService(networkPolicy: .init(), transport: transport, cache: cache)

        let streamed = try await service.audioStream(engine: engine, text: "第一段", speechRate: 10)
        #expect(await transport.streamURL?.query == "rate=1&length=3")
        #expect(streamed.isIncremental)
        #expect(streamed.expectedContentLength == 7)
        var received: [Data] = []
        for try await chunk in streamed.chunks { received.append(chunk) }
        #expect(received == [first, second])

        let cached = try await service.audioStream(engine: engine, text: "第一段", speechRate: 10)
        #expect(!cached.isIncremental)
        var cachedData = Data()
        for try await chunk in cached.chunks { cachedData.append(chunk) }
        #expect(cachedData == first + second)
        #expect(await transport.requestCount() == 1)
    }

    @Test func persistentCookiesHydrateAcrossPolicyInstancesAndClearOnRemove() async throws {
        let sourceID = "https://persist-\(UUID().uuidString.lowercased()).example"
        let url = try #require(URL(string: "\(sourceID)/chapter"))
        let firstPolicy = SourceNetworkPolicy(persistentCookies: true)
        await firstPolicy.setCookieHeader("token=persisted123", sourceID: sourceID, url: url)

        let secondPolicy = SourceNetworkPolicy(persistentCookies: true)
        let hydrated = await secondPolicy.cookieHeader(sourceID: sourceID, url: url)
        #expect(hydrated.contains("token=persisted123"))

        await secondPolicy.removeCookies(sourceID: sourceID)
        let thirdPolicy = SourceNetworkPolicy(persistentCookies: true)
        #expect(await thirdPolicy.cookieHeader(sourceID: sourceID, url: url).isEmpty)
    }

    @Test func httpTTSCacheInvalidatesWhenLoginInfoOrRevisionChanges() async throws {
        let url = try #require(URL(string: "https://tts-auth.example/audio"))
        let audio1 = Data([0x01, 0x02, 0x03, 0x04])
        let audio2 = Data([0x05, 0x06, 0x07, 0x08])
        let transport = RecordingPolicyTransport(results: [
            .success(.init(data: audio1, statusCode: 200, headers: ["Content-Type": "audio/wav"], finalURL: url)),
            .success(.init(data: audio2, statusCode: 200, headers: ["Content-Type": "audio/wav"], finalURL: url))
        ])
        let engineID = Int64.random(in: 100_000...999_999)
        var engine = HttpTTS(id: engineID, name: "鉴权测试", url: url.absoluteString)
        engine.contentType = #"audio/.*"#
        defer { BookSourceRuntimeStore.shared.evict(sourceID: engine.sourceKey) }

        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let service = HttpTTSService(networkPolicy: .init(), transport: transport, cache: .init(directory: cacheDir))

        BookSourceRuntimeStore.shared.put(sourceID: engine.sourceKey, key: "loginInfo", value: #"{"token":"v1"}"#)
        let first = try await service.audio(engine: engine, text: "同一句", speechRate: 5)
        #expect(first.data == audio1)

        BookSourceRuntimeStore.shared.put(sourceID: engine.sourceKey, key: "loginInfo", value: #"{"token":"v2"}"#)
        let second = try await service.audio(engine: engine, text: "同一句", speechRate: 5)
        #expect(second.data == audio2)
        #expect(await transport.requests().count == 2)
    }

    @Test func httpTTSCacheSeparatesEnginesAndInvalidatesEditedVoiceConfiguration() async throws {
        let url = try #require(URL(string: "https://tts.example/shared"))
        let transport = RecordingPolicyTransport(results: ["first", "second", "edited"].map {
            .success(.init(data: Data($0.utf8), statusCode: 200, headers: ["Content-Type": "audio/mpeg"], finalURL: url))
        })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = HttpTTSService(networkPolicy: .init(), transport: transport, cache: .init(directory: directory))
        var engine = HttpTTS(id: 1, name: "声音一", url: url.absoluteString)
        engine.header = #"{"X-Voice":"first"}"#
        let first = try await service.audio(engine: engine, text: "相同正文", speechRate: 5)
        engine.id = 2
        let second = try await service.audio(engine: engine, text: "相同正文", speechRate: 5)
        engine.header = #"{"X-Voice":"edited"}"#
        let edited = try await service.audio(engine: engine, text: "相同正文", speechRate: 5)
        let cached = try await service.audio(engine: engine, text: "相同正文", speechRate: 5)
        #expect(first.data == Data("first".utf8))
        #expect(second.data == Data("second".utf8))
        #expect(edited.data == Data("edited".utf8))
        #expect(cached.data == edited.data)
        #expect(await transport.requests().count == 3)
    }

    @Test func httpTTSDecodesDefaultsWithMissingFieldsAndLoginUIArray() throws {
        let data = Data(#"{"id":-100,"name":"百度","url":"https://tts.example","loginUi":[{"name":"token","type":"text"}]}"#.utf8)
        let value = try JSONDecoder().decode(HttpTTS.self, from: data)
        #expect(value.id == -100)
        #expect(value.concurrentRate == nil)
        #expect(value.enabledCookieJar == false)
        #expect(value.loginUi?.contains("token") == true)
        #expect(value.lastUpdateTime > 0)
    }

    @Test func httpTTSImportsAndroidFieldTypesAndPreservesExactIdentifiers() throws {
        let json = #"""
        [
            {"id":" 9007199254740993 ","name":"一","url":"https://tts.example","concurrentRate":2.5,
             "header":{"Accept":"audio/mpeg","X-Voice":"一"},"enabledCookieJar":1,"lastUpdateTime":9007199254740995},
            {"id":-100,"name":"二","url":"https://tts.example","concurrentRate":"3/1000",
             "header":"@js:makeHeaders()","enabledCookieJar":" FALSE ","lastUpdateTime":"1700000000000"}
        ]
        """#
        let values = try HttpTTSImporter.decode(Data(json.utf8))
        #expect(values.map(\.id) == [9_007_199_254_740_993, -100])
        #expect(values.map(\.lastUpdateTime) == [9_007_199_254_740_995, 1_700_000_000_000])
        #expect(values.map(\.concurrentRate) == ["2.5", "3/1000"])
        #expect(values.map(\.enabledCookieJar) == [true, false])
        let header = try #require(values[0].header)
        #expect(try JSONDecoder().decode([String: String].self, from: Data(header.utf8)) == ["Accept": "audio/mpeg", "X-Voice": "一"])
        #expect(values[1].header == "@js:makeHeaders()")
        #expect(try HttpTTSImporter.decode(JSONEncoder().encode(values)) == values)
    }

    @Test func httpTTSImportsSingleEngineInChineseTextEncodings() throws {
        let json = " \r\n" + #"{"id":42,"name":"中文朗读","url":"https://tts.example","concurrentRate":3,"enabledCookieJar":"1"}"# + " \t\n"
        let gb18030 = try #require(HTTPTextDecoder.encoding(named: "GB18030"))
        let formats: [(String.Encoding, [UInt8])] = [
            (.utf8, []), (.utf8, [0xEF, 0xBB, 0xBF]),
            (.utf16LittleEndian, [0xFF, 0xFE]), (.utf16LittleEndian, []),
            (.utf16BigEndian, [0xFE, 0xFF]), (.utf16BigEndian, []),
            (.utf32LittleEndian, []), (.utf32BigEndian, []), (gb18030, [])
        ]
        for (encoding, bom) in formats {
            let body = try #require(json.data(using: encoding))
            let engines = try HttpTTSImporter.decode(Data(bom) + body)
            #expect(engines.map(\.name) == ["中文朗读"])
            #expect(engines[0].id == 42)
            #expect(engines[0].concurrentRate == "3")
            #expect(engines[0].enabledCookieJar == true)
        }
    }

    @Test func httpTTSKeepsDistinctEnginesWithoutIDsAcrossRepeatedImports() throws {
        let json = #"""
        [{"name":"朗读","url":"https://tts.example","header":{"Voice":"一"}},
         {"name":"朗读","url":"https://tts.example","header":{"Voice":"二"}}]
        """#
        let engines = try HttpTTSImporter.decode(Data(json.utf8))
        #expect(Set(engines.map(\.id)).count == 2)
        let reordered = #"{"url":"https://tts.example","header":{"Voice":"一"},"name":"朗读"}"#
        #expect(try HttpTTSImporter.decode(Data(reordered.utf8)).first?.id == engines[0].id)
    }

    @Test func httpTTSRejectsEmptyMalformedAndNonEngineDocuments() {
        let invalid: [(Data, HttpTTSImporter.Failure)] = [
            (Data(), .empty), (Data("\u{FEFF} \n\t".utf8), .empty), (Data("[]".utf8), .empty),
            (Data("{".utf8), .invalidJSON), (Data("null".utf8), .invalidJSON),
            (Data(#"[{"name":"错","url":"ok","header":[]}]"#.utf8), .invalidJSON),
            (Data(#"{"bookSourceName":"书源"}"#.utf8), .missingFields(1)),
            (Data(#"[{"name":"一","url":"ok"},{"name":"二","url":" "}]"#.utf8), .missingFields(2)),
            (Data([0xEF, 0xBB, 0xBF, 0xFF]), .encoding)
        ]
        for (data, failure) in invalid {
            #expect(throws: failure) { try HttpTTSImporter.decode(data) }
        }
    }

    @Test func httpTTSRejectsTextErrorResponse() async throws {
        let url = try #require(URL(string: "https://tts.example/error"))
        let response = HTTPResponse(
            data: Data("额度不足".utf8),
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            finalURL: url
        )
        let transport = RecordingPolicyTransport(results: [.success(response)])
        let engine = HttpTTS(id: 10, name: "错误", url: url.absoluteString)
        let cache = HttpTTSAudioCache(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))

        await #expect(throws: HttpTTSServiceError.self) {
            _ = try await HttpTTSService(
                networkPolicy: .init(),
                transport: transport,
                cache: cache
            ).audio(engine: engine, text: "测试", speechRate: 5)
        }
        #expect(await transport.requests().count == 1)
    }

    @Test func httpTTSRebuildsRequestWhenLoginCheckInitializesURL() async throws {
        let url = try #require(URL(string: "https://tts.example/recover"))
        let transport = RecordingPolicyTransport(results: [
            .success(.init(
                data: Data(#"{"status":40000001}"#.utf8),
                statusCode: 401,
                headers: ["Content-Type": "application/json"],
                finalURL: url
            )),
            .success(.init(
                data: Data([0x49, 0x44, 0x33]),
                statusCode: 200,
                headers: ["Content-Type": "audio/mpeg"],
                finalURL: url
            ))
        ])
        var engine = HttpTTS(id: 11, name: "恢复", url: url.absoluteString)
        engine.loginCheckJs = "java.initUrl(); java.getResponse()"
        engine.contentType = "audio/.*"
        let cache = HttpTTSAudioCache(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))

        let audio = try await HttpTTSService(
            networkPolicy: .init(),
            transport: transport,
            cache: cache
        ).audio(engine: engine, text: "测试", speechRate: 5)

        #expect(audio.contentType == "audio/mpeg")
        #expect(await transport.requests().count == 2)
    }
}

private actor RecordingPolicyTransport: HTTPTransport {
    private var results: [Result<HTTPResponse, any Error>]
    private var recorded: [URLRequest] = []

    init(results: [Result<HTTPResponse, any Error>]) { self.results = results }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        recorded.append(request)
        guard !results.isEmpty else { throw URLError(.badServerResponse) }
        return try results.removeFirst().get()
    }

    func requests() -> [URLRequest] { recorded }
}

private actor RecordingStreamingTransport: StreamingHTTPTransport {
    let url: URL
    let values: [Data]
    private(set) var streamURL: URL?
    private var count = 0

    init(url: URL, chunks: [Data]) {
        self.url = url
        values = chunks
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        count += 1
        return .init(
            data: values.reduce(into: Data()) { $0.append($1) },
            statusCode: 200,
            headers: ["Content-Type": "audio/mpeg"],
            finalURL: url
        )
    }

    func stream(for request: URLRequest) async throws -> HTTPStreamResponse {
        streamURL = request.url
        count += 1
        let chunks = values
        return .init(
            statusCode: 200,
            headers: ["Content-Type": "audio/mpeg"],
            finalURL: url,
            expectedContentLength: Int64(chunks.reduce(0) { $0 + $1.count }),
            chunks: AsyncThrowingStream { continuation in
                for chunk in chunks { continuation.yield(chunk) }
                continuation.finish()
            }
        )
    }

    func requestCount() -> Int { count }
}

private actor ProxyRecordingPolicyTransport: ProxyHTTPTransport {
    let response: HTTPResponse
    private(set) var proxy: String?
    private(set) var request: URLRequest?

    init(response: HTTPResponse) { self.response = response }

    func data(for request: URLRequest) async throws -> HTTPResponse { response }

    func data(for request: URLRequest, proxy: String) async throws -> HTTPResponse {
        self.request = request
        self.proxy = proxy
        return response
    }
}

@MainActor
private final class RecordingWebViewExecutor: SourceWebViewRequestExecuting, @unchecked Sendable {
    let response: HTTPResponse
    private(set) var callCount = 0
    private(set) var lastPrepared: PreparedRequest?

    init(response: HTTPResponse) { self.response = response }

    func execute(_ prepared: PreparedRequest, source: BookSource, timeout: TimeInterval) async throws -> HTTPResponse {
        callCount += 1
        lastPrepared = prepared
        return response
    }
}
