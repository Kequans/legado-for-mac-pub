import Foundation

/// 与 Mac 万分比并存。SwiftUI 只上报滚动比例，文本位置是估算值，不是排版行坐标。
enum ReadingAnchor {
    private static let offsetPrefix = "utf16-v1:"
    private static let quotePrefix = "quote-v1:"

    static func android(offset: Int) -> String? {
        offset > 0 ? offsetPrefix + String(offset) : nil
    }

    static func capture(in text: String, position: Int) -> String? {
        guard (1..<10000).contains(position) else { return nil }
        let offset = Int(Double(text.utf16.count) * Double(position) / 10000)
        let start = String.Index(utf16Offset: offset, in: text)
        // 避免切开 emoji、组合字符，也不在章尾保存过短的片段。
        guard start.samePosition(in: text) != nil else { return nil }
        let quote = String(text[start...].prefix(24))
        guard quote.count == 24, quote.utf8.count <= 256 else { return nil }
        return quotePrefix + quote
    }

    static func resolve(_ anchor: String?, in text: String, fallback: Int) -> Int {
        guard let anchor, !text.isEmpty else { return fallback }
        let offset: Int
        if anchor.hasPrefix(offsetPrefix), let value = Int(anchor.dropFirst(offsetPrefix.count)), value >= 0 {
            offset = min(value, text.utf16.count)
        } else if anchor.hasPrefix(quotePrefix) {
            let quote = String(anchor.dropFirst(quotePrefix.count))
            guard quote.utf8.count <= 256, quote.count == 24,
                  let hit = text.range(of: quote), hit == text.range(of: quote, options: .backwards) else { return fallback }
            offset = hit.lowerBound.utf16Offset(in: text)
            // 正文未变化时不因 UTF-16 取整而逐次向前漂移。
            if offset == Int(Double(text.utf16.count) * Double(fallback) / 10000) { return fallback }
        } else {
            return fallback
        }
        return Int((Double(offset) * 10000 / Double(text.utf16.count)).rounded())
    }
}
