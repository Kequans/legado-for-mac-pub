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

    // 仅识别字段路径；不把 JS 自身的嵌套花括号、注释或其他模板当作可执行规则。
    private static let fieldPath = #"\$(?:\.{1,2}[\w$-]+|\[\d+\])+"#
    private static let fieldPattern = #"\{\{\s*(\#(fieldPath)(?:\s*\|\|\s*\#(fieldPath))*)\s*\}\}"#
    private static let fieldToken = try! NSRegularExpression(pattern: fieldPattern)
    private static let scriptToken = try! NSRegularExpression(
        pattern: #"//[^\r\n]*|/\*[\s\S]*?\*/|"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|`(?:\\[\s\S]|[^`\\])*`|"# + fieldPattern)

    /// 将 JS 中的 {{$.id}} 换成绑定变量的下标，而不是响应原文。字符串内按字符串拼接，
    /// 例如 '/book/{{$.id}}' → ('/book/' + __legadoFields[0] + '')。
    static func bindJSONFields(in script: String, variables: inout [String: Any],
                               read: (String) throws -> Any) throws -> String {
        guard script.contains("{{"), script.contains("$") else { return script }
        let source = script as NSString
        var fields: [Any] = []
        var output = ""
        var start = 0
        for token in scriptToken.matches(in: script, range: NSRange(location: 0, length: source.length)) {
            let text = source.substring(with: token.range)
            guard !text.hasPrefix("/"), text.contains("{{") else { continue }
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
                fields.append(try read(literal.substring(with: match.range(at: 1))))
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
