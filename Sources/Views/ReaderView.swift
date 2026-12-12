import SwiftUI
import AppKit

private struct ReaderViewport: Equatable {
    let id: UUID
    let frame: CGRect
    let height: CGFloat
}

private struct ReaderViewportKey: PreferenceKey {
    static var defaultValue: ReaderViewport? { nil }
    static func reduce(value: inout ReaderViewport?, nextValue: () -> ReaderViewport?) {
        value = nextValue() ?? value
    }
}

// 窗口查找辅助器
struct HostingWindowFinder: NSViewRepresentable {
    var callback: (NSWindow?) -> Void
    
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            self.callback(view.window)
        }
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            self.callback(nsView.window)
        }
    }
}

struct ReaderView: View {
    private var book: Book { viewModel.book }
    @StateObject private var viewModel: ReaderViewModel
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("interfaceMotion") private var motion = InterfaceMotion.lively.rawValue
    private var motionTheme: InterfaceMotion { InterfaceMotion(rawValue: motion) ?? .lively }
    @State private var showSettings = false
    @State private var showChapterList = false
    @State private var showBookmarks = false
    @State private var showBookDetail = false
    @State private var showSourceSwitcher = false
    @State private var fontSizeInputText = ""
    @FocusState private var isFontSizeInputFocused: Bool
    @State private var chapterJumpInput = ""
    @FocusState private var isChapterJumpInputFocused: Bool
    @State private var pendingChapterIndex: Int?
    @State private var hostingWindow: NSWindow?
    @State private var windowUpdateTimer: Timer?
    
    init(book: Book) {
        _viewModel = StateObject(wrappedValue: ReaderViewModel(book: book))
    }
    
    var body: some View {
        ZStack {
            // 背景色
            viewModel.backgroundColor
                .ignoresSafeArea()
            
            ZStack(alignment: .top) {
                readingArea
                if let warning = viewModel.refreshWarning {
                    HStack {
                        Text(warning).lineLimit(2)
                        Button("关闭提示") { viewModel.refreshWarning = nil }
                    }
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, viewModel.showToolbar ? 84 : 12)
                    .zIndex(2)
                }

                if viewModel.showToolbar {
                    VStack(spacing: 0) {
                        topToolbar
                        Spacer(minLength: 0)
                        bottomToolbar
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(motionTheme.transition(reduce: reduceMotion))
                    .zIndex(1)
                }
            }
            .animation(
                motionTheme.animation(reduce: reduceMotion),
                value: viewModel.showToolbar
            )
            
            // 隐藏的窗口查找器
            HostingWindowFinder { window in
                self.hostingWindow = window
                viewModel.bindWindow(window)
            }
            .frame(width: 0, height: 0)
        }
        .sheet(isPresented: $showChapterList) {
            ChapterListView(
                chapters: viewModel.nearbyChapters,
                startIndex: viewModel.chapterWindowStartIndex,
                currentIndex: viewModel.currentChapterIndex
            ) { index in
                Task {
                    await viewModel.loadChapter(at: index)
                }
            }
        }
        .sheet(isPresented: $showBookmarks) {
            BookmarkListView(
                bookmarks: viewModel.bookmarks,
                currentIndex: viewModel.currentChapterIndex,
                onSelect: { bookmark in
                    showBookmarks = false
                    Task { await viewModel.loadChapter(at: bookmark.chapterIndex, position: bookmark.chapterPos) }
                },
                onDelete: { bookmark in
                    viewModel.deleteBookmark(bookmark)
                }
            )
        }
        .sheet(isPresented: $showSettings) {
            ReaderSettingsView(viewModel: viewModel)
        }
        .sheet(isPresented: $showBookDetail) {
            BookDetailView(book: book, hideActions: true)
        }
        .sheet(isPresented: $showSourceSwitcher) {
            SourceSwitcherView(book: book, viewModel: viewModel)
        }
        .task {
            await viewModel.initialize()
        }
        .onAppear {
            chapterJumpInput = "\(viewModel.currentChapterIndex + 1)"
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === hostingWindow { viewModel.setActive(false) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === hostingWindow { viewModel.setActive(true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            viewModel.close()
        }
        .onReceive(NotificationCenter.default.publisher(for: .databaseRestored)) { _ in
            viewModel.close(save: false)
            dismiss()
        }
        .onDisappear { viewModel.close() }
        .onChange(of: viewModel.pageWidth) { _ in
            updateWindowSize()
        }
        .onChange(of: viewModel.pageHeight) { _ in
            updateWindowSize()
        }
        .onChange(of: viewModel.currentChapterIndex) { _ in
            if !isChapterJumpInputFocused {
                chapterJumpInput = "\(viewModel.currentChapterIndex + 1)"
            }
        }
    }

    private var readingArea: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(viewModel.currentChapter?.title ?? "")
                            .font(.title2).bold().padding(.top)
                        Text(viewModel.content)
                            .font(.system(size: viewModel.fontSize))
                            .lineSpacing(viewModel.lineSpacing)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundColor(viewModel.textColor)
                    .padding()
                    .frame(width: viewModel.pageWidth)
                    .frame(maxWidth: .infinity)
                    .background(GeometryReader { page in
                        if let id = viewModel.displayID {
                            Color.clear.preference(key: ReaderViewportKey.self, value: ReaderViewport(
                                id: id, frame: page.frame(in: .named("readerScroll")), height: viewport.size.height))
                        }
                    })
                    .id("document")
                }
                .coordinateSpace(name: "readerScroll")
                .onPreferenceChange(ReaderViewportKey.self) { value in
                    guard let value else { return }
                    if let fraction = viewModel.measureScroll(id: value.id, offset: -value.frame.minY,
                                                             document: value.frame.height, viewport: value.height) {
                        proxy.scrollTo("document", anchor: UnitPoint(x: 0.5, y: fraction))
                    }
                }
                .id(viewModel.displayID)
                .onTapGesture { toggleToolbar() }
            }
        }
    }

    private func toggleToolbar() {
        if reduceMotion {
            viewModel.showToolbar.toggle()
        } else {
            withAnimation(motionTheme.animation(reduce: reduceMotion)) {
                viewModel.showToolbar.toggle()
            }
        }
    }
    
    // 顶部工具栏
    private var topToolbar: some View {
        HStack {
            Button("关闭") {
                dismiss()
            }
            
            Spacer()
            
            // 书名和书源信息
            VStack(spacing: 2) {
                Text(book.name)
                    .font(.headline)
                
                // 显示书源信息，可点击换源
                Button(action: { showSourceSwitcher = true }) {
                    HStack(spacing: 4) {
                        Text(book.originName)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help("点击换源")
            }
            
            Spacer()
            
            Button(action: { showBookDetail = true }) {
                Image(systemName: "info.circle")
            }

            Button(action: {
                viewModel.addBookmarkFromCurrentChapter()
                showBookmarks = true
            }) {
                Image(systemName: "bookmark")
            }
            .disabled(viewModel.displayID == nil)
            .help("添加书签")

            Button(action: { showBookmarks = true }) {
                Image(systemName: "bookmark.fill")
            }
            .help("查看书签")
            
            Button(action: { showSettings = true }) {
                Image(systemName: "gearshape")
            }

            if viewModel.canRefreshChapterContent {
                Button {
                    Task { await viewModel.refreshCurrentAndFollowingChapters() }
                } label: {
                    if viewModel.isRefreshingChapters {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(viewModel.isRefreshingChapters)
                .help("重新获取本章及后续缓存章节")
                .accessibilityLabel("刷新本章及后续章节")
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .buttonStyle(MotionButtonStyle())
    }
    
    // 底部工具栏
    private var bottomToolbar: some View {
        let windowStart = viewModel.chapterWindowStartIndex
        let windowEnd = viewModel.chapterWindowEndIndex
        let windowLength = max(0, windowEnd - windowStart)

        let toolbar = VStack(spacing: 12) {
            // 只显示当前章节附近的导航窗口，避免把整本书的章节数量和范围交给 Slider。
            HStack {
                Text("第 \(viewModel.currentChapterIndex + 1) 章")
                    .font(.caption)
                
                if windowLength > 0 {
                    Slider(
                        value: Binding(
                            get: {
                                let selectedIndex = pendingChapterIndex ?? viewModel.currentChapterIndex
                                return Double(min(max(selectedIndex, windowStart), windowEnd) - windowStart)
                            },
                            set: { newValue in
                                pendingChapterIndex = windowStart + Int(newValue.rounded())
                            }
                        ),
                        in: 0...Double(windowLength),
                        step: 1,
                        onEditingChanged: { isEditing in
                            guard !isEditing, let targetIndex = pendingChapterIndex else { return }
                            pendingChapterIndex = nil
                            Task {
                                await viewModel.loadChapter(at: targetIndex)
                            }
                        }
                    )
                } else {
                    Spacer()
                }

                Text("附近 \(windowStart + 1)-\(windowEnd + 1)章")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                
                Text(viewModel.currentChapter?.title ?? "")
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: 150, alignment: .leading)
            }
            
            // 按钮组
            HStack(spacing: 40) {
                Button(action: { Task { await viewModel.previousChapter() } }) {
                    Image(systemName: "chevron.left")
                        .font(.title2)
                }
                .disabled(viewModel.currentChapterIndex == 0)
                .keyboardShortcut(.leftArrow, modifiers: [])
                
                Button(action: { showChapterList = true }) {
                    Image(systemName: "list.bullet")
                        .font(.title2)
                }
                .help("查看当前章节附近的目录")

                HStack(spacing: 4) {
                    TextField("章节", text: $chapterJumpInput)
                        .frame(width: 54)
                        .textFieldStyle(.roundedBorder)
                        .focused($isChapterJumpInputFocused)
                        .multilineTextAlignment(.center)
                        .font(.caption)
                        .onSubmit {
                            jumpToChapter()
                        }

                    Button("跳转") {
                        jumpToChapter()
                    }
                    .buttonStyle(.bordered)
                    .help("输入章节号后跳转")
                }
                
                // 字体大小快捷调整
                HStack(spacing: 8) {
                    Button(action: { viewModel.decreaseFontSize() }) {
                        Image(systemName: "textformat.size.smaller")
                    }
                    .help("减小字号 (Cmd+-)")
                    .keyboardShortcut("-", modifiers: .command)
                    
                    TextField("字号", text: $fontSizeInputText)
                        .frame(width: 35)
                        .textFieldStyle(.roundedBorder)
                        .focused($isFontSizeInputFocused)
                        .multilineTextAlignment(.center)
                        .font(.caption)
                        .onSubmit {
                            if let size = Int(fontSizeInputText) {
                                viewModel.setFontSize(CGFloat(size))
                            }
                            fontSizeInputText = "\(Int(viewModel.fontSize))"
                            isFontSizeInputFocused = false
                        }
                        .onTapGesture {
                            if !isFontSizeInputFocused {
                                fontSizeInputText = "\(Int(viewModel.fontSize))"
                                isFontSizeInputFocused = true
                            }
                        }
                    
                    Button(action: { viewModel.increaseFontSize() }) {
                        Image(systemName: "textformat.size.larger")
                    }
                    .help("增大字号 (Cmd++)")
                    .keyboardShortcut("+", modifiers: .command)
                }
                .onChange(of: viewModel.fontSize) { newSize in
                    if !isFontSizeInputFocused {
                        fontSizeInputText = "\(Int(newSize))"
                    }
                }
                .onAppear {
                    fontSizeInputText = "\(Int(viewModel.fontSize))"
                }
                
                Button(action: { showSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.title2)
                }
                
                Button(action: { Task { await viewModel.nextChapter() } }) {
                    Image(systemName: "chevron.right")
                        .font(.title2)
                }
                .disabled(viewModel.currentChapterIndex >= viewModel.chapters.count - 1)
                .keyboardShortcut(.rightArrow, modifiers: [])
            }
        }
        return toolbar
            .padding()
            .background(.ultraThinMaterial)
    }

    private func jumpToChapter() {
        guard let chapterNumber = Int(chapterJumpInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              chapterNumber >= 1,
              chapterNumber <= viewModel.chapters.count else {
            chapterJumpInput = "\(viewModel.currentChapterIndex + 1)"
            isChapterJumpInputFocused = false
            return
        }

        chapterJumpInput = "\(chapterNumber)"
        isChapterJumpInputFocused = false
        pendingChapterIndex = nil
        Task {
            await viewModel.loadChapter(at: chapterNumber - 1)
        }
    }
    
    // 更新窗口大小以匹配内容
    private func updateWindowSize(animated: Bool = true) {
        guard let window = hostingWindow else { return }
        
        DispatchQueue.main.async {
            // 计算需要的窗口尺寸（始终预留工具栏空间）
            let toolbarHeight: CGFloat = 200  // 固定预留工具栏空间
            let titleBarHeight: CGFloat = 28
            
            let targetWidth = viewModel.pageWidth
            let targetHeight = viewModel.pageHeight + toolbarHeight + titleBarHeight
            
            let newSize = NSSize(width: targetWidth, height: targetHeight)
            let currentFrame = window.frame
            
            // 保持左上角位置不变（macOS坐标系中左下角）
            let newOriginX = currentFrame.origin.x
            let newOriginY = currentFrame.origin.y + (currentFrame.height - newSize.height)
            
            let newFrame = NSRect(
                x: newOriginX,
                y: newOriginY,
                width: newSize.width,
                height: newSize.height
            )
            
            // 根据参数决定是否动画
            let shouldAnimate = animated && !showSettings
            window.setFrame(newFrame, display: true, animate: shouldAnimate)
        }
    }
}

// 章节列表视图
struct ChapterListView: View {
    let chapters: [BookChapter]
    let startIndex: Int
    let currentIndex: Int
    let onSelect: (Int) -> Void
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        NavigationView {
            List(chapters.indices, id: \.self) { offset in
                let index = startIndex + offset
                Button(action: {
                    onSelect(index)
                    dismiss()
                }) {
                    HStack {
                        Text(chapters[offset].title)
                            .foregroundColor(index == currentIndex ? .accentColor : .primary)
                        
                        Spacer()
                        
                        if index == currentIndex {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
            .navigationTitle("附近章节")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 400, minHeight: 500)
    }
}

struct BookmarkListView: View {
    let bookmarks: [Bookmark]
    let currentIndex: Int
    let onSelect: (Bookmark) -> Void
    let onDelete: (Bookmark) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Group {
                if bookmarks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text("还没有书签")
                            .foregroundColor(.secondary)
                        Text("点击阅读器工具栏的书签按钮添加当前章节")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(bookmarks) { bookmark in
                            Button {
                                onSelect(bookmark)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(bookmark.chapterName)
                                            .font(.headline)
                                        if bookmark.chapterIndex == currentIndex {
                                            Image(systemName: "book.fill")
                                                .font(.caption)
                                                .foregroundColor(.accentColor)
                                        }
                                        Spacer()
                                        Text(Date(timeIntervalSince1970: TimeInterval(bookmark.time)).relativeDescription)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Text(bookmark.bookText)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("删除", role: .destructive) {
                                    onDelete(bookmark)
                                }
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets where index < bookmarks.count {
                                onDelete(bookmarks[index])
                            }
                        }
                    }
                }
            }
            .navigationTitle("书签")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .frame(minWidth: 450, minHeight: 420)
    }
}

// 阅读设置视图
struct ReaderSettingsView: View {
    @ObservedObject var viewModel: ReaderViewModel
    @Environment(\.dismiss) var dismiss
    @State private var widthText = ""
    @State private var heightText = ""
    @State private var fontSizeText = ""
    @State private var lineSpacingText = ""
    @State private var recordingMonitor: Any?
    @State private var isRecordingPrevious = false
    @State private var isRecordingNext = false
    @FocusState private var isWidthFocused: Bool
    @FocusState private var isHeightFocused: Bool
    @FocusState private var isFontSizeFocused: Bool
    @FocusState private var isLineSpacingFocused: Bool
    
    var body: some View {
        Form {
            // 页面布局设置
            GroupBox(label: Label("页面布局", systemImage: "rectangle.portrait")) {
                VStack(alignment: .leading, spacing: 16) {
                    // 页面宽度
                    HStack(spacing: 12) {
                        Text("宽度")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)
                        
                        Button(action: { viewModel.decreasePageWidth() }) {
                            Image(systemName: "minus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("减小宽度 (Cmd+[)")
                        
                        TextField("", text: $widthText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .multilineTextAlignment(.center)
                            .font(.system(.body, design: .monospaced))
                            .focused($isWidthFocused)
                            .onSubmit {
                                if let newWidth = Double(widthText) {
                                    viewModel.setPageWidth(newWidth)
                                }
                                widthText = "\(Int(viewModel.pageWidth))"
                            }
                            .onTapGesture {
                                if !isWidthFocused {
                                    isWidthFocused = true
                                    widthText = ""
                                }
                            }
                        
                        Button(action: { viewModel.increasePageWidth() }) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("增大宽度 (Cmd+])")
                        
                        Text("像素")
                            .foregroundColor(.secondary)
                            .font(.callout)
                        
                        Spacer()
                        
                        Text("范围: 600-1400")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    
                    // 窗口高度
                    HStack(spacing: 12) {
                        Text("高度")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)
                        
                        Button(action: { viewModel.decreasePageHeight() }) {
                            Image(systemName: "minus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("减小高度")
                        
                        TextField("", text: $heightText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .multilineTextAlignment(.center)
                            .font(.system(.body, design: .monospaced))
                            .focused($isHeightFocused)
                            .onSubmit {
                                if let newHeight = Double(heightText) {
                                    viewModel.setPageHeight(newHeight)
                                }
                                heightText = "\(Int(viewModel.pageHeight))"
                            }
                            .onTapGesture {
                                if !isHeightFocused {
                                    isHeightFocused = true
                                    heightText = ""
                                }
                            }
                        
                        Button(action: { viewModel.increasePageHeight() }) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("增大高度")
                        
                        Text("像素")
                            .foregroundColor(.secondary)
                            .font(.callout)
                        
                        Spacer()
                        
                        Text("范围: 400-1200")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    
                    Text("💡 窗口高度控制可见区域，内容可滚动查看")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.top, 4)
                }
                .padding(12)
            }
            
            // 字体设置
            GroupBox(label: Label("字体", systemImage: "textformat.size")) {
                VStack(alignment: .leading, spacing: 16) {
                    // 字号
                    HStack(spacing: 12) {
                        Text("字号")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)
                        
                        Button(action: { viewModel.decreaseFontSize() }) {
                            Image(systemName: "minus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("减小字号 (Cmd+-)")
                        
                        TextField("", text: $fontSizeText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .multilineTextAlignment(.center)
                            .font(.system(.body, design: .monospaced))
                            .focused($isFontSizeFocused)
                            .onSubmit {
                                if let newSize = Double(fontSizeText) {
                                    viewModel.setFontSize(CGFloat(newSize))
                                }
                                fontSizeText = "\(Int(viewModel.fontSize))"
                            }
                            .onTapGesture {
                                if !isFontSizeFocused {
                                    isFontSizeFocused = true
                                    fontSizeText = ""
                                }
                            }
                        
                        Button(action: { viewModel.increaseFontSize() }) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("增大字号 (Cmd++)")
                        
                        Text("pt")
                            .foregroundColor(.secondary)
                            .font(.callout)
                        
                        Spacer()
                        
                        Text("范围: 12-32")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    
                    // 行距
                    HStack(spacing: 12) {
                        Text("行距")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)
                        
                        Button(action: { 
                            if viewModel.lineSpacing > 0 {
                                viewModel.lineSpacing -= 1
                            }
                        }) {
                            Image(systemName: "minus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("减小行距")
                        
                        TextField("", text: $lineSpacingText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .multilineTextAlignment(.center)
                            .font(.system(.body, design: .monospaced))
                            .focused($isLineSpacingFocused)
                            .onSubmit {
                                if let newSpacing = Double(lineSpacingText) {
                                    viewModel.lineSpacing = CGFloat(max(0, min(20, newSpacing)))
                                }
                                lineSpacingText = "\(Int(viewModel.lineSpacing))"
                            }
                            .onTapGesture {
                                if !isLineSpacingFocused {
                                    isLineSpacingFocused = true
                                    lineSpacingText = ""
                                }
                            }
                        
                        Button(action: { 
                            if viewModel.lineSpacing < 20 {
                                viewModel.lineSpacing += 1
                            }
                        }) {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                        }
                        .buttonStyle(.plain)
                        .help("增大行距")
                        
                        Text("pt")
                            .foregroundColor(.secondary)
                            .font(.callout)
                        
                        Spacer()
                        
                        Text("范围: 0-20")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(12)
            }
            
            // 颜色设置
            GroupBox(label: Label("颜色", systemImage: "paintpalette")) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Text("背景色")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)
                        ColorPicker("", selection: $viewModel.backgroundColor)
                            .labelsHidden()
                        Spacer()
                    }

                    HStack(spacing: 12) {
                        Text("文字色")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)
                        ColorPicker("", selection: $viewModel.textColor)
                            .labelsHidden()
                        Spacer()
                    }
                }
                .padding(12)
            }

            // 快捷键设置
            GroupBox(label: Label("快捷键", systemImage: "keyboard")) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Text("上一章")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)

                        Text(shortcutDisplayText(viewModel.previousChapterShortcut))
                            .font(.system(.body, design: .monospaced))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(6)

                        Button(isRecordingPrevious ? "按下按键..." : "录制") {
                            isRecordingPrevious = true
                            recordShortcut(for: .previous)
                        }
                        .disabled(isRecordingPrevious || isRecordingNext)

                        Button("重置") {
                            viewModel.previousChapterShortcut = .leftArrow
                        }
                        .disabled(viewModel.previousChapterShortcut == .leftArrow)

                        Spacer()
                    }

                    HStack(spacing: 12) {
                        Text("下一章")
                            .frame(width: 60, alignment: .leading)
                            .font(.body)

                        Text(shortcutDisplayText(viewModel.nextChapterShortcut))
                            .font(.system(.body, design: .monospaced))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(6)

                        Button(isRecordingNext ? "按下按键..." : "录制") {
                            isRecordingNext = true
                            recordShortcut(for: .next)
                        }
                        .disabled(isRecordingPrevious || isRecordingNext)

                        Button("重置") {
                            viewModel.nextChapterShortcut = .rightArrow
                        }
                        .disabled(viewModel.nextChapterShortcut == .rightArrow)

                        Spacer()
                    }
                }
                .padding(12)
            }
        }
        .padding()
        .frame(width: 520, height: 680)
        .navigationTitle("阅读设置")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    dismiss()
                }
            }
        }
        .onDisappear { stopRecording() }
        .onAppear {
            widthText = "\(Int(viewModel.pageWidth))"
            heightText = "\(Int(viewModel.pageHeight))"
            fontSizeText = "\(Int(viewModel.fontSize))"
            lineSpacingText = "\(Int(viewModel.lineSpacing))"
        }
        .onChange(of: viewModel.pageWidth) { _ in
            if !isWidthFocused {
                widthText = "\(Int(viewModel.pageWidth))"
            }
        }
        .onChange(of: viewModel.pageHeight) { _ in
            if !isHeightFocused {
                heightText = "\(Int(viewModel.pageHeight))"
            }
        }
        .onChange(of: viewModel.fontSize) { _ in
            if !isFontSizeFocused {
                fontSizeText = "\(Int(viewModel.fontSize))"
            }
        }
        .onChange(of: viewModel.lineSpacing) { _ in
            if !isLineSpacingFocused {
                lineSpacingText = "\(Int(viewModel.lineSpacing))"
            }
        }
    }

    private func shortcutDisplayText(_ shortcut: KeyboardShortcut) -> String {
        var parts: [String] = []

        for modifier in shortcut.modifiers {
            switch modifier {
            case "command": parts.append("⌘")
            case "option": parts.append("⌥")
            case "control": parts.append("⌃")
            case "shift": parts.append("⇧")
            default: break
            }
        }

        switch shortcut.key {
        case "leftArrow": parts.append("←")
        case "rightArrow": parts.append("→")
        case "upArrow": parts.append("↑")
        case "downArrow": parts.append("↓")
        case "pageUp": parts.append("Page Up")
        case "pageDown": parts.append("Page Down")
        case "space": parts.append("Space")
        case "return": parts.append("Return")
        case "escape": parts.append("Esc")
        default: parts.append(shortcut.key.uppercased())
        }

        return parts.joined(separator: " ")
    }

    enum ShortcutTarget {
        case previous
        case next
    }

    private func stopRecording() {
        if let recordingMonitor { NSEvent.removeMonitor(recordingMonitor) }
        recordingMonitor = nil
        isRecordingPrevious = false
        isRecordingNext = false
    }

    private func recordShortcut(for target: ShortcutTarget) {
        guard let window = NSApp.keyWindow else { stopRecording(); return }
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard let window, event.window === window, window.isKeyWindow else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let keyCode = event.keyCode

            var modifierStrings: [String] = []
            if modifiers.contains(.command) { modifierStrings.append("command") }
            if modifiers.contains(.option) { modifierStrings.append("option") }
            if modifiers.contains(.control) { modifierStrings.append("control") }
            if modifiers.contains(.shift) { modifierStrings.append("shift") }

            let keyString = self.keyCodeToString(keyCode)
            let newShortcut = KeyboardShortcut(key: keyString, modifiers: modifierStrings)

            stopRecording()

            // 更新快捷键
            DispatchQueue.main.async {
                switch target {
                case .previous:
                    if newShortcut != self.viewModel.nextChapterShortcut {
                        self.viewModel.previousChapterShortcut = newShortcut
                    }
                    self.isRecordingPrevious = false
                case .next:
                    if newShortcut != self.viewModel.previousChapterShortcut {
                        self.viewModel.nextChapterShortcut = newShortcut
                    }
                    self.isRecordingNext = false
                }
            }

            return nil
        }
    }

    private func keyCodeToString(_ keyCode: UInt16) -> String {
        switch keyCode {
        case 123: return "leftArrow"
        case 124: return "rightArrow"
        case 126: return "upArrow"
        case 125: return "downArrow"
        case 116: return "pageUp"
        case 121: return "pageDown"
        case 49: return "space"
        case 36: return "return"
        case 53: return "escape"
        default:
            if keyCode <= 25 {
                let char = Character(UnicodeScalar(keyCode + 97)!)
                return String(char)
            }
            return "unknown"
        }
    }
}

// MARK: - 换源视图
struct SourceSwitcherView: View {
    let book: Book
    @ObservedObject var viewModel: ReaderViewModel
    @Environment(\.dismiss) var dismiss
    @State private var searchResults: [SearchBook] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var isRefreshing = false  // 是否正在刷新当前书源
    @State private var searchTask: Task<Void, Never>?  // 搜索任务

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack {
                Text("换源")
                    .font(.title2)
                    .bold()
                Spacer()
                Button("取消") {
                    // 取消搜索任务
                    searchTask?.cancel()
                    dismiss()
                }
            }
            .padding()

            Divider()

            // 当前书源
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("当前书源")
                        .font(.headline)
                    Spacer()
                    Button(action: {
                        Task {
                            await refreshCurrentSource()
                        }
                    }) {
                        Label("刷新本书源", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .disabled(isRefreshing || isSearching)
                }
                .padding(.horizontal)

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.originName)
                            .font(.subheadline)
                            .bold()
                        Text(book.origin)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()

                    if isRefreshing {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    }
                }
                .padding()
                .background(Color.green.opacity(0.1))
                .cornerRadius(8)
                .padding(.horizontal)
            }
            .padding(.vertical)

            Divider()

            // 搜索结果
            if isSearching && searchResults.isEmpty {
                ProgressView("正在搜索其他书源...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 48))
                        .foregroundColor(.orange)
                    Text(error)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if searchResults.isEmpty && !isSearching {
                VStack(spacing: 16) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("未找到其他可用书源")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(searchResults) { result in
                                SourceResultRow(searchBook: result, currentSource: book.origin) {
                                    searchTask?.cancel()
                                    Task {
                                        await switchToSource(result)
                                    }
                                }
                            }
                        }
                        .padding()
                    }

                    // 底部搜索状态
                    if isSearching {
                        HStack {
                            ProgressView()
                                .scaleEffect(0.8)
                            Text("正在搜索更多书源...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(Color(NSColor.controlBackgroundColor))
                    }
                }
            }
        }
        .frame(width: 500, height: 600)
        .onAppear {
            // 打开对话框时自动开始搜索
            searchTask = Task {
                await performSearch()
            }
        }
        .onDisappear {
            // 关闭对话框时取消搜索
            searchTask?.cancel()
        }
    }
    
    private func performSearch() async {
        isSearching = true
        searchResults = []
        errorMessage = nil

        let keyword = book.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            errorMessage = "当前书籍缺少书名，无法搜索其它书源"
            isSearching = false
            return
        }

        do {
            let bookSourceDAO = BookSourceDAO()
            let sources = try bookSourceDAO.getEnabled()

            guard sources.count > 1 else {
                errorMessage = "没有其他可用书源"
                isSearching = false
                return
            }

            print("🔍 开始搜索其他书源，书名: \(book.name)")

            let otherSources = sources.filter { $0.bookSourceUrl != book.origin }
            await BookSourceEngine.shared.searchAll(keyword: keyword, sources: otherSources) { source, result in
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let books):
                    let matches = books.filter {
                        $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == keyword.lowercased()
                    }
                    if !matches.isEmpty {
                        searchResults.append(contentsOf: matches)
                        searchResults.sort { $0.bookSourceName < $1.bookSourceName }
                    }
                case .failure(let error):
                    print("❌ 书源【\(source.bookSourceName)】搜索失败: \(error.localizedDescription)")
                }
            }

            guard !Task.isCancelled else {
                print("⏹️ 搜索已取消")
                return
            }

            print("🔄 搜索完成，共找到 \(searchResults.count) 个可换源")

            if searchResults.isEmpty {
                errorMessage = "未找到完全匹配的书源"
            }
        } catch {
            errorMessage = "搜索失败: \(error.localizedDescription)"
            print("搜索失败: \(error)")
        }

        isSearching = false
    }

    private func refreshCurrentSource() async {
        // 取消正在进行的搜索
        searchTask?.cancel()

        isRefreshing = true
        isSearching = false
        errorMessage = nil

        print("🔄 开始刷新当前书源...")

        // 重新加载章节列表
        let chaptersSuccess = await viewModel.loadChaptersFromNetwork()

        if !chaptersSuccess {
            errorMessage = viewModel.refreshWarning ?? "刷新失败：无法加载章节列表"
            isRefreshing = false
            return
        }

        // 重新加载当前章节内容
        let contentSuccess = await viewModel.loadChapterFromNetwork()

        if !contentSuccess {
            errorMessage = "刷新失败：无法加载章节内容"
            isRefreshing = false
            return
        }

        print("✅ 刷新完成")

        isRefreshing = false

        await MainActor.run {
            dismiss()
        }
    }

    private func switchToSource(_ newSource: SearchBook) async {
        isSearching = true
        
        do {
            // 获取新书源的完整信息
            let bookSourceDAO = BookSourceDAO()
            guard let bookSource = try bookSourceDAO.get(bookSourceUrl: newSource.bookSourceUrl) else {
                errorMessage = "找不到对应的书源"
                isSearching = false
                return
            }
            
            // 获取书籍详情
            let engine = BookSourceEngine.shared
            var newBook = try await engine.getBookInfo(bookUrl: newSource.bookUrl, bookSource: bookSource, variable: newSource.variable)
            engine.mergeSearchResult(newSource, into: &newBook, bookSource: bookSource)

            guard !newBook.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BookSourceError.parseError
            }
            
            // 保留原有的阅读进度
            guard !viewModel.isClosed else { return }
            viewModel.saveProgress()
            newBook.durChapterIndex = viewModel.currentChapterIndex
            newBook.durChapterTitle = viewModel.currentChapter?.title
            newBook.durChapterPos = viewModel.book.durChapterPos
            newBook.durChapterTime = viewModel.book.durChapterTime
            
            // 更新书籍信息
            let bookDAO = BookDAO()
            try bookDAO.save(newBook)
            
            // 重新加载章节
            await viewModel.reloadWithNewSource(newBook)
            
            print("✅ 成功切换到书源: \(newSource.bookSourceName)")
            
            await MainActor.run {
                dismiss()
            }
        } catch {
            errorMessage = "换源失败: \(error.localizedDescription)"
            print("❌ 换源失败: \(error)")
        }
        
        isSearching = false
    }
}

// MARK: - 换源结果行
struct SourceResultRow: View {
    let searchBook: SearchBook
    let currentSource: String
    let onSwitch: () -> Void
    
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(searchBook.bookSourceName)
                    .font(.subheadline)
                    .bold()
                Text(searchBook.bookSourceUrl)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
            
            if let latest = searchBook.latestChapterTitle {
                VStack(alignment: .trailing, spacing: 4) {
                    Text("最新")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(latest)
                        .font(.caption)
                        .lineLimit(1)
                        .frame(maxWidth: 150, alignment: .trailing)
                }
            }
            
            Button("换源") {
                onSwitch()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(Color.gray.opacity(0.05))
        .cornerRadius(8)
    }
}

// 预览仅在 Xcode 中使用，CLI 构建移除
