import Foundation

/// 规则解析器 - 支持CSS、XPath、JSON、JS混合规则
class RuleAnalyzer {
    enum RuleMode {
        case `default`  // CSS选择器
        case xpath      // XPath
        case json       // JSONPath
        case js         // JavaScript
        case regex      // 正则表达式
    }
    
    struct RuleSegment {
        let content: String
        let mode: RuleMode
    }
    
    private static let jsPattern = try! NSRegularExpression(
        pattern: #"<js>([\s\S]*?)<\/js>|@js:([\s\S]*)"#, options: [.caseInsensitive])

    static func hasScript(_ rule: String) -> Bool {
        guard rule.contains("<") || rule.contains("@") else { return false }
        return jsPattern.firstMatch(in: rule, range: NSRange(rule.startIndex..., in: rule)) != nil
    }

    /// 将规则字符串拆分为多个片段
    static func splitRule(_ ruleStr: String) -> [RuleSegment] {
        var segments: [RuleSegment] = []
        let nsString = ruleStr as NSString
        let matches = jsPattern.matches(in: ruleStr, options: [], range: NSRange(location: 0, length: nsString.length))
        
        var lastEnd = 0
        
        for match in matches {
            // 添加JS之前的部分（如果有）
            if match.range.location > lastEnd {
                let range = NSRange(location: lastEnd, length: match.range.location - lastEnd)
                let beforeJS = nsString.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
                if !beforeJS.isEmpty {
                    segments.append(RuleSegment(content: beforeJS, mode: inferMode(beforeJS)))
                }
            }
            
            // 添加JS部分
            // group(1) = <js>内容</js>中的内容
            // group(2) = @js:后的内容
            var jsContent = ""
            if match.range(at: 1).location != NSNotFound {
                jsContent = nsString.substring(with: match.range(at: 1))
            } else if match.range(at: 2).location != NSNotFound {
                jsContent = nsString.substring(with: match.range(at: 2))
            }
            
            segments.append(RuleSegment(content: jsContent.trimmingCharacters(in: .whitespacesAndNewlines), mode: .js))
            
            lastEnd = match.range.location + match.range.length
        }
        
        // 添加最后剩余的部分
        if lastEnd < nsString.length {
            let remaining = nsString.substring(from: lastEnd).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remaining.isEmpty {
                segments.append(RuleSegment(content: remaining, mode: inferMode(remaining)))
            }
        }
        
        // 如果没有匹配到任何JS，返回整个规则
        if segments.isEmpty {
            segments.append(RuleSegment(content: ruleStr, mode: inferMode(ruleStr)))
        }
        
        return segments
    }
    
    /// 推断规则模式
    private static func inferMode(_ rule: String) -> RuleMode {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // XPath: 以 / 开头或者有 @XPath: 前缀
        if trimmed.hasPrefix("/") || trimmed.lowercased().hasPrefix("@xpath:") {
            return .xpath
        }
        
        // JSON: 以 $. 或 $[ 开头或者有 @Json: 前缀
        if trimmed.hasPrefix("$.") || trimmed.hasPrefix("$[") || trimmed.lowercased().hasPrefix("@json:") {
            return .json
        }
        
        // Regex: 以 : 开头（AllInOne模式）
        if trimmed.hasPrefix(":") {
            return .regex
        }
        
        // 默认为CSS选择器
        return .default
    }
}
