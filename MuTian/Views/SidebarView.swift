import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var downloadStore: DownloadTaskStore
    @State private var expandedClassificationIDs: Set<String> = []
    @State private var expandedDirectoryPaths: Set<String> = []
    @State private var renamingSeries: String?
    @State private var newSeriesName = ""

    var body: some View {
        let summary = libraryStore.browseSummary

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Section {
                    scopeRow(nil, title: "全部馆藏", icon: "books.vertical")
                    scopeRow(.classic, title: "古籍", icon: "book.closed")
                    scopeRow(.modern, title: "现代图书", icon: "book")
                    SidebarNavRow(
                        title: "收藏",
                        systemImage: "star",
                        count: summary.favoriteCount
                    )
                    .sidebarDestination(.favorites, in: libraryStore)
                    SidebarNavRow(title: "下载", systemImage: "arrow.down.circle") {
                        if downloadStore.hasRunningTasks {
                            ProgressView()
                                .controlSize(.mini)
                                .help("有下载任务正在运行")
                        }
                    }
                    .sidebarDestination(.downloads, in: libraryStore)
                    SidebarNavRow(title: "统计", systemImage: "chart.bar")
                        .sidebarDestination(.statistics, in: libraryStore)
                }

                if libraryStore.catalogScope == .modern {
                    let tree = libraryStore.modernDirectories
                    if let locations = tree.children[""] {
                        Section {
                            ForEach(locations, id: \.self) { path in
                                DirectoryRow(path: path, tree: tree, expandedPaths: $expandedDirectoryPaths)
                            }
                        } header: { sidebarHeading("原文件夹") }
                    }
                } else {
                    let counts = summary.classificationCounts
                    Section {
                        ForEach(libraryStore.children(of: nil)) { node in
                            ClassificationSidebarRow(
                                node: node,
                                counts: counts,
                                expandedClassificationIDs: $expandedClassificationIDs
                            )
                        }
                    } header: {
                        sidebarHeading("四库")
                    }
                }

                let series = summary.series
                if !series.isEmpty {
                    Section {
                        ForEach(series, id: \.name) { item in
                            SidebarNavRow(title: item.name, systemImage: "square.stack", count: item.count)
                                .lineLimit(1)
                                .help(item.name)
                                .sidebarDestination(.series(item.name), in: libraryStore)
                                .contextMenu {
                                    Button("重命名丛书…") {
                                        newSeriesName = item.name
                                        renamingSeries = item.name
                                    }
                                    Button("移出丛书（\(item.count) 部）") {
                                        libraryStore.renameSeries(item.name, to: "")
                                    }
                                }
                        }
                    } header: {
                        sidebarHeading("丛书")
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .alert("重命名丛书", isPresented: Binding(
            get: { renamingSeries != nil },
            set: { if !$0 { renamingSeries = nil } }
        )) {
            TextField("丛书名", text: $newSeriesName)
            Button("取消", role: .cancel) { renamingSeries = nil }
            Button("重命名") {
                if let old = renamingSeries {
                    libraryStore.renameSeries(old, to: newSeriesName.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                renamingSeries = nil
            }
        } message: {
            Text("该丛书下的所有书目会一起改名；两部丛书改成同名即合并。")
        }
        .background(MuTianTheme.sidebarBackground)
        .navigationTitle("木天")
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                SidebarBrandHeader()
                SidebarStatusStrip()
            }
            .background(MuTianTheme.sidebarBackground)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarFoldersFooter()
        }
        .onAppear(perform: expandSelectedSection)
        .onChange(of: libraryStore.sidebarSelection) { _, _ in
            expandSelectedSection()
        }
    }

    private func sidebarHeading(_ title: String) -> some View {
        Text(title)
            .font(.song(11, weight: .semibold))
            .tracking(3)
            .foregroundStyle(.secondary)
            .padding(.leading, 16)
            .padding(.top, 14)
            .padding(.bottom, 5)
            .accessibilityAddTraits(.isHeader)
    }

    private func scopeRow(_ scope: CatalogKind?, title: String, icon: String) -> some View {
        let selected = libraryStore.catalogScope == scope && libraryStore.sidebarSelection == .all
        return SidebarButton(isSelected: selected) {
            if !selected { libraryStore.catalogScope = scope }
        } label: {
            SidebarNavRow(title: title, systemImage: icon, count: scope == nil ? libraryStore.catalogCount : 0)
        }
    }

    private func expandSelectedSection() {
        guard case .classification(let id) = libraryStore.sidebarSelection,
              let top = topAncestorID(of: id) else { return }
        expandedClassificationIDs = [top]
    }

    private func topAncestorID(of id: String) -> String? {
        var current = libraryStore.classifications.first { $0.id == id }
        while let parentID = current?.parentID {
            current = libraryStore.classifications.first { $0.id == parentID }
        }
        return current?.id
    }
}

private struct DirectoryRow: View {
    @EnvironmentObject private var store: LibraryStore
    let path: String
    let tree: LibraryDirectories
    @Binding var expandedPaths: Set<String>
    var depth = 0

    var body: some View {
        let name = (path as NSString).lastPathComponent
        let children = tree.children[path] ?? []
        SidebarNavRow(title: name, systemImage: "folder", count: tree.counts[path] ?? 0)
            .lineLimit(1)
            .help(path)
            .sidebarDestination(.folder(path), in: store, depth: depth, disclosure: children.isEmpty ? nil :
                SidebarDisclosure(title: name, expanded: expandedPaths.contains(path)) { toggle(path, in: &expandedPaths) })
        if expandedPaths.contains(path) {
            ForEach(children, id: \.self) { child in
                DirectoryRow(path: child, tree: tree, expandedPaths: $expandedPaths, depth: depth + 1)
            }
        }
    }
}

private func toggle(_ key: String, in expanded: inout Set<String>) {
    if !expanded.insert(key).inserted { expanded.remove(key) }
}

private struct SidebarBrandHeader: View {
    var body: some View {
        HStack(spacing: 11) {
            SealMark(text: "木天", size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text("木天")
                    .font(.song(18, weight: .bold))
                    .tracking(3)
                    .foregroundStyle(MuTianTheme.ink)
                Text("电子书库")
                    .font(.system(size: 10))
                    .tracking(2.5)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("木天 电子书库")
    }
}

private struct SidebarCount: View {
    let value: Int

    var body: some View {
        if value > 0 {
            Text(value.formatted())
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
    }
}

private struct SidebarNavRow<Accessory: View>: View {
    let title: String
    let systemImage: String
    var count: Int = 0
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(MuTianTheme.ink.opacity(0.62))
                .frame(width: 20)
            Text(title)
                .font(.song(14, weight: .medium))
                .foregroundStyle(MuTianTheme.ink)
            Spacer(minLength: 4)
            accessory
            SidebarCount(value: count)
        }
        .padding(.vertical, 2)
    }
}

extension SidebarNavRow where Accessory == EmptyView {
    init(title: String, systemImage: String, count: Int = 0) {
        self.init(title: title, systemImage: systemImage, count: count) { EmptyView() }
    }
}

private struct SidebarDisclosure {
    let title: String
    let expanded: Bool
    let toggle: () -> Void
}

/// The disclosure and navigation buttons share the row with no gaps. Hover stays local to the row.
private struct SidebarButton<Label: View>: View {
    var isSelected = false
    var minHeight: CGFloat = 32
    var depth = 0
    var disclosure: SidebarDisclosure?
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var isHovered = false

    var body: some View {
        let indent = CGFloat(depth) * 12
        HStack(spacing: 0) {
            if let disclosure {
                Button(action: disclosure.toggle) {
                    Image(systemName: disclosure.expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, indent)
                        .frame(width: 24 + indent, height: minHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel((disclosure.expanded ? "收起" : "展开") + disclosure.title)
            }
            Button(action: action) {
                label
                    .padding(.leading, disclosure == nil ? 16 + indent : 0)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .buttonStyle(.plain)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(MuTianTheme.ink.opacity(isHovered ? 0.09 : (isSelected ? 0.075 : 0)))
                .overlay(alignment: .leading) {
                    if isSelected {
                        Capsule().fill(MuTianTheme.cinnabar)
                            .frame(width: 3).padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 4)
        }
        .onHover { isHovered = $0 }
    }
}

private extension View {
    @MainActor
    func sidebarDestination(_ destination: SidebarSelection, in store: LibraryStore, depth: Int = 0,
                            disclosure: SidebarDisclosure? = nil) -> some View {
        SidebarButton(isSelected: store.sidebarSelection == destination, depth: depth, disclosure: disclosure) {
            if store.sidebarSelection != destination { store.sidebarSelection = destination }
        } label: { self }
    }
}

private struct SidebarStatusStrip: View {
    @EnvironmentObject private var libraryStore: LibraryStore

    var body: some View {
        let hasContent = libraryStore.isScanning
            || libraryStore.loadError != nil
            || libraryStore.saveError != nil
            || !libraryStore.lastImportMessage.isEmpty

        VStack(spacing: 0) {
            if hasContent {
                strip
            }
        }
        .task(id: dismissKey) { await autoDismiss() }
    }

    private var strip: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = libraryStore.saveError {
                Text(error)
                    .foregroundStyle(MuTianTheme.cinnabar)
                    .lineLimit(3)
                Button("重试保存") { libraryStore.flush() }
                    .controlSize(.small)
            }
            if libraryStore.loadError != nil {
                Button("从备份恢复资料库…") { libraryStore.presentRecoveryPanel() }
                    .controlSize(.small)
            }
            if libraryStore.isScanning || !libraryStore.lastImportMessage.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if libraryStore.isScanning {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(libraryStore.lastImportMessage)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(libraryStore.lastImportMessage)
                    Spacer(minLength: 0)
                    if !libraryStore.isScanning {
                        Button {
                            libraryStore.lastImportMessage = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tertiary)
                        .help("关闭提示")
                    }
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
        .transition(.opacity)
    }

    private var dismissKey: String {
        "\(libraryStore.isScanning)|\(libraryStore.lastImportMessage)"
    }

    private func autoDismiss() async {
        let message = libraryStore.lastImportMessage
        guard !libraryStore.isScanning, !message.isEmpty else { return }
        let isWarning = ["失败", "无法", "不可用"].contains { message.contains($0) }
        try? await Task.sleep(for: .seconds(isWarning ? 12 : 5))
        guard !Task.isCancelled, !libraryStore.isScanning, libraryStore.lastImportMessage == message else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            libraryStore.lastImportMessage = ""
        }
    }
}

private struct SidebarFoldersFooter: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        SidebarButton(minHeight: 39) {
            openWindow(id: LibraryFoldersWindow.id)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(MuTianTheme.ink.opacity(0.62))
                    .frame(width: 20)
                Text("资料库文件夹")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("\(libraryStore.roots.count)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
        }
        .help("查看资料库来自哪些文件夹，添加或移除位置（⇧⌘L）")
        .background(MuTianTheme.sidebarBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(MuTianTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 12)
        }
    }
}

private struct ClassificationSidebarRow: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    let node: Classification
    let counts: [String: Int]
    @Binding var expandedClassificationIDs: Set<String>

    var depth = 0

    var body: some View {
        let children = libraryStore.children(of: node.id)
        let expanded = expandedClassificationIDs.contains(node.id)
        rowLabel.sidebarDestination(.classification(node.id), in: libraryStore, depth: depth, disclosure: children.isEmpty ? nil :
            SidebarDisclosure(title: node.name, expanded: expanded) { toggle(node.id, in: &expandedClassificationIDs) })
        if expanded {
            ForEach(children) { child in
                ClassificationSidebarRow(node: child, counts: counts, expandedClassificationIDs: $expandedClassificationIDs, depth: depth + 1)
            }
        }
    }

    private var rowLabel: some View {
        HStack(spacing: 9) {
            if node.parentID == nil {
                SealMark(
                    text: MuTianTheme.sectionGlyph(forClassificationID: node.id, name: node.name),
                    color: MuTianTheme.sealColor(forClassificationID: node.id),
                    size: 18
                )
                .frame(width: 20)
                Text(node.name)
                    .font(.song(14, weight: .medium))
                    .foregroundStyle(MuTianTheme.ink)
            } else {
                Text(node.name)
                    .font(.system(size: 13))
                    .foregroundStyle(MuTianTheme.ink.opacity(0.86))
            }
            Spacer(minLength: 4)
            SidebarCount(value: counts[node.id, default: 0])
        }
        .lineLimit(1)
        .padding(.vertical, node.parentID == nil ? 2 : 0)
    }

}
