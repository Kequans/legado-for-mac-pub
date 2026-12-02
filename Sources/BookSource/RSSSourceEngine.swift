import Foundation
import SwiftSoup

/// 订阅源解析引擎
class RSSSourceEngine {
    private var jsEngine: JavaScriptEngine { JavaScriptEngine.shared }
    private let bookSourceEngine: BookSourceEngine

    init() {
        self.bookSourceEngine = BookSourceEngine.shared
    }

    // MARK: - 主解析方法

    /// 解析订阅源，返回文章列表
    func parse(source: RSSSource) async throws -> [Article] {
        try await JavaScriptEngine.withScope { try await self.parseImpl(source: source) }
    }

    private func parseImpl(source: RSSSource) async throws -> [Article] {
        print("📰 开始解析订阅源: \(source.sourceName)")

        // 1. 检查是否是标准RSS
        if source.isStandardRSS {
            print("📰 使用标准RSS解析")
            return try await parseStandardRSS(source: source)
        }

        // 2. 使用自定义规则解析
        print("📰 使用自定义规则解析")
        return try await parseCustomRules(source: source)
    }

    // MARK: - 标准RSS解析

    /// 解析标准RSS源（RSS 2.0, Atom）
    private func parseStandardRSS(source: RSSSource) async throws -> [Article] {
        guard let url = URL(string: source.sourceUrl) else { throw NetworkError.invalidURL }
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = source.headerMap
        let response = try await NetworkManager.shared.response(for: request)
        return try parseStandardDocument(response.text, sourceUrl: source.sourceUrl, baseURL: response.url)
    }

    /// 网络层已解码文本，XML 声明中的原始字节编码不应再应用一次。
    func parseStandardDocument(_ text: String, sourceUrl: String, baseURL: URL) throws -> [Article] {
        var xml = text[...]
        if xml.first == "\u{FEFF}" { xml = xml.dropFirst() }
        if xml.hasPrefix("<?xml "), let declarationEnd = xml.range(of: "?>") {
            xml = xml[declarationEnd.upperBound...]
        }
        let document = try XMLDocument(xmlString: String(xml), options: [.nodeLoadExternalEntitiesNever])
        guard let root = document.rootElement() else { throw RSSError.unsupportedFormat }
        let entries: [XMLElement]
        let isAtom: Bool
        switch root.localName {
        case "rss":
            guard let channel = children("channel", of: root).first else { throw RSSError.unsupportedFormat }
            entries = children("item", of: channel)
            isAtom = false
        case "feed":
            entries = children("entry", of: root)
            isAtom = true
        default:
            throw RSSError.unsupportedFormat
        }
        return entries.compactMap { entry in
            func field(_ name: String) -> String? {
                children(name, of: entry).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let rawLink: String?
            if isAtom {
                rawLink = children("link", of: entry).first {
                    let rel = $0.attribute(forName: "rel")?.stringValue ?? "alternate"
                    return rel == "alternate" && $0.attribute(forName: "href") != nil
                }?.attribute(forName: "href")?.stringValue
            } else {
                rawLink = field("link")
            }
            guard let title = field("title"), !title.isEmpty, let rawLink, !rawLink.isEmpty else { return nil }
            let description = isAtom ? field("content") ?? field("summary") : field("description")
            let date = isAtom ? field("published") ?? field("updated") : field("pubDate")
            let image = children("enclosure", of: entry).first?.attribute(forName: "url")?.stringValue
                ?? description.flatMap(extractImageFromHTML)
            return Article(title: title, link: resolveUrl(rawLink, baseUrl: baseURL.absoluteString),
                           description: description, imageUrl: image.map { resolveUrl($0, baseUrl: baseURL.absoluteString) },
                           pubDate: date.flatMap(isAtom ? parseISO8601Date : parseRFC822Date), sourceUrl: sourceUrl)
        }
    }

    private func children(_ name: String, of parent: XMLElement) -> [XMLElement] {
        (parent.children ?? []).compactMap { $0 as? XMLElement }
            .filter { $0.localName == name && $0.uri == parent.uri }
    }

    // MARK: - 自定义规则解析

    /// 使用自定义规则解析
    private func parseCustomRules(source: RSSSource) async throws -> [Article] {
        var allArticles: [Article] = []
        var currentUrl: String? = source.sourceUrl
        var visitedURLs: Set<String> = []
        let maxPages = 50

        // 循环处理分页
        while let url = currentUrl, allArticles.count < 1000, visitedURLs.count < maxPages {
            guard !visitedURLs.contains(url) else { break }
            visitedURLs.insert(url)
            print("📰 解析页面: \(url)")

            // 获取页面内容
            let content = try await fetchContent(url: url, headers: source.headerMap)

            // 解析文章列表
            guard let ruleArticles = source.ruleArticles, !ruleArticles.isEmpty else {
                throw RSSError.missingRule("ruleArticles")
            }

            if content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ||
                content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
                let objects = try LegadoRuleParser.jsonObjects(from: content, rule: ruleArticles)
                for object in objects {
                    if let article = try parseJSONArticle(object, source: source, baseUrl: url) {
                        allArticles.append(article)
                    }
                }
            } else {
                let elements = try bookSourceEngine.selectRuleElements(html: content, rule: ruleArticles, baseUrl: url)
                for element in elements {
                    if let article = try parseArticle(element: element, source: source, baseUrl: url) {
                        allArticles.append(article)
                    }
                }
            }

            guard let nextRule = source.ruleNextUrl, !nextRule.isEmpty else { break }
            currentUrl = try await parseNextUrl(rule: nextRule, content: content, baseUrl: url, source: source)
        }

        print("✅ 订阅源解析完成，共找到 \(allArticles.count) 篇文章")
        return allArticles
    }

    /// 通过共享规则引擎解析单篇文章
    private func parseArticle(element: Element, source: RSSSource, baseUrl: String) throws -> Article? {
        let elementHTML = try element.outerHtml()
        let title = try parseField(source.ruleTitle, html: elementHTML, fallback: try element.text(), baseUrl: baseUrl, source: source)
        let rawLink = try parseField(source.ruleLink, html: elementHTML, fallback: "", baseUrl: baseUrl, source: source)
        guard !title.isEmpty, !rawLink.isEmpty else { return nil }
        let link = resolveUrl(rawLink, baseUrl: baseUrl)
        let description = try parseOptionalField(source.ruleDescription, html: elementHTML, baseUrl: baseUrl, source: source)
        let image = try parseOptionalField(source.ruleImage, html: elementHTML, baseUrl: baseUrl, source: source)
        let dateText = try parseOptionalField(source.rulePubDate, html: elementHTML, baseUrl: baseUrl, source: source)

        return Article(
            title: title,
            link: link,
            description: description,
            imageUrl: image.map { resolveUrl($0, baseUrl: baseUrl) },
            pubDate: dateText.flatMap(parseDate),
            sourceUrl: source.sourceUrl
        )
    }

    private func parseJSONArticle(_ object: [String: Any], source: RSSSource, baseUrl: String) throws -> Article? {
        let title = try parseJSONField(source.ruleTitle, object: object, fallback: "")
        let rawLink = try parseJSONField(source.ruleLink, object: object, fallback: "")
        guard !title.isEmpty, !rawLink.isEmpty else { return nil }
        let description = try parseJSONOptionalField(source.ruleDescription, object: object)
        let image = try parseJSONOptionalField(source.ruleImage, object: object)
        let dateText = try parseJSONOptionalField(source.rulePubDate, object: object)
        return Article(
            title: title,
            link: resolveUrl(rawLink, baseUrl: baseUrl),
            description: description,
            imageUrl: image.map { resolveUrl($0, baseUrl: baseUrl) },
            pubDate: dateText.flatMap(parseDate),
            sourceUrl: source.sourceUrl
        )
    }

    /// 解析下一页URL
    private func parseNextUrl(rule: String, content: String, baseUrl: String, source: RSSSource) async throws -> String? {
        let nextUrl: String
        if rule.contains("<js>") || rule.hasPrefix("@js:") {
            nextUrl = try jsEngine.parseJSRule(rule, html: content, baseUrl: baseUrl)
        } else if content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ||
                    content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
            nextUrl = (try? LegadoRuleParser.jsonValue(from: content, rule: rule)) ?? ""
        } else {
            nextUrl = (try? bookSourceEngine.parseRuleValue(html: content, rule: rule, baseUrl: baseUrl)) ?? ""
        }
        guard !nextUrl.isEmpty else { return nil }
        return resolveUrl(nextUrl, baseUrl: baseUrl)
    }

    // MARK: - 内容获取

    /// 获取文章内容（用于无描述规则的源）
    func fetchArticleContent(article: Article, source: RSSSource) async throws -> String {
        guard let ruleContent = source.ruleContent, !ruleContent.isEmpty else {
            // 没有内容规则，返回空字符串（将打开网页）
            return ""
        }

        // 获取文章页面内容
        let content = try await fetchContent(url: article.link, headers: source.headerMap)

        var result = try bookSourceEngine.parseRuleValue(
            html: content,
            rule: ruleContent,
            baseUrl: article.link
        )
        if result.contains("<") {
            if let document = try? SwiftSoup.parse(result) {
                result = (try? document.text()) ?? result
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func parseField(_ rule: String?, html: String, fallback: String, baseUrl: String, source: RSSSource) throws -> String {
        guard let rule, !rule.isEmpty else { return fallback }
        return try bookSourceEngine.parseRuleValue(html: html, rule: rule, baseUrl: baseUrl)
    }

    private func parseOptionalField(_ rule: String?, html: String, baseUrl: String, source: RSSSource) throws -> String? {
        guard let rule, !rule.isEmpty else { return nil }
        let value = try bookSourceEngine.parseRuleValue(html: html, rule: rule, baseUrl: baseUrl)
        return value.isEmpty ? nil : value
    }

    private func parseJSONField(_ rule: String?, object: [String: Any], fallback: String) throws -> String {
        guard let rule, !rule.isEmpty else { return fallback }
        return (try? LegadoRuleParser.jsonValue(from: object, rule: rule)) ?? fallback
    }

    private func parseJSONOptionalField(_ rule: String?, object: [String: Any]) throws -> String? {
        guard let rule, !rule.isEmpty else { return nil }
        let value = try? LegadoRuleParser.jsonValue(from: object, rule: rule)
        return value?.isEmpty == false ? value : nil
    }

    // MARK: - 辅助方法

    /// 获取网页内容
    private func fetchContent(url: String, headers: [String: String]?) async throws -> String {
        return try await NetworkManager.shared.get(url: url, headers: headers)
    }

    /// 从HTML中提取图片URL
    private func extractImageFromHTML(_ html: String) -> String? {
        let pattern = "<img[^>]*src=\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }

        let nsHtml = html as NSString
        guard let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: nsHtml.length)) else {
            return nil
        }

        return nsHtml.substring(with: match.range(at: 1))
    }

    /// 解析RFC822日期格式（RSS 2.0）
    private func parseRFC822Date(_ dateString: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.date(from: dateString)
    }

    /// 解析ISO8601日期格式（Atom）
    private func parseISO8601Date(_ dateString: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: dateString)
    }

    /// 解析通用日期格式
    private func parseDate(_ dateString: String) -> Date? {
        // 尝试多种日期格式
        let formatters: [DateFormatter] = [
            {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd HH:mm:ss"
                return f
            }(),
            {
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                return f
            }(),
            {
                let f = DateFormatter()
                f.dateFormat = "yyyy/MM/dd HH:mm:ss"
                return f
            }(),
            {
                let f = DateFormatter()
                f.dateFormat = "yyyy/MM/dd"
                return f
            }()
        ]

        for formatter in formatters {
            if let date = formatter.date(from: dateString) {
                return date
            }
        }

        // 尝试RFC822和ISO8601
        if let date = parseRFC822Date(dateString) {
            return date
        }

        if let date = parseISO8601Date(dateString) {
            return date
        }

        return nil
    }

    private func resolveUrl(_ urlString: String, baseUrl: String) -> String {
        guard let base = URL(string: baseUrl) else { return urlString }
        return URL(string: urlString, relativeTo: base)?.absoluteURL.absoluteString ?? urlString
    }

}

// MARK: - 错误类型

enum RSSError: Error, LocalizedError {
    case unsupportedFormat
    case parseError(String)
    case missingRule(String)
    case networkError(Error)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "不支持的RSS格式"
        case .parseError(let message):
            return "解析错误: \(message)"
        case .missingRule(let rule):
            return "缺少必填规则: \(rule)"
        case .networkError(let error):
            return "网络错误: \(error.localizedDescription)"
        }
    }
}
