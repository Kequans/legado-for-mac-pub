import Foundation

/// 规则连接符号处理器
class RuleConnector {
    /// 连接符号类型
    enum ConnectorType {
        case and    // && - 合并所有取到的值
        case or     // || - 以第一个取到值的为准
        case mod    // %% - 依次取数（轮流从多个列表中取值）
    }

    /// 检测规则中的连接符号
    static func detectConnector(in rule: String) -> ConnectorType? {
        if rule.contains("&&") {
            return .and
        } else if rule.contains("||") {
            return .or
        } else if rule.contains("%%") {
            return .mod
        }
        return nil
    }

    /// 分割规则（按连接符号）
    static func splitRule(_ rule: String, by connector: ConnectorType) -> [String] {
        let separator: String
        switch connector {
        case .and:
            separator = "&&"
        case .or:
            separator = "||"
        case .mod:
            separator = "%%"
        }

        return rule.components(separatedBy: separator).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// 合并结果（根据连接符号类型）
    static func mergeResults(_ results: [[Any]], connector: ConnectorType) -> [Any] {
        switch connector {
        case .and:
            // && - 合并所有取到的值
            return mergeAnd(results)
        case .or:
            // || - 以第一个取到值的为准
            return mergeOr(results)
        case .mod:
            // %% - 依次取数（轮流从多个列表中取值）
            return mergeMod(results)
        }
    }

    /// && 合并：合并所有取到的值
    private static func mergeAnd(_ results: [[Any]]) -> [Any] {
        var merged: [Any] = []

        for result in results {
            merged.append(contentsOf: result)
        }

        return merged
    }

    /// || 合并：以第一个取到值的为准
    private static func mergeOr(_ results: [[Any]]) -> [Any] {
        for result in results {
            if !result.isEmpty {
                return result
            }
        }
        return []
    }

    /// %% 合并：依次取数（轮流从多个列表中取值）
    private static func mergeMod(_ results: [[Any]]) -> [Any] {
        var merged: [Any] = []
        var maxLength = 0

        // 找出最长的列表
        for result in results {
            maxLength = max(maxLength, result.count)
        }

        // 轮流取值
        for i in 0..<maxLength {
            for result in results {
                if i < result.count {
                    merged.append(result[i])
                }
            }
        }

        return merged
    }
}

/// 正则AllInOne规则处理器
class RegexAllInOneParser {
    /// 检测是否是AllInOne规则（以:开头）
    static func isAllInOneRule(_ rule: String) -> Bool {
        return rule.hasPrefix(":")
    }

    /// 解析AllInOne规则
    /// - Parameters:
    ///   - rule: 规则字符串（如 `:href="(/chapter/[^"]*)">([^<]*)</a>`）
    ///   - content: 要解析的内容
    /// - Returns: 解析结果数组，每个元素是一个字典，包含捕获组
    static func parse(rule: String, content: String) throws -> [[String: String]] {
        // 移除开头的 :
        let pattern = String(rule.dropFirst())

        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            throw RegexError.invalidPattern(pattern)
        }

        let nsContent = content as NSString
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: nsContent.length))

        var results: [[String: String]] = []

        for match in matches {
            var dict: [String: String] = [:]

            // 捕获组从1开始（0是整个匹配）
            for i in 1..<match.numberOfRanges {
                let range = match.range(at: i)
                if range.location != NSNotFound {
                    let value = nsContent.substring(with: range)
                    dict["$\(i)"] = value
                }
            }

            if !dict.isEmpty {
                results.append(dict)
            }
        }

        return results
    }

    /// 从AllInOne结果中提取指定字段
    /// - Parameters:
    ///   - results: AllInOne解析结果
    ///   - field: 字段名（如 "$1", "$2"）
    /// - Returns: 提取的值数组
    static func extractField(from results: [[String: String]], field: String) -> [String] {
        return results.compactMap { $0[field] }
    }
}

/// 正则净化处理器
class RegexCleaner {
    /// 检测规则中的正则净化（##pattern##replacement）
    static func hasCleanRule(in rule: String) -> Bool {
        return rule.contains("##")
    }

    struct CleanRule {
        let pattern: String
        let replacement: String
        let firstOnly: Bool
    }

    static func extractCleanRules(from rule: String) -> (mainRule: String, cleanRules: [CleanRule]) {
        guard hasCleanRule(in: rule) else { return (rule, []) }
        let parts = RuleTemplate.splitClean(rule)
        // Android 的“字段##正则##替换###”只返回第一个匹配的替换值，不保留前后文本。
        if parts.count == 4, parts[3] == "#" {
            return (parts[0], [CleanRule(pattern: parts[1], replacement: parts[2], firstOnly: true)])
        }
        let rules = stride(from: 1, to: parts.count, by: 2).map { index in
            CleanRule(pattern: parts[index], replacement: index + 1 < parts.count ? parts[index + 1] : "", firstOnly: false)
        }
        return (parts[0], rules)
    }

    static func clean(content: String, with cleanRules: [CleanRule]) -> String {
        var result = content
        for rule in cleanRules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.dotMatchesLineSeparators]) else {
                continue
            }
            let range = NSRange(location: 0, length: result.utf16.count)
            if rule.firstOnly {
                guard let match = regex.firstMatch(in: result, range: range) else { return "" }
                result = regex.replacementString(for: match, in: result, offset: 0, template: rule.replacement)
            } else {
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.replacement)
            }
        }
        return result
    }
}

/// 正则OnlyOne处理器（只获取第一个匹配）
class RegexOnlyOneParser {
    /// 检测是否是OnlyOne规则（以##开头，以###结尾）
    static func isOnlyOneRule(_ rule: String) -> Bool {
        return rule.hasPrefix("##") && rule.hasSuffix("###")
    }

    /// 解析OnlyOne规则
    /// - Parameters:
    ///   - rule: 规则字符串（如 `##正则表达式##替换内容###`）
    ///   - content: 要解析的内容
    /// - Returns: 第一个匹配结果
    static func parse(rule: String, content: String) throws -> String? {
        // 移除开头的 ## 和结尾的 ###
        var cleanRule = rule
        if cleanRule.hasPrefix("##") {
            cleanRule = String(cleanRule.dropFirst(2))
        }
        if cleanRule.hasSuffix("###") {
            cleanRule = String(cleanRule.dropLast(3))
        }

        // 分割pattern和replacement
        let parts = cleanRule.components(separatedBy: "##")
        guard parts.count >= 1 else {
            return nil
        }

        let pattern = parts[0]
        let replacement = parts.count > 1 ? parts[1] : "$0"

        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            throw RegexError.invalidPattern(pattern)
        }

        let nsContent = content as NSString
        guard let match = regex.firstMatch(in: content, range: NSRange(location: 0, length: nsContent.length)) else {
            return nil
        }

        return regex.replacementString(for: match, in: content, offset: 0, template: replacement)
    }
}

/// 正则错误类型
enum RegexError: Error, LocalizedError {
    case invalidPattern(String)
    case noMatch

    var errorDescription: String? {
        switch self {
        case .invalidPattern(let pattern):
            return "无效的正则表达式: \(pattern)"
        case .noMatch:
            return "没有匹配结果"
        }
    }
}
