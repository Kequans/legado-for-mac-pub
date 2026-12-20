import Foundation
import SwiftSoup

/// Android Legado 规则的共享解析器。
///
/// 书源和 RSS 订阅源使用同一套规则语法。旧代码在两个模块各自实现了一部分
/// 解析，导致 RSS 的 CSS/JSON/JS 规则无法复用；这个类型提供统一的最小语义层。
final class LegadoRuleParser {
    static func value(in element: Element, rule: String, baseURL: String = "", jsLib: String? = nil) throws -> String {
        if let put = try RuleTemplate.extractPut(rule) {
            for (key, nested) in put.fields {
                JavaScriptEngine.shared.putVariable(key, value: try value(in: element, rule: nested, baseURL: baseURL, jsLib: jsLib))
            }
            return put.remaining.isEmpty ? "" : try value(in: element, rule: put.remaining, baseURL: baseURL, jsLib: jsLib)
        }
        if RuleAnalyzer.hasScript(rule) {
            return try fieldText(run(element, rule: rule, output: .field, baseURL: baseURL, jsLib: jsLib))
        }
        if let cached = RuleTemplate.get(rule) { return cached }
        if rule.contains("{{") {
            let parts = RuleTemplate.splitClean(rule)
            let expanded = try RuleTemplate.expand(parts[0]) { expression in
                if expression.hasPrefix("@") {
                    let nested = expression.hasPrefix("@js:") || expression.lowercased().hasPrefix("@xpath:") || expression.lowercased().hasPrefix("@json:")
                        ? expression : String(expression.dropFirst())
                    return try value(in: element, rule: nested, baseURL: baseURL, jsLib: jsLib)
                }
                return try JavaScriptEngine.shared.evaluateRule(expression,
                    variables: ["result": try element.outerHtml(), "baseUrl": baseURL], jsLib: jsLib)
            }
            let cleans = RegexCleaner.extractCleanRules(from: parts.dropFirst().isEmpty ? "" : "##" + parts.dropFirst().joined(separator: "##")).cleanRules
            return RegexCleaner.clean(content: expanded, with: cleans)
        }
        let (mainRule, cleanRules) = RegexCleaner.extractCleanRules(from: rule)
        let segments = RuleAnalyzer.splitRule(mainRule)
        if segments.count == 1, let segment = segments.first, segment.mode == .default {
            return RegexCleaner.clean(content: try LegacyRuleEvaluator.value(in: element,
                rule: cleanRulePrefix(segment.content, mode: segment.mode), baseURL: baseURL),
                with: cleanRules).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let connectorParts = splitConnector(mainRule)
        if connectorParts.parts.count > 1, let connector = connectorParts.connector {
            var results: [String] = []
            for part in connectorParts.parts {
                let result = try value(in: element, rule: part, baseURL: baseURL, jsLib: jsLib)
                if connector == .or, !result.isEmpty {
                    return RegexCleaner.clean(content: result, with: cleanRules)
                }
                results.append(result)
            }
            let merged: String
            switch connector {
            case .and:
                merged = results.filter { !$0.isEmpty }.joined(separator: "\n")
            case .or:
                merged = results.first(where: { !$0.isEmpty }) ?? ""
            case .mod:
                merged = results.joined()
            }
            return RegexCleaner.clean(content: merged, with: cleanRules)
        }

        // 脚本链和普通 DOM 规则已在入口处理；这里只剩单段显式规则。
        guard let segment = segments.first else { return "" }
        let clean = cleanRulePrefix(segment.content, mode: segment.mode)
        let result: String
        switch segment.mode {
        case .json: result = try jsonValue(from: element.outerHtml(), rule: clean)
        case .xpath: result = try LegacyRuleEvaluator.xpathValue(html: element.outerHtml(), rule: clean, baseURL: baseURL)
        case .regex: result = try regexValue(from: element.outerHtml(), pattern: clean)
        case .default, .js: throw BookSourceError.parseError
        }
        return RegexCleaner.clean(content: result, with: cleanRules)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func value(html: String, rule: String, baseURL: String = "", jsLib: String? = nil) throws -> String {
        if RuleAnalyzer.hasScript(rule) {
            return try fieldText(run(html, rule: rule, output: .field, baseURL: baseURL, jsLib: jsLib))
        }
        let raw = html.trimmingCharacters(in: .whitespacesAndNewlines)
        if (raw.hasPrefix("{") || raw.hasPrefix("[")),
           let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) {
            return try jsonField(from: object, rule: rule, baseURL: baseURL, jsLib: jsLib, rawResponse: html)
        }
        let document = try SwiftSoup.parse(html, baseURL)
        return try value(in: document, rule: rule, baseURL: baseURL, jsLib: jsLib)
    }

    static func values(html: String, rule: String, baseURL: String = "", jsLib: String? = nil) throws -> [String] {
        let cleanRule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        if RuleAnalyzer.hasScript(cleanRule) {
            let output = try run(html, rule: cleanRule, output: .strings, baseURL: baseURL, jsLib: jsLib)
            return (output as? [Any] ?? [output]).map(stringify).filter { !$0.isEmpty }
        }
        if cleanRule.hasPrefix("/") || cleanRule.lowercased().hasPrefix("@xpath:") {
            let (main, cleans) = RegexCleaner.extractCleanRules(from: cleanRule)
            return try XPathRuleEvaluator.values(html: html, rule: main).map { RegexCleaner.clean(content: $0, with: cleans) }
        }
        if isJSONRule(cleanRule) || html.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") || html.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
            let (mainRule, cleanRules) = RegexCleaner.extractCleanRules(from: cleanRule)
            let objects = try jsonValues(from: html, rule: mainRule)
            return objects.map { RegexCleaner.clean(content: stringify($0), with: cleanRules) }
        }

        let (mainRule, cleanRules) = RegexCleaner.extractCleanRules(from: cleanRule)
        return try LegacyRuleEvaluator.values(html: html, rule: mainRule, baseURL: baseURL)
            .map { RegexCleaner.clean(content: $0, with: cleanRules) }
    }

    static func selectElements(html: String, rule: String, baseURL: String = "") throws -> [Element] {
        let (mainRule, _) = RegexCleaner.extractCleanRules(from: rule)
        let segments = RuleAnalyzer.splitRule(mainRule)
        guard let first = segments.first else { return [] }
        guard first.mode == .default || first.mode == .xpath else { return [] }

        let selectorRule = cleanRulePrefix(first.content, mode: first.mode)
        let document = try SwiftSoup.parse(html, baseURL)
        return try LegacyRuleEvaluator.selectElements(in: document, rule: selectorRule)
    }

    static func jsonObjects(from html: String, rule: String) throws -> [[String: Any]] {
        guard let data = html.data(using: .utf8) else { throw BookSourceError.parseError }
        let object = try JSONSerialization.jsonObject(with: data)
        let (mainRule, _) = RegexCleaner.extractCleanRules(from: rule)
        return try jsonValues(from: object, rule: mainRule).compactMap { $0 as? [String: Any] }
    }

    static func jsonValue(from html: String, rule: String) throws -> String {
        guard let data = html.data(using: .utf8) else { throw BookSourceError.parseError }
        let object = try JSONSerialization.jsonObject(with: data)
        let (mainRule, cleanRules) = RegexCleaner.extractCleanRules(from: rule)
        let values = try jsonValues(from: object, rule: mainRule)
        return RegexCleaner.clean(content: values.map(stringify).joined(separator: "\n"), with: cleanRules)
    }

    static func jsonDictionary(from html: String, rule: String) throws -> [String: Any]? {
        guard let data = html.data(using: .utf8) else { throw BookSourceError.parseError }
        let object = try JSONSerialization.jsonObject(with: data)
        let (mainRule, _) = RegexCleaner.extractCleanRules(from: rule)
        return try jsonValues(from: object, rule: mainRule).first as? [String: Any]
    }

    static func jsonValue(from object: [String: Any], rule: String) throws -> String {
        let (mainRule, cleanRules) = RegexCleaner.extractCleanRules(from: rule)
        let values = try jsonValues(from: object, rule: mainRule)
        return RegexCleaner.clean(content: values.map(stringify).joined(separator: "\n"), with: cleanRules)
    }

    /// 对单行 JSON 的取值先分段，再以值传递给 JS，不把响应文本拼入脚本源码。
    static func jsonField(from object: Any, rule: String, baseURL: String, jsLib: String? = nil,
                          bindings: [String: Any] = [:], rawResponse: String? = nil, scripted: Bool = false) throws -> String {
        guard !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        if let put = try RuleTemplate.extractPut(rule) {
            for (key, nested) in put.fields {
                JavaScriptEngine.shared.putVariable(key, value: try jsonField(from: object, rule: nested, baseURL: baseURL,
                    jsLib: jsLib, bindings: bindings, rawResponse: rawResponse, scripted: scripted))
            }
            return try jsonField(from: object, rule: put.remaining, baseURL: baseURL, jsLib: jsLib,
                                 bindings: bindings, rawResponse: rawResponse, scripted: scripted)
        }
        if RuleAnalyzer.hasScript(rule) {
            let input: Any = scripted ? object : (rawResponse ?? stringify(object))
            let result = try run(input, rule: rule, output: .field, baseURL: baseURL,
                                 jsLib: jsLib, bindings: bindings, original: object)
            return fieldText(result)
        }
        if let cached = RuleTemplate.get(rule) { return cached }
        func variables() -> [String: Any] {
            var vars = bindings
            vars["baseUrl"] = baseURL
            vars["html"] = rawResponse ?? stringify(object)
            vars["result"] = vars["html"]
            return vars
        }
        let (main, cleans) = RegexCleaner.extractCleanRules(from: rule)
        func read(_ path: String) throws -> String {
            if !path.contains("{") && !path.contains("||") && !path.hasPrefix("/") && !path.hasPrefix("https://") && !path.hasPrefix("http://") {
                return try jsonValues(from: object, rule: path).map(stringify).joined(separator: "\n")
            }
            let connection = splitConnector(path)
            if connection.parts.count > 1, let op = connection.connector, op != .mod {
                var fields: [String] = []
                for part in connection.parts {
                    let value = try read(part)
                    if value.isEmpty { continue }
                    if op == .or { return value }
                    fields.append(value)
                }
                return fields.joined(separator: "\n")
            }
            if path.contains("{{") || path.contains("{$.") {
                return try RuleTemplate.expand(path, jsonPaths: true) { expression in
                    if isJSONRule(expression) {
                        return try jsonValues(from: object, rule: expression).map(stringify).joined(separator: "\n")
                    }
                    return try JavaScriptEngine.shared.evaluateRule(expression, variables: variables(), jsLib: jsLib)
                }
            }
            if path.hasPrefix("https://") || path.hasPrefix("http://") || path.hasPrefix("/") { return path }
            return try jsonValues(from: object, rule: path).map(stringify).joined(separator: "\n")
        }
        return RegexCleaner.clean(content: try read(main), with: cleans)
    }

    // MARK: JSONPath

    private static func jsonValues(from raw: String, rule: String) throws -> [Any] {
        guard let data = raw.data(using: .utf8) else { throw BookSourceError.parseError }
        let object = try JSONSerialization.jsonObject(with: data)
        return try jsonValues(from: object, rule: rule)
    }

    static func jsonValues(from object: Any, rule: String) throws -> [Any] {
        let connection = splitConnector(rule)
        if connection.parts.count > 1, let connector = connection.connector {
            var groups: [[Any]] = []
            for part in connection.parts {
                let result = try jsonValues(from: object, rule: part)
                if connector == .or, !result.isEmpty { return result }
                groups.append(result)
            }
            switch connector {
            case .and:
                return groups.flatMap { $0 }
            case .or:
                return groups.first(where: { !$0.isEmpty }) ?? []
            case .mod:
                var result: [Any] = []
                let maxCount = groups.map { $0.count }.max() ?? 0
                for index in 0..<maxCount {
                    for group in groups where index < group.count {
                        result.append(group[index])
                    }
                }
                return result
            }
        }
        // Android getList 直接读取数组。先展开最终一层，再判断 || 是否应尝试下一支。
        let matches = try JSONPathEvaluator.values(object, path: cleanRulePrefix(rule, mode: .json))
        return matches.flatMap { ($0 as? [Any]) ?? [$0] }.filter { !($0 is NSNull) }
    }

    static func stringify(_ value: Any) -> String {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: []),
           let string = String(data: data, encoding: .utf8) {
            return string
        }
        return String(describing: value)
    }

    // MARK: HTML / rule syntax

    private static func regexValue(from input: String, pattern: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return "" }
        let range = NSRange(location: 0, length: input.utf16.count)
        guard let match = regex.firstMatch(in: input, range: range) else { return "" }
        let ns = input as NSString
        if match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound {
            return ns.substring(with: match.range(at: 1))
        }
        return ns.substring(with: match.range)
    }

    private static func cleanRulePrefix(_ rule: String, mode: RuleAnalyzer.RuleMode) -> String {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .default:
            if trimmed.lowercased().hasPrefix("@css:") { return String(trimmed.dropFirst(5)) }
            if trimmed.hasPrefix("@@") { return String(trimmed.dropFirst(2)) }
        case .json:
            if trimmed.lowercased().hasPrefix("@json:") { return String(trimmed.dropFirst(6)) }
        case .xpath:
            if trimmed.lowercased().hasPrefix("@xpath:") { return String(trimmed.dropFirst(7)) }
        case .regex:
            if trimmed.hasPrefix(":") { return String(trimmed.dropFirst()) }
        case .js:
            break
        }
        return trimmed
    }

    private static func isJSONRule(_ rule: String) -> Bool {
        let lower = rule.lowercased()
        return rule.hasPrefix("$." ) || rule.hasPrefix("$[") || lower.hasPrefix("@json:")
    }

    private static func splitConnector(_ rule: String) -> (parts: [String], connector: RuleConnector.ConnectorType?) {
        var parts: [String] = []
        var current = ""
        var connector: RuleConnector.ConnectorType?
        var bracketDepth = 0
        var quote: Character?
        var index = rule.startIndex

        while index < rule.endIndex {
            let character = rule[index]
            if let activeQuote = quote {
                current.append(character)
                if character == activeQuote { quote = nil }
                index = rule.index(after: index)
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                current.append(character)
                index = rule.index(after: index)
                continue
            }
            if character == "(" || character == "[" || character == "{" {
                bracketDepth += 1
                current.append(character)
                index = rule.index(after: index)
                continue
            }
            if character == ")" || character == "]" || character == "}" {
                bracketDepth = max(0, bracketDepth - 1)
                current.append(character)
                index = rule.index(after: index)
                continue
            }

            if bracketDepth == 0, index < rule.index(before: rule.endIndex) {
                let next = rule[rule.index(after: index)]
                let detected: RuleConnector.ConnectorType?
                if character == "&" && next == "&" {
                    detected = .and
                } else if character == "|" && next == "|" {
                    detected = .or
                } else if character == "%" && next == "%" {
                    detected = .mod
                } else {
                    detected = nil
                }
                if let detected {
                    if connector == nil { connector = detected }
                    if connector == detected {
                        parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                        current = ""
                        index = rule.index(index, offsetBy: 2)
                        continue
                    }
                }
            }
            current.append(character)
            index = rule.index(after: index)
        }

        parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return (parts.filter { !$0.isEmpty }, connector)
    }
}
