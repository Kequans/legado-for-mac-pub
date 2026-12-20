import Foundation
import SwiftSoup

extension LegadoRuleParser {
    /// 保留 DOM 节点和结构化数据，只有脚本边界才把 DOM 转成 HTML。
    enum Row {
        case element(Element)
        case data(Any, scripted: Bool)

        func read(_ rule: String?, baseURL: String, jsLib: String?, bindings: [String: Any] = [:]) throws -> String {
            guard let rule, !rule.isEmpty else { return "" }
            switch self {
            case .element(let element):
                if RuleAnalyzer.hasScript(rule), !rule.contains("@put:") {
                    return try fieldText(run(element, rule: rule, output: .field, baseURL: baseURL, jsLib: jsLib, bindings: bindings))
                }
                return try LegadoRuleParser.value(in: element, rule: rule, baseURL: baseURL, jsLib: jsLib)
            case .data(let object, let scripted):
                return try jsonField(from: object, rule: rule, baseURL: baseURL, jsLib: jsLib,
                                     bindings: bindings, scripted: scripted)
            }
        }
    }

    enum Output { case rows, field, strings }

    static func rows(html: String, rule: String, baseURL: String, jsLib: String?) throws -> [Row] {
        if let put = try RuleTemplate.extractPut(rule) {
            for (key, nested) in put.fields {
                JavaScriptEngine.shared.putVariable(key, value: try value(html: html, rule: nested, baseURL: baseURL, jsLib: jsLib))
            }
            return put.remaining.isEmpty ? [] : try rows(html: html, rule: put.remaining, baseURL: baseURL, jsLib: jsLib)
        }
        let result = try run(html, rule: rule, output: .rows, baseURL: baseURL, jsLib: jsLib)
        if let elements = result as? [Element] { return elements.map(Row.element) }
        let value = decoded(result) ?? result
        let scripted = RuleAnalyzer.hasScript(rule)
        return (value as? [Any] ?? [value]).compactMap { item in
            if item is NSNull || (item as? String)?.isEmpty == true { return nil }
            return .data(item, scripted: scripted)
        }
    }

    private static func decoded(_ input: Any) -> Any? {
        guard let text = input as? String else { return nil }
        let start = text.drop(while: { $0.isWhitespace }).first
        guard start == "[" || start == "{" else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    static func fieldText(_ value: Any) -> String {
        if value is NSNull { return "" }
        if let items = value as? [Any] { return items.map(stringify).joined(separator: "\n") }
        return stringify(value)
    }

    /// 与 AnalyzeRule 一样，下一段消费上一段结果，而非重新从原响应查找。
    static func run(_ input: Any, rule: String, output: Output, baseURL: String, jsLib: String?,
                    bindings: [String: Any] = [:], original: Any? = nil) throws -> Any {
        var current = input
        lazy var engine = JavaScriptEngine.shared
        let segments = RuleAnalyzer.splitRule(rule)
        for (index, segment) in segments.enumerated() {
            try Task.checkCancellation()
            if segment.mode == .js {
                var vars = bindings
                vars["baseUrl"] = baseURL
                vars["html"] = try (input as? Element)?.outerHtml() ?? stringify(input)
                vars["src"] = vars["html"]
                if let elements = current as? [Element] {
                    vars["result"] = try elements.map { try $0.outerHtml() }
                } else if let element = current as? Element {
                    vars["result"] = try element.outerHtml()
                } else {
                    vars["result"] = current
                }
                let expressionVars = vars
                let script = try RuleTemplate.bindFields(in: segment.content, variables: &vars) { path in
                    if path.hasPrefix("@") {
                        let nested = path.hasPrefix("@@") || path.lowercased().hasPrefix("@xpath:") || path.lowercased().hasPrefix("@css:")
                            ? path : String(path.dropFirst())
                        guard !RuleAnalyzer.hasScript(nested) else { throw BookSourceError.parseError }
                        if let element = input as? Element {
                            return try value(in: element, rule: nested, baseURL: baseURL, jsLib: jsLib)
                        }
                        return try value(html: stringify(input), rule: nested, baseURL: baseURL, jsLib: jsLib)
                    }
                    if !path.hasPrefix("$.") && !path.hasPrefix("$[") {
                        return try engine.evaluateRule(path, variables: expressionVars, jsLib: jsLib)
                    }
                    let root = original ?? decoded(input) ?? input
                    let matches = try jsonValues(from: root, rule: path)
                    if matches.count == 1, let number = matches.first as? NSNumber,
                       abs(number.doubleValue) <= 9_007_199_254_740_991 { return number }
                    return matches.map(stringify).joined(separator: "\n")
                }
                let result = try engine.evaluate(script, variables: vars, jsLib: jsLib, elements: current as? [Element])
                if result.isUndefined || result.isNull { return "" }
                if let nodes = engine.dom.selected(result) {
                    current = output == .rows ? nodes : try nodes.map { try $0.outerHtml() }.joined(separator: "\n")
                } else if result.isArray {
                    current = result.toArray() ?? []
                } else if result.isObject {
                    current = result.toDictionary() as? [String: Any] ?? [:]
                } else if index + 1 < segments.count, segments[index + 1].mode == .js, result.isNumber || result.isBoolean {
                    current = result.toObject() ?? ""
                } else {
                    current = result.toString() ?? ""
                }
                continue
            }
            let (selector, cleans) = RegexCleaner.extractCleanRules(from: segment.content)
            if !selector.isEmpty {
                let object = decoded(current) ?? current
                let isJSON = segment.mode == .json || (segment.mode == .default &&
                    (object is [String: Any] || object is [Any]) && !(object is [Element]) && !selector.lowercased().hasPrefix("@css:"))
                if isJSON {
                    if output == .field {
                        current = try jsonField(from: object, rule: selector, baseURL: baseURL, jsLib: jsLib, bindings: bindings)
                    } else {
                        current = try jsonValues(from: object, rule: selector)
                    }
                } else if let nodes = current as? [Element], output == .rows {
                    current = try nodes.flatMap { try LegacyRuleEvaluator.selectElements(in: $0, rule: selector) }
                } else if let element = current as? Element, output == .field {
                    current = try value(in: element, rule: selector, baseURL: baseURL, jsLib: jsLib)
                } else {
                    let text = stringify(current)
                    switch output {
                    case .rows: current = try selectElements(html: text, rule: selector, baseURL: baseURL)
                    case .strings: current = try values(html: text, rule: selector, baseURL: baseURL, jsLib: jsLib)
                    case .field: current = try value(html: text, rule: selector, baseURL: baseURL, jsLib: jsLib)
                    }
                }
            }
            if !cleans.isEmpty {
                if let items = current as? [Any] {
                    current = items.map { RegexCleaner.clean(content: stringify($0), with: cleans) }
                } else {
                    current = RegexCleaner.clean(content: stringify(current), with: cleans)
                }
            }
        }
        return current
    }
}
