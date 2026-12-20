import Foundation

/// 不跨站比较 URL。先找全名，再按附近章号和副标题匹配；重复标题用相对进度消歧。
enum ChapterMatcher {
    struct Match {
        let index: Int
        let matched: Bool
    }

    static func find(title: String?, index: Int, count: Int, in chapters: [BookChapter]) -> Match? {
        guard !chapters.isEmpty else { return nil }
        let fallback = Match(index: min(max(0, index), chapters.count - 1), matched: false)
        guard let title else { return fallback }
        let old = Title(title)
        guard !old.full.isEmpty else { return fallback }
        let ratio = count > 1 ? min(1, Double(max(0, index)) / Double(count - 1)) : 0
        let expected = count > 1 ? Int((ratio * Double(chapters.count - 1)).rounded()) : fallback.index
        let window = (min(expected, fallback.index) - 10)...(max(expected, fallback.index) + 10)
        var best: (rank: Int, distance: Int, index: Int)?
        for (i, chapter) in chapters.enumerated() {
            let candidate = Title(chapter.title)
            let distance = abs(i - expected)
            let sameNumber = old.number != nil && old.number == candidate.number
            let sameName = !old.name.isEmpty && old.name == candidate.name
            let rank: Int
            if old.full == candidate.full || (sameNumber && sameName) { rank = 4 }
            else if !window.contains(i) { continue }
            else if sameName && old.name.count >= 2 { rank = 3 }
            else if sameNumber { rank = 2 }
            else { continue }
            if let best, best.rank > rank || (best.rank == rank && best.distance <= distance) { continue }
            best = (rank, distance, i)
        }
        return best.map { Match(index: $0.index, matched: true) } ?? fallback
    }

    private struct Title {
        static let prefix = try! NSRegularExpression(pattern: #"^(?:正文\s*)?第?\s*([0-9０-９零〇一二两三四五六七八九十百千万]+)\s*[章节回话]"#)
        let full: String
        let name: String
        let number: Int?

        init(_ title: String) {
            let value = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            func clean(_ value: String) -> String { value.filter { !$0.isWhitespace && !$0.isPunctuation } }
            full = clean(value)
            if let hit = Self.prefix.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
               let digits = Range(hit.range(at: 1), in: value), let span = Range(hit.range, in: value) {
                number = Self.parse(value[digits])
                name = clean(String(value[span.upperBound...]))
            } else {
                name = full
                number = nil
            }
        }

        static func parse(_ value: Substring) -> Int? {
            guard value.count <= 12 else { return nil }
            let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000, "万": 10000]
            var total = 0, section = 0, digit = 0
            for c in value {
                if let unit = units[c] {
                    if unit == 10000 {
                        total += max(1, section + digit) * unit
                        section = 0
                    } else {
                        section += max(1, digit) * unit
                    }
                    digit = 0
                } else if let n = c == "两" ? 2 : c.wholeNumberValue {
                    digit = digit * 10 + n
                } else { return nil }
            }
            return total + section + digit
        }
    }
}
