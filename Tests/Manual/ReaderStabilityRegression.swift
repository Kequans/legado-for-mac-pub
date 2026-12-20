import Foundation
import GRDB

private func mustFail(_ operation: () throws -> Void) {
    do {
        try operation()
        preconditionFailure("应拒绝无效数据或回滚失败的写入")
    } catch { }
}

/// 用真实旧表启动，避免只验证新装路径。所有数据库和本地文件均位于随机临时目录。
private func createLegacyDatabase(at root: URL) throws {
    let queue = try DatabaseQueue(path: root.appendingPathComponent("legado.db").path)
    try queue.write { db in
        try db.execute(sql: """
            CREATE TABLE books (bookUrl TEXT PRIMARY KEY, name TEXT, author TEXT, origin TEXT, tocUrl TEXT,
                originName TEXT, type INTEGER, "group" INTEGER, latestChapterTime INTEGER, lastCheckTime INTEGER,
                lastCheckCount INTEGER, totalChapterNum INTEGER, durChapterIndex INTEGER, durChapterPos INTEGER,
                durChapterTime INTEGER, canUpdate INTEGER, "order" INTEGER, originOrder INTEGER, kind TEXT,
                customTag TEXT, coverUrl TEXT, customCoverUrl TEXT, localCoverPath TEXT, intro TEXT, customIntro TEXT,
                latestChapterTitle TEXT, durChapterTitle TEXT, wordCount TEXT, variable TEXT, skipDetailPage INTEGER);
            CREATE TABLE book_chapters (url TEXT PRIMARY KEY, title TEXT, bookUrl TEXT, "index" INTEGER,
                isVip INTEGER, isPay INTEGER, resourceUrl TEXT, tag TEXT, start INTEGER, end INTEGER,
                variable TEXT, startFragmentId TEXT, endFragmentId TEXT);
            CREATE TABLE chapter_contents (chapterUrl TEXT PRIMARY KEY, bookUrl TEXT, content TEXT, cachedTime INTEGER);
            INSERT INTO book_chapters (url,title,bookUrl,"index",isVip,isPay) VALUES ('shared','第一章','A',0,0,0);
            INSERT INTO chapter_contents VALUES ('shared','A','旧缓存',1234);
            """)
    }
}

@MainActor
func runReaderStabilityRegression() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ReaderTests-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try createLegacyDatabase(at: root)
    let manager = DatabaseManager.shared
    precondition(!manager.isInitialized)
    manager.initialize(in: root)
    let queue = try XCTUnwrap(manager.getDatabase())
    let books = BookDAO(), chapters = BookChapterDAO(), cache = ChapterContentDAO()
    var a = Book(bookUrl: "A", name: "甲", author: "作者")
    a.origin = "https://fixture.test/"
    var b = a
    b.bookUrl = "B"
    try books.saveAll([a, b])
    let shared = try XCTUnwrap(chapters.get(bookUrl: "A", url: "shared"))
    let other = BookChapter(url: "shared", title: "第一章", bookUrl: "B", index: 0)
    _ = try chapters.replaceDirectory(bookUrl: "B", chapters: [other])
    try cache.save(ChapterContent(chapterUrl: "shared", bookUrl: "B", content: "另一册"))
    XCTAssertEqual(try cache.get(bookUrl: "A", chapterUrl: "shared")?.content, "旧缓存")
    XCTAssertEqual(try cache.get(bookUrl: "B", chapterUrl: "shared")?.content, "另一册")
    mustFail { try cache.save(ChapterContent(chapterUrl: "shared", bookUrl: "A", content: " \n")) }
    let intro = BookChapter(url: "intro", title: "序", bookUrl: "A", index: 0)
    let oldMarker = Bookmark(bookUrl: "A", bookName: "甲", chapterIndex: 0, chapterPos: 3250,
                             chapterName: "第一章", bookText: "旧缓存", content: "旧版笔记")
    try ReadingDataDAO().saveBookmark(oldMarker)
    var moved = shared
    moved.index = 1
    let updated = try chapters.replaceDirectory(bookUrl: "A", chapters: [intro, moved])
    XCTAssertEqual(updated.durChapterIndex, 1)
    let remapped = try XCTUnwrap(ReadingDataDAO().getBookmarks(bookUrl: "A").first)
    XCTAssertEqual(remapped.chapterIndex, 1)
    XCTAssertEqual(remapped.chapterPos, 3250)
    XCTAssertEqual(remapped.content, "旧版笔记")
    mustFail { _ = try chapters.replaceDirectory(bookUrl: "A", chapters: [intro]) }
    mustFail { _ = try chapters.replaceDirectory(bookUrl: "A", chapters: []) }
    XCTAssertEqual(try chapters.getChapters(bookUrl: "A").map(\.index), [0, 1])
    XCTAssertEqual(try cache.get(bookUrl: "A", chapterUrl: "shared")?.content, "旧缓存")
    moved.url = "replacement"
    _ = try chapters.replaceDirectory(bookUrl: "A", chapters: [intro, moved])
    XCTAssertEqual(try chapters.getChapters(bookUrl: "A").map(\.url), ["intro", "replacement"])
    XCTAssertEqual(try cache.isCached(bookUrl: "A", chapterUrl: "shared"), false)
    XCTAssertEqual(try books.updateProgress(chapter: moved, position: 2300, time: 4567), true)
    XCTAssertEqual(try books.get(bookUrl: "A")?.totalChapterNum, 2)
    try books.delete(bookUrl: "A")
    XCTAssertEqual(try books.updateProgress(chapter: moved, position: 0, time: 4568), false)
    XCTAssertEqual(try books.get(bookUrl: "A"), nil)
    mustFail { try ReadingDataDAO().saveBookmark(oldMarker) }

    let text = "序言🌻\n不能遗漏\n第一章 出发\n" + String(repeating: "甲", count: 600) + String(repeating: "乙", count: 600)
    let local = Book(bookUrl: "local-test", name: "临时书", author: "测试")
    let toc = TXTImporter.parseChapters(content: text, bookUrl: local.bookUrl)
    XCTAssertEqual(toc.map(\.title), ["前言", "第一章 出发"])
    XCTAssertEqual(toc.first?.start, 0)
    XCTAssertEqual(toc.first?.end, toc.last?.start)
    try books.save(local)
    try chapters.saveAll(toc)
    precondition(FileUtils.cacheLocalBookSource(bookUrl: local.bookUrl, content: text))
    let vm = ReaderViewModel(book: local, config: ReaderConfig())
    await vm.initialize()
    XCTAssertEqual(vm.content, "序言🌻\n不能遗漏")
    await vm.nextChapter()
    vm.setActive(true)
    let id = try XCTUnwrap(vm.displayID)
    XCTAssertEqual(vm.measureScroll(id: id, offset: 0, document: 3000, viewport: 1000), 0)
    _ = vm.measureScroll(id: id, offset: 200, document: 3000, viewport: 1000)
    vm.addBookmarkFromCurrentChapter()
    _ = vm.measureScroll(id: id, offset: 1300, document: 3000, viewport: 1000)
    vm.addBookmarkFromCurrentChapter()
    XCTAssertEqual(vm.bookmarks.map(\.chapterPos), [6500, 1000])
    precondition(vm.bookmarks[0].bookText != vm.bookmarks[1].bookText && vm.bookmarks[0].content.isEmpty)
    try await Task.sleep(nanoseconds: 1_100_000_000)
    XCTAssertEqual(try books.get(bookUrl: local.bookUrl)?.durChapterPos, 6500)
    vm.setActive(false)
    vm.saveProgress()
    XCTAssertEqual(try ReadingDataDAO().getReadRecords().count, 1)
    await vm.loadChapter(at: 1, position: 1000)
    XCTAssertEqual(vm.measureScroll(id: id, offset: 0, document: 3000, viewport: 1000), nil)
    XCTAssertEqual(vm.measureScroll(id: try XCTUnwrap(vm.displayID), offset: 0, document: 3000, viewport: 1000), 0.1)
    await vm.previousChapter()
    await vm.loadChapter(at: vm.bookmarks[0].chapterIndex, position: vm.bookmarks[0].chapterPos)
    XCTAssertEqual(vm.measureScroll(id: try XCTUnwrap(vm.displayID), offset: 0, document: 3000, viewport: 1000), 0.65)
    vm.close()
    XCTAssertEqual(try books.get(bookUrl: local.bookUrl)?.durChapterPos, 6500)

    try await checkContentBoundaries(book: b)
    try checkRestore(root: root, queue: queue, local: local, toc: toc)
    try await checkContinuity(queue: queue)
    try checkSourceBatch(queue: queue)
    print("PASS: 旧库迁移、按书隔离、目录替换、进度、计时、书签、TXT、分页、刷新和恢复回滚")
}

@MainActor
private func checkContentBoundaries(book: Book) async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RuleFixtureProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let engine = BookSourceEngine(network: NetworkManager(session: session))
    let first = BookChapter(url: "https://fixture.test/content", title: "一", bookUrl: book.bookUrl, index: 0)
    let second = BookChapter(url: "https://fixture.test/mirror/content/two", title: "二", bookUrl: book.bookUrl, index: 1)
    var source = BookSource(bookSourceUrl: book.origin, bookSourceName: "fixture")
    source.ruleContent = ContentRule(content: ".article@html", nextContentUrl: "option.0@value")
    try BookSourceDAO().save(source)
    _ = try BookChapterDAO().replaceDirectory(bookUrl: book.bookUrl, chapters: [first, second])
    let vm = ReaderViewModel(book: book, config: ReaderConfig(), engine: engine, preloadCount: { 0 })
    await vm.initialize()
    XCTAssertEqual(vm.content, "正文一")
    let displayed = vm.displayID
    source.ruleContent = ContentRule(content: ".missing@html")
    try BookSourceDAO().save(source)
    await vm.refreshCurrentAndFollowingChapters()
    precondition(vm.refreshWarning != nil)
    XCTAssertEqual(vm.displayID, displayed)
    XCTAssertEqual(vm.content, "正文一")
    XCTAssertEqual(try ChapterContentDAO().get(bookUrl: book.bookUrl, chapterUrl: first.url)?.content, "正文一")
    await vm.nextChapter()
    XCTAssertEqual(vm.displayID, nil)
    vm.close()
    XCTAssertEqual(try BookDAO().get(bookUrl: book.bookUrl)?.durChapterIndex, 0)
    XCTAssertEqual(try ChapterContentDAO().isCached(bookUrl: book.bookUrl, chapterUrl: second.url), false)

    // 强制 A 请求晚于 B 返回，旧失败回调不能污染 B 或提交进度。
    var slow = first
    slow.url = "https://fixture.test/slow"
    _ = try BookChapterDAO().replaceDirectory(bookUrl: book.bookUrl, chapters: [slow, second])
    source.ruleContent = ContentRule(content: ".article@html")
    try BookSourceDAO().save(source)
    let reader = ReaderViewModel(book: book, config: ReaderConfig(), engine: engine, preloadCount: { 0 })
    let pending = Task { await reader.initialize() }
    for _ in 0..<100 where reader.currentChapter == nil { try await Task.sleep(nanoseconds: 10_000_000) }
    XCTAssertEqual(reader.currentChapter?.url, slow.url)
    await reader.nextChapter()
    XCTAssertEqual(reader.content, "正文二")
    await pending.value
    XCTAssertEqual(reader.content, "正文二")
    XCTAssertEqual(reader.refreshWarning, nil)
    reader.close()
    XCTAssertEqual(try BookDAO().get(bookUrl: book.bookUrl)?.durChapterIndex, 1)
}

private func checkRestore(root: URL, queue: DatabaseQueue, local: Book, toc: [BookChapter]) throws {
    let service = BackupService.shared
    let file = root.appendingPathComponent("restore.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let feed = RSSSource(sourceName: "feed", sourceUrl: "https://fixture.test/feed")
    let article = Article(title: "文章", link: "https://fixture.test/one", sourceUrl: feed.sourceUrl)
    var backup = try service.makeBackup()
    backup.articles = [article]
    try encoder.encode(backup).write(to: file)
    mustFail { try service.restore(from: file) }
    XCTAssertEqual(try BookDAO().getAll().count, 2)
    backup.rssSources = [feed]
    backup.books[0].name = "恢复版本"
    let key = "\(local.bookUrl)\u{1F}0"
    backup.localChapterFiles.removeValue(forKey: key)
    try encoder.encode(backup).write(to: file)
    mustFail { try service.restore(from: file) }
    backup.localChapterFiles[key] = "新前言"
    try encoder.encode(backup).write(to: file)
    let before = try DatabaseManager.shared.booksDirectory()
    // 用非空目录阻止安全快照的原子写入；必须在触碰旧表之前失败。
    let blocker = root.appendingPathComponent("BeforeRestore.json")
    try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
    try Data([1]).write(to: blocker.appendingPathComponent("block"))
    mustFail { try service.restore(from: file) }
    XCTAssertEqual(try DatabaseManager.shared.booksDirectory(), before)
    XCTAssertEqual(try BookDAO().getAll().allSatisfy { $0.name != "恢复版本" }, true)
    try FileManager.default.removeItem(at: blocker)
    try queue.write { db in
        try db.execute(sql: "CREATE TRIGGER failRestore BEFORE INSERT ON articles BEGIN SELECT RAISE(ABORT, 'rollback'); END")
    }
    mustFail { try service.restore(from: file) }
    XCTAssertEqual(try DatabaseManager.shared.booksDirectory(), before)
    XCTAssertEqual(FileUtils.readLocalChapterContent(bookUrl: local.bookUrl, chapter: toc[0]), "序言🌻\n不能遗漏")
    XCTAssertEqual(try BookDAO().getAll().allSatisfy { $0.name != "恢复版本" }, true)
    try queue.write { db in try db.execute(sql: "DROP TRIGGER failRestore") }
    try service.restore(from: file)
    XCTAssertEqual(FileUtils.readLocalChapterContent(bookUrl: local.bookUrl, chapter: toc[0]), "新前言")
    XCTAssertEqual(try RSSSourceDAO().getAllArticlesForBackup().count, 1)
    XCTAssertEqual(try service.decodeBackup(from: root.appendingPathComponent("BeforeRestore.json")).localChapterFiles[key], "序言🌻\n不能遗漏")
    try service.export(to: file)
    try service.restore(from: file)
    XCTAssertEqual(try service.makeBackup().localChapterFiles[key], "新前言")
}

private func checkSourceBatch(queue: DatabaseQueue) throws {
    let dao = BookSourceDAO()
    let original = BookSource(bookSourceUrl: "https://fixture.test/batch/0", bookSourceName: "原书源")
    try dao.save(original)
    let batch = (0..<497).map { index in
        var item = BookSource(bookSourceUrl: "https://fixture.test/batch/\(index)", bookSourceName: "测试\(index)")
        item.ruleSearch = SearchRule(bookList: "$.data", name: "title", bookUrl: "/books/{$.id}")
        return item
    }
    try queue.write { db in
        try db.execute(sql: """
            CREATE TRIGGER failBatch BEFORE INSERT ON book_sources
            WHEN NEW.bookSourceName = '测试496' BEGIN SELECT RAISE(ABORT, 'rollback'); END
            """)
    }
    mustFail { try dao.saveAll(batch) }
    XCTAssertEqual(try dao.get(bookSourceUrl: original.id), original)
    XCTAssertEqual(try dao.get(bookSourceUrl: batch[1].id), nil)
    try queue.write { try $0.execute(sql: "DROP TRIGGER failBatch") }
    try dao.saveAll(batch)
    let stored = try dao.getAll().filter { $0.id.hasPrefix("https://fixture.test/batch/") }
    precondition(stored.count == batch.count && Set(stored) == Set(batch))
    print("PASS: 497 条合成书源批量写入、读回与末条失败回滚")
}

@MainActor
private func checkContinuity(queue: DatabaseQueue) async throws {
    let sample = """
    {"books":[{"book_url":"imported", "name":"甲", "origin":"https://fixture.test/", "type":24,
      "dur_chapter_title":"第十二章 归来", "dur_chapter_pos":12000, "dur_chapter_time":"1700000000123",
      "latestChapterTime":1700000001, "lastCheckTime":1700000002222},
      {"bookUrl":"audio", "type":48}, {"bookUrl":"image", "type":320}, {"bookUrl":"download", "type":128}]}
    """
    let imported = try BookImportService.decodeBooks(from: Data(sample.utf8))
    XCTAssertEqual(imported.map(\.type), [.text, .audio, .image, .file])
    XCTAssertEqual(imported[2].isLocal, true)
    let book = imported[0]
    XCTAssertEqual(book.durChapterTime, 1700000000)
    XCTAssertEqual(book.latestChapterTime, 1700000001)
    XCTAssertEqual(book.lastCheckTime, 1700000002)
    XCTAssertEqual(book.durChapterPos, 0)
    XCTAssertEqual(book.readingAnchor, "utf16-v1:12000")
    var old = book
    old.readingAnchor = nil
    old.durChapterPos = 6312
    let oldData = try JSONEncoder().encode(old)
    XCTAssertEqual(try JSONDecoder().decode(Book.self, from: oldData), old)
    XCTAssertEqual(try BookImportService.decodeBooks(from: oldData), [old])
    XCTAssertEqual(try BookImportService.decodeBooks(from: JSONEncoder().encode(book)), [book])
    let body = String(repeating: "🌻", count: 6000) + "abcdefghijklmnopqrstuvwxyz" + String(repeating: "末", count: 11974)
    XCTAssertEqual(ReadingAnchor.resolve(book.readingAnchor, in: body, fallback: 0), 5000)
    let quote = try XCTUnwrap(ReadingAnchor.capture(in: body, position: 5000))
    XCTAssertEqual(ReadingAnchor.resolve(quote, in: String(repeating: "增", count: 6000) + body, fallback: 5000), 6000)
    XCTAssertEqual(ReadingAnchor.resolve(quote, in: body + body, fallback: 6723), 6723)
    XCTAssertEqual(ReadingAnchor.resolve("future:123", in: body, fallback: 6543), 6543)
    let books = BookDAO(), chapters = BookChapterDAO(), cache = ChapterContentDAO()
    try books.save(book)
    let titles = ["序言", "第１２章：归来", "第十三章 山河", "第12章 归来"]
    let toc = titles.enumerated().map { BookChapter(url: "part-\($0.offset)", title: $0.element, bookUrl: book.bookUrl, index: $0.offset) }
    XCTAssertEqual(ChapterMatcher.find(title: book.durChapterTitle, index: 3, count: 4, in: toc)?.index, 3)
    XCTAssertEqual(ChapterMatcher.find(title: "第13章 改名", index: 1, count: 4, in: toc)?.index, 2)
    XCTAssertEqual(ChapterMatcher.find(title: "未知", index: 42, count: 43, in: toc)?.index, 3)
    XCTAssertEqual(ChapterMatcher.find(title: "未知", index: 42, count: 43, in: toc)?.matched, false)
    let restored = try chapters.replaceDirectory(bookUrl: book.bookUrl, chapters: toc)
    XCTAssertEqual(restored.durChapterIndex, 1)
    try cache.save(ChapterContent(chapterUrl: toc[1].url, bookUrl: book.bookUrl, content: body))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RuleFixtureProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let engine = BookSourceEngine(network: NetworkManager(session: session))
    let vm = ReaderViewModel(book: restored, config: ReaderConfig(), engine: engine, preloadCount: { 0 })
    await vm.initialize()
    XCTAssertEqual(vm.measureScroll(id: try XCTUnwrap(vm.displayID), offset: 0, document: 2000, viewport: 500), 0.5)
    vm.saveProgress()
    XCTAssertEqual(try books.get(bookUrl: book.bookUrl)?.readingAnchor, quote)
    vm.addBookmarkFromCurrentChapter()
    var source = BookSource(bookSourceUrl: "https://fixture.test/alternate-source", bookSourceName: "替代")
    source.ruleBookInfo = BookInfoRule(name: "h1@text", tocUrl: "a.toc@href")
    source.ruleToc = TocRule(chapterList: "a", chapterName: "text", chapterUrl: "href")
    source.ruleContent = ContentRule(content: ".missing@html")
    try BookSourceDAO().save(source)
    let result = SearchBook(name: "甲", bookUrl: "https://fixture.test/alternate", bookSourceUrl: source.bookSourceUrl)
    do { try await vm.switchSource(to: result); preconditionFailure("不应接受空正文") } catch BookSourceError.parseError { }
    XCTAssertEqual(vm.content, body)
    XCTAssertEqual(try books.get(bookUrl: result.bookUrl), nil)
    source.ruleContent = ContentRule(content: ".article@html")
    try BookSourceDAO().save(source)
    try await queue.write { try $0.execute(sql: "CREATE TRIGGER failSwitch BEFORE INSERT ON chapter_contents BEGIN SELECT RAISE(ABORT, 'rollback'); END") }
    do { try await vm.switchSource(to: result); preconditionFailure("应回滚换源写入") } catch is GRDB.DatabaseError { }
    try await queue.write { try $0.execute(sql: "DROP TRIGGER failSwitch") }
    XCTAssertEqual(vm.book.bookUrl, book.bookUrl)
    XCTAssertEqual(try books.get(bookUrl: result.bookUrl), nil)
    XCTAssertEqual(try chapters.getChapterCount(bookUrl: result.bookUrl), 0)
    let cancelled = Task { try await vm.switchSource(to: result) }
    cancelled.cancel()
    do { try await cancelled.value; preconditionFailure("换源已取消") } catch is CancellationError { }
    XCTAssertEqual(try books.get(bookUrl: result.bookUrl), nil)
    try await vm.switchSource(to: result)
    XCTAssertEqual(vm.currentChapterIndex, 2)
    XCTAssertEqual(vm.content, "正文一")
    XCTAssertEqual(vm.book.durChapterPos, 5000)
    XCTAssertEqual(try books.get(bookUrl: result.bookUrl)?.totalChapterNum, 3)
    XCTAssertEqual(try ReadingDataDAO().getBookmarks(bookUrl: book.bookUrl).count, 1)
    XCTAssertEqual(try books.get(bookUrl: book.bookUrl)?.durChapterPos, 5000)
    XCTAssertEqual(try cache.get(bookUrl: result.bookUrl, chapterUrl: "https://fixture.test/content")?.content, "正文一")
    vm.close()
    let saved = try XCTUnwrap(books.get(bookUrl: result.bookUrl))
    try BookSourceDAO().save(BookSource(bookSourceUrl: source.bookSourceUrl, bookSourceName: "无规则"))
    let reopened = ReaderViewModel(book: saved, config: ReaderConfig(), engine: engine, preloadCount: { 0 })
    await reopened.initialize()
    XCTAssertEqual(reopened.content, "正文一")
    XCTAssertEqual(reopened.measureScroll(id: try XCTUnwrap(reopened.displayID), offset: 0, document: 3000, viewport: 500), 0.5)
    reopened.close()
    var conflict = saved
    conflict.origin = "https://fixture.test/unrelated"
    mustFail { _ = try chapters.commitSourceSwitch(book: conflict, chapters: reopened.chapters, content: "不能覆盖") }
    XCTAssertEqual(try cache.get(bookUrl: result.bookUrl, chapterUrl: "https://fixture.test/content")?.content, "正文一")
    print("PASS: Android 书架、旧版位置、UTF-16、正文锚点、章节匹配、换源验证与写入回滚")
}
