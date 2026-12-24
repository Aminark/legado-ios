import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SourceManagementView: View {
    @EnvironmentObject private var library: SourceLibraryModel
    @EnvironmentObject private var clipboard: ShibbolethClipboard
    @State private var showsGenerator = false
    @State private var showsImporter = false
    @State private var pickedImportFiles: [SourceImportFile] = []
    @State private var importPickerHasDismissed = true
    @State private var showsNewSource = false
    @State private var showsQRImporter = false
    @State private var showsTextImporter = false
    @State private var pendingTextImport: (mode: Int, value: String)?
    @State private var showsGroupManager = false
    @State private var showsBatchGroups = false
    @State private var showsBatchTest = false
    @State private var selectedGroup: String?
    @State private var searchText = ""
    @State private var visibleEntries: [SourceCatalogIndex.Entry] = []
    @State private var presentedDetailSource: BookSource?
    @State private var presentedSearchSource: BookSource?
    @State private var isSelecting = false
    @State private var selectedSourceIDs = Set<String>()
    @State private var confirmsBatchDelete = false
    @AppStorage("bookSourceSort") private var sortMode = "manual"
    @AppStorage("bookSourceSortDescending") private var sortDescending = false

    private struct QueryKey: Equatable {
        let revision: Int
        let group: String?
        let sortMode: String
        let sortDescending: Bool
    }

    private var structuralQueryKey: QueryKey {
        QueryKey(
            revision: library.catalogRevision,
            group: selectedGroup,
            sortMode: sortMode,
            sortDescending: sortDescending
        )
    }

    private func recomputeVisibleEntries(for query: String) {
        let index = library.catalogIndex
        let sort = SourceSortKey(storedValue: sortMode)
        visibleEntries = index.query(
            group: selectedGroup,
            searchText: query,
            sort: sort,
            descending: sortDescending
        )
        if isSelecting {
            let visibleSet = Set(visibleEntries.map(\.id))
            selectedSourceIDs.formIntersection(visibleSet)
        }
    }

    var body: some View {
        let displayed = visibleEntries
        VStack(spacing: 0) {
            ReadingPillSearchField(placeholder: "名称、地址或分组", text: $searchText)
            if library.sources.isEmpty, !library.isWorking {
                ReadingIllustratedEmptyState(
                    artwork: "SourceEmptyArtwork",
                    title: "还没有书源",
                    message: "新建书源，或从文件、链接、JSON、二维码、阅读口令导入",
                    bottomBalance: 116
                ) {
                    Menu {
                        Button("新建书源", systemImage: "plus") { showsNewSource = true }
                        Button("从文件导入", systemImage: "doc.badge.plus", action: presentFileImporter)
                        textImportActions
                        Button("二维码导入", systemImage: "qrcode.viewfinder") { showsQRImporter = true }
                    } label: {
                        Label("导入书源", systemImage: "plus")
                            .font(.system(size: 15, weight: .medium))
                            .padding(.horizontal, 28)
                            .frame(minHeight: 38)
                            .foregroundStyle(ReadingTheme.onAccent)
                            .background(ReadingTheme.accentFill, in: Capsule())
                    }
                    .padding(.top, 26)
                    .accessibilityIdentifier("sources.import")
                }
            } else {
                List {
                    Section {
                        Picker("分组", selection: $selectedGroup) {
                            Text("全部").tag(String?.none)
                            Text("未分组").tag(String?.some(""))
                            ForEach(library.groups, id: \.self) { group in
                                Text(group).tag(String?.some(group))
                            }
                        }
                    }
                    Section {
                        ForEach(displayed) { entry in
                            if isSelecting {
                                Button {
                                    if !selectedSourceIDs.insert(entry.id).inserted { selectedSourceIDs.remove(entry.id) }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: selectedSourceIDs.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(selectedSourceIDs.contains(entry.id) ? ReadingTheme.accent : .secondary)
                                        SourceRow(entry: entry, showsToggle: false) { _ in }
                                    }
                                }
                                .buttonStyle(.plain)
                            } else {
                                SourceRow(
                                    entry: entry,
                                    showsDisclosure: true,
                                    onSelect: {
                                        presentedDetailSource = library.source(id: entry.id)
                                    },
                                    onEnabledChanged: { enabled in
                                        Task { await library.setEnabled(enabled, for: entry.id) }
                                    }
                                )
                                .contextMenu {
                                    Button("搜索", systemImage: "magnifyingglass") {
                                        presentedSearchSource = library.source(id: entry.id)
                                    }
                                    Button(entry.enabledExplore ? "停用发现" : "启用发现", systemImage: "safari") {
                                        Task { await library.setExploreEnabled(!entry.enabledExplore, for: entry.id) }
                                    }
                                    Button("删除", systemImage: "trash", role: .destructive) {
                                        Task { await library.remove(sourceIDs: [entry.id]) }
                                    }
                                }
                            }
                        }
                        .onDelete { offsets in
                            let ids = Set(offsets.compactMap { displayed.indices.contains($0) ? displayed[$0].id : nil })
                            Task { await library.remove(sourceIDs: ids) }
                        }
                    } header: {
                        Text("\(displayed.count) 个书源")
                    } footer: {
                        Text("共 \(library.sources.count) 个书源，\(library.enabledCount) 个已启用")
                    }
                }
                .listStyle(.insetGrouped)
                .readingScrollContentBackgroundHidden()
                .background(ReadingTheme.groupedCanvas)
                .overlay {
                    if library.isWorking { ProgressView() }
                }
            }
        }
        .navigationTitle("书源")
        .background(ReadingTheme.canvas)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .onAppear { recomputeVisibleEntries(for: searchText) }
        .onChange(of: structuralQueryKey) { _ in
            recomputeVisibleEntries(for: searchText)
        }
        .task(id: searchText) {
            let query = searchText
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || library.catalogIndex.entries.count < 300 {
                recomputeVisibleEntries(for: query)
                return
            }
            do {
                try await Task.sleep(nanoseconds: 140_000_000)
            } catch { return }
            guard !Task.isCancelled else { return }
            let key = structuralQueryKey
            let index = library.catalogIndex
            let sort = SourceSortKey(storedValue: key.sortMode)
            let result = await Task.detached(priority: .userInitiated) {
                index.query(group: key.group, searchText: query, sort: sort, descending: key.sortDescending)
            }.value
            guard !Task.isCancelled, searchText == query, structuralQueryKey == key else { return }
            visibleEntries = result
            if isSelecting {
                selectedSourceIDs.formIntersection(Set(result.map(\.id)))
            }
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { presentedDetailSource != nil },
            set: { if !$0 { presentedDetailSource = nil } }
        )) {
            if let source = presentedDetailSource {
                SourceDetailView(source: source)
            }
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { presentedSearchSource != nil },
            set: { if !$0 { presentedSearchSource = nil } }
        )) {
            if let source = presentedSearchSource {
                SearchView(fixedSource: source)
            }
        }
        .readingNavigationDestination(isPresented: $showsBatchTest) {
            SourceBatchTestView()
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(isSelecting ? "完成" : "选择") {
                    isSelecting.toggle()
                    if !isSelecting { selectedSourceIDs.removeAll() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("更多", systemImage: "ellipsis") {
                    Button("新建书源", systemImage: "plus") { showsNewSource = true }
                    Button("二维码导入", systemImage: "qrcode.viewfinder") { showsQRImporter = true }
                    Button("从文件导入", systemImage: "doc.badge.plus", action: presentFileImporter)
                    textImportActions
                    Divider()
                    Button("测试书源", systemImage: "checkmark.circle") { showsBatchTest = true }
                    Button("管理分组", systemImage: "folder.badge.gearshape") { showsGroupManager = true }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("排序", systemImage: "arrow.up.arrow.down") {
                    Toggle("倒序", isOn: $sortDescending)
                    Picker("排序方式", selection: $sortMode) {
                        Text("手动排序").tag("manual")
                        Text("自动排序").tag("weight")
                        Text("按名称").tag("name")
                        Text("按网址").tag("url")
                        Text("按更新时间").tag("update")
                        Text("按响应时间").tag("respond")
                        Text("按启用状态").tag("enabled")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                HStack(spacing: 12) {
                    Button(!displayed.isEmpty && selectedSourceIDs.count == displayed.count ? "取消全选" : "全选") {
                        if !displayed.isEmpty && selectedSourceIDs.count == displayed.count {
                            selectedSourceIDs.removeAll()
                        } else {
                            selectedSourceIDs = Set(displayed.map(\.id))
                        }
                    }
                    .disabled(displayed.isEmpty)
                    Spacer()
                    Button("分组", systemImage: "folder") { showsBatchGroups = true }
                        .disabled(selectedSourceIDs.isEmpty)
                    Button("启用", systemImage: "checkmark.circle") {
                        Task { await library.setEnabled(true, for: selectedSourceIDs) }
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                    Button("停用", systemImage: "pause.circle") {
                        Task { await library.setEnabled(false, for: selectedSourceIDs) }
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                    Button("删除", systemImage: "trash", role: .destructive) { confirmsBatchDelete = true }
                        .disabled(selectedSourceIDs.isEmpty)
                }
                .labelStyle(.titleOnly)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .alert("删除所选书源？", isPresented: $confirmsBatchDelete) {
            Button("删除 \(selectedSourceIDs.count) 个", role: .destructive) {
                let ids = selectedSourceIDs
                selectedSourceIDs.removeAll()
                Task { await library.remove(sourceIDs: ids) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除已选的 \(selectedSourceIDs.count) 个书源，无法撤销。")
        }
        .sheet(isPresented: $showsNewSource) { SourceEditorView().environmentObject(library) }
        .sheet(isPresented: $showsGenerator) { ShibbolethGenerator(allowsTypeSelection: false) }
        .sheet(isPresented: $showsQRImporter) {
            QRCodeImportView { value in Task { await library.previewInput(value) } }
        }
        .sheet(isPresented: $showsTextImporter, onDismiss: {
            guard let pending = pendingTextImport else { return }
            pendingTextImport = nil
            Task {
                if pending.mode == 0 { await library.previewRemoteURL(pending.value) }
                else { await library.previewText(pending.value) }
            }
        }) {
            SourceTextImportView { mode, input in
                pendingTextImport = (mode, input)
                showsTextImporter = false
            }
        }
        .sheet(isPresented: $showsGroupManager) {
            SourceGroupManagerView().environmentObject(library)
        }
        .sheet(isPresented: $showsBatchGroups) {
            SourceBatchGroupView(sourceIDs: selectedSourceIDs).environmentObject(library)
        }
        .sheet(isPresented: $showsImporter, onDismiss: {
            importPickerHasDismissed = true
            previewPickedFilesWhenReady()
        }) {
            SourceFileImportPicker { files in
                pickedImportFiles = files
                showsImporter = false
                previewPickedFilesWhenReady()
            } onCancel: {
                showsImporter = false
            }
        }
    }

    @ViewBuilder private var textImportActions: some View {
        Button("URL 或粘贴 JSON", systemImage: "link.badge.plus") { showsTextImporter = true }
        Button("从剪贴板导入口令", systemImage: "doc.on.clipboard") { clipboard.read(for: .bookSource) }
        Button("生成阅读口令", systemImage: "square.and.arrow.up") { showsGenerator = true }
    }

    private func presentFileImporter() {
        pickedImportFiles = []
        importPickerHasDismissed = false
        showsImporter = true
    }

    private func previewPickedFilesWhenReady() {
        // Import-copy mode can dismiss before returning URLs. Other providers
        // return URLs first, so wait for both events instead of assuming order.
        guard importPickerHasDismissed, !pickedImportFiles.isEmpty else { return }
        let files = pickedImportFiles
        pickedImportFiles = []
        Task { await library.previewPickedFiles(files) }
    }
}

private struct SourceFileImportPicker: UIViewControllerRepresentable {
    let onPick: @MainActor ([SourceImportFile]) -> Void
    let onCancel: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Ask the provider to import copies, including JSON files whose provider
        // does not support opening documents in place. Multi-select gives Files
        // an explicit confirmation action for the selected files.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: SourceFileImportPicker

        init(parent: SourceFileImportPicker) { self.parent = parent }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            // Hold the picker grants before dismissing, until the model has
            // finished its coordinated background reads.
            parent.onPick(urls.map { SourceImportFile(url: $0) })
        }
    }
}

private struct SourceTextImportView: View {
    @Environment(\.dismiss) private var dismiss
    let onSubmit: (Int, String) -> Void
    @State private var mode = 0
    @State private var value = ""

    var body: some View {
        ReadingNavigationStack {
            Form {
                Picker("导入方式", selection: $mode) {
                    Text("URL").tag(0)
                    Text("粘贴 JSON").tag(1)
                }
                .pickerStyle(.segmented)

                Section(mode == 0 ? "书源 URL 或阅读口令" : "书源 JSON") {
                    if mode == 0 {
                        TextField("https://example.com/sources.json", text: $value)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                    } else {
                        SyntaxCodeEditor(text: $value, language: .json)
                            .frame(minHeight: 220)
                    }
                }
                Section {
                    Text("支持 JSON、URL 或阅读口令。导入前可预览并选择书源，地址相同的书源将被替换。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        onSubmit(mode, value)
                    }
                    .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct SourceRow: View {
    let entry: SourceCatalogIndex.Entry
    var showsToggle = true
    var showsDisclosure = false
    var onSelect: (() -> Void)? = nil
    let onEnabledChanged: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            rowLabel
            Spacer(minLength: 8)
            if showsToggle {
                Toggle("启用", isOn: Binding(
                    get: { entry.enabled },
                    set: { enabled in
                        Task { @MainActor in onEnabledChanged(enabled) }
                    }
                ))
                .labelsHidden()
                .tint(.green)
                .accessibilityLabel("启用\(entry.name)")
            }
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var rowLabel: some View {
        let label = HStack(spacing: 12) {
            Image(systemName: entry.enabled ? "network" : "wifi.slash")
                .font(.system(size: 20))
                .frame(width: 28)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name)
                    .font(.body)
                    .foregroundStyle(entry.enabled ? Color.primary : .secondary)
                Text(entry.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())

        if let onSelect {
            Button(action: onSelect) { label }
                .buttonStyle(.plain)
        } else {
            label
        }
    }
}

private struct SourceGroupManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: SourceLibraryModel
    @State private var newGroup = ""
    @State private var renaming: String?
    @State private var renamedValue = ""

    var body: some View {
        let groupCounts = library.groupCounts
        ReadingNavigationStack {
            List {
                Section("新建分组") {
                    HStack {
                        TextField("例如：文学", text: $newGroup)
                        Button("添加") {
                            let value = newGroup
                            newGroup = ""
                            let ungrouped = Set(library.catalogIndex.ungroupedEntries.map(\.id))
                            Task { await library.addGroup(value, to: ungrouped) }
                        }
                        .disabled(BookSource.parseGroups(newGroup).isEmpty)
                    }
                    Text("添加后，所有未分组的书源都会加入该分组。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(library.groups, id: \.self) { group in
                        HStack {
                            NavigationLink {
                                SourceGroupContentsView(group: group)
                            } label: {
                                HStack {
                                    Label(group, systemImage: "folder.fill")
                                    Spacer()
                                    Text("\(groupCounts[group, default: 0]) 个书源")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Menu {
                                Button("重命名", systemImage: "pencil") {
                                    renaming = group
                                    renamedValue = group
                                }
                                Button("删除分组", systemImage: "trash", role: .destructive) {
                                    Task { await library.deleteGroup(group) }
                                }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(group)分组操作")
                        }
                    }
                } header: {
                    Text("已有分组")
                } footer: {
                    Text("点击分组可查看其中的书源。")
                }
            }
            .navigationTitle("书源分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .readingTextInputAlert(
                "重命名分组",
                isPresented: Binding(
                    get: { renaming != nil },
                    set: { if !$0 { renaming = nil } }
                ),
                placeholder: "分组名称",
                text: $renamedValue,
                confirmTitle: "保存",
                onCancel: { renaming = nil },
                onConfirm: { name in
                    if let old = renaming { Task { await library.renameGroup(old, to: name) } }
                    renaming = nil
                }
            )
        }
    }
}

private struct SourceGroupContentsView: View {
    @EnvironmentObject private var library: SourceLibraryModel
    let group: String
    @State private var isSelecting = false
    @State private var selectedSourceIDs = Set<String>()
    @State private var confirmsBatchDelete = false
    @State private var presentedDetailSource: BookSource?

    private var entries: [SourceCatalogIndex.Entry] {
        library.entries(inGroup: group)
    }

    var body: some View {
        let items = entries
        let allSelected = !items.isEmpty && selectedSourceIDs.count == items.count
        List {
            Section {
                ForEach(items) { entry in
                    if isSelecting {
                        Button {
                            if !selectedSourceIDs.insert(entry.id).inserted { selectedSourceIDs.remove(entry.id) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selectedSourceIDs.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedSourceIDs.contains(entry.id) ? ReadingTheme.accent : .secondary)
                                SourceRow(entry: entry, showsToggle: false) { _ in }
                            }
                        }
                        .buttonStyle(.plain)
                    } else {
                        SourceRow(
                            entry: entry,
                            showsDisclosure: true,
                            onSelect: {
                                presentedDetailSource = library.source(id: entry.id)
                            },
                            onEnabledChanged: { enabled in
                                Task { await library.setEnabled(enabled, for: entry.id) }
                            }
                        )
                    }
                }
                .onDelete { offsets in
                    let ids = Set(offsets.compactMap { items.indices.contains($0) ? items[$0].id : nil })
                    Task { await library.remove(sourceIDs: ids) }
                }
                if items.isEmpty {
                    Text("该分组暂无书源")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("\(items.count) 个书源")
            }
        }
        .listStyle(.insetGrouped)
        .readingScrollContentBackgroundHidden()
        .background(ReadingTheme.groupedCanvas)
        .navigationTitle(group)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: library.catalogRevision) { _ in
            let valid = Set(entries.map(\.id))
            selectedSourceIDs.formIntersection(valid)
            if valid.isEmpty { isSelecting = false }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(isSelecting ? "完成" : "选择") {
                    isSelecting.toggle()
                    if !isSelecting { selectedSourceIDs.removeAll() }
                }
                .disabled(items.isEmpty && !isSelecting)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                HStack(spacing: 12) {
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected { selectedSourceIDs.removeAll() }
                        else { selectedSourceIDs = Set(items.map(\.id)) }
                    }
                    .disabled(items.isEmpty)
                    Spacer()
                    Button("移出分组") {
                        let ids = selectedSourceIDs
                        selectedSourceIDs.removeAll()
                        Task { await library.removeGroup(group, from: ids) }
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                    Button("启用") {
                        Task { await library.setEnabled(true, for: selectedSourceIDs) }
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                    Button("停用") {
                        Task { await library.setEnabled(false, for: selectedSourceIDs) }
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                    Button("删除", role: .destructive) {
                        confirmsBatchDelete = true
                    }
                    .disabled(selectedSourceIDs.isEmpty)
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .alert("删除所选书源？", isPresented: $confirmsBatchDelete) {
            Button("删除 \(selectedSourceIDs.count) 个", role: .destructive) {
                let ids = selectedSourceIDs
                selectedSourceIDs.removeAll()
                Task { await library.remove(sourceIDs: ids) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将永久删除已选的 \(selectedSourceIDs.count) 个书源，无法撤销。")
        }
        .readingNavigationDestination(isPresented: Binding(
            get: { presentedDetailSource != nil },
            set: { if !$0 { presentedDetailSource = nil } }
        )) {
            if let source = presentedDetailSource {
                SourceDetailView(source: source)
            }
        }
    }
}

private struct SourceBatchGroupView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: SourceLibraryModel
    let sourceIDs: Set<String>
    @State private var customGroup = ""

    var body: some View {
        ReadingNavigationStack {
            List {
                Section("已选择 \(sourceIDs.count) 个书源") {
                    HStack {
                        TextField("输入新分组", text: $customGroup)
                        Button("加入") {
                            let value = customGroup
                            customGroup = ""
                            Task { await library.addGroup(value, to: sourceIDs) }
                        }
                        .disabled(BookSource.parseGroups(customGroup).isEmpty)
                    }
                }
                Section("加入现有分组") {
                    ForEach(library.groups, id: \.self) { group in
                        Button { Task { await library.addGroup(group, to: sourceIDs) } } label: {
                            Label(group, systemImage: "folder.badge.plus")
                        }
                    }
                }
                Section("从分组移除") {
                    ForEach(library.groups, id: \.self) { group in
                        Button(role: .destructive) {
                            Task { await library.removeGroup(group, from: sourceIDs) }
                        } label: { Label(group, systemImage: "folder.badge.minus") }
                    }
                }
            }
            .navigationTitle("批量归组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct SourceDetailView: View {
    @EnvironmentObject private var library: SourceLibraryModel
    let source: BookSource
    @State private var showsEditor = false
    @State private var showsPixivLogin = false
    @State private var editedSourceID: String?
    private var current: BookSource { library.sources.first { $0.id == (editedSourceID ?? source.id) } ?? source }

    var body: some View {
        List {
            Section("基本信息") {
                ReadingLabeledContent("名称", value: current.bookSourceName)
                ReadingLabeledContent("地址", value: current.bookSourceUrl)
                ReadingLabeledContent("分组", value: current.bookSourceGroup ?? "未分组")
                ReadingLabeledContent("类型", value: String(current.bookSourceType))
            }
            Section("能力") {
                CapabilityRow(title: "搜索", available: current.searchUrl?.isEmpty == false)
                CapabilityRow(title: "发现", available: current.exploreUrl?.isEmpty == false)
                CapabilityRow(title: "详情", available: current.ruleBookInfo != nil)
                CapabilityRow(title: "目录", available: current.ruleToc != nil)
                CapabilityRow(title: "正文", available: current.ruleContent != nil)
            }
            Section("状态") {
                Toggle("启用书源", isOn: Binding(
                    get: { library.sources.first(where: { $0.id == current.id })?.enabled ?? current.enabled },
                    set: { value in Task { await library.setEnabled(value, for: current.id) } }
                ))
                Toggle("启用发现", isOn: Binding(
                    get: { library.sources.first(where: { $0.id == current.id })?.enabledExplore ?? current.enabledExplore },
                    set: { value in Task { await library.setExploreEnabled(value, for: current.id) } }
                ))
            }
            Section("兼容检查") {
                NavigationLink {
                    SearchView(fixedSource: current)
                } label: {
                    Label("搜索此书源", systemImage: "magnifyingglass")
                }
                NavigationLink {
                    SourceDebugView(source: current)
                } label: {
                    Label("运行端到端调试", systemImage: "stethoscope")
                }
                Text("使用你输入的关键词，逐步验证搜索、详情、目录和正文规则。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if current.offersLogin {
                Section("账户") {
                    if PixivDiscoveryWebsite(source: current) != nil {
                        Button("登录 Pixiv", systemImage: "key.fill") { showsPixivLogin = true }
                        Text("登录后可以在发现页浏览关注作品与账户可见的榜单。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        NavigationLink {
                            SourceLoginView(source: current)
                        } label: {
                            Label("登录此书源", systemImage: "key.fill")
                        }
                        Text("登录 Cookie 与阅读请求共享；若书源提供检测脚本，会在页面载入后自动验证。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if let comment = current.bookSourceComment, !comment.isEmpty {
                Section("说明") { Text(comment) }
            }
        }
        .navigationTitle(current.bookSourceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("编辑") { showsEditor = true }
            }
        }
        .sheet(isPresented: $showsEditor) {
            SourceEditorView(source: current) { editedSourceID = $0.id }.environmentObject(library)
        }
        .sheet(isPresented: $showsPixivLogin) {
            if let site = PixivDiscoveryWebsite(source: current) {
                ReadingWebBrowser(url: site.login(), close: { showsPixivLogin = false }).ignoresSafeArea()
            }
        }
    }
}

struct SourceImportReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: SourceLibraryModel
    let pending: SourceLibraryModel.PendingImport
    @State private var selectedIDs: Set<String>
    @State private var importError: String?
    @State private var isImporting = false
    @State private var keepOriginalName = false
    @State private var keepOriginalGroup = false
    @State private var keepOriginalEnabled = false
    @State private var showComments = false
    @State private var customGroup = ""
    @State private var addCustomGroup = true

    init(pending: SourceLibraryModel.PendingImport) {
        self.pending = pending
        _selectedIDs = State(initialValue: Set(pending.items.filter { $0.existing == nil || $0.state == "更新" }.map(\.id)))
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        importCountCard(
                            title: "有效",
                            count: pending.validCount,
                            color: .green,
                            systemImage: "checkmark.circle.fill"
                        )
                        importCountCard(
                            title: "失效",
                            count: pending.invalidCount,
                            color: .red,
                            systemImage: "xmark.circle.fill"
                        )
                        importCountCard(
                            title: "总计",
                            count: pending.totalCount,
                            color: .secondary,
                            systemImage: "doc.text.fill"
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))

                    Label("仅有效书源可被选择和导入", systemImage: "checkmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if !pending.items.isEmpty {
                    Section("导入设置") {
                        HStack {
                            TextField("自定义分组", text: $customGroup)
                            Toggle("追加", isOn: $addCustomGroup).labelsHidden()
                        }
                        Toggle("保留原名称", isOn: $keepOriginalName)
                        Toggle("保留原分组", isOn: $keepOriginalGroup)
                        Toggle("保留原启用状态", isOn: $keepOriginalEnabled)
                        Toggle("显示书源备注", isOn: $showComments)
                    }
                }

                Section("有效书源（\(pending.validCount)）") {
                    ForEach(pending.items) { item in
                        Button {
                            if !selectedIDs.insert(item.id).inserted { selectedIDs.remove(item.id) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: selectedIDs.contains(item.id) ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(selectedIDs.contains(item.id) ? ReadingTheme.accent : .secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.source.bookSourceName).foregroundStyle(.primary)
                                    HStack {
                                        Text(item.state)
                                            .font(.caption.bold())
                                            .foregroundStyle(item.state == "新增" ? .green : item.state == "更新" ? .orange : .secondary)
                                        Text(item.source.bookSourceUrl)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    if showComments, let comment = item.source.bookSourceComment, !comment.isEmpty {
                                        Text(comment).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }

                if !pending.invalidItems.isEmpty {
                    Section("失效书源（\(pending.invalidCount)）") {
                        ForEach(pending.invalidItems) { item in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.red)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.source.bookSourceName.isEmpty ? "未命名书源" : item.source.bookSourceName)
                                        .foregroundStyle(.primary)
                                    if !item.source.bookSourceUrl.isEmpty {
                                        Text(item.source.bookSourceUrl)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Text(item.issues.map(\.message).joined(separator: "；"))
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("书源导入预检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        library.cancelPendingImport()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("选择") {
                        Button("全选") { selectedIDs = Set(pending.items.map(\.id)) }
                        Button("取消全选") { selectedIDs.removeAll() }
                        Button("仅选择新增") {
                            selectedIDs = Set(pending.items.filter { $0.existing == nil }.map(\.id))
                        }
                        Button("仅选择更新") {
                            selectedIDs = Set(pending.items.filter { $0.existing != nil }.map(\.id))
                        }
                    }
                    .disabled(pending.items.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        let ids = selectedIDs
                        isImporting = true
                        Task {
                            await library.commitPendingImport(
                                selectedIDs: ids,
                                keepOriginalName: keepOriginalName,
                                keepOriginalGroup: keepOriginalGroup,
                                keepOriginalEnabled: keepOriginalEnabled,
                                customGroup: customGroup.isEmpty ? nil : customGroup,
                                addCustomGroup: addCustomGroup
                            )
                            isImporting = false
                            if library.pendingImport == nil { dismiss() }
                            else {
                                let message = library.notice?.detail ?? "保存失败，请重试"
                                library.notice = nil
                                importError = message
                            }
                        }
                    }
                    .disabled(selectedIDs.isEmpty || isImporting)
                }
            }
        }
        .interactiveDismissDisabled()
        .alert("导入保存失败", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(importError ?? "") }
    }

    private func importCountCard(
        title: String,
        count: Int,
        color: Color,
        systemImage: String
    ) -> some View {
        VStack(spacing: 5) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            Text("\(count)")
                .font(.title2.bold())
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CapabilityRow: View {
    let title: String
    let available: Bool

    var body: some View {
        ReadingLabeledContent(title) {
            Image(systemName: available ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(available ? .green : .secondary)
                .accessibilityLabel(available ? "已配置" : "未配置")
        }
    }
}
