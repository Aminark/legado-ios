import Foundation

public struct LocalAPIRouter: Sendable {
    public typealias ConfigurationProvider = @Sendable () -> LocalServerConfiguration
    public typealias TokenProvider = @Sendable () -> String
    public typealias AuditLogger = @Sendable (LocalServerAuditEntry) async -> Void

    private let provider: any LocalServerDataProvider
    private let mcp: MCPHandler
    private let configurationProvider: ConfigurationProvider
    private let tokenProvider: TokenProvider
    private let onAudit: AuditLogger?

    public init(
        provider: any LocalServerDataProvider,
        configurationProvider: @escaping ConfigurationProvider,
        tokenProvider: @escaping TokenProvider,
        onAudit: AuditLogger? = nil
    ) {
        self.provider = provider
        self.mcp = MCPHandler(provider: provider)
        self.configurationProvider = configurationProvider
        self.tokenProvider = tokenProvider
        self.onAudit = onAudit
    }

    public func handle(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        if request.method == "OPTIONS" {
            return .empty(statusCode: 204)
        }

        let config = configurationProvider()

        // Public endpoints: health check & built-in LAN web workbench HTML (contains no user data).
        if request.method == "GET" && (request.path == "/" || request.path == "/index.html") {
            return .html(Self.workbenchHTML(requireToken: config.requireToken, allowWrite: config.allowWrite))
        }
        if request.method == "GET" && request.path == "/health" {
            return .json([
                "status": "ok",
                "app": "小浣熊阅读",
                "mcpEndpoint": "/mcp",
                "allowWrite": config.allowWrite,
                "requireToken": config.requireToken
            ])
        }

        // Authentication gate for all data, MCP, and API routes.
        if config.requireToken {
            let expected = tokenProvider().trimmingCharacters(in: .whitespacesAndNewlines)
            let provided = request.bearerToken ?? ""
            guard !expected.isEmpty, Self.constantTimeEqual(expected, provided) else {
                await recordAudit(request: request, operation: "auth.rejected", status: 401, isWrite: false, summary: "Token 校验未通过")
                return .apiError(statusCode: 401, message: LocalServerError.unauthorized.localizedDescription)
            }
        }

        // Standard MCP Streamable HTTP endpoint.
        if request.path == "/mcp" {
            let result = await mcp.handle(request: request, configuration: config)
            await recordAudit(
                request: request,
                operation: result.operation,
                status: result.response.statusCode,
                isWrite: result.isWrite,
                summary: result.summary
            )
            return result.response
        }

        // Legado-compatible & Extended REST API routes.
        let outcome = await dispatchREST(request: request, config: config)
        await recordAudit(
            request: request,
            operation: outcome.operation,
            status: outcome.response.statusCode,
            isWrite: outcome.isWrite,
            summary: outcome.summary
        )
        return outcome.response
    }

    private struct RESTResult {
        let response: LocalHTTPResponse
        let operation: String
        let isWrite: Bool
        let summary: String
    }

    private func dispatchREST(request: LocalHTTPRequest, config: LocalServerConfiguration) async -> RESTResult {
        do {
            switch (request.method, request.path) {
            case ("GET", "/getBookshelf"):
                let books = try await provider.loadBooks()
                return RESTResult(
                    response: Self.legadoSuccess(encodable: books),
                    operation: "api.getBookshelf",
                    isWrite: false,
                    summary: "获取书架（\(books.count) 本）"
                )

            case ("GET", "/getChapterList"):
                guard let url = request.queryItems["url"], !url.isEmpty else {
                    throw LocalServerError.badRequest("缺少参数 url。")
                }
                let books = try await provider.loadBooks()
                guard let book = books.first(where: { $0.bookUrl == url }) else {
                    throw LocalServerError.notFound("书架中不存在该书籍。")
                }
                let chapters = try await provider.loadChapters(book: book)
                return RESTResult(
                    response: Self.legadoSuccess(encodable: chapters),
                    operation: "api.getChapterList",
                    isWrite: false,
                    summary: "《\(book.name)》目录（\(chapters.count) 章）"
                )

            case ("GET", "/getBookContent"):
                guard let url = request.queryItems["url"], !url.isEmpty else {
                    throw LocalServerError.badRequest("缺少参数 url。")
                }
                let index = Int(request.queryItems["index"] ?? "") ?? 0
                let books = try await provider.loadBooks()
                guard let book = books.first(where: { $0.bookUrl == url }) else {
                    throw LocalServerError.notFound("书架中不存在该书籍。")
                }
                let chapters = try await provider.loadChapters(book: book)
                guard chapters.indices.contains(index) else {
                    throw LocalServerError.notFound("章节序号 \(index) 越界。")
                }
                let content = try await provider.readChapterContent(book: book, chapter: chapters[index])
                return RESTResult(
                    response: .json(["isSuccess": true, "errorMsg": "", "data": content]),
                    operation: "api.getBookContent",
                    isWrite: false,
                    summary: "读取《\(book.name)》第 \(index + 1) 章"
                )

            case ("POST", "/saveBookProgress"):
                guard config.allowWrite else { throw LocalServerError.writeDisabled }
                guard let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
                    throw LocalServerError.badRequest("进度 JSON 无效。")
                }
                let bookURL = (body["bookUrl"] as? String) ?? (body["url"] as? String) ?? ""
                guard !bookURL.isEmpty else { throw LocalServerError.badRequest("缺少 bookUrl。") }
                let chapterIndex = (body["durChapterIndex"] as? Int) ?? (body["index"] as? Int) ?? 0
                let chapterPos = (body["durChapterPos"] as? Int) ?? (body["pos"] as? Int) ?? 0
                let title = (body["durChapterTitle"] as? String) ?? (body["title"] as? String)
                try await provider.saveBookProgress(
                    bookURL: bookURL,
                    chapterIndex: chapterIndex,
                    chapterPos: chapterPos,
                    chapterTitle: title
                )
                return RESTResult(
                    response: .json(["isSuccess": true, "errorMsg": ""]),
                    operation: "api.saveBookProgress",
                    isWrite: true,
                    summary: "同步阅读进度（第 \(chapterIndex + 1) 章）"
                )

            case ("GET", "/getBookSources"):
                let sources = try await provider.loadBookSources()
                let exposed = config.exposeSourceSecrets ? sources : sources.map(Self.redactingSecrets)
                return RESTResult(
                    response: Self.legadoSuccess(encodable: exposed),
                    operation: "api.getBookSources",
                    isWrite: false,
                    summary: "导出书源（\(exposed.count) 个）"
                )

            case ("GET", "/getBookSource"):
                guard let url = request.queryItems["url"], !url.isEmpty else {
                    throw LocalServerError.badRequest("缺少参数 url。")
                }
                let sources = try await provider.loadBookSources()
                guard let matched = sources.first(where: { $0.bookSourceUrl == url }) else {
                    throw LocalServerError.notFound("找不到书源：\(url)")
                }
                let exposed = config.exposeSourceSecrets ? matched : Self.redactingSecrets(matched)
                return RESTResult(
                    response: Self.legadoSuccess(encodable: exposed),
                    operation: "api.getBookSource",
                    isWrite: false,
                    summary: "获取书源 \(matched.bookSourceName)"
                )

            case ("POST", "/saveBookSource"), ("POST", "/saveBookSources"):
                guard config.allowWrite else { throw LocalServerError.writeDisabled }
                let report = try BookSourceImporter().inspect(request.body)
                guard !report.sources.isEmpty else {
                    throw LocalServerError.badRequest(report.rejected.first?.issues.first?.message ?? "书源 JSON 无效。")
                }
                let saved = try await provider.saveBookSources(report.sources)
                return RESTResult(
                    response: .json(["isSuccess": true, "errorMsg": "", "data": ["saved": saved, "rejected": report.rejected.count]]),
                    operation: "api.saveBookSources",
                    isWrite: true,
                    summary: "保存 \(saved) 个书源"
                )

            case ("GET", "/getReplaceRules"):
                let rules = try await provider.loadReplaceRules()
                return RESTResult(
                    response: Self.legadoSuccess(encodable: rules),
                    operation: "api.getReplaceRules",
                    isWrite: false,
                    summary: "获取替换规则（\(rules.count) 条）"
                )

            case ("POST", "/saveReplaceRule"):
                guard config.allowWrite else { throw LocalServerError.writeDisabled }
                let decoded = try ReplaceRuleImporter().decode(request.body)
                guard !decoded.isEmpty else { throw LocalServerError.badRequest("替换规则 JSON 为空。") }
                for rule in decoded { try ReplaceRuleValidator.validate(rule) }
                let saved = try await provider.saveReplaceRules(decoded)
                return RESTResult(
                    response: .json(["isSuccess": true, "errorMsg": "", "data": ["saved": saved]]),
                    operation: "api.saveReplaceRule",
                    isWrite: true,
                    summary: "保存 \(saved) 条替换规则"
                )

            case ("POST", "/testReplaceRule"):
                guard let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                      let text = body["text"] as? String else {
                    throw LocalServerError.badRequest("需要 JSON 参数 rule 与 text。")
                }
                let ruleObj: ReplaceRule
                if let ruleDict = body["rule"], let ruleData = try? JSONSerialization.data(withJSONObject: ruleDict),
                   let parsed = try? JSONDecoder().decode(ReplaceRule.self, from: ruleData) {
                    ruleObj = parsed
                } else if let pattern = body["pattern"] as? String {
                    var draft = ReplaceRule(id: 0, name: "测试", pattern: pattern, replacement: (body["replacement"] as? String) ?? "")
                    draft.isRegex = (body["isRegex"] as? Bool) ?? true
                    ruleObj = draft
                } else {
                    throw LocalServerError.badRequest("缺少 rule 或 pattern。")
                }
                let result = try ReplaceRuleTester().test(
                    rule: ruleObj,
                    title: "",
                    content: text,
                    bookName: (body["bookName"] as? String) ?? "",
                    sourceURL: ""
                )
                return RESTResult(
                    response: .json([
                        "isSuccess": true,
                        "errorMsg": "",
                        "data": [
                            "result": result.report.content,
                            "changed": result.report.content != text,
                            "elapsedMs": result.elapsedMilliseconds
                        ]
                    ]),
                    operation: "api.testReplaceRule",
                    isWrite: false,
                    summary: "测试替换规则"
                )

            case ("GET", "/api/v1/notes"):
                let notes = try await provider.loadBookmarks(
                    query: request.queryItems["q"],
                    bookName: request.queryItems["book"]
                )
                return RESTResult(
                    response: Self.legadoSuccess(encodable: notes),
                    operation: "api.notes",
                    isWrite: false,
                    summary: "获取书签与笔记（\(notes.count) 条）"
                )

            case ("GET", "/api/v1/stats"):
                let records = try await provider.loadReadRecords()
                let summaries = ReadingActivityService().summaries(records).map {
                    ReadStatsPayload(bookName: $0.bookName, readTime: $0.readTime, readMinutes: $0.readTime / 60_000, lastRead: $0.lastRead)
                }
                return RESTResult(
                    response: Self.legadoSuccess(encodable: summaries),
                    operation: "api.stats",
                    isWrite: false,
                    summary: "获取阅读统计（\(summaries.count) 本）"
                )

            case ("GET", "/api/v1/search"):
                guard let q = request.queryItems["q"]?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
                    throw LocalServerError.badRequest("缺少搜索关键词参数 q。")
                }
                let limit = min(max(Int(request.queryItems["limit"] ?? "") ?? 30, 1), 100)
                let hits = try await provider.searchPassages(query: q, bookURL: request.queryItems["bookUrl"], limit: limit)
                return RESTResult(
                    response: Self.legadoSuccess(encodable: hits),
                    operation: "api.search",
                    isWrite: false,
                    summary: "全文检索「\(q)」（\(hits.count) 命中）"
                )

            case ("POST", "/api/v1/debugBookSource"):
                guard config.allowWrite else { throw LocalServerError.writeDisabled }
                guard let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                      let url = body["sourceUrl"] as? String, !url.isEmpty,
                      let keyword = body["keyword"] as? String, !keyword.isEmpty else {
                    throw LocalServerError.badRequest("需要 JSON 参数 sourceUrl 和 keyword。")
                }
                let report = try await provider.debugBookSource(url: url, keyword: keyword)
                return RESTResult(
                    response: Self.legadoSuccess(encodable: report),
                    operation: "api.debugBookSource",
                    isWrite: true,
                    summary: "调试书源 \(url)"
                )

            case ("POST", "/api/v1/uploadLocalBook"):
                guard config.allowWrite else { throw LocalServerError.writeDisabled }
                let rawName = request.queryItems["filename"]
                    ?? request.header("x-filename")?.removingPercentEncoding
                    ?? ""
                let filename = URL(fileURLWithPath: rawName).lastPathComponent
                guard !filename.isEmpty, !request.body.isEmpty else {
                    throw LocalServerError.badRequest("请通过 ?filename=书名.txt|epub|cbz|zip 上传非空文件。")
                }
                let report = try await provider.uploadLocalBook(filename: filename, data: request.body)
                return RESTResult(
                    response: .json([
                        "isSuccess": true,
                        "errorMsg": "",
                        "data": [
                            "bookUrl": report.book.bookUrl,
                            "name": report.book.name,
                            "chapters": report.chapters.count
                        ]
                    ]),
                    operation: "api.uploadLocalBook",
                    isWrite: true,
                    summary: "上传本地书《\(report.book.name)》（\(report.chapters.count) 章）"
                )

            default:
                return RESTResult(
                    response: .apiError(statusCode: 404, message: "未找到接口：\(request.method) \(request.path)"),
                    operation: "api.notFound",
                    isWrite: false,
                    summary: "404 \(request.path)"
                )
            }
        } catch let error as LocalServerError {
            let status: Int
            switch error {
            case .unauthorized: status = 401
            case .writeDisabled: status = 403
            case .notFound: status = 404
            default: status = 400
            }
            return RESTResult(
                response: .apiError(statusCode: status, message: error.localizedDescription),
                operation: "api.error",
                isWrite: status == 403,
                summary: error.localizedDescription
            )
        } catch {
            return RESTResult(
                response: .apiError(statusCode: 400, message: error.localizedDescription),
                operation: "api.error",
                isWrite: false,
                summary: error.localizedDescription
            )
        }
    }

    private func recordAudit(
        request: LocalHTTPRequest,
        operation: String,
        status: Int,
        isWrite: Bool,
        summary: String
    ) async {
        let entry = LocalServerAuditEntry(
            method: request.method,
            path: request.path,
            operation: operation,
            statusCode: status,
            isWrite: isWrite,
            clientAddress: request.remoteAddress,
            summary: summary
        )
        DiagnosticLog.shared.record(
            status >= 400 ? .warning : .info,
            category: "本地服务",
            message: "\(entry.method) \(entry.path) [\(entry.operation)] -> \(entry.statusCode) \(entry.summary)"
        )
        await onAudit?(entry)
    }

    private struct ReadStatsPayload: Encodable {
        let bookName: String
        let readTime: Int64
        let readMinutes: Int64
        let lastRead: Int64
    }

    private struct LegadoSuccessEnvelope<Payload: Encodable>: Encodable {
        let isSuccess: Bool
        let errorMsg: String
        let data: Payload
    }

    private static func legadoSuccess<T: Encodable>(encodable value: T) -> LocalHTTPResponse {
        .jsonEncodable(LegadoSuccessEnvelope(isSuccess: true, errorMsg: "", data: value))
    }

    public static func redactingSecrets(_ source: BookSource) -> BookSource {
        var copy = source
        if let header = copy.header, !header.isEmpty {
            let lower = header.lowercased()
            if lower.contains("cookie") || lower.contains("authorization") || lower.contains("token") {
                copy.header = "[REDACTED]"
            }
        }
        return copy
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for index in a.indices { diff |= a[index] ^ b[index] }
        return diff == 0
    }

    private static func workbenchHTML(requireToken: Bool, allowWrite: Bool) -> String {
        """
        <!doctype html>
        <html lang="zh-Hans">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width,initial-scale=1" />
        <title>小浣熊阅读 · 局域网与 MCP 工作台</title>
        <style>
          :root { color-scheme: light dark; --bg:#f7f5f0; --card:#ffffff; --ink:#221c18; --muted:#6f645b; --accent:#2f5c4f; --border:rgba(34,28,24,.12); }
          @media (prefers-color-scheme: dark) { :root { --bg:#161513; --card:#22201d; --ink:#f3efe9; --muted:#a89f95; --accent:#5fa790; --border:rgba(255,255,255,.12); } }
          body { margin:0; font:15px/1.6 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif; background:var(--bg); color:var(--ink); }
          main { max-width:860px; margin:0 auto; padding:24px 16px 48px; display:grid; gap:16px; }
          .card { background:var(--card); border:1px solid var(--border); border-radius:14px; padding:18px; }
          h1 { margin:0 0 4px; font-size:22px; }
          h2 { margin:0 0 10px; font-size:16px; }
          p, small { color:var(--muted); margin:0; }
          .row { display:flex; gap:10px; flex-wrap:wrap; align-items:center; margin-top:10px; }
          input[type=text], input[type=password], textarea { width:100%; box-sizing:border-box; padding:10px 12px; border-radius:10px; border:1px solid var(--border); background:transparent; color:var(--ink); font:inherit; }
          button { background:var(--accent); color:#fff; border:none; border-radius:10px; padding:9px 15px; font:600 14px/1 inherit; cursor:pointer; }
          button.secondary { background:transparent; color:var(--ink); border:1px solid var(--border); }
          .drop { border:2px dashed var(--border); border-radius:12px; padding:22px; text-align:center; cursor:pointer; margin-top:10px; }
          pre { margin:10px 0 0; padding:12px; border-radius:10px; background:rgba(127,127,127,.1); overflow:auto; font-size:13px; }
          .pill { display:inline-block; padding:2px 8px; border-radius:99px; font-size:12px; background:rgba(95,167,144,.16); color:var(--accent); }
          ul { list-style:none; padding:0; margin:10px 0 0; display:grid; gap:8px; }
          li { padding:8px 10px; border:1px solid var(--border); border-radius:10px; }
        </style>
        </head>
        <body>
        <main>
          <section class="card">
            <h1>小浣熊阅读 · 局域网与 MCP 工作台</h1>
            <p>MCP 端点：<code>/mcp</code> · 权限：<span class="pill">\(allowWrite ? "允许写入" : "只读模式")</span> · 鉴权：<span class="pill">\(requireToken ? "需要 Bearer Token" : "局域网免 Token")</span></p>
            <div class="row">
              <input id="token" type="password" placeholder="粘贴 App 内显示的 Bearer Token（如已开启验证）" />
              <button onclick="loadShelf()">加载书架</button>
              <button class="secondary" onclick="loadNotes()">加载笔记</button>
            </div>
            <p id="status" style="margin-top:8px;"></p>
          </section>

          <section class="card">
            <h2>局域网传书（TXT / EPUB / CBZ / ZIP）</h2>
            <p>需在 App 内开启「允许外部写入」。可一次多选或拖拽文件到下方区域。</p>
            <div class="drop" id="drop" onclick="document.getElementById('picker').click()">点击选择或拖拽 TXT / EPUB / CBZ / ZIP 文件到这里</div>
            <input id="picker" type="file" multiple accept=".txt,.epub,.cbz,.zip" style="display:none" onchange="uploadFiles(this.files)" />
            <pre id="uploadOut" style="display:none"></pre>
          </section>

          <section class="card">
            <h2>书架 / 笔记预览</h2>
            <ul id="list"><li><small>点击上方按钮加载数据。</small></li></ul>
          </section>
        </main>
        <script>
          const tokenEl = document.getElementById('token');
          tokenEl.value = sessionStorage.getItem('legado_token') || '';
          tokenEl.addEventListener('input', () => sessionStorage.setItem('legado_token', tokenEl.value.trim()));
          function headers(extra = {}) {
            const h = { ...extra };
            const t = tokenEl.value.trim();
            if (t) h['Authorization'] = 'Bearer ' + t;
            return h;
          }
          async function loadShelf() {
            const st = document.getElementById('status');
            st.textContent = '正在加载书架…';
            try {
              const r = await fetch('/getBookshelf', { headers: headers() });
              const j = await r.json();
              if (!r.ok || !j.isSuccess) throw new Error(j.errorMsg || r.statusText);
              st.textContent = '已加载 ' + j.data.length + ' 本书';
              document.getElementById('list').innerHTML = j.data.map(b =>
                '<li><strong>' + esc(b.name) + '</strong> <small>' + esc(b.author || '') + ' · ' + esc(b.durChapterTitle || '') + '</small></li>'
              ).join('') || '<li><small>书架为空</small></li>';
            } catch (e) { st.textContent = '加载失败：' + e.message; }
          }
          async function loadNotes() {
            const st = document.getElementById('status');
            st.textContent = '正在加载书签与笔记…';
            try {
              const r = await fetch('/api/v1/notes', { headers: headers() });
              const j = await r.json();
              if (!r.ok || !j.isSuccess) throw new Error(j.errorMsg || r.statusText);
              st.textContent = '已加载 ' + j.data.length + ' 条书签与笔记';
              document.getElementById('list').innerHTML = j.data.map(n =>
                '<li><strong>《' + esc(n.bookName) + '》</strong> <small>' + esc(n.chapterName || '') + '</small><div>' + esc(n.bookText || '') + '</div>' + (n.content ? '<small>批注：' + esc(n.content) + '</small>' : '') + '</li>'
              ).join('') || '<li><small>暂无书签或笔记</small></li>';
            } catch (e) { st.textContent = '加载失败：' + e.message; }
          }
          async function uploadFiles(files) {
            const out = document.getElementById('uploadOut');
            out.style.display = 'block';
            const logs = [];
            for (const f of files) {
              logs.push('上传中：' + f.name + '…');
              out.textContent = logs.join('\\n');
              try {
                const r = await fetch('/api/v1/uploadLocalBook?filename=' + encodeURIComponent(f.name), {
                  method: 'POST', headers: headers({ 'Content-Type': 'application/octet-stream' }), body: f
                });
                const j = await r.json();
                if (!r.ok || !j.isSuccess) throw new Error(j.errorMsg || r.statusText);
                logs[logs.length - 1] = '成功：' + f.name + ' → 《' + j.data.name + '》（' + j.data.chapters + ' 章）';
              } catch (e) {
                logs[logs.length - 1] = '失败：' + f.name + ' — ' + e.message;
              }
              out.textContent = logs.join('\\n');
            }
          }
          const drop = document.getElementById('drop');
          drop.addEventListener('dragover', e => { e.preventDefault(); drop.style.borderColor = 'var(--accent)'; });
          drop.addEventListener('dragleave', () => { drop.style.borderColor = 'var(--border)'; });
          drop.addEventListener('drop', e => { e.preventDefault(); drop.style.borderColor = 'var(--border)'; uploadFiles(e.dataTransfer.files); });
          function esc(s) { return String(s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }
        </script>
        </body>
        </html>
        """
    }
}
