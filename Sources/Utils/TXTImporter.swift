import Foundation

enum TXTImporter {
    static func parseChapters(content: String, bookUrl: String) -> [BookChapter] {
        var chapters: [BookChapter] = []

        // 简单的正则匹配章节
        // 匹配 "第x章" 或 "第x节" 等
        let pattern = "(?m)^\\s*第[0-9一二三四五六七八九十百千]+[章回节卷集部篇].*$"

        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [])
            let nsString = content as NSString
            let results = regex.matches(in: content, options: [], range: NSRange(location: 0, length: nsString.length))

            if results.isEmpty {
                // 如果没有匹配到章节，则作为一整章
                var chapter = BookChapter(url: "\(bookUrl)_0", title: "全文", bookUrl: bookUrl, index: 0)
                chapter.start = 0
                chapter.end = Int64(content.utf8.count)
                chapters.append(chapter)
                print("未识别到章节标题，作为单章处理")
            } else {
                print("识别到 \(results.count) 个章节标题")
                var titles = results.map { match in
                    (title: nsString.substring(with: match.range).trimmingCharacters(in: .whitespacesAndNewlines),
                     start: match.range.location)
                }
                if let first = titles.first, first.start > 0,
                   !nsString.substring(to: first.start).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    titles.insert((title: "前言", start: 0), at: 0)
                }
                for (index, item) in titles.enumerated() {
                    let end = index + 1 < titles.count ? titles[index + 1].start : nsString.length
                    var chapter = BookChapter(url: "\(bookUrl)_\(index)", title: item.title, bookUrl: bookUrl, index: index)
                    chapter.start = Int64(utf8Offset(forUTF16Offset: item.start, in: content))
                    chapter.end = Int64(utf8Offset(forUTF16Offset: end, in: content))
                    chapters.append(chapter)
                }
            }
        } catch {
            print("正则解析失败: \(error)")
            // 降级为单章
            var chapter = BookChapter(url: "\(bookUrl)_0", title: "全文", bookUrl: bookUrl, index: 0)
            chapter.start = 0
            chapter.end = Int64(content.utf8.count)
            chapters.append(chapter)
        }

        return chapters
    }

    private static func utf8Offset(forUTF16Offset offset: Int, in content: String) -> Int {
        guard offset > 0 else { return 0 }
        let stringIndex = String.Index(utf16Offset: offset, in: content)
        return content[..<stringIndex].utf8.count
    }
}
