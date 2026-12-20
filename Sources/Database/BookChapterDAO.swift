import Foundation
import GRDB

/// 章节数据访问对象
class BookChapterDAO {
    private var db: DatabaseQueue? { DatabaseManager.shared.getDatabase() }
    
    // 保存章节
    func save(_ chapter: BookChapter) throws {
        try saveAll([chapter])
    }

    func saveAll(_ chapters: [BookChapter]) throws {
        guard let db else { throw DatabaseError.notInitialized }
        try db.write { db in
            for chapter in chapters { try save(chapter, in: db) }
        }
    }

    func save(_ chapter: BookChapter, in db: Database) throws {
        try db.execute(sql: """
            INSERT OR REPLACE INTO book_chapters (
                url, title, bookUrl, "index", isVip, isPay,
                resourceUrl, tag, start, end, variable,
                startFragmentId, endFragmentId
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [
            chapter.url, chapter.title, chapter.bookUrl, chapter.index,
            chapter.isVip, chapter.isPay, chapter.resourceUrl, chapter.tag,
            chapter.start, chapter.end, chapter.variable,
            chapter.startFragmentId, chapter.endFragmentId
        ])
    }
    
    /// 仅用于完整的在线目录。缺页、乱序、跨书或明显截断时保留旧目录。
    func replaceDirectory(bookUrl: String, chapters: [BookChapter]) throws -> Book {
        try replaceDirectory(bookUrl: bookUrl, chapters: chapters, switching: nil)
    }

    /// 新书、目录、进度与已验证正文只提交一次，原书和原书签保持独立。
    func commitSourceSwitch(book: Book, chapters: [BookChapter], content: String) throws -> Book {
        guard chapters.indices.contains(book.durChapterIndex),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DatabaseError.invalidData }
        return try replaceDirectory(bookUrl: book.bookUrl, chapters: chapters, switching: (book, content))
    }

    private func replaceDirectory(bookUrl: String, chapters: [BookChapter],
                                  switching: (book: Book, content: String)?) throws -> Book {
        guard let db else { throw DatabaseError.notInitialized }
        guard !chapters.isEmpty, Set(chapters.map(\.url)).count == chapters.count,
              chapters.enumerated().allSatisfy({ index, item in
                  item.bookUrl == bookUrl && item.index == index && !item.url.isEmpty
              }) else { throw DatabaseError.invalidData }
        return try db.write { db in
            let existing = try Book.fetchOne(db, sql: "SELECT * FROM books WHERE bookUrl = ?", arguments: [bookUrl])
            guard var book = existing ?? switching?.book else { throw DatabaseError.invalidData }
            if let incoming = switching?.book {
                guard !book.isLocal, book.origin == incoming.origin, book.name == incoming.name else {
                    throw DatabaseError.invalidData
                }
                book.tocUrl = incoming.tocUrl
                book.variable = incoming.variable
                book.durChapterPos = incoming.durChapterPos
                book.durChapterTime = incoming.durChapterTime
                book.readingAnchor = incoming.readingAnchor
            }
            let old = try BookChapter.fetchAll(db, sql: """
                SELECT * FROM book_chapters WHERE bookUrl = ? ORDER BY "index"
                """, arguments: [bookUrl])
            let oldByIndex = Dictionary(grouping: old, by: \.index)
            guard chapters.count >= oldByIndex.count else { throw DatabaseError.shortDirectory }
            let byURL = Dictionary(uniqueKeysWithValues: chapters.map { ($0.url, $0.index) })
            let byTitle = Dictionary(grouping: chapters, by: \.title)
            func remap(_ index: Int, _ title: String?) -> Int? {
                let candidates = oldByIndex[index] ?? []
                let prior = candidates.count == 1 ? candidates.first : candidates.first { $0.title == title }
                if let prior, let match = byURL[prior.url] { return match }
                if let title, let matches = byTitle[title], matches.count == 1 { return matches.first?.index }
                return nil
            }
            let target: Int
            if let switching {
                target = switching.book.durChapterIndex
            } else if let index = remap(book.durChapterIndex, book.durChapterTitle) {
                target = index
            } else if old.isEmpty, let match = ChapterMatcher.find(title: book.durChapterTitle,
                index: book.durChapterIndex, count: book.totalChapterNum, in: chapters) {
                target = match.index
            } else {
                target = min(max(0, book.durChapterIndex), chapters.count - 1)
            }
            book.durChapterIndex = target
            book.durChapterTitle = chapters[target].title
            book.totalChapterNum = chapters.count
            book.latestChapterTitle = chapters.last?.title
            book.lastCheckTime = Int64(Date().timeIntervalSince1970)
            if switching != nil { try BookDAO().save(book, in: db) }
            let marks = try Row.fetchAll(db, sql: "SELECT id, chapterIndex, chapterName FROM bookmarks WHERE bookUrl = ?", arguments: [bookUrl])
            for mark in marks {
                let id: String = mark["id"]
                if let index = remap(mark["chapterIndex"], mark["chapterName"]) {
                    try db.execute(sql: "UPDATE bookmarks SET chapterIndex = ?, chapterName = ? WHERE id = ?",
                                   arguments: [index, chapters[index].title, id])
                }
            }
            try db.execute(sql: "DELETE FROM book_chapters WHERE bookUrl = ?", arguments: [bookUrl])
            for chapter in chapters { try save(chapter, in: db) }
            try db.execute(sql: """
                DELETE FROM chapter_contents WHERE bookUrl = ? AND NOT EXISTS (
                    SELECT 1 FROM book_chapters WHERE bookUrl = ? AND url = chapter_contents.chapterUrl
                )
                """, arguments: [bookUrl, bookUrl])
            if let switching {
                let cache = ChapterContent(chapterUrl: chapters[target].url, bookUrl: bookUrl, content: switching.content)
                try ChapterContentDAO().save(cache, in: db)
                return book
            }
            try db.execute(sql: """
                UPDATE books SET totalChapterNum = ?, latestChapterTitle = ?, lastCheckTime = ?,
                    durChapterIndex = ?, durChapterTitle = ? WHERE bookUrl = ?
                """, arguments: [chapters.count, book.latestChapterTitle, book.lastCheckTime,
                                  target, book.durChapterTitle, bookUrl])
            return book
        }
    }

    // 获取书籍的所有章节
    func getChapters(bookUrl: String) throws -> [BookChapter] {
        guard let db = db else { return [] }
        return try db.read { db in
            try BookChapter.fetchAll(db, sql: """
                SELECT * FROM book_chapters 
                WHERE bookUrl = ? 
                ORDER BY "index"
            """, arguments: [bookUrl])
        }
    }

    /// 获取数据库中的全部章节，用于备份和数据迁移。
    func getAll() throws -> [BookChapter] {
        guard let db else { return [] }
        return try db.read { db in
            try BookChapter.fetchAll(db, sql: "SELECT * FROM book_chapters ORDER BY bookUrl, \"index\"")
        }
    }
    
    // 获取指定章节
    func get(bookUrl: String, url: String) throws -> BookChapter? {
        guard let db = db else { return nil }
        return try db.read { db in
            try BookChapter.fetchOne(db, sql: "SELECT * FROM book_chapters WHERE bookUrl = ? AND url = ?", arguments: [bookUrl, url])
        }
    }
    
    // 删除书籍的所有章节
    func deleteChapters(bookUrl: String) throws {
        try db?.write { db in
            try db.execute(sql: "DELETE FROM book_chapters WHERE bookUrl = ?", arguments: [bookUrl])
        }
    }
    
    // 获取章节数量
    func getChapterCount(bookUrl: String) throws -> Int {
        guard let db = db else { return 0 }
        return try db.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM book_chapters WHERE bookUrl = ?", arguments: [bookUrl]) ?? 0
        }
    }
}

// MARK: - BookChapter GRDB 扩展
extension BookChapter: FetchableRecord, PersistableRecord {
    init(row: Row) {
        self.url = row["url"]
        self.title = row["title"]
        self.bookUrl = row["bookUrl"]
        self.index = row["index"]
        self.isVip = row["isVip"]
        self.isPay = row["isPay"]
        self.resourceUrl = row["resourceUrl"]
        self.tag = row["tag"]
        self.start = row["start"]
        self.end = row["end"]
        self.variable = row["variable"]
        self.startFragmentId = row["startFragmentId"]
        self.endFragmentId = row["endFragmentId"]
    }
    
    func encode(to container: inout PersistenceContainer) {
        container["url"] = url
        container["title"] = title
        container["bookUrl"] = bookUrl
        container["index"] = index
        container["isVip"] = isVip
        container["isPay"] = isPay
        container["resourceUrl"] = resourceUrl
        container["tag"] = tag
        container["start"] = start
        container["end"] = end
        container["variable"] = variable
        container["startFragmentId"] = startFragmentId
        container["endFragmentId"] = endFragmentId
    }
}
