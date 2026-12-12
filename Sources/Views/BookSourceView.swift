import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct BookSourceView: View {
    @StateObject private var viewModel = BookSourceViewModel()
    @State private var showImport = false
    @State private var showAddNew = false
    @State private var selectedSource: BookSource?
    @State private var searchText = ""
    @State private var selectedSources: Set<String> = [] // 选中的书源ID集合
    @State private var isSelectionMode = false // 是否处于选择模式
    @State private var confirmBatchDelete = false

    var body: some View {
        let displayed = filteredSources
        let displayedIDs = Set(displayed.map(\.id))
        let hiddenCount = selectedSources.subtracting(displayedIDs).count
        VStack(spacing: 0) {
            // 工具栏
            HStack {
                Text("书源管理")
                    .font(.title)
                    .bold()

                Spacer()

                if isSelectionMode {
                    // 选择模式下的操作按钮
                    Button(action: {
                        confirmBatchDelete = true
                    }) {
                        Label("删除选中", systemImage: "trash")
                    }
                    .disabled(selectedSources.isEmpty)

                    Button(action: {
                        exportSelectedSources()
                    }) {
                        Label("导出选中", systemImage: "square.and.arrow.up")
                    }
                    .disabled(selectedSources.isEmpty)

                    Button("取消") {
                        isSelectionMode = false
                        selectedSources.removeAll()
                    }
                } else {
                    // 正常模式下的按钮
                    Button(action: {
                        isSelectionMode = true
                    }) {
                        Label("选择", systemImage: "checkmark.circle")
                    }

                    Button(action: { showAddNew = true }) {
                        Label("自定义", systemImage: "plus")
                    }

                    Button(action: { showImport = true }) {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            
            // 搜索栏
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("搜索书源", text: $searchText)
                    .textFieldStyle(.plain)
                
                if !searchText.isEmpty {
                    Button(action: { searchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(Color.gray.opacity(0.1))
            .cornerRadius(8)
            .padding(.horizontal)
            
            if isSelectionMode {
                selectionBar(displayedIDs: displayedIDs, hiddenCount: hiddenCount)
            }

            Divider()
                .padding(.top)

            List(displayed) { source in
                Group {
                    if isSelectionMode {
                        let selected = selectedSources.contains(source.id)
                        Button {
                            toggleSelection(source)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(selected ? .accentColor : .secondary)
                                BookSourceRow(source: source)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(selected ? "已选中" : "未选中")
                    } else {
                        BookSourceRow(source: source)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedSource = source }
                    }
                }
                .contextMenu {
                    if !isSelectionMode {
                        Button(source.enabled ? "禁用" : "启用") {
                            viewModel.toggleEnabled(source)
                        }
                        Button("编辑") {
                            selectedSource = source
                        }
                        Divider()
                        Button("删除", role: .destructive) {
                            viewModel.deleteSource(source)
                        }
                    }
                }
            }
        }
        .onChange(of: viewModel.sources.map(\.id)) { ids in
            selectedSources.formIntersection(ids)
        }
        .alert("删除选中的 \(selectedSources.count) 个书源？", isPresented: $confirmBatchDelete) {
            Button("取消", role: .cancel) { }
            Button("删除", role: .destructive) { deleteSelectedSources() }
        } message: {
            if hiddenCount > 0 {
                Text("包含当前筛选结果之外的 \(hiddenCount) 个书源。删除后无法撤销。")
            } else {
                Text("删除后无法撤销。")
            }
        }
        .sheet(isPresented: $showImport) {
            ImportBookSourceView()
        }
        .onDisappear {
            // 当导入窗口关闭时刷新书源列表
            Task {
                await viewModel.loadSources()
            }
        }
        .sheet(isPresented: $showAddNew) {
            BookSourceEditView(bookSource: nil)
        }
        .sheet(item: $selectedSource) { source in
            BookSourceEditView(bookSource: source)
        }
        .task {
            await viewModel.loadSources()
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookSourceImported)) { _ in
            // 收到书源导入通知时刷新
            Task {
                await viewModel.loadSources()
            }
        }
    }
    
    private var filteredSources: [BookSource] {
        if searchText.isEmpty {
            return viewModel.sources
        } else {
            return viewModel.sources.filter {
                $0.bookSourceName.localizedCaseInsensitiveContains(searchText) ||
                $0.bookSourceUrl.localizedCaseInsensitiveContains(searchText)
            }
        }
    }

    private func selectionBar(displayedIDs: Set<String>, hiddenCount: Int) -> some View {
        let allSelected = !displayedIDs.isEmpty && displayedIDs.isSubset(of: selectedSources)
        return HStack {
            Button(allSelected ? "取消全选" : "全选") {
                if allSelected {
                    selectedSources.subtract(displayedIDs)
                } else {
                    selectedSources.formUnion(displayedIDs)
                }
            }
            Button("反选") {
                selectedSources.formSymmetricDifference(displayedIDs)
            }
            Spacer()
            Text("已选 \(selectedSources.count) 个")
            if hiddenCount > 0 {
                Text("（含筛选外 \(hiddenCount) 个）")
                    .foregroundColor(.secondary)
            }
        }
        .disabled(displayedIDs.isEmpty)
        .help("全选、取消全选和反选只影响当前筛选结果")
        .padding(.horizontal)
        .padding(.top, 10)
    }

    private func toggleSelection(_ source: BookSource) {
        selectedSources.formSymmetricDifference([source.id])
    }

    private func deleteSelectedSources() {
        for sourceUrl in selectedSources {
            if let source = viewModel.sources.first(where: { $0.bookSourceUrl == sourceUrl }) {
                viewModel.deleteSource(source)
            }
        }
        selectedSources.removeAll()
        isSelectionMode = false
    }

    private func exportSelectedSources() {
        // 获取选中的书源
        let sourcesToExport = viewModel.sources.filter { selectedSources.contains($0.bookSourceUrl) }

        guard !sourcesToExport.isEmpty else {
            print("❌ 没有选中的书源")
            return
        }

        // 创建保存面板
        let savePanel = NSSavePanel()
        savePanel.title = "导出书源"
        savePanel.message = "选择保存位置"
        savePanel.nameFieldStringValue = "书源导出_\(Date().formatted(date: .numeric, time: .omitted)).json"
        savePanel.allowedContentTypes = [.json]
        savePanel.canCreateDirectories = true

        savePanel.begin { response in
            guard response == .OK, let url = savePanel.url else {
                print("❌ 用户取消导出")
                return
            }

            do {
                // 将书源转换为JSON
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let jsonData = try encoder.encode(sourcesToExport)

                // 写入文件
                try jsonData.write(to: url)

                print("✅ 成功导出 \(sourcesToExport.count) 个书源到: \(url.path)")

                // 导出成功后退出选择模式
                selectedSources.removeAll()
                isSelectionMode = false
            } catch {
                print("❌ 导出失败: \(error)")
            }
        }
    }
}

struct BookSourceRow: View {
    let source: BookSource
    
    var body: some View {
        HStack(spacing: 12) {
            // 启用状态指示器
            Circle()
                .fill(source.enabled ? Color.green : Color.gray)
                .frame(width: 8, height: 8)
            
            VStack(alignment: .leading, spacing: 4) {
                Text(source.bookSourceName)
                    .font(.headline)
                
                Text(source.bookSourceUrl)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                
                if let group = source.bookSourceGroup, !group.isEmpty {
                    Text(group)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.2))
                        .cornerRadius(4)
                }
            }
            
            Spacer()
            
            VStack(alignment: .trailing, spacing: 4) {
                Text(typeText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                if source.respondTime < 5000 {
                    Text("快速")
                        .font(.caption2)
                        .foregroundColor(.green)
                } else if source.respondTime < 15000 {
                    Text("正常")
                        .font(.caption2)
                        .foregroundColor(.orange)
                } else {
                    Text("较慢")
                        .font(.caption2)
                        .foregroundColor(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }
    
    private var typeText: String {
        switch source.bookSourceType {
        case 0: return "文本"
        case 1: return "音频"
        case 2: return "图片"
        case 3: return "文件"
        default: return "未知"
        }
    }
}

@MainActor
class BookSourceViewModel: ObservableObject {
    @Published var sources: [BookSource] = []
    private let bookSourceDAO = BookSourceDAO()
    
    func loadSources() async {
        do {
            sources = try bookSourceDAO.getAll()
        } catch {
            print("加载书源失败: \(error)")
        }
    }
    
    func toggleEnabled(_ source: BookSource) {
        do {
            try bookSourceDAO.updateEnabled(bookSourceUrl: source.bookSourceUrl, enabled: !source.enabled)
            if let index = sources.firstIndex(where: { $0.id == source.id }) {
                sources[index].enabled.toggle()
            }
        } catch {
            print("更新书源状态失败: \(error)")
        }
    }
    
    func deleteSource(_ source: BookSource) {
        do {
            try bookSourceDAO.delete(bookSourceUrl: source.bookSourceUrl)
            sources.removeAll { $0.id == source.id }
        } catch {
            print("删除书源失败: \(error)")
        }
    }
}

// 预览仅在 Xcode 中使用，CLI 构建移除
