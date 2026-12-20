import Foundation

/// 跨格式、跨步骤的合成规则，不使用外部站点、登录数据或用户脚本。
func runPipelineRegression(_ engine: BookSourceEngine) async throws {
    let base = "https://fixture.test"
    let js = JavaScriptEngine.shared
    XCTAssertEqual(try js.evaluateRule("var a = 2; if (a) { a ** 3 } else { 0 }"), "8")
    XCTAssertEqual(try js.evaluateRule("const a = 'x**y'; a"), "x**y")
    XCTAssertEqual(try js.evaluateRule("if (true) return 'ok';"), "ok")
    XCTAssertEqual(try js.evaluateRule("null"), "")
    XCTAssertEqual(try js.evaluateRule("java.log({label:'ok'}).label"), "ok")
    do {
        _ = try js.evaluate("java.put('attempt', String(Number(java.get('attempt')||0)+1)); throw Error('x')")
        preconditionFailure("脚本错误必须向上传递")
    } catch is JavaScriptError { }
    XCTAssertEqual(js.getVariable("attempt"), "1")
    XCTAssertEqual(try LegadoRuleParser.value(html: "{}", rule: "@js:'@js:literal'"), "@js:literal")
    let json = #"{"records":[{"name":"甲","id":1},{"name":"乙","id":2},{"name":"丙","id":3}]}"#
    let filtered = try LegadoRuleParser.rows(html: json,
        rule: "$.records[?(@.id >= 2)]<js>({rows:result.toArray().reverse()})</js>$.rows[:1]<js>result.map(r=>({label:r.name}))</js>",
        baseURL: base, jsLib: nil)
    XCTAssertEqual(try filtered.first?.read("label", baseURL: base, jsLib: nil), "丙")
    XCTAssertEqual(try LegadoRuleParser.value(html: json, rule: "<js>JSON.parse(result)</js>$.records[0].name<js>result + '##1'</js>##1##2"), "甲##2")
    XCTAssertEqual(try LegadoRuleParser.values(html: json, rule: "$.records[*].id@js:result.map(i=>'/p/'+i)"), ["/p/1","/p/2","/p/3"])
    XCTAssertEqual(try LegadoRuleParser.value(html: json, rule: "<js>2</js><js>result + 1</js>"), "3")
    XCTAssertEqual(try LegadoRuleParser.value(html: json, rule: "<js>false</js><js>result ? 1 : 0</js>"), "0")
    XCTAssertEqual(try LegadoRuleParser.value(html: json, rule: "$.records[0].name@js:result + java.getString('$.records[1].name') + JSON.parse(src).records[2].name"), "甲乙丙")
    let html = "<section><b>一</b><b>二</b></section>"
    XCTAssertEqual(try LegadoRuleParser.value(html: html, rule: "@js:java.getElement('section').select('b').last().text()"), "二")
    XCTAssertEqual(try LegadoRuleParser.value(html: html, rule: "<js>result</js>@css:section@b.0@text@js:result+'章'"), "一章")
    let hostile = "<div><a href='/book'>甲');throw Error('oops');//</a></div>"
    XCTAssertEqual(try LegadoRuleParser.value(html: hostile, rule: "@js:'{{@@a@text}}' + {{@a@href}}"), "甲');throw Error('oops');///book")
    try await JavaScriptEngine.withScope(bindings: ["title": "甲/乙", "chapter": ["title": "甲/乙"]]) {
        JavaScriptEngine.shared.putVariable("id", value: "\";throw Error();//")
        let query = #"@js:"id={{java.get("id")}}&name={{chapter.title}}""#
        XCTAssertEqual(try LegadoRuleParser.value(html: "", rule: query), "id=\";throw Error();//&name=甲/乙")
        let regex = #"""
            @js:result.replace(/^\s*{{
                title.replace(/[!]/g, '')
            }}\s*/g, '')
            """#
        XCTAssertEqual(try LegadoRuleParser.value(html: " 甲/乙 正文", rule: regex), "正文")
        XCTAssertEqual(try LegadoRuleParser.value(html: "甲/乙", rule: "@js:result.replace(/{{title}}/,'')"), "")
    }
    let request = try SourceRequest.parse("""
        /start<js>result.replace('start','api')</js>@result/<first,more>/{{page}},{method:'POST',
          headers:{'X-Test':'{{page+1}}'}, body:{query:'{{key}}',options:['{{page}}',true]},js:'result+"?ok=1"'}
        """, baseURL: base, keyword: "甲\"{{1+1}}<a,b>", page: 3)
    XCTAssertEqual(request.request.url?.absoluteString, base + "/api/more/3?ok=1")
    XCTAssertEqual(request.request.value(forHTTPHeaderField: "X-Test"), "4")
    let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.request.httpBody)) as? [String: Any]
    XCTAssertEqual(body?["query"] as? String, "甲\"{{1+1}}<a,b>")
    XCTAssertEqual((body?["options"] as? [Any])?.first as? String, "3")
    do {
        _ = try SourceRequest.parse("/start<js>java.put('bad','x')</js>", baseURL: base, allowScripts: false)
        preconditionFailure("边界探测不执行脚本")
    } catch NetworkError.invalidURL { }

    do {
        _ = try SourceRequest.parse("@js:'/test?q='+key", baseURL: base, keyword: "{{java.put('bad','1')}}")
        preconditionFailure("JS 地址里的关键词不能变成新的脚本")
    } catch NetworkError.invalidURL { }

    var source = BookSource(bookSourceUrl: base, bookSourceName: "规则链")
    source.header = "@js:const n = Number(java.get('headerCount') || 0) + 1; java.put('headerCount', String(n)); ({'X-Calls':String(n)})"
    source.searchUrl = "/pip<js>result+'eline'</js>"
    source.ruleSearch = SearchRule(bookList: ".hit<js>result.toArray().filter(x=>x.attr('data-active')==='1')</js>",
        name: "a@text<js>result+'附加'</js>##附加", bookUrl: "a@href")
    let hits = try await engine.search(keyword: "甲", bookSource: source)
    XCTAssertEqual(hits.map(\.name), ["甲"])
    XCTAssertEqual(hits.first?.bookUrl, base + "/books/17")
    source.header = nil
    source.ruleSearch = SearchRule(bookList: "<js>java.ajax('/script-search').replace('books','shelf')</js>$.data.shelf",
                                   name: "title", bookUrl: "/books/{$.id}")
    source.searchUrl = "/class-list"
    XCTAssertEqual(try await engine.search(keyword: "甲", bookSource: source).map(\.name), ["甲", "乙"])
    source.exploreUrl = "/script-search"
    source.ruleExplore = ExploreRule(bookList: "<js>JSON.parse(result)</js>$.data.books", name: "title", bookUrl: "/books/{$.id}")
    XCTAssertEqual(try await engine.explore(bookSource: source).map(\.name), ["甲", "乙"])
    source.ruleBookInfo = BookInfoRule(init: "<js>JSON.parse(result)</js>$.data", name: "title@put:{id:'$.book_id'}", tocUrl: "@get:{id}@js:'/books/'+result+'/toc'")
    let book = try await engine.getBookInfo(bookUrl: base + "/books/17", bookSource: source)
    XCTAssertEqual(book.tocUrl, base + "/books/17/toc")
    source.ruleToc = TocRule(preUpdateJs: "book.putVariable('state','ready'); book.tocUrl='/toc'",
        chapterList: "-<js>result</js>a.chapter", chapterName: "text", chapterUrl: "href", nextTocUrl: "option@value",
        formatJs: "gInt++; book.getVariable('state')+index+'-'+gInt+title")
    let chapters = try await engine.getChapterList(book: book, bookSource: source, refresh: true)
    XCTAssertEqual(chapters.map(\.title), ["ready1-1三", "ready2-2二", "ready3-3一"])
    source.ruleToc = TocRule(chapterList: "$.data@js:result.reverse()", chapterName: "title##正文 ",
        chapterUrl: "@js:'/part/'+result.id", isVip: "@js:result.id===2")
    let original = try await engine.getChapterList(book: book, bookSource: source)
    XCTAssertEqual(original.map(\.title), ["一", "二"])
    XCTAssertEqual(original.map(\.isVip), [false, true])
    var chapter = try XCTUnwrap(original.first)
    chapter.url = base + "/content"
    source.ruleContent = ContentRule(content: ".article@text<js>({body:result})</js>$.body", nextContentUrl: "option@value",
        replaceRegex: #"<js>result.replace(/一\n正文二/,'合并') + book.name</js>##正文三##末"#)
    XCTAssertEqual(try await engine.getChapterContent(chapter: chapter, bookSource: source, book: book), "正文合并\n末甲")
    source.ruleContent?.replaceRegex = "@js:''"
    do {
        _ = try await engine.getChapterContent(chapter: chapter, bookSource: source)
        preconditionFailure("净化后空正文不可缓存")
    } catch BookSourceError.parseError { }
    print("PASS: 通用规则链、动态请求、原生 JS 完成值、只读 DOM、目录钩子及合页净化")
}
