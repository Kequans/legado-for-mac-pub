import Foundation
import SwiftSoup

/// 书源解析引擎
class BookSourceEngine {
    static let shared = BookSourceEngine()
    
    private let network: NetworkManager
    init(network: NetworkManager = .shared) { self.network = network }

    private func request(_ raw: String, baseURL: String, source: BookSource, keyword: String? = nil) throws -> SourceRequest {
        try SourceRequest.parse(raw, baseURL: baseURL, headers: JavaScriptEngine.shared.requestHeaders,
                                keyword: keyword, jsLib: source.jsLib, allowStaticSearch: keyword != nil)
    }
    
    /// 脚本请求头与后续 URL、字段、ajax 在同一隔离作用域内求值，不能在进入作用域之前执行。
    private func withSource<T>(_ source: BookSource, seed: String? = nil, bindings: [String: Any] = [:],
                               operation: () async throws -> T) async throws -> T {
        var variables = bindings
        variables["source"] = ["bookSourceUrl": source.bookSourceUrl, "bookSourceName": source.bookSourceName,
                               "bookSourceComment": source.bookSourceComment ?? ""]
        return try await JavaScriptEngine.withScope(seed: seed, bindings: variables, network: network) {
            let headers = try self.parseHeaders(source)
            JavaScriptEngine.shared.requestHeaders = headers
            return try await operation()
        }
    }

    private static func jsObject<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        // 阅读位置锚点可能含本地正文片段，不能提供给书源脚本。
        object.removeValue(forKey: "readingAnchor")
        return object
    }

    // 搜索书籍
    func search(keyword: String, bookSource: BookSource) async throws -> [SearchBook] {
        return try await withSource(bookSource, bindings: ["key": keyword, "page": 1]) {
            var value = try await self.searchImpl(keyword: keyword, bookSource: bookSource)
            for index in value.indices where value[index].variable == nil { value[index].variable = JavaScriptEngine.shared.savedVariables }
            return value
        }
    }

    private func searchImpl(keyword: String, bookSource: BookSource) async throws -> [SearchBook] {
        guard let searchURL = bookSource.searchUrl, !searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookSourceError.noSearchUrl
        }
        let searchRequest: SourceRequest
        do {
            searchRequest = try request(searchURL, baseURL: bookSource.bookSourceUrl, source: bookSource, keyword: keyword)
        } catch let error as JavaScriptError {
            throw BookSourceError.searchScript("搜索地址", error)
        }
        let response = try await network.fetch(searchRequest)
        try Task.checkCancellation()
        var books: [SearchBook]
        do {
            books = try parseSearchResult(html: response.text, rule: bookSource.ruleSearch,
                baseUrl: response.url.absoluteString, bookSource: bookSource)
        } catch let error as JavaScriptError {
            throw BookSourceError.searchScript("书目提取", error)
        }
        try Task.checkCancellation()
        var seen = Set<String>()
        books = books.filter { !$0.name.isEmpty && !$0.bookUrl.isEmpty && seen.insert($0.bookUrl).inserted }
        if searchRequest.usesStaticWebViewResponse {
            guard !books.isEmpty else { throw SourceRequestError.staticSearchMiss }
            for index in books.indices { books[index].fromStaticResponse = true }
        }
        return books
    }

    /// 在线搜索和换源共用并发上限。只在同一源内去重，保留跨源同名候选。
    func searchAll(keyword: String, sources: [BookSource],
                   onResult: @MainActor (BookSource, Result<[SearchBook], Error>) -> Void) async {
        await withTaskGroup(of: (Int, Result<[SearchBook], Error>).self) { group in
            var next = 0
            var active = 0
            while !Task.isCancelled {
                while next < sources.count && active < 6 {
                    let index = next
                    next += 1
                    active += 1
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            let books = try await self.search(keyword: keyword, bookSource: sources[index])
                            return (index, .success(books))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                }
                guard let (index, result) = await group.next(), !Task.isCancelled else { break }
                active -= 1
                await onResult(sources[index], result)
            }
            group.cancelAll()
        }
    }

    /// 将搜索结果中的可靠字段补回详情解析结果，避免书源详情页规则失效时保存空书籍。
    func mergeSearchResult(_ result: SearchBook, into book: inout Book, bookSource: BookSource) {
        if book.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            book.name = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if book.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            book.author = result.author.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if book.bookUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            book.bookUrl = result.bookUrl
        }
        if book.tocUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            book.tocUrl = result.bookUrl
        }
        if book.coverUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            book.coverUrl = result.coverUrl
        }
        if book.intro?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            book.intro = result.intro
        }
        if book.kind?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            book.kind = result.kind
        }
        if book.latestChapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            book.latestChapterTitle = result.latestChapterTitle
        }
        if book.wordCount?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            book.wordCount = result.wordCount
        }

        book.origin = bookSource.bookSourceUrl
        book.originName = bookSource.bookSourceName
    }

    /// 获取书源的发现页内容。
    func explore(bookSource: BookSource, screen: String? = nil) async throws -> [SearchBook] {
        return try await withSource(bookSource, bindings: ["key": screen ?? "", "page": 1]) {
            var value = try await self.exploreImpl(bookSource: bookSource, screen: screen)
            for index in value.indices where value[index].variable == nil { value[index].variable = JavaScriptEngine.shared.savedVariables }
            return value
        }
    }

    private func exploreImpl(bookSource: BookSource, screen: String? = nil) async throws -> [SearchBook] {
        guard let exploreUrl = bookSource.exploreUrl,
              let exploreRule = bookSource.ruleExplore,
              let listRule = exploreRule.bookList,
              !listRule.isEmpty else {
            throw BookSourceError.noRule
        }

        let response = try await network.fetch(request(exploreUrl, baseURL: bookSource.bookSourceUrl, source: bookSource))
        let url = response.url.absoluteString
        let html = response.text
        let rule = SearchRule(
            bookList: listRule,
            name: exploreRule.name,
            author: exploreRule.author,
            kind: exploreRule.kind,
            intro: exploreRule.intro,
            coverUrl: exploreRule.coverUrl,
            bookUrl: exploreRule.bookUrl,
            wordCount: exploreRule.wordCount,
            lastChapter: exploreRule.lastChapter
        )
        return try parseSearchResult(
            html: html,
            rule: rule,
            baseUrl: url,
            bookSource: bookSource
        )
    }
    
    // 获取书籍信息
    func getBookInfo(bookUrl: String, bookSource: BookSource, variable: String? = nil) async throws -> Book {
        return try await withSource(bookSource, seed: variable, bindings: ["book": ["bookUrl": bookUrl]]) {
            var value = try await self.getBookInfoImpl(bookUrl: bookUrl, bookSource: bookSource)
            value.variable = JavaScriptEngine.shared.savedVariables
            return value
        }
    }

    private func getBookInfoImpl(bookUrl: String, bookSource: BookSource) async throws -> Book {
        let response = try await network.fetch(request(bookUrl, baseURL: bookSource.bookSourceUrl, source: bookSource))
        var book = try parseBookInfo(html: response.text, bookUrl: response.url.absoluteString, rule: bookSource.ruleBookInfo, bookSource: bookSource)
        // 持久化身份保持原始 URL，规则基址使用最终响应地址。
        book.bookUrl = bookUrl
        return book
    }

    // 获取章节列表
    func getChapterList(book: Book, bookSource: BookSource, refresh: Bool = false) async throws -> [BookChapter] {
        return try await withSource(bookSource, seed: book.variable, bindings: ["book": Self.jsObject(book)]) {
            var target = book
            // Android 只在主动更新目录时运行 preUpdateJs；初次取目录与换源不重复触发。
            if refresh, let script = bookSource.ruleToc?.preUpdateJs?.trimmingCharacters(in: .whitespacesAndNewlines),
               !script.isEmpty, let address = try JavaScriptEngine.shared.preUpdate(script, baseURL: book.bookUrl, jsLib: bookSource.jsLib) {
                target.tocUrl = address
            }
            var value = try await self.getChapterListImpl(book: target, bookSource: bookSource)
            for index in value.indices where value[index].variable == nil { value[index].variable = JavaScriptEngine.shared.savedVariables }
            return value
        }
    }

    private func getChapterListImpl(book: Book, bookSource: BookSource) async throws -> [BookChapter] {
        guard var tocRule = bookSource.ruleToc else { throw BookSourceError.noRule }
        let reverse = stripListDirection(&tocRule.chapterList)
        let first = try request(book.tocUrl.isEmpty ? book.bookUrl : book.tocUrl, baseURL: book.bookUrl, source: bookSource)
        let fetched = try await SourcePagination.collect(first: first, fetch: network.fetch) { response in
            let chapters = try self.parseChapterList(html: response.text, bookUrl: book.bookUrl,
                baseURL: response.url.absoluteString, rule: tocRule, jsLib: bookSource.jsLib)
            let next = try self.nextRequests(response: response, rule: tocRule.nextTocUrl, source: bookSource)
            return (chapters, next)
        }
        var seen = Set<String>()
        var chapters = fetched.filter { seen.insert($0.url).inserted }
        if reverse { chapters.reverse() }
        let format = tocRule.formatJs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for index in chapters.indices {
            try Task.checkCancellation()
            chapters[index].index = index
            guard !format.isEmpty else { continue }
            var variables: [String: Any] = ["index": index + 1, "title": chapters[index].title,
                "chapter": Self.jsObject(chapters[index]), "result": chapters[index].title]
            if index == 0 { variables["gInt"] = 0 }
            // 与 Android 一致，格式化失败不丢弃原章节或改变 URL。
            if let title = try? JavaScriptEngine.shared.evaluateRule(format, variables: variables, jsLib: bookSource.jsLib),
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                chapters[index].title = title
            }
        }
        try Task.checkCancellation()
        return chapters
    }

    // 获取章节内容
    func getChapterContent(chapter: BookChapter, bookSource: BookSource, book: Book? = nil,
                           nextChapterURL: String? = nil) async throws -> String {
        var bookFields = ["bookUrl": chapter.bookUrl, "variable": chapter.variable ?? "{}"]
        if let book, book.bookUrl == chapter.bookUrl {
            bookFields["name"] = book.name
            bookFields["author"] = book.author
            bookFields["tocUrl"] = book.tocUrl
        }
        let bindings: [String: Any] = ["chapter": Self.jsObject(chapter), "title": chapter.title,
                                       "book": bookFields, "nextChapterUrl": nextChapterURL ?? ""]
        return try await withSource(bookSource, seed: chapter.variable, bindings: bindings) {
            return try await self.getChapterContentImpl(chapter: chapter, bookSource: bookSource, nextChapterURL: nextChapterURL)
        }
    }

    private func getChapterContentImpl(chapter: BookChapter, bookSource: BookSource, nextChapterURL: String?) async throws -> String {
        guard let contentRule = bookSource.ruleContent else { throw BookSourceError.noRule }
        if contentRule.webJs?.isEmpty == false || contentRule.sourceRegex?.isEmpty == false {
            throw SourceRequestError.unsupported("正文 WebView/资源嗅探")
        }
        let first = try request(chapter.url, baseURL: chapter.bookUrl, source: bookSource)
        // 只比较静态请求，不能为判断边界提前执行下一章的 JS 或改变本章变量。
        let boundary = nextChapterURL.flatMap {
            try? SourceRequest.parse($0, baseURL: chapter.bookUrl, allowScripts: false)
        }
        let pages = try await SourcePagination.collect(first: first, stopBefore: boundary, fetch: network.fetch) { response in
            let content = try self.parseContent(html: response.text, rule: contentRule,
                baseURL: response.url.absoluteString, jsLib: bookSource.jsLib)
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BookSourceError.parseError }
            let next = try self.nextRequests(response: response, rule: contentRule.nextContentUrl, source: bookSource)
            return ([content], next)
        }
        guard !pages.isEmpty else { throw BookSourceError.parseError }
        var content = pages.joined(separator: "\n")
        if let rule = contentRule.replaceRegex?.trimmingCharacters(in: .whitespacesAndNewlines), !rule.isEmpty {
            // Android BookContent 在分页合并后才应用全文规则；保留旧 Mac 的逐行正则写法。
            if RuleAnalyzer.hasScript(rule) {
                content = try LegadoRuleParser.fieldText(LegadoRuleParser.run(content, rule: rule, output: .field,
                    baseURL: chapter.url, jsLib: bookSource.jsLib))
            } else {
                for line in rule.components(separatedBy: .newlines) where line.contains("##") {
                    let normalized = line.hasPrefix("##") ? line : "##" + line
                    content = RegexCleaner.clean(content: content, with: RegexCleaner.extractCleanRules(from: normalized).cleanRules)
                }
            }
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BookSourceError.parseError }
        return content
    }

    private func nextRequests(response: NetworkManager.Response, rule: String?, source: BookSource) throws -> [SourceRequest] {
        guard let rule, !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return try LegadoRuleParser.values(html: response.text, rule: rule,
            baseURL: response.url.absoluteString, jsLib: source.jsLib)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { try request($0, baseURL: response.url.absoluteString, source: source) }
    }

    /// 供 RSS 订阅源和发现页复用的统一规则入口。
    func parseRuleValue(html: String, rule: String, baseUrl: String, jsLib: String? = nil) throws -> String {
        try LegadoRuleParser.value(html: html, rule: rule, baseURL: baseUrl, jsLib: jsLib)
    }

    func parseRuleValues(html: String, rule: String, baseUrl: String, jsLib: String? = nil) throws -> [String] {
        try LegadoRuleParser.values(html: html, rule: rule, baseURL: baseUrl, jsLib: jsLib)
    }

    func selectRuleElements(html: String, rule: String, baseUrl: String) throws -> [Element] {
        try LegadoRuleParser.selectElements(html: html, rule: rule, baseURL: baseUrl)
    }

    // MARK: - 解析方法
    
    // 方向标记属于整份列表，不属于 CSS、JSONPath 或某一个分页。
    private func stripListDirection(_ raw: inout String?) -> Bool {
        guard var rule = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let reverse = rule.hasPrefix("-")
        if reverse { rule.removeFirst() }
        if rule.hasPrefix("+") { rule.removeFirst() }
        raw = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        return reverse
    }

    private func parseSearchResult(html: String, rule: SearchRule?, baseUrl: String, bookSource: BookSource) throws -> [SearchBook] {
        guard var rule else { throw BookSourceError.noRule }
        let reverse = stripListDirection(&rule.bookList)
        var books = try parseSearchRows(html: html, rule: rule, baseUrl: baseUrl, bookSource: bookSource)
        if reverse { books.reverse() }
        return books
    }

    private func parseSearchRows(html: String, rule: SearchRule, baseUrl: String, bookSource: BookSource) throws -> [SearchBook] {
        var books: [SearchBook] = []
        
        // 获取书籍列表 - 支持JS规则
        guard let bookListRule = rule.bookList else {
            throw BookSourceError.noRule
        }

        if RegexAllInOneParser.isAllInOneRule(bookListRule) {
            return try parseSearchResultWithAllInOne(
                html: html,
                rule: rule,
                baseUrl: baseUrl,
                bookSource: bookSource
            )
        }
        
        let rows = try LegadoRuleParser.rows(html: html, rule: bookListRule, baseURL: baseUrl, jsLib: bookSource.jsLib)
        var firstFailure: Error?
        for row in rows {
            try Task.checkCancellation()
            var book = SearchBook()
            func read(_ field: String?) throws -> String {
                try row.read(field, baseURL: baseUrl, jsLib: bookSource.jsLib,
                             bindings: ["book": ["name": book.name, "author": book.author, "kind": book.kind ?? ""]])
            }
            do {
                book.name = try read(rule.name)
                guard !book.name.isEmpty else { continue }
                book.author = (try? read(rule.author)) ?? ""
                if let kind = rule.kind { book.kind = try? read(kind) }
                if let intro = rule.intro { book.intro = try? read(intro) }
                if let last = rule.lastChapter { book.latestChapterTitle = try? read(last) }
                if let count = rule.wordCount { book.wordCount = try? read(count) }
                if let cover = rule.coverUrl,
                   !(cover.contains("java.ajax(") && bookSource.ruleBookInfo?.coverUrl?.isEmpty == false) {
                    book.coverUrl = resolveUrl((try? read(cover)) ?? "", baseUrl: baseUrl)
                }
                let link = try read(rule.bookUrl)
                guard !link.isEmpty else { continue }
                book.bookUrl = resolveUrl(link, baseUrl: baseUrl)
                book.bookSourceUrl = bookSource.bookSourceUrl
                book.bookSourceName = bookSource.bookSourceName
                book.variable = JavaScriptEngine.shared.savedVariables
                books.append(book)
            } catch {
                try Task.checkCancellation()
                if firstFailure == nil { firstFailure = error }
            }
        }
        if books.isEmpty, let firstFailure { throw firstFailure }
        return books
    }

    private func parseSearchResultWithAllInOne(
        html: String,
        rule: SearchRule,
        baseUrl: String,
        bookSource: BookSource
    ) throws -> [SearchBook] {
        guard let listRule = rule.bookList else { throw BookSourceError.noRule }
        let matches = try RegexAllInOneParser.parse(rule: listRule, content: html)

        return matches.compactMap { match in
            var book = SearchBook()
            let read: (String?) -> String = { rule in
                guard let rule else { return "" }
                if let direct = match[rule.trimmingCharacters(in: .whitespacesAndNewlines)] {
                    return direct
                }
                let pattern = #"\$(\d+)"#
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return rule }
                var value = rule
                let source = rule as NSString
                for item in regex.matches(in: rule, range: NSRange(location: 0, length: source.length)).reversed() {
                    let key = "$\(source.substring(with: item.range(at: 1)))"
                    value = (value as NSString).replacingCharacters(in: item.range, with: match[key] ?? "")
                }
                return value
            }
            book.name = read(rule.name)
            book.author = read(rule.author)
            book.bookUrl = resolveUrl(read(rule.bookUrl), baseUrl: baseUrl)
            book.coverUrl = resolveUrl(read(rule.coverUrl), baseUrl: baseUrl)
            book.intro = read(rule.intro)
            book.kind = read(rule.kind)
            book.latestChapterTitle = read(rule.lastChapter)
            book.wordCount = read(rule.wordCount)
            book.bookSourceUrl = bookSource.bookSourceUrl
            book.bookSourceName = bookSource.bookSourceName
            return book.name.isEmpty || book.bookUrl.isEmpty ? nil : book
        }
    }
    
    private func parseBookInfo(html: String, bookUrl: String, rule: BookInfoRule?, bookSource: BookSource) throws -> Book {
        guard let rule else { throw BookSourceError.noRule }
        var input = html
        var selected: LegadoRuleParser.Row?
        if let initial = rule.`init`?.trimmingCharacters(in: .whitespacesAndNewlines), !initial.isEmpty {
            let rows = try LegadoRuleParser.rows(html: html, rule: initial, baseURL: bookUrl, jsLib: bookSource.jsLib)
            switch rows.first {
            case .element(let element): selected = .element(element)
            case .data(let text as String, _): input = text
            case .data(let object as [String: Any], let scripted): selected = .data(object, scripted: scripted)
            default: break
            }
        }
        let row: LegadoRuleParser.Row
        if let selected { row = selected }
        else if let json = try? JSONSerialization.jsonObject(with: Data(input.utf8)) { row = .data(json, scripted: false) }
        else { row = .element(try SwiftSoup.parse(input, bookUrl)) }
        func read(_ field: String?) throws -> String {
            try row.read(field, baseURL: bookUrl, jsLib: bookSource.jsLib)
        }
        var name = (try? read(rule.name)) ?? ""
        var author = (try? read(rule.author)) ?? ""
        if case .element(let element) = row {
            if name.isEmpty { name = firstMetaContent(in: element, propertySuffix: "book_name") ?? firstText(in: element, selector: "h1, title") }
            if author.isEmpty { author = firstMetaContent(in: element, propertySuffix: "author") ?? firstText(in: element, selector: "[rel=author], .author") }
        }
        var book = Book(bookUrl: bookUrl, name: name, author: author)
        book.origin = bookSource.bookSourceUrl
        book.originName = bookSource.bookSourceName
        book.intro = try? read(rule.intro)
        book.coverUrl = resolveUrl((try? read(rule.coverUrl)) ?? "", baseUrl: bookUrl)
        book.kind = try? read(rule.kind)
        book.latestChapterTitle = try? read(rule.lastChapter)
        book.wordCount = try? read(rule.wordCount)
        let toc = try read(rule.tocUrl)
        book.tocUrl = toc.isEmpty ? bookUrl : resolveUrl(toc, baseUrl: bookUrl)
        return book
    }

    private func firstMetaContent(in document: Element, propertySuffix: String) -> String? {
        guard let metaElements = try? document.select("meta[property]") else { return nil }
        for meta in metaElements {
            guard let property = try? meta.attr("property"),
                  property.lowercased().hasSuffix(propertySuffix.lowercased()),
                  let content = try? meta.attr("content") else {
                continue
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private func firstText(in document: Element, selector: String) -> String {
        guard let elements = try? document.select(selector),
              let element = elements.first(),
              let text = try? element.text() else {
            return ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 解析章节列表
    private func parseChapterList(html: String, bookUrl: String, baseURL: String, rule: TocRule?, jsLib: String? = nil) throws -> [BookChapter] {
        guard let rule = rule, let chapterListRule = rule.chapterList else {
            throw BookSourceError.noRule
        }

        if RegexAllInOneParser.isAllInOneRule(chapterListRule) {
            return try parseChapterListWithAllInOne(html: html, bookUrl: bookUrl, baseURL: baseURL, rule: rule)
        }

        let rows = try LegadoRuleParser.rows(html: html, rule: chapterListRule, baseURL: baseURL, jsLib: jsLib)
        let components = URLComponents(string: SourceRequest.splitOptions(bookUrl).address)
        if let id = components?.queryItems?.first(where: { $0.name == "bookid" })?.value {
            JavaScriptEngine.shared.putVariable("bookid", value: id)
        }
        let fallbackID = components?.path.split(separator: "/").last.map(String.init)
        var chapters: [BookChapter] = []
        for var row in rows {
            try Task.checkCancellation()
            if case .data(let object, let scripted) = row, var fields = object as? [String: Any], fields["book_id"] == nil {
                fields["book_id"] = fallbackID
                row = .data(fields, scripted: scripted)
            }
            func read(_ field: String?) throws -> String {
                try row.read(field, baseURL: baseURL, jsLib: jsLib)
            }
            let title: String, rawURL: String
            switch row {
            case .element(let element):
                title = try rule.chapterName.map(read) ?? element.text()
                rawURL = try rule.chapterUrl.map(read) ?? element.attr("href")
            case .data(let item, _):
                title = try rule.chapterName.map(read) ?? "第 \(chapters.count + 1) 章"
                rawURL = try rule.chapterUrl.map(read) ?? (item as? String ?? "")
            }
            let url = resolveUrl(rawURL, baseUrl: baseURL)
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !url.isEmpty else { continue }
            var chapter = BookChapter(url: url, title: name, bookUrl: bookUrl, index: chapters.count)
            chapter.isVip = isTruthy(try? read(rule.isVip))
            chapter.isPay = isTruthy(try? read(rule.isPay))
            if let update = rule.updateTime { chapter.tag = try? read(update) }
            chapter.variable = JavaScriptEngine.shared.savedVariables
            chapters.append(chapter)
        }
        return chapters
    }

    private func isTruthy(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["1", "true", "yes", "vip", "付费", "收费"].contains(
            value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
    }

    private func parseChapterListWithAllInOne(
        html: String,
        bookUrl: String,
        baseURL: String,
        rule: TocRule
    ) throws -> [BookChapter] {
        guard let listRule = rule.chapterList else { throw BookSourceError.noRule }
        let matches = try RegexAllInOneParser.parse(rule: listRule, content: html)
        func read(_ field: String?, from match: [String: String]) -> String {
            guard let field else { return "" }
            if let direct = match[field.trimmingCharacters(in: .whitespacesAndNewlines)] {
                return direct
            }
            let pattern = #"\$(\d+)"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return field }
            var result = field
            let source = field as NSString
            for item in regex.matches(in: field, range: NSRange(location: 0, length: source.length)).reversed() {
                let key = "$\(source.substring(with: item.range(at: 1)))"
                result = (result as NSString).replacingCharacters(in: item.range, with: match[key] ?? "")
            }
            return result
        }

        var chapters = matches.compactMap { match -> BookChapter? in
            let title = read(rule.chapterName, from: match)
            let url = resolveUrl(read(rule.chapterUrl, from: match), baseUrl: baseURL)
            guard !title.isEmpty, !url.isEmpty else { return nil }
            return BookChapter(url: url, title: title, bookUrl: bookUrl, index: 0)
        }
        for index in chapters.indices { chapters[index].index = index }
        return chapters
    }

    // 解析正文内容
    private func parseContent(html: String, rule: ContentRule?, baseURL: String = "", jsLib: String? = nil) throws -> String {
        guard let rule = rule, let contentRule = rule.content else {
            throw BookSourceError.noRule
        }

        // sourceRegex 在 Android 端用于 WebView 资源嗅探；macOS 没有 WebView
        // 资源回调，因此保留原始响应，避免把 URL 正则误当成正文正则。
        let source = html

        if RegexOnlyOneParser.isOnlyOneRule(contentRule),
           let result = try RegexOnlyOneParser.parse(rule: contentRule, content: source) {
            return result
        }
        
        var content = try LegadoRuleParser.value(html: source, rule: contentRule, baseURL: baseURL, jsLib: jsLib)
        guard content.contains("<") else { return content }
        // 如果内容本身是HTML，需要提取纯文本并保留段落结构
        if !contentRule.contains("@text") {
            // 解析HTML内容
            let contentDoc = try SwiftSoup.parse(content)
            
            // 遍历所有<p>标签，提取文本并添加换行
            var paragraphs: [String] = []
            let pElements = try contentDoc.select("p")
            for p in pElements {
                let text = try p.text().trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    paragraphs.append(text)
                }
            }
            
            // 如果没有<p>标签，尝试其他方式
            if paragraphs.isEmpty {
                // 处理<br>换行
                content = content.replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
                content = content.replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
                content = content.replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
                content = try SwiftSoup.parse(content).text()
            } else {
                // 用双换行连接段落（段落间有空行）
                content = paragraphs.joined(separator: "\n\n")
            }
            
            // 清理首尾空白
            content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        
        return content
    }

    // 解析请求头
    private func parseHeaders(_ source: BookSource) throws -> [String: String] {
        guard var text = source.header?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return [:] }
        if text.lowercased().hasPrefix("@js:") || text.lowercased().hasPrefix("<js>") {
            let value = try LegadoRuleParser.run("", rule: text, output: .field,
                                                 baseURL: source.bookSourceUrl, jsLib: source.jsLib)
            if let headers = value as? [String: Any] { return headers.mapValues { String(describing: $0) } }
            text = LegadoRuleParser.fieldText(value)
        }
        if let headers = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .json5Allowed) as? [String: Any] {
            return headers.mapValues { String(describing: $0) }
        }
        var headers: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        }
        return headers
    }

    private func resolveUrl(_ urlString: String, baseUrl: String) -> String {
        let value = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        let parts = SourceRequest.splitOptions(value)
        guard !parts.address.isEmpty, let base = URL(string: baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
              let resolved = URL(string: parts.address, relativeTo: base) else { return value }
        return resolved.absoluteURL.absoluteString + parts.suffix
    }
    

}

// 搜索书籍结果
struct SearchBook: Identifiable {
    let id = UUID()
    var fromStaticResponse = false
    var variable: String?
    var name: String = ""
    var author: String = ""
    var bookUrl: String = ""
    var coverUrl: String?
    var intro: String?
    var kind: String?
    var latestChapterTitle: String?
    var wordCount: String?
    var bookSourceUrl: String = "" // 书源URL，用于后续获取详情
    var bookSourceName: String = "" // 书源名称，用于显示
}

// 书源错误
enum BookSourceError: Error, LocalizedError {
    case noSearchUrl
    case searchScript(String, JavaScriptError)
    case noRule
    case parseError
    case unsupportedJavaScript(sourceName: String)
    case unsupportedJavaScriptInRule
    
    var errorDescription: String? {
        switch self {
        case .searchScript(let stage, let error):
            return "\(stage)：\(error.localizedDescription)"
        case .noSearchUrl:
            return "书源未配置搜索地址"
        case .noRule:
            return "书源规则不完整"
        case .parseError:
            return "解析失败"
        case .unsupportedJavaScript(let sourceName):
            return "书源【\(sourceName)】使用了当前 macOS 版本无法执行的 Java/WebView 扩展。"
        case .unsupportedJavaScriptInRule:
            return "该规则依赖 Android WebView 或 Java 类扩展，macOS 版本无法执行。"
        }
    }
}
