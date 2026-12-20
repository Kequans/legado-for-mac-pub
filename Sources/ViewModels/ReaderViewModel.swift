import SwiftUI
import AppKit

@MainActor
class ReaderViewModel: ObservableObject {
    @Published var chapters: [BookChapter] = []
    @Published var bookmarks: [Bookmark] = []
    @Published var currentChapterIndex: Int = 0
    @Published var currentChapter: BookChapter?
    @Published var content: String = "正在加载..."
    @Published private(set) var isRefreshingChapters = false
    @Published var showToolbar: Bool = true {
        didSet { saveConfig() }
    }

    var canRefreshChapterContent: Bool {
        !book.isLocal && !chapters.isEmpty && currentChapter != nil
    }

    /// 目录弹层和底部 Slider 只展示当前章节附近的窗口，完整章节数组仅用于索引和精确跳转。
    var chapterWindowStartIndex: Int {
        guard !chapters.isEmpty else { return 0 }
        let safeIndex = min(max(currentChapterIndex, 0), chapters.count - 1)
        return max(0, safeIndex - 10)
    }

    var chapterWindowEndIndex: Int {
        guard !chapters.isEmpty else { return 0 }
        let safeIndex = min(max(currentChapterIndex, 0), chapters.count - 1)
        return min(chapters.count - 1, safeIndex + 10)
    }

    var nearbyChapters: [BookChapter] {
        guard !chapters.isEmpty else { return [] }
        return Array(chapters[chapterWindowStartIndex...chapterWindowEndIndex])
    }

    // 阅读设置
    @Published var pageWidth: CGFloat = 900 {
        didSet { saveConfig() }
    }
    @Published var pageHeight: CGFloat = 800 {
        didSet { saveConfig() }
    }
    @Published var fontSize: CGFloat = 18 {
        didSet { saveConfig() }
    }
    @Published var lineSpacing: CGFloat = 8 {
        didSet { saveConfig() }
    }
    @Published var backgroundColor: Color = .white {
        didSet { saveConfig() }
    }
    @Published var textColor: Color = .black {
        didSet { saveConfig() }
    }
    @Published var previousChapterShortcut: KeyboardShortcut = .leftArrow {
        didSet {
            saveConfig()
            setupKeyboardShortcuts()
        }
    }
    @Published var nextChapterShortcut: KeyboardShortcut = .rightArrow {
        didSet {
            saveConfig()
            setupKeyboardShortcuts()
        }
    }

    // 只有成功显示正文后才持有显示代号；旧布局、加载提示和错误页不得写进度。
    @Published private(set) var displayID: UUID?
    @Published var refreshWarning: String?
    @Published private(set) var book: Book
    private(set) var isClosed = false
    private var position = 0
    private var pendingAnchor: String?
    private var needsRestore = false
    private var progressChanged = false
    private var progressTask: Task<Void, Never>?
    private weak var window: NSWindow?
    private var isActive = false
    private var readingSince: Date?
    private var elapsed: TimeInterval = 0
    private var record: ReadRecord?
    private let engine: BookSourceEngine
    private let preloadCount: () -> Int
    private let bookSourceDAO = BookSourceDAO()
    private let bookChapterDAO = BookChapterDAO()
    private let bookDAO = BookDAO()
    private let chapterContentDAO = ChapterContentDAO()
    private let readingDataDAO = ReadingDataDAO()
    private var isLoadingConfig = false  // 防止加载配置时触发保存
    private var chapterRequestID = UUID()
    private var refreshRequestID = UUID()
    private var preloadTask: Task<Void, Never>?  // 预加载任务
    private var keyboardMonitor: Any?  // 快捷键监听器

    init(book: Book, config: ReaderConfig = ReaderConfig.load(), engine: BookSourceEngine = .shared,
         preloadCount: @escaping () -> Int = { MainAppConfig.load().preloadChapterCount }) {
        self.engine = engine
        self.preloadCount = preloadCount
        self.book = book
        self.currentChapterIndex = max(0, book.durChapterIndex)
        loadConfig(config)
    }

    func initialize() async {
        loadBookmarks()
        chapters = (try? bookChapterDAO.getChapters(bookUrl: book.bookUrl)) ?? []
        if chapters.isEmpty && !book.isLocal {
            guard await loadChaptersFromNetwork() else { return }
        }
        guard !chapters.isEmpty else { content = "暂无章节"; return }
        await loadChapter(at: min(currentChapterIndex, chapters.count - 1))
    }

    @discardableResult
    func loadChaptersFromNetwork() async -> Bool {
        guard !book.isLocal, !isClosed else { return false }
        cancelPendingLoads()
        let requestID = chapterRequestID
        let snapshot = book
        do {
            guard let source = try bookSourceDAO.get(bookSourceUrl: snapshot.origin) else { throw BookSourceError.noRule }
            let fetched = try await engine.getChapterList(book: snapshot, bookSource: source, refresh: !chapters.isEmpty)
            guard requestID == chapterRequestID, !Task.isCancelled else { return false }
            saveProgress()
            let updated = try bookChapterDAO.replaceDirectory(bookUrl: snapshot.bookUrl, chapters: fetched)
            book = updated
            chapters = fetched
            currentChapterIndex = updated.durChapterIndex
            currentChapter = fetched[currentChapterIndex]
            loadBookmarks()
            return true
        } catch {
            guard requestID == chapterRequestID, !Task.isCancelled else { return false }
            reportFailure("目录刷新失败：\(error.localizedDescription)")
            return false
        }
    }

    func loadChapter(at index: Int, position requested: Int? = nil) async {
        guard !isClosed, chapters.indices.contains(index) else { return }
        let resumingAfterFailure = displayID == nil && index == book.durChapterIndex
        pendingAnchor = requested == nil && resumingAfterFailure ? book.readingAnchor : nil
        let start = requested ?? (resumingAfterFailure ? book.durChapterPos : (index == currentChapterIndex ? position : 0))
        saveProgress()
        readingSince = nil
        cancelPendingLoads()
        let requestID = chapterRequestID
        currentChapterIndex = index
        let chapter = chapters[index]
        currentChapter = chapter
        displayID = nil
        refreshWarning = nil
        position = min(10000, max(0, start))
        content = "正在加载..."
        if book.isLocal {
            guard let text = FileUtils.readLocalChapterContent(bookUrl: book.bookUrl, chapter: chapter), !text.isEmpty else {
                content = "无法读取本地章节内容"
                return
            }
            display(text)
            return
        }
        if let cached = try? chapterContentDAO.get(bookUrl: book.bookUrl, chapterUrl: chapter.url) {
            display(cached.content)
        } else {
            guard await loadChapterFromNetwork() else { return }
        }
        guard requestID == chapterRequestID, !Task.isCancelled else { return }
        preloadNextChapters()
    }

    private func display(_ raw: String) {
        let anchor = displayID == nil ? pendingAnchor : ReadingAnchor.capture(in: content, position: position)
        pendingAnchor = nil
        let rendered = applyReplaceRules(to: raw)
        position = ReadingAnchor.resolve(anchor, in: rendered, fallback: position)
        showRenderedContent(rendered)
    }

    private func showRenderedContent(_ rendered: String) {
        content = rendered
        needsRestore = true
        displayID = UUID()
        refreshWarning = nil
        if isActive && readingSince == nil { readingSince = Date() }
        scheduleProgress()
    }

    private func reportFailure(_ message: String) {
        if displayID != nil { refreshWarning = message } else { content = message }
    }

    private static func nextURL(after index: Int, in chapters: [BookChapter]) -> String? {
        chapters.indices.contains(index + 1) ? chapters[index + 1].url : nil
    }

    @discardableResult
    func loadChapterFromNetwork() async -> Bool {
        guard let chapter = currentChapter, !isClosed else { return false }
        let requestID = chapterRequestID
        do {
            guard let source = try bookSourceDAO.get(bookSourceUrl: book.origin) else { throw BookSourceError.noRule }
            let fetched = try await engine.getChapterContent(
                chapter: chapter, bookSource: source, book: book, nextChapterURL: Self.nextURL(after: currentChapterIndex, in: chapters))
            guard requestID == chapterRequestID, !Task.isCancelled else { return false }
            display(fetched)
            do {
                try chapterContentDAO.save(ChapterContent(chapterUrl: chapter.url, bookUrl: chapter.bookUrl, content: fetched))
            } catch {
                refreshWarning = "正文已加载，但无法写入离线缓存：\(error.localizedDescription)"
            }
            return true
        } catch {
            guard requestID == chapterRequestID, !Task.isCancelled else { return false }
            reportFailure("加载失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 忽略已有缓存，重新获取当前章节和配置数量的后续章节。
    func refreshCurrentAndFollowingChapters() async {
        guard !isClosed, canRefreshChapterContent, !isRefreshingChapters,
              chapters.indices.contains(currentChapterIndex) else { return }

        let startIndex = currentChapterIndex
        let preloadCount = max(0, preloadCount())
        let endIndex = startIndex + min(chapters.count - startIndex - 1, preloadCount)
        let chaptersToRefresh = Array(chapters[startIndex...endIndex])

        guard let bookSource = try? bookSourceDAO.get(bookSourceUrl: book.origin) else {
            reportFailure("找不到书源")
            return
        }

        cancelPendingLoads()
        let refreshID = refreshRequestID
        let bookUrl = book.bookUrl
        isRefreshingChapters = true
        defer {
            if refreshID == refreshRequestID { isRefreshingChapters = false }
        }

        refreshWarning = nil
        if displayID == nil { content = "正在重新获取章节..." }

        print("🔁 开始手动刷新本章及后续 \(chaptersToRefresh.count - 1) 章")
        var refreshedCount = 0

        for (offset, chapter) in chaptersToRefresh.enumerated() {
            guard refreshID == refreshRequestID, !Task.isCancelled else { return }
            do {
                let fetchedContent = try await engine.getChapterContent(
                    chapter: chapter,
                    bookSource: bookSource, book: book,
                    nextChapterURL: Self.nextURL(after: startIndex + offset, in: chapters)
                )

                guard refreshID == refreshRequestID, !Task.isCancelled else { return }
                guard !fetchedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BookSourceError.parseError
                }
                try chapterContentDAO.save(ChapterContent(
                    chapterUrl: chapter.url,
                    bookUrl: bookUrl,
                    content: fetchedContent
                ))
                if offset == 0, currentChapter?.url == chapter.url {
                    display(fetchedContent)
                }

                refreshedCount += 1
                print("✅ 手动刷新完成: \(chapter.title)")
            } catch {
                guard refreshID == refreshRequestID, !Task.isCancelled else { return }
                if offset == 0, currentChapter?.url == chapter.url {
                    reportFailure("刷新失败：\(error.localizedDescription)")
                }
                print("⚠️ 手动刷新失败: \(chapter.title) - \(error)")
            }

            if offset + 1 < chaptersToRefresh.count {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        print("🎉 手动刷新结束：成功 \(refreshedCount)/\(chaptersToRefresh.count) 章")
    }

    /// 每次成功切章只预取快照内尚未缓存的章节。
    private func preloadNextChapters() {
        let preloadCount = preloadCount()
        guard preloadCount > 0 else { return }
        // 取消之前的预加载任务
        preloadTask?.cancel()

        let startIndex = currentChapterIndex
        let chapterSnapshot = chapters
        let bookSnapshot = book
        let bookUrl = book.bookUrl
        let origin = book.origin
        // 创建新的预加载任务，章节范围不随阅读导航变化。
        preloadTask = Task {
            guard let bookSource = try? bookSourceDAO.get(bookSourceUrl: origin) else {
                return
            }

            // 计算实际可预加载的章节数（不超过剩余章节）
            let remainingChapters = chapterSnapshot.count - startIndex - 1
            let actualPreloadCount = min(preloadCount, remainingChapters)

            if actualPreloadCount <= 0 {
                print("📚 已是最后一章，无需预加载")
                return
            }

            print("🔄 开始预加载后续 \(actualPreloadCount) 章（剩余 \(remainingChapters) 章）")

            for offset in 1...actualPreloadCount {
                // 检查任务是否被取消
                if Task.isCancelled { break }

                let nextIndex = startIndex + offset
                guard nextIndex < chapterSnapshot.count else { break }

                let chapter = chapterSnapshot[nextIndex]

                // 检查是否已缓存
                if let isCached = try? chapterContentDAO.isCached(bookUrl: bookUrl, chapterUrl: chapter.url),
                   isCached {
                    print("⏭️ 章节已缓存，跳过: \(chapter.title)")
                    continue
                }

                // 从网络加载并缓存
                do {
                    let fetchedContent = try await engine.getChapterContent(
                        chapter: chapter,
                        bookSource: bookSource, book: bookSnapshot,
                        nextChapterURL: Self.nextURL(after: nextIndex, in: chapterSnapshot)
                    )

                    // 请求期间可能收到手动刷新并取消本任务，取消后不得再写入旧结果。
                    guard !Task.isCancelled else { break }

                    let chapterContent = ChapterContent(
                        chapterUrl: chapter.url,
                        bookUrl: bookUrl,
                        content: fetchedContent
                    )
                    try chapterContentDAO.save(chapterContent)
                    print("✅ 预加载完成: \(chapter.title)")

                    // 添加小延迟避免请求过快
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5秒
                } catch {
                    print("⚠️ 预加载失败: \(chapter.title) - \(error)")
                }
            }

            if !Task.isCancelled {
                print("🎉 预加载完成")
            }
        }
    }

    func previousChapter() async {
        if currentChapterIndex > 0 {
            await loadChapter(at: currentChapterIndex - 1)
        }
    }

    func nextChapter() async {
        if currentChapterIndex < chapters.count - 1 {
            await loadChapter(at: currentChapterIndex + 1)
        }
    }

    /// 与 scrollTo 对齐同一个完整文档，分母是可滚动距离，非整章高度。
    func measureScroll(id: UUID, offset: CGFloat, document: CGFloat, viewport: CGFloat) -> CGFloat? {
        guard !isClosed, displayID == id, viewport > 0, document > 0 else { return nil }
        let distance = document - viewport
        if needsRestore {
            needsRestore = false
            return distance > 0 ? CGFloat(position) / 10000 : nil
        }
        guard distance > 0 else { return nil }
        let value = Int((min(1, max(0, offset / distance)) * 10000).rounded())
        if value != position {
            position = value
            scheduleProgress()
        }
        return nil
    }

    private func scheduleProgress() {
        progressChanged = true
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
            self?.saveProgress()
        }
    }

    func bindWindow(_ window: NSWindow?) {
        guard !isClosed, window !== self.window else { return }
        self.window = window
        setActive(window?.isKeyWindow == true)
        setupKeyboardShortcuts()
    }

    func setActive(_ active: Bool) {
        guard !isClosed, active != isActive else { return }
        isActive = active
        if active {
            if displayID != nil { readingSince = Date() }
        } else {
            saveProgress()
            readingSince = nil
        }
    }

    func close(save: Bool = true) {
        guard !isClosed else { return }
        if save { saveProgress() }
        isClosed = true
        progressTask?.cancel()
        cancelPendingLoads()
        removeKeyboardShortcuts()
        if save { NotificationCenter.default.post(name: .bookshelfUpdated, object: nil) }
    }

    func saveProgress() {
        progressTask?.cancel()
        guard !isClosed, displayID != nil, progressChanged || readingSince != nil,
              let chapter = currentChapter, chapter.bookUrl == book.bookUrl else { return }
        let now = Date()
        let timestamp = Int64(now.timeIntervalSince1970)
        do {
            let anchor = ReadingAnchor.capture(in: content, position: position)
            guard try bookDAO.updateProgress(chapter: chapter, position: position, time: timestamp, anchor: anchor) else { return }
            progressChanged = false
            var updated = book
            updated.durChapterIndex = currentChapterIndex
            updated.durChapterTitle = chapter.title
            updated.durChapterTime = timestamp
            updated.durChapterPos = position
            updated.readingAnchor = anchor
            book = updated
            if let start = readingSince {
                elapsed += max(0, now.timeIntervalSince(start))
                readingSince = now
                // 同一会话始终更新同一条历史记录，不按滚动次数叠加总时长。
                if record == nil { record = ReadRecord(bookName: book.name, readTime: 0) }
                if var entry = record, Int64(elapsed) > entry.readTime {
                    entry.readTime = Int64(elapsed)
                    try readingDataDAO.saveReadRecord(entry)
                    record = entry
                }
            }
        } catch {
            refreshWarning = "保存进度失败：\(error.localizedDescription)"
        }
    }

    func loadBookmarks() {
        bookmarks = (try? readingDataDAO.getBookmarks(bookUrl: book.bookUrl)) ?? []
    }

    func addBookmarkFromCurrentChapter() {
        guard displayID != nil, let chapter = currentChapter, !isClosed else { return }
        let length = content.count
        let offset = min(max(0, length - 120), Int(Double(length) * Double(position) / 10000))
        let excerpt = content.dropFirst(offset).prefix(120)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = Bookmark(
            bookUrl: book.bookUrl,
            bookName: book.name,
            chapterIndex: currentChapterIndex,
            chapterPos: position,
            chapterName: chapter.title,
            bookText: excerpt,
            content: ""
        )
        do {
            try readingDataDAO.saveBookmark(bookmark)
            bookmarks.insert(bookmark, at: 0)
        } catch {
            refreshWarning = "保存书签失败：\(error.localizedDescription)"
        }
    }

    func deleteBookmark(_ bookmark: Bookmark) {
        do {
            try readingDataDAO.deleteBookmark(id: bookmark.id)
            bookmarks.removeAll { $0.id == bookmark.id }
        } catch {
            print("❌ 删除书签失败: \(error)")
        }
    }

    private func applyReplaceRules(to value: String) -> String {
        readingDataDAO.applyReplaceRules(to: value, bookUrl: book.bookUrl)
    }

    // 字体大小调整方法
    func increaseFontSize() {
        if fontSize < 32 {
            fontSize += 1
        }
    }

    func decreaseFontSize() {
        if fontSize > 12 {
            fontSize -= 1
        }
    }

    func setFontSize(_ size: CGFloat) {
        fontSize = max(12, min(32, size))
    }

    // 页面宽度调整方法
    func increasePageWidth() {
        if pageWidth < 1400 {
            pageWidth += 50
        }
    }

    func decreasePageWidth() {
        if pageWidth > 600 {
            pageWidth -= 50
        }
    }

    func setPageWidth(_ width: Double) {
        pageWidth = CGFloat(max(600, min(1400, width)))
    }

    // 页面高度调整方法
    func increasePageHeight() {
        if pageHeight < 1200 {
            pageHeight += 50
        }
    }

    func decreasePageHeight() {
        if pageHeight > 400 {
            pageHeight -= 50
        }
    }

    func setPageHeight(_ height: Double) {
        pageHeight = CGFloat(max(300, min(1200, height)))
    }

    /// 使已经发出的请求失效；即使底层网络晚返回，也不能更新页面或缓存。
    func cancelPendingLoads() {
        chapterRequestID = UUID()
        refreshRequestID = UUID()
        isRefreshingChapters = false
        preloadTask?.cancel()
        preloadTask = nil
    }

    /// 在原书保持可读的状态下验证目标。取消、切章、关闭或另一次换源都会使本次结果失效。
    func switchSource(to result: SearchBook) async throws {
        let requestID = chapterRequestID
        func checkRequest() throws {
            try Task.checkCancellation()
            guard !isClosed, requestID == chapterRequestID else { throw CancellationError() }
        }
        try checkRequest()
        guard result.bookUrl != book.bookUrl,
              let source = try bookSourceDAO.get(bookSourceUrl: result.bookSourceUrl) else {
            throw BookSourceError.noRule
        }
        var target = try await engine.getBookInfo(bookUrl: result.bookUrl, bookSource: source, variable: result.variable)
        try checkRequest()
        engine.mergeSearchResult(result, into: &target, bookSource: source)
        guard target.bookUrl != book.bookUrl, !target.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookSourceError.parseError
        }
        let directory = try await engine.getChapterList(book: target, bookSource: source)
        try checkRequest()
        guard let match = ChapterMatcher.find(title: currentChapter?.title ?? book.durChapterTitle,
                                              index: currentChapterIndex, count: chapters.count, in: directory) else {
            throw BookSourceError.parseError
        }
        let chapter = directory[match.index]
        let raw = try await engine.getChapterContent(chapter: chapter, bookSource: source, book: target,
                                                     nextChapterURL: Self.nextURL(after: match.index, in: directory))
        try checkRequest()
        let rendered = readingDataDAO.applyReplaceRules(to: raw, bookUrl: target.bookUrl)
        guard !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BookSourceError.parseError }

        saveProgress()
        target.durChapterIndex = match.index
        target.durChapterTitle = chapter.title
        target.durChapterTime = Int64(Date().timeIntervalSince1970)
        if match.matched {
            let anchor = displayID == nil ? pendingAnchor : ReadingAnchor.capture(in: content, position: position)
            target.durChapterPos = ReadingAnchor.resolve(anchor, in: rendered, fallback: position)
            target.readingAnchor = ReadingAnchor.capture(in: rendered, position: target.durChapterPos)
        }
        target = try bookChapterDAO.commitSourceSwitch(book: target, chapters: directory, content: raw)
        cancelPendingLoads()
        book = target
        chapters = directory
        currentChapterIndex = match.index
        currentChapter = chapter
        position = target.durChapterPos
        pendingAnchor = nil
        readingSince = nil
        record = nil
        elapsed = 0
        loadBookmarks()
        showRenderedContent(rendered)
        if !match.matched { refreshWarning = "未匹配到原章节，已按目录顺序打开第 \(match.index + 1) 章，请核对。" }
        preloadNextChapters()
        NotificationCenter.default.post(name: .bookshelfUpdated, object: nil)
    }

    // MARK: - 配置管理

    /// 加载配置
    private func loadConfig(_ config: ReaderConfig) {
        isLoadingConfig = true

        pageWidth = config.pageWidth
        pageHeight = config.pageHeight
        fontSize = config.fontSize
        lineSpacing = config.lineSpacing
        backgroundColor = config.getBackgroundColor()
        textColor = config.getTextColor()
        showToolbar = config.showToolbar
        previousChapterShortcut = config.previousChapterShortcut
        nextChapterShortcut = config.nextChapterShortcut

        isLoadingConfig = false
        print("已加载阅读器配置")
    }

    /// 保存配置
    private func saveConfig() {
        guard !isLoadingConfig else { return }  // 加载配置时不保存

        let config = ReaderConfig(
            pageWidth: pageWidth,
            pageHeight: pageHeight,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            backgroundColor: ReaderConfig.colorToHex(backgroundColor),
            textColor: ReaderConfig.colorToHex(textColor),
            showToolbar: showToolbar,
            previousChapterShortcut: previousChapterShortcut,
            nextChapterShortcut: nextChapterShortcut
        )
        config.save()
    }

    // MARK: - 快捷键管理

    private func setupKeyboardShortcuts() {
        removeKeyboardShortcuts()
        guard window != nil else { return }

        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  window.isKeyWindow, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView), !(window.firstResponder is NSTextField),
                  !self.isClosed else { return event }

            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let keyCode = event.keyCode

            if self.matchesShortcut(keyCode: keyCode, modifiers: modifiers, shortcut: self.previousChapterShortcut) {
                Task { @MainActor in
                    await self.previousChapter()
                }
                return nil
            }

            if self.matchesShortcut(keyCode: keyCode, modifiers: modifiers, shortcut: self.nextChapterShortcut) {
                Task { @MainActor in
                    await self.nextChapter()
                }
                return nil
            }

            return event
        }
    }

    private func removeKeyboardShortcuts() {
        if let monitor = keyboardMonitor {
            NSEvent.removeMonitor(monitor)
            keyboardMonitor = nil
        }
    }

    deinit {
        if let monitor = keyboardMonitor {
            NSEvent.removeMonitor(monitor)
        }
        preloadTask?.cancel()
        progressTask?.cancel()
    }

    private func matchesShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, shortcut: KeyboardShortcut) -> Bool {
        let keyMatches = keyCodeMatches(keyCode, key: shortcut.key)
        let modifiersMatch = modifiersMatch(modifiers, expected: shortcut.modifiers)
        return keyMatches && modifiersMatch
    }

    private func keyCodeMatches(_ keyCode: UInt16, key: String) -> Bool {
        switch key {
        case "leftArrow": return keyCode == 123
        case "rightArrow": return keyCode == 124
        case "upArrow": return keyCode == 126
        case "downArrow": return keyCode == 125
        case "pageUp": return keyCode == 116
        case "pageDown": return keyCode == 121
        case "space": return keyCode == 49
        case "return": return keyCode == 36
        case "escape": return keyCode == 53
        default:
            if key.count == 1, let char = key.lowercased().first {
                let charCode = Int(char.asciiValue ?? 0)
                if charCode >= 97 && charCode <= 122 {
                    let expectedKeyCode = UInt16(charCode - 97)
                    return keyCode == expectedKeyCode
                }
            }
            return false
        }
    }

    private func modifiersMatch(_ actual: NSEvent.ModifierFlags, expected: [String]) -> Bool {
        var expectedFlags: NSEvent.ModifierFlags = []
        for modifier in expected {
            switch modifier {
            case "command": expectedFlags.insert(.command)
            case "option": expectedFlags.insert(.option)
            case "control": expectedFlags.insert(.control)
            case "shift": expectedFlags.insert(.shift)
            default: break
            }
        }

        let relevantFlags: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        return actual.intersection(relevantFlags) == expectedFlags
    }
}
