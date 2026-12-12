import Foundation

/// Legado macOS 的可移植备份格式。
///
/// 使用 JSON 而不是直接复制 SQLite 文件，避免把 WAL 临时状态带到另一台 Mac，
/// 也让用户可以在需要时检查或迁移备份内容。
struct LegadoBackup: Codable {
    static let currentVersion = 1

    let version: Int
    let createdAt: Date
    var books: [Book]
    var bookSources: [BookSource]
    var chapters: [BookChapter]
    var chapterContents: [ChapterContent]
    var bookmarks: [Bookmark]
    var readRecords: [ReadRecord]
    var replaceRules: [ReplaceRule]
    var rssSources: [RSSSource]
    var articles: [Article]
    var localChapterFiles: [String: String]
}

enum BackupError: Error, LocalizedError {
    case invalidBackup
    case unsupportedVersion(Int)
    case inconsistent(String)

    var errorDescription: String? {
        switch self {
        case .invalidBackup:
            return "备份文件格式无效"
        case .inconsistent(let reason):
            return "备份数据不完整：\(reason)"
        case .unsupportedVersion(let version):
            return "不支持的备份版本: \(version)"
        }
    }
}

final class BackupService {
    static let shared = BackupService()

    private let bookDAO = BookDAO()
    private let bookSourceDAO = BookSourceDAO()
    private let chapterDAO = BookChapterDAO()
    private let contentDAO = ChapterContentDAO()
    private let readingDataDAO = ReadingDataDAO()
    private let rssDAO = RSSSourceDAO()

    private init() {}

    func makeBackup() throws -> LegadoBackup {
        let books = try bookDAO.getAll()
        let localBookURLs = Set(books.filter { $0.isLocal }.map(\.bookUrl))
        let chapters = try chapterDAO.getAll()
        var localFiles: [String: String] = [:]
        for chapter in chapters where localBookURLs.contains(chapter.bookUrl) {
            guard let content = FileUtils.readLocalChapterContent(bookUrl: chapter.bookUrl, chapter: chapter) else {
                throw BackupError.inconsistent("无法读取本地章节：\(chapter.title)")
            }
            localFiles[localChapterKey(bookUrl: chapter.bookUrl, index: chapter.index)] = content
        }

        return LegadoBackup(
            version: LegadoBackup.currentVersion,
            createdAt: Date(),
            books: books,
            bookSources: try bookSourceDAO.getAll(),
            chapters: chapters,
            chapterContents: try contentDAO.getAll(),
            bookmarks: try readingDataDAO.getBookmarks(),
            readRecords: try readingDataDAO.getReadRecords(limit: Int.max),
            replaceRules: try readingDataDAO.getReplaceRules(),
            rssSources: try rssDAO.getAllSources(),
            articles: try rssDAO.getAllArticlesForBackup(),
            localChapterFiles: localFiles
        )
    }

    func export(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let backup = try makeBackup()
        try validate(backup)
        let data = try encoder.encode(backup)
        try data.write(to: url, options: .atomic)
    }

    func decodeBackup(from url: URL) throws -> LegadoBackup {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let backup = try? decoder.decode(LegadoBackup.self, from: data) else {
            throw BackupError.invalidBackup
        }
        guard backup.version == LegadoBackup.currentVersion else {
            throw BackupError.unsupportedVersion(backup.version)
        }
        try validate(backup)
        return backup
    }

    private func validate(_ backup: LegadoBackup) throws {
        func identifiers(_ keys: [String], _ name: String) throws -> Set<String> {
            let values = Set(keys)
            guard values.count == keys.count,
                  !values.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw BackupError.inconsistent("\(name)标识为空或重复")
            }
            return values
        }
        let books = try identifiers(backup.books.map(\.bookUrl), "书籍")
        let feeds = try identifiers(backup.rssSources.map(\.sourceUrl), "订阅源")
        _ = try identifiers(backup.bookSources.map(\.bookSourceUrl), "书源")
        _ = try identifiers(backup.articles.map(\.link), "文章")
        guard backup.articles.allSatisfy({ feeds.contains($0.sourceUrl) }),
              backup.bookmarks.allSatisfy({ books.contains($0.bookUrl) && $0.chapterIndex >= 0 }),
              Set(backup.bookmarks.map(\.id)).count == backup.bookmarks.count,
              Set(backup.replaceRules.map(\.id)).count == backup.replaceRules.count,
              Set(backup.readRecords.map(\.id)).count == backup.readRecords.count else {
            throw BackupError.inconsistent("文章、书签、规则或阅读记录关联异常")
        }
        let local = Set(backup.books.filter(\.isLocal).map(\.bookUrl))
        var urls = [String: Set<String>]()
        var files = Set<String>()
        for chapter in backup.chapters {
            guard books.contains(chapter.bookUrl), !chapter.url.isEmpty, chapter.index >= 0,
                  urls[chapter.bookUrl, default: []].insert(chapter.url).inserted else {
                throw BackupError.inconsistent("章节重复或所属书籍不存在")
            }
            if local.contains(chapter.bookUrl) {
                guard files.insert(localChapterKey(bookUrl: chapter.bookUrl, index: chapter.index)).inserted else {
                    throw BackupError.inconsistent("本地章节序号重复")
                }
            }
        }
        guard files == Set(backup.localChapterFiles.keys) else {
            throw BackupError.inconsistent("本地章节文件与目录不匹配")
        }
        var caches = [String: Set<String>]()
        for cache in backup.chapterContents {
            guard urls[cache.bookUrl]?.contains(cache.chapterUrl) == true,
                  caches[cache.bookUrl, default: []].insert(cache.chapterUrl).inserted else {
                throw BackupError.inconsistent("章节缓存重复或找不到对应章节")
            }
        }
    }

    func restore(from url: URL) throws {
        let backup = try decodeBackup(from: url)
        let manager = DatabaseManager.shared
        guard let root = manager.dataDirectoryURL else { throw DatabaseError.notInitialized }
        let previous = try manager.booksDirectory()
        let generation = UUID()
        let folder = root.appendingPathComponent("Books", isDirectory: true)
            .appendingPathComponent(generation.uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var committed = false
        defer { if !committed { try? fm.removeItem(at: folder) } }

        // 文件名只从已校验的章节生成，不把备份 key 当成路径。未提交的目录不可见。
        for chapter in backup.chapters {
            let key = localChapterKey(bookUrl: chapter.bookUrl, index: chapter.index)
            guard let text = backup.localChapterFiles[key] else { continue }
            let directory = folder.appendingPathComponent(chapter.bookUrl.md5, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try text.write(to: directory.appendingPathComponent("\(chapter.index).txt"), atomically: true, encoding: .utf8)
        }
        let snapshot = root.appendingPathComponent("BeforeRestore.json")
        let undo = snapshot.resolvingSymlinksInPath() == url.resolvingSymlinksInPath()
        try export(to: undo ? root.appendingPathComponent("BeforeUndo.json") : snapshot)
        try manager.replaceUserData(generation: generation) { db in
            for source in backup.bookSources { try bookSourceDAO.save(source, in: db) }
            for book in backup.books { try bookDAO.save(book, in: db) }
            for chapter in backup.chapters { try chapterDAO.save(chapter, in: db) }
            for cache in backup.chapterContents { try contentDAO.save(cache, in: db) }
            for bookmark in backup.bookmarks { try readingDataDAO.saveBookmark(bookmark, in: db) }
            for record in backup.readRecords { try readingDataDAO.saveReadRecord(record, in: db) }
            for rule in backup.replaceRules { try readingDataDAO.saveReplaceRule(rule, in: db) }
            for source in backup.rssSources { try rssDAO.save(source, in: db) }
            for article in backup.articles { try rssDAO.save(article, in: db) }
        }
        committed = true
        // 仅回收以前由恢复流程创建的代目录，不能删除包含新目录的旧版 Books 根目录。
        if UUID(uuidString: previous.lastPathComponent) != nil { try? fm.removeItem(at: previous) }
    }

    private func localChapterKey(bookUrl: String, index: Int) -> String {
        "\(bookUrl)\u{1F}\(index)"
    }
}
