import Foundation

/// 直接运行订阅引擎使用的文档解析入口，覆盖会被空 RSS 列表吞掉的 Atom 响应。
func runRSSRegression() throws {
    let base = URL(string: "https://mirror.example:8043/feeds/news.xml")!
    let source = "https://example.org/news"
    let oldJSON = #"{"sourceName":"旧源","sourceUrl":"https://example.org","enabled":1,"ruleNextPage":"a.next@href"}"#
    var legacy = try JSONDecoder().decode(RSSSource.self, from: Data(oldJSON.utf8))
    precondition(legacy.enabled && legacy.usesArticleList)
    XCTAssertEqual(legacy.ruleNextUrl, "a.next@href")
    legacy.singleUrl = true
    precondition(!legacy.usesArticleList)
    legacy.singleUrl = false
    legacy.sortUrl = "分类::https://example.org/section"
    precondition(!legacy.usesArticleList)
    let engine = RSSSourceEngine()
    func parse(_ xml: String) throws -> [Article] {
        try engine.parseStandardDocument(xml, sourceUrl: source, baseURL: base)
    }

    let rss = try parse("""
        <rss version="2.0"><channel><item><title><![CDATA[甲 & 乙]]></title>
        <link>/story?x=1&amp;y=2</link><description>&#x4E66;</description>
        <enclosure url="//images.example/art.jpg"/></item></channel></rss>
        """)
    XCTAssertEqual(rss.count, 1)
    XCTAssertEqual(rss[0].title, "甲 & 乙")
    XCTAssertEqual(rss[0].description, "书")
    XCTAssertEqual(rss[0].link, "https://mirror.example:8043/story?x=1&y=2")
    XCTAssertEqual(rss[0].sourceUrl, source)
    XCTAssertEqual(rss[0].imageUrl, "https://images.example/art.jpg")

    let atom = try parse("""
        <a:feed xmlns:a="http://www.w3.org/2005/Atom"><a:entry>
        <a:title>新文章</a:title><a:link rel="self" href="metadata"/>
        <a:link href='../post'/><a:summary>摘要</a:summary>
        <a:updated>2026-11-07T12:30:00Z</a:updated></a:entry></a:feed>
        """)
    XCTAssertEqual(atom.count, 1)
    XCTAssertEqual(atom[0].link, "https://mirror.example:8043/post")
    XCTAssertEqual(atom[0].description, "摘要")
    precondition(atom[0].pubDate != nil)
    XCTAssertEqual(try parse("<feed xmlns='http://www.w3.org/2005/Atom'/>").count, 0)
    XCTAssertEqual(try parse("<rss><channel/></rss>").count, 0)
    do {
        _ = try parse("<html><body>站点维护</body></html>")
        preconditionFailure("站点错误页被识别为有效订阅")
    } catch RSSError.unsupportedFormat {}
    print("PASS: RSS/Atom dispatch, fields, entities, relative links, empty feeds and unsupported documents")
}
