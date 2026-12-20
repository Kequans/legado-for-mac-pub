import Foundation

/// 模板边界扫描：保留模板内部的 ##、引号、转义和 JS 对象花括号。
enum RuleTemplate {
    struct Part {
        let range: Range<String.Index>
        let expression: String
    }
    static func parts(_ text: String, jsonPaths: Bool = false) throws -> [Part] {
        var result: [Part] = []
        var cursor = text.startIndex
        while let open = text[cursor...].firstIndex(of: "{") {
            let double = text[open...].hasPrefix("{{")
            if !double && !(jsonPaths && text[open...].hasPrefix("{$.")) {
                cursor = text.index(after: open)
                continue
            }
            let width = double ? 2 : 1
            var index = text.index(open, offsetBy: width)
            let start = index
            var depth = 0
            var quote: Character?
            var escaped = false
            var closed = false
            while index < text.endIndex {
                let char = text[index]
                if let active = quote {
                    if escaped { escaped = false }
                    else if char == "\\" { escaped = true }
                    else if char == active { quote = nil }
                } else if char == "\"" || char == "'" || char == "`" {
                    quote = char
                } else if char == "}" && depth == 0 && (!double || text[index...].hasPrefix("}}")) {
                    let end = text.index(index, offsetBy: width)
                    result.append(Part(range: open..<end, expression: String(text[start..<index])))
                    cursor = end
                    closed = true
                    break
                } else if char == "{" { depth += 1 }
                else if char == "}" { depth -= 1 }
                index = text.index(after: index)
            }
            guard closed else { throw SourceRequestError.unsupported("未闭合的 {{...}} 模板") }
        }
        return result
    }

    static func expand(_ text: String, jsonPaths: Bool = false, evaluate: (String) throws -> String) throws -> String {
        var output = ""
        var cursor = text.startIndex
        for part in try parts(text, jsonPaths: jsonPaths) {
            output += text[cursor..<part.range.lowerBound]
            output += try evaluate(part.expression.trimmingCharacters(in: .whitespacesAndNewlines))
            cursor = part.range.upperBound
        }
        output += text[cursor...]
        return output
    }

    // 书源表达式、JSONPath 和 DOM 取值都通过绑定传递；不解释普通 JS 块或注释。
    private static let fieldPath = #"\$(?:\.{1,2}[\w$-]+|\[\d+\])+"#
    private static let lookup = #"java\.get\(\s*(?:"[^"\r\n]*"|'[^'\r\n]*')\s*\)"#
    private static let fieldPattern = #"\{\{\s*(\#(fieldPath)(?:\s*\|\|\s*\#(fieldPath))*|@[^{}'\"`\r\n]+|\#(lookup)|title|(?:book|chapter)\.\w+)\s*\}\}"#
    private static let fieldToken = try! NSRegularExpression(pattern: fieldPattern)
    // 只识别参数、赋值等明确位置的正则字面量。模板内可能有换行、引号和另一段正则。
    private static let regexToken = #"(?<=[(=,:])\h*/(?![*/])((?:\\.|\[(?:\\.|[^\]\\\r\n])*\]|\{\{(?:(?!\}\})[\s\S])*\}\}|\{(?!\{)|[^/\\\[\r\n{])+)/([dgimsuy]*)"#
    private static let regexField = try! NSRegularExpression(pattern: #"\{\{([\s\S]+?)\}\}"#)
    private static let scriptToken = try! NSRegularExpression(
        pattern: #"//[^\r\n]*|/\*[\s\S]*?\*/|"(?:\\[\s\S]|\{\{\s*\#(lookup)\s*\}\}|[^"\\])*+"|'(?:\\[\s\S]|\{\{\s*\#(lookup)\s*\}\}|[^'\\])*+'|`(?:\\[\s\S]|[^`\\])*`|"# + regexToken + "|" + fieldPattern)

    /// 将 JS 中的 {{@@a@href}}、{{$.id}} 换成绑定变量的下标，而不是响应原文。字符串内按字符串拼接，
    /// 例如 '/book/{{$.id}}' → ('/book/' + __legadoFields[0] + '')。
    static func bindFields(in script: String, variables: inout [String: Any],
                           read: (String) throws -> Any) throws -> String {
        guard script.contains("{{") else { return script }
        let source = script as NSString
        var fields: [Any] = []
        var output = ""
        var start = 0
        for token in scriptToken.matches(in: script, range: NSRange(location: 0, length: source.length)) {
            let text = source.substring(with: token.range)
            guard text.contains("{{") else { continue }
            if token.range(at: 1).location != NSNotFound {
                // 不把标题或其他响应值插到 /.../ 源码里，尤其要保留斜线、引号和换行的边界。
                let pattern = source.substring(with: token.range(at: 1)) as NSString
                let flags = source.substring(with: token.range(at: 2))
                func literal(_ text: String) throws -> String {
                    String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
                }
                var pieces: [String] = []
                var cursor = 0
                for match in regexField.matches(in: pattern as String, range: NSRange(location: 0, length: pattern.length)) {
                    pieces.append(try literal(pattern.substring(with: NSRange(location: cursor, length: match.range.location - cursor))))
                    pieces.append("__legadoFields[\(fields.count)]")
                    fields.append(try read(pattern.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)))
                    cursor = NSMaxRange(match.range)
                }
                guard cursor > 0 else { continue }
                pieces.append(try literal(pattern.substring(from: cursor)))
                output += source.substring(with: NSRange(location: start, length: token.range.location - start))
                output += "new RegExp(" + pieces.joined(separator: " + ") + ", '\(flags)')"
                start = NSMaxRange(token.range)
                continue
            }
            guard !text.hasPrefix("/") else { continue }
            let literal = text as NSString
            let matches = fieldToken.matches(in: text, range: NSRange(location: 0, length: literal.length))
            guard !matches.isEmpty else { continue }
            let quote = text.hasPrefix("{") ? "" : String(text.prefix(1))
            output += source.substring(with: NSRange(location: start, length: token.range.location - start))
            if !quote.isEmpty { output += "(" }
            var cursor = 0
            for match in matches {
                output += literal.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                let ref = "__legadoFields[\(fields.count)]"
                fields.append(try read(literal.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)))
                if quote == "`" { output += "${\(ref)}" }
                else if quote.isEmpty { output += ref }
                else { output += "\(quote) + \(ref) + \(quote)" }
                cursor = NSMaxRange(match.range)
            }
            output += literal.substring(from: cursor)
            if !quote.isEmpty { output += ")" }
            start = NSMaxRange(token.range)
        }
        guard !fields.isEmpty else { return script }
        variables["__legadoFields"] = fields
        return output + source.substring(from: start)
    }

    /// 只读取规则区中的 JSON5 数据；引号内的 } 和逗号不得截断对象，也不执行对象源码。
    private static let put = try! NSRegularExpression(
        pattern: #"@put:\s*(\{(?:[^{}'\"]|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*')*\})"#, options: [.caseInsensitive])

    static func extractPut(_ rule: String) throws -> (fields: [String: String], remaining: String)? {
        guard let hit = put.firstMatch(in: rule, range: NSRange(rule.startIndex..., in: rule)),
              let range = Range(hit.range, in: rule), let body = Range(hit.range(at: 1), in: rule) else { return nil }
        let before = String(rule[..<range.lowerBound]).lowercased()
        guard !before.contains("@js:"), !before.contains("<js>") else { return nil }
        guard let fields = try JSONSerialization.jsonObject(with: Data(rule[body].utf8), options: .json5Allowed) as? [String: String]
        else { throw BookSourceError.parseError }
        return (fields, rule.replacingCharacters(in: range, with: "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func get(_ rule: String) -> String? {
        guard rule.hasPrefix("@get:") else { return nil }
        let (main, clean) = RegexCleaner.extractCleanRules(from: rule)
        var key = String(main.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        if key.hasPrefix("{"), key.hasSuffix("}") { key = String(key.dropFirst().dropLast()) }
        return RegexCleaner.clean(content: JavaScriptEngine.shared.getVariable(key), with: clean)
    }

    static func splitClean(_ text: String) -> [String] {
        let templates = (try? parts(text)) ?? []
        var result: [String] = []
        var start = text.startIndex
        var index = start
        while index < text.endIndex {
            if let part = templates.first(where: { $0.range.lowerBound == index }) {
                index = part.range.upperBound
                continue
            }
            if text[index...].hasPrefix("##") {
                result.append(String(text[start..<index]))
                index = text.index(index, offsetBy: 2)
                start = index
            } else { index = text.index(after: index) }
        }
        result.append(String(text[start...]))
        return result
    }
}
