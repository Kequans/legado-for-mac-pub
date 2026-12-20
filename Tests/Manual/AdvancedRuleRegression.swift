import Foundation

private func check(_ condition: Bool, _ message: String) {
    precondition(condition, message)
}

/// 所有响应均由内存 URLProtocol 提供；不发起公网请求、不访问用户数据库。
final class RuleFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var paths: [String] = []
    nonisolated(unsafe) static var retries = 0
    private var pending: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        Self.lock.lock()
        Self.paths.append(path)
        if path == "/retry" { Self.retries += 1 }
        let retry = Self.retries
        Self.lock.unlock()
        if path == "/slow" {
            let work = DispatchWorkItem { [weak self] in self?.reply("late", final: "https://fixture.test/slow") }
            pending = work
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: work)
            return
        }
        switch path {
        case "/pipeline":
            check(request.value(forHTTPHeaderField: "X-Calls") == "1", "dynamic header evaluated once")
            reply("<div class='hit' data-active='0'>忽略</div><div class='hit' data-active='1'><a href='/books/17'>甲</a></div>", final: request.url!.absoluteString)
        case "/search":
            reply("<div class='book'><a href='info'>测试书</a></div>", final: "https://fixture.test/mirror/book/")
        case "/mobile":
            check(request.httpMethod == "POST", "static search requires POST")
            let row = "<div class='bookbox'><a>封面</a><h4><a href='/b/1'>同名书</a></h4><p class='author'>甲</p></div>"
            reply(row + row, final: request.url!.absoluteString)
        case "/desktop":
            check(request.httpMethod == "POST", "JSON5 method")
            reply("<ul class='novelslist2'><li>标题</li><li><a href='/b/1'>同名书</a><span class='s4'>甲</span></li></ul>", final: request.url!.absoluteString)
        case "/json-search":
            check(request.url?.query?.removingPercentEncoding == "q=测试&page=1", "JS search keyword and page")
            reply(#"{"empty":[],"data":{"bookList":[{"title":"甲","id":17,"category":"历史","status":"30"},{"title":"乙","id":18}]}}"#, final: request.url!.absoluteString)
        case "/script-search":
            reply(#"{"data":{"books":[{"id":17,"title":"甲"},{"id":18,"title":"乙"}]}}"#, final: request.url!.absoluteString)
        case "/script-detail":
            check(request.url?.query == "id=17" && request.value(forHTTPHeaderField: "X-Test") == "fixture", "options survived JS detail URL")
            reply(#"{"data":{"book":{"id":17,"title":"甲"}}}"#, final: request.url!.absoluteString)
        case "/books/17":
            reply(#"{"data":{"title":"甲","book_id":17,"author":"作者"}}"#, final: request.url!.absoluteString)
        case "/books/17/toc":
            reply(#"{"data":[{"title":"正文 二","book_id":17,"id":2},{"title":"正文 一","book_id":17,"id":1}]}"#, final: request.url!.absoluteString)
        case "/chapter/17/1":
            check(request.httpMethod == "POST", "preserve request options after relative URL resolution")
            reply(#"{"data":{"content":"前缀甲|乙"}}"#, final: request.url!.absoluteString)
        case "/bracket-text":
            reply("[序章]<p>开篇</p>", final: request.url!.absoluteString)
        case "/class-list":
            reply("<ul class='cards'><li>排除</li></ul><ul class='extra cards grid'><li><a href='one'>保留</a></li></ul>", final: request.url!.absoluteString)
        case "/alternate":
            reply("<h1>甲</h1><a class='toc' href='/alternate-directory'>目录</a>", final: request.url!.absoluteString)
        case "/alternate-directory":
            reply("<a href='/intro'>引言</a><a href='/first'>第一章</a><a href='/content'>第12章：归来</a>", final: request.url!.absoluteString)
        case "/info":
            reply("<h1>测试书</h1><a class='toc' href='toc/'>目录</a>", final: "https://fixture.test/mirror/book/info")
        case "/toc":
            reply("<a class='chapter' href='one'>一</a><option value='two'>2</option><option value='three'>3</option><option value='two'>2</option>", final: "https://fixture.test/mirror/toc/")
        case "/mirror/toc/two":
            reply("<a class='chapter' href='one'>重复</a><a class='chapter' href='second'>二</a><option value='./'>循环</option>", final: request.url!.absoluteString)
        case "/mirror/toc/three":
            reply("<a class='chapter' href='third'>三</a>", final: request.url!.absoluteString)
        case "/content":
            reply("<div class='article'><p>正文一</p></div><option value='two'>2</option><option value='three'>3</option>", final: "https://fixture.test/mirror/content/")
        case "/mirror/content/two":
            reply("<div class='article'><p>正文二</p></div><option value='./'>循环</option>", final: request.url!.absoluteString)
        case "/mirror/content/three":
            reply("<div class='article'><p>正文三</p></div>", final: request.url!.absoluteString)
        case "/retry": reply("ok", final: request.url!.absoluteString, status: retry < 2 ? 503 : 200)
        default: reply("unknown", final: request.url!.absoluteString, status: 404)
        }
    }
    private func reply(_ text: String, final: String, status: Int = 200) {
        let response = HTTPURLResponse(url: URL(string: final)!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { pending?.cancel() }
}

func runAdvancedRegression() async throws {
    // 模板内净化不能被外层 ## 分割；JS 字符串中的 }} 不能提前结束模板。
    let expanded = try BookSourceEngine.shared.parseRuleValue(html: "<div class='intro'>简介广告</div>",
        rule: "🔖 {{@.intro@text##广告##}}{{'\\n'}}{{'}}'}}", baseUrl: "https://fixture.test/")
    check(expanded == "🔖 简介\n}}", "nested template cleanup: \(expanded)")

    let json = """
    {"books":[{"name":"A","price":1},{"name":"B","price":5},{"name":"C","price":9}],"nested":{"books":[{"name":"D"}]},"a.b":"quoted"}
    """
    check(tryValueList(json, "$['a.b']") == ["quoted"], "quoted property")
    check(tryValueList(json, "$.books[0,2].name") == ["A", "C"], "union")
    check(tryValueList(json, "$.books[0:2].name") == ["A", "B"], "exclusive slice end")
    check(tryValueList(json, "$.books[::-1].name") == ["C", "B", "A"], "reverse slice")
    check(tryValueList(json, "$.books[?(@.price >= 5 && @.name != 'C')].name") == ["B"], "filter")
    check(Set(tryValueList(json, "$..books[*].name")) == Set(["A", "B", "C", "D"]), "recursive path")

    let html = "<div id='toc'><a href='1'>一</a><section><a href='2'>二</a></section><a href='3'>三</a></div>"
    check(try LegadoRuleParser.values(html: html, rule: "@XPath://div[@id='toc']/a/@href") == ["1", "3"], "child axis")
    check(try LegadoRuleParser.values(html: html, rule: "@XPath://div[@id='toc']//a[contains(@href,'2')]/text()") == ["二"], "descendant predicate")
    check(try LegadoRuleParser.values(html: html, rule: "@XPath://div/a[last()]/@href") == ["3"], "last predicate")

    let configured = try SourceRequest.parse("/search,{\"method\":\"POST\",\"body\":\"q={{key}}&page={{page+1}}\",\"headers\":{\"X-Test\":\"ok\"},\"retry\":2}",
        baseURL: "https://fixture.test/", keyword: "甲 &乙")
    check(configured.request.httpMethod == "POST", "POST")
    check(String(data: configured.request.httpBody!, encoding: .utf8) == "q=%E7%94%B2%20%26%E4%B9%99&page=2", "form encoding")
    check(configured.request.value(forHTTPHeaderField: "X-Test") == "ok" && configured.retries == 2, "request config")
    do {
        _ = try SourceRequest.parse("/,{\"webView\":true}", baseURL: "https://fixture.test/")
        preconditionFailure("WebView must fail explicitly")
    } catch SourceRequestError.unsupported { }

    async let first: String = JavaScriptEngine.withScope {
        _ = try JavaScriptEngine.shared.evaluate("java.put('id', 'A');\n'A'")
        try await Task.sleep(nanoseconds: 20_000_000)
        return try JavaScriptEngine.shared.evaluateRule("java.get('id')")
    }
    async let second: String = JavaScriptEngine.withScope {
        _ = try JavaScriptEngine.shared.evaluate("java.put('id', 'B');\n'B'")
        return try JavaScriptEngine.shared.evaluateRule("java.get('id')")
    }
    let (a,b) = try await (first, second)
    check(a == "A" && b == "B", "isolated JS caches")
    let seed = try await JavaScriptEngine.withScope {
        _ = try JavaScriptEngine.shared.evaluate("java.put('persist', '值');\n'值'")
        return JavaScriptEngine.shared.savedVariables
    }
    let restored = try await JavaScriptEngine.withScope(seed: seed) {
        try JavaScriptEngine.shared.evaluateRule("java.get('persist')")
    }
    check(restored == "值", "persisted rule variables")
    check(try JavaScriptEngine.shared.evaluateRule("'abc'.match(/b/)[0]") == "b", "native String.match")
    do {
        _ = try JavaScriptEngine.shared.evaluate("new JavaImporter()")
        preconditionFailure("Java extension must fail explicitly")
    } catch BookSourceError.unsupportedJavaScriptInRule { }

    let stored = try await JavaScriptEngine.withScope {
        let result = try LegadoRuleParser.value(html: "<h1>书名</h1><a data-id='123'></a>", rule: "h1@text@put:{bid:'a@data-id'}")
        check(result == "书名", "inline put result")
        return try LegadoRuleParser.value(html: "", rule: "@get:{bid}")
    }
    check(stored == "123", "inline put/get")
    let jsonPages = try LegadoRuleParser.values(html: "{}", rule: "@js:['one','two']")
    check(jsonPages == ["one", "two"], "explicit JS before JSON response")
    let oldChapterData = Data(#"{"url":"x","title":"旧章","bookUrl":"b","index":0,"isVip":false,"isPay":false}"#.utf8)
    let oldChapter = try JSONDecoder().decode(BookChapter.self, from: oldChapterData)
    check(oldChapter.variable == nil, "old chapter JSON remains decodable")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RuleFixtureProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let network = NetworkManager(session: session)
    let engine = BookSourceEngine(network: network)
    try await runPipelineRegression(engine)
    try await runSearchRegression(engine)
    try await runCorpusRuleRegression(engine)
    try await runFieldScriptRegression(engine, network: network)
    var source = BookSource(bookSourceUrl: "https://fixture.test/", bookSourceName: "fixture")
    source.searchUrl = "/search"
    source.ruleSearch = SearchRule(bookList: ".book", name: "a@text", bookUrl: "a@href")
    source.ruleBookInfo = BookInfoRule(name: "h1@text", tocUrl: "a.toc@href")
    source.ruleToc = TocRule(chapterList: "a.chapter", chapterName: "text", chapterUrl: "href", nextTocUrl: "option@value")
    source.ruleContent = ContentRule(content: ".article@html", nextContentUrl: "option@value")
    let results = try await engine.search(keyword: "测试", bookSource: source)
    check(results.first?.bookUrl == "https://fixture.test/mirror/book/info", "search final response base")
    let book = try await engine.getBookInfo(bookUrl: "https://fixture.test/info", bookSource: source)
    check(book.bookUrl == "https://fixture.test/info" && book.tocUrl == "https://fixture.test/mirror/book/toc/", "detail identity and base")
    var tocBook = book
    tocBook.readingAnchor = "quote-v1:仅限本地"
    tocBook.tocUrl = "@js:book.readingAnchor === undefined ? 'https://fixture.test/toc' : 'https://fixture.test/unexpected'"
    let chapters = try await engine.getChapterList(book: tocBook, bookSource: source)
    check(chapters.map(\.title) == ["一", "二", "三"], "multi-page directory dedup")
    let content = try await engine.getChapterContent(chapter: BookChapter(url: "https://fixture.test/content", title: "正文", bookUrl: book.bookUrl, index: 0), bookSource: source)
    check(content == "正文一\n正文二\n正文三", "multi-page content order: \(content)")
    let retry = try await network.fetch(SourceRequest.parse("/retry,{\"retry\":1}", baseURL: "https://fixture.test/"))
    check(retry.text == "ok", "transient retry")
    let task = Task { try await network.get(url: "https://fixture.test/slow") }
    try await Task.sleep(nanoseconds: 50_000_000)
    task.cancel()
    do { _ = try await task.value; preconditionFailure("cancelled request succeeded") }
    catch is CancellationError { }
    catch let error as URLError { check(error.code == .cancelled, "URLSession cancellation") }
    let ajax = Task {
        try await JavaScriptEngine.withScope(network: network) {
            try JavaScriptEngine.shared.evaluateRule("java.ajax('/slow').body()",
                variables: ["baseUrl": "https://fixture.test/"])
        }
    }
    try await Task.sleep(nanoseconds: 50_000_000)
    ajax.cancel()
    do { _ = try await ajax.value; preconditionFailure("ajax cancellation failed") }
    catch { check(ajax.isCancelled, "ajax cancelled") }
    let jsList = try LegadoRuleParser.values(html: "", rule: "@js:['a','b']")
    check(jsList == ["a", "b"], "JS array pagination")
    let template = try LegadoRuleParser.value(html: json, rule: "{{$.books[0].name}}/{{java.getString('$.books[1].name')}}")
    check(template == "A/B", "JSON and JS template")
    let firstPage = try SourceRequest.parse("https://fixture.test/toc", baseURL: "https://fixture.test/")
    do {
        let _: [String] = try await SourcePagination.collect(first: firstPage, limit: 1, fetch: network.fetch) { response in
            ([response.text], [try SourceRequest.parse("two", baseURL: response.url.absoluteString)])
        }
        preconditionFailure("page cap must report failure")
    } catch SourceRequestError.pageLimit { }
    print("PASS: advanced templates, JSONPath, XPath, JS isolation, request config, pagination, redirect-base, retry and cancellation")
}

private func tryValueList(_ json: String, _ rule: String) -> [String] {
    do { return try LegadoRuleParser.values(html: json, rule: rule) }
    catch { preconditionFailure("\(rule): \(error)") }
}


@MainActor
private func runSearchRegression(_ engine: BookSourceEngine) async throws {
    let base = "https://fixture.test"
    var mobile = BookSource(bookSourceUrl: " \(base) ", bookSourceName: "移动")
    mobile.searchUrl = #"/mobile,{"body":"searchkey={{key}}","method":"POST","webView":true}"#
    mobile.ruleSearch = SearchRule(bookList: ".bookbox", name: "h4@text", author: ".author.0@text", bookUrl: "a.1@href")
    var desktop = BookSource(bookSourceUrl: base + "#desktop", bookSourceName: "桌面")
    desktop.searchUrl = "{{cookie.removeCookie(source.getKey())}}\n/desktop,{method:'post',body:'searchkey={{key}}&Submit='}"
    desktop.ruleSearch = SearchRule(bookList: ".novelslist2@li!0||.l@li", name: "a.0@text", author: ".s4@text",
                                    coverUrl: "a.0@href<js>java.ajax('/unwanted')</js>img@src", bookUrl: "a.0@href")
    desktop.ruleBookInfo = BookInfoRule(coverUrl: "img@src")
    var missing = mobile
    missing.bookSourceUrl = base + "#missing"
    missing.ruleSearch?.bookList = ".dynamic-only"
    var books: [SearchBook] = []
    var staticMiss = false
    await engine.searchAll(keyword: "测试", sources: [mobile, desktop, missing]) { _, result in
        switch result {
        case .success(let matches): books += matches
        case .failure(SourceRequestError.staticSearchMiss): staticMiss = true
        case .failure(let error): preconditionFailure(error.localizedDescription)
        }
    }
    check(staticMiss && books.count == 2, "static fallback and per-source dedup")
    check(books.allSatisfy { $0.name == "同名书" && $0.author == "甲" && $0.bookUrl == base + "/b/1" }, "search fields")
    check(books.filter(\.fromStaticResponse).map(\.bookSourceName) == ["移动"], "static response label")
    check(!RuleFixtureProtocol.paths.contains("/unwanted"), "defer cover request to detail")
    try await JavaScriptEngine.withScope(bindings: ["source": ["bookSourceUrl": base]]) {
        let req = try SourceRequest.parse("{{cookie.removeCookie(source.key)}}\n/desktop,{method:'post',body:'q={{key}}'}",
                                          baseURL: base, keyword: "甲")
        check(req.request.url?.absoluteString == base + "/desktop" && !req.request.httpShouldHandleCookies, "cookie scope and URL trimming")
        check(String(data: req.request.httpBody!, encoding: .utf8) == "q=%E7%94%B2", "JSON5 POST body")
        check(try SourceRequest.parse("https://other.test/", baseURL: base).request.httpShouldHandleCookies, "other hosts unchanged")
    }
    check(try SourceRequest.parse("/desktop", baseURL: base).request.httpShouldHandleCookies, "new operation unaffected")
    for raw in ["/x,{webView:true}", "/x,{webView:true,method:'POST',webJs:'x'}", "/x,{method:'POST',serverID:'x'}",
                "/x,{webView:true,method:'POST',webViewDelayTime:500}", "/x,{method:'POST',sourceRegex:'x'}"] {
        do {
            _ = try SourceRequest.parse(raw, baseURL: base, allowStaticSearch: true)
            preconditionFailure("unsupported dynamic request: \(raw)")
        } catch SourceRequestError.unsupported { }
    }
    do {
        _ = try SourceRequest.parse(mobile.searchUrl!, baseURL: base)
        preconditionFailure("non-search WebView POST must still fail")
    } catch SourceRequestError.unsupported { }
    print("PASS: 静态 POST 搜索、同名多源、JSON5、Cookie 隔离、WebView 边界")
}


/// 用模拟响应覆盖共享规则中出现的形态，不读取个人书源、不访问公网。
private func runCorpusRuleRegression(_ engine: BookSourceEngine) async throws {
    let base = "https://fixture.test"
    var source = BookSource(bookSourceUrl: base, bookSourceName: "JSON 列表")
    source.searchUrl = "@js:'/json-search?q=' + encodeURIComponent(key) + '&page=' + page"
    source.ruleSearch = SearchRule(bookList: "-$.empty||$.data.bookList", name: "title",
        kind: "{{$.category}},{{$.status}}@js:result.replace('30','连载')", bookUrl: "$.id@js:'/books/' + result")
    source.ruleBookInfo = BookInfoRule(init: "$.data", name: "$.title", author: "author", tocUrl: "/books/{$.book_id}/toc")
    source.ruleToc = TocRule(chapterList: "-$.data", chapterName: "$.title##^正文 ",
        chapterUrl: "/chapter/{{$.book_id}}/{$.id},{method:'POST',body:'id={{$.id}}'}")
    source.ruleContent = ContentRule(content: "$.data.content@js:result.replace('|','和')", replaceRegex: "##前缀")
    let hits = try await engine.search(keyword: "测试", bookSource: source)
    check(hits.map(\.name) == ["乙", "甲"] && hits.last?.kind == "历史,连载", "JSON array, fallback, order and JS")
    let hit = try XCTUnwrap(hits.last)
    check(hit.bookUrl == base + "/books/17", "JSONPath followed by JS")
    let book = try await engine.getBookInfo(bookUrl: hit.bookUrl, bookSource: source, variable: hit.variable)
    check(book.name == "甲" && book.author == "作者" && book.tocUrl == base + "/books/17/toc", "JSON detail init and inline path")
    let chapters = try await engine.getChapterList(book: book, bookSource: source)
    check(chapters.map(\.title) == ["一", "二"] && chapters.map(\.index) == [0, 1], "reverse chapters after merge")
    let first = try XCTUnwrap(chapters.first)
    check(first.url == base + "/chapter/17/1,{method:'POST',body:'id=1'}", "row id and unescaped options")
    let text = try await engine.getChapterContent(chapter: first, bookSource: source)
    check(text == "甲和乙", "JSON content JS and cleanup")
    source.ruleContent = ContentRule(content: "$.missing")
    do {
        _ = try await engine.getChapterContent(chapter: first, bookSource: source)
        preconditionFailure("unrelated JSON object must not become chapter content")
    } catch BookSourceError.parseError { }
    var plain = first
    plain.url = base + "/bracket-text"
    source.ruleContent = ContentRule(content: "p@text")
    let plainText = try await engine.getChapterContent(chapter: plain, bookSource: source)
    check(plainText == "开篇", "bracket-prefixed text is not necessarily JSON")
    let values = #"{"score":7,"tags":["甲","乙"],"unused":null,"id":12}"#
    check(try LegadoRuleParser.value(html: values, rule: "{$.score}分&&$.tags") == "7分\n甲\n乙", "embedded field and array")
    check(try LegadoRuleParser.value(html: values, rule: "$.unused||$.id") == "12", "null branch fallback")
    check(try LegadoRuleParser.jsonObjects(from: "[{\"name\":\"A\"}]", rule: "$.[*]").count == 1, "explicit root wildcard")
    check(try LegadoRuleParser.value(html: values, rule: "@js:html === result ? result : ''") == values, "JS sees raw JSON")
    check(try LegadoRuleParser.value(html: values, rule: "$.tags##(甲|乙)##标签$1###") == "标签甲", "first JSON match only")
    check(try LegadoRuleParser.value(html: "<p>前12后34</p>", rule: "p@text##([0-9]+)##id=$1###") == "id=12", "first DOM match only")
    check(try LegadoRuleParser.value(html: "<p>无</p>", rule: "p@text##([0-9]+)##$1###").isEmpty, "missing first match")
    source.searchUrl = "/class-list"
    source.ruleSearch = SearchRule(bookList: "+class.cards grid.0@li", name: "a@text", bookUrl: "a@href")
    let cards = try await engine.search(keyword: "测试", bookSource: source)
    check(cards.map(\.name) == ["保留"], "compound classes before index")
    source.ruleToc = TocRule(chapterList: "-a.chapter", chapterName: "text", chapterUrl: "href<js>result + '.html'</js>", nextTocUrl: "option@value")
    var htmlBook = book
    htmlBook.tocUrl = base + "/toc"
    let reversed = try await engine.getChapterList(book: htmlBook, bookSource: source)
    check(reversed.map(\.title) == ["三", "二", "一"], "reverse across pages")
    check(reversed.last?.url == base + "/mirror/toc/one.html", "current anchor href before inline JS")
    print("PASS: JSON 搜索→详情→目录→正文、复合类名、跨页倒序")
}


/// 只模拟规则结构，不加载外部脚本、签名参数或真实请求头。
private func runFieldScriptRegression(_ engine: BookSourceEngine, network: NetworkManager) async throws {
    let base = "https://fixture.test"
    var source = BookSource(bookSourceUrl: base, bookSourceName: "字段脚本")
    source.searchUrl = """
        @js:
        java.put('options', JSON.stringify({headers:{'X-Test':'fixture'}}));
        '/script-search'
        """
    source.ruleSearch = SearchRule(bookList: "data.books", name: "title", bookUrl: """
        @js:
        var params = {'id':{{$.id}},'mode':0};
        '/script-detail?id=' + params.id + ',' + java.get('options')
        """)
    source.ruleBookInfo = BookInfoRule(init: "data.book", name: "title", tocUrl: """
        @js:
        var params = {'id':{{$.id}}}
        '/books/' + params.id + '/toc'
        """)
    source.ruleToc = TocRule(chapterList: "data", chapterName: "title", chapterUrl: "<js>'/chapter/{{$.book_id}}/{{$.id}}'</js>")
    let hits = try await engine.search(keyword: "测试", bookSource: source)
    check(hits.map { SourceRequest.splitOptions($0.bookUrl).address } == [base + "/script-detail?id=17", base + "/script-detail?id=18"], "inline JSON field in JS object")
    let first = try XCTUnwrap(hits.first)
    let book = try await engine.getBookInfo(bookUrl: first.bookUrl, bookSource: source, variable: first.variable)
    check(book.tocUrl == base + "/books/17/toc", "detail template before closing object brace")
    let chapters = try await engine.getChapterList(book: book, bookSource: source)
    check(chapters.map(\.url) == [base + "/chapter/17/2", base + "/chapter/17/1"], "quoted chapter template")
    var scripted = source
    scripted.ruleSearch?.bookList = "@js:JSON.stringify(JSON.parse(result).data.books)"
    scripted.ruleSearch?.name = "@js:result.title"
    let scriptHits = try await engine.search(keyword: "测试", bookSource: scripted)
    check(scriptHits.map(\.bookUrl) == hits.map(\.bookUrl), "script-returned rows keep java helpers and field bindings")
    var broken = source
    broken.ruleSearch?.bookUrl = "@js:var bad = {;"
    do {
        _ = try await engine.search(keyword: "测试", bookSource: broken)
        preconditionFailure("invalid script must not be reported as zero matches")
    } catch BookSourceError.searchScript(let stage, let error) {
        check(stage == "书目提取" && error.localizedDescription.contains("SyntaxError"), "search field diagnostic")
    }
    broken.searchUrl = "@js:java.ajax('/not-found')"
    do {
        _ = try await engine.search(keyword: "测试", bookSource: broken)
        preconditionFailure("HTTP failure during search URL construction")
    } catch BookSourceError.searchScript(let stage, let error) {
        check(stage == "搜索地址" && error.localizedDescription.contains("404"), "search request diagnostic")
    }
    try await JavaScriptEngine.withScope(bindings: ["source": ["bookSourceUrl": base]], network: network) {
        let payload = "');java.put('bad','1');//\"` ${1+1}\\\n书"
        let row: [String: Any] = ["id": 22292070000065702 as Int64, "nested": ["name":payload]]
        for script in ["{{$.nested.name}}", "'{{$.nested.name}}'", "\"{{$.nested.name}}\"", "`{{$.nested.name}}`"] {
            let value = try LegadoRuleParser.jsonField(from: row, rule: "@js:" + script, baseURL: base)
            check(value == payload, "field is data, not JS")
        }
        check(JavaScriptEngine.shared.getVariable("bad").isEmpty, "no script injection")
        check(try LegadoRuleParser.jsonField(from: row, rule: "@js:String({{$.id}})", baseURL: base) == "22292070000065702", "large identifier preserved")
        check(try LegadoRuleParser.jsonField(from: ["id": 7], rule: "@js:{{$.id}} + 1", baseURL: base) == "8", "number stays numeric")
        let multiline = """
            @js:
            const suffix = '章';
            const joinParts = (a,b) => a+b;
            joinParts(
                '{{$.missing||$..name}}',
                suffix
            )
            """
        check(try LegadoRuleParser.jsonField(from: row, rule: multiline, baseURL: base) == payload + "章", "multiline final call and fallback")
        for _ in 0..<2 {
            let value = try JavaScriptEngine.shared.evaluateRule("libraryValue", jsLib: "const libraryValue = 7;")
            check(value == "7", "shared JS library loads once per operation")
        }
        do {
            _ = try JavaScriptEngine.shared.evaluate("throw new Error('private-data');\n''")
            preconditionFailure("script exception must propagate")
        } catch { check(!error.localizedDescription.contains("private-data"), "no sensitive script message") }
        for (script, expected) in [("var bad = {;", "SyntaxError"), ("java.ajax('/not-found')", "404"),
                                   ("cookie.removeCookie('https://other.test')", "Cookie")] {
            do {
                _ = try JavaScriptEngine.shared.evaluate(script, variables: ["baseUrl":base])
                preconditionFailure("expected JS error: \(expected)")
            } catch {
                check(error.localizedDescription.contains(expected), "useful JS error: \(error.localizedDescription)")
            }
        }
        check(try JavaScriptEngine.shared.evaluateRule("1 + 1") == "2", "JS exception does not contaminate next rule")
        check(try SourceRequest.parse("https://other.test/", baseURL: base).request.httpShouldHandleCookies, "no cross-host cookie changes")
    }
    print("PASS: 字段脚本绑定、长 ID、HTTP 错误及跨站 Cookie 隔离")
}
