import SwiftUI

struct ImportBooksButton: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.openWindow) private var openWindow
    var title = "导入"
    var location: LibraryRoot?

    var body: some View {
        Button {
            let urls = location.map { [URL(fileURLWithPath: $0.path)] } ?? store.chooseImportLocations()
            guard let first = urls.first else { return }
            let initial = LibraryRoot.owning(first.standardizedFileURL.path, in: store.roots)?.kind ?? store.catalogScope ?? .modern
            store.importRequest = ImportRequest(urls: urls, initialKind: initial)
            openWindow(id: "import-books")
        } label: {
            Label(title, systemImage: "square.and.arrow.down")
        }
        .disabled(store.isScanning)
    }
}

struct ImportBooksWindow: View {
    @EnvironmentObject private var store: LibraryStore

    var body: some View {
        if let request = store.importRequest {
            ImportBooksView(request: request).id(request.id)
        } else {
            ImportBooksButton(title: "选择图书文件或文件夹…")
        }
    }
}

private struct PreviewRow: Identifiable {
    let id: String
    let name: String
    let location: String
    let status: String
    let selectable: Bool
}

private struct ImportBooksView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let request: ImportRequest
    @State private var kind: CatalogKind
    @State private var preview: ImportPreview?
    @State private var selected: Set<String> = []
    @State private var rows: [PreviewRow] = []
    @State private var refresh = UUID()
    @State private var message = ""

    init(request: ImportRequest) {
        self.request = request
        _kind = State(initialValue: request.initialKind)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.urls.map(\.lastPathComponent).joined(separator: "、"))
                .font(.headline).lineLimit(2)
            Picker("位置默认编目", selection: $kind) {
                ForEach(CatalogKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("子目录已设的规则优先。取消勾选会跳过本次及以后的扫描，已收录的书目保留。")
                .font(.callout).foregroundStyle(.secondary)
            if let preview {
                List(rows) { row in
                    HStack {
                        if row.selectable {
                            Toggle(row.name, isOn: Binding(get: { selected.contains(row.id) }, set: { checked in
                                if checked { selected.insert(row.id) } else { selected.remove(row.id) }
                            })).labelsHidden().toggleStyle(.checkbox)
                        } else { Image(systemName: "minus").foregroundStyle(.secondary) }
                        VStack(alignment: .leading) {
                            Text(row.name).lineLimit(1)
                            Text(row.location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                        Spacer()
                        Text(row.status).font(.caption).foregroundStyle(.secondary)
                    }.help(row.id)
                }
                Text("已选 \\(selected.count) 项，共列出 \\(rows.count) 项" + (preview.results.contains { !$0.isComplete } ? " · 部分位置未能完整扫描" : ""))
            } else {
                ProgressView("正在扫描…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            HStack {
                Button("重新预览") { preview = nil; refresh = UUID() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认导入") {
                    if let preview, store.confirm(preview, selecting: selected) {
                        store.searchText = ""
                        store.catalogScope = kind
                        if kind == .modern, request.urls.count == 1, let path = request.urls.first?.standardizedFileURL.path,
                           store.modernDirectories.counts[path] != nil {
                            store.sidebarSelection = .folder(path)
                        }
                        dismiss()
                    } else { message = "资料库已变化或正在扫描，请重新预览。" }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(preview == nil || store.isScanning || preview?.results.contains(where: { !$0.isComplete }) == true || (rows.allSatisfy { !$0.selectable } && preview?.results.allSatisfy { $0.directories.isEmpty } == true))
            }
        }
        .padding(20)
        .frame(minWidth: 540, minHeight: 360)
        .onChange(of: kind) { _, _ in preview = nil; refresh = UUID() }
        .task(id: refresh) {
            let result = await store.makePreview(urls: request.urls, kind: kind)
            guard !Task.isCancelled else { return }
            let existing = Set(store.books.map(\.localPath))
            var items: [String: PreviewRow] = [:]
            for scan in result.results {
                for book in scan.books {
                    let path = book.localPath
                    let state = existing.contains(path) ? "已收录" : (scan.reviewReasons[path] == nil ? "新增" : "待确认")
                    items[path] = PreviewRow(id: path, name: book.displayTitle, location: path,
                                             status: [state, scan.reviewReasons[path]].compactMap { $0 }.joined(separator: " · "), selectable: true)
                }
                for (path, reason) in scan.skipped {
                    items[path] = PreviewRow(id: path, name: URL(fileURLWithPath: path).lastPathComponent,
                                             location: path, status: "跳过 · " + reason, selectable: false)
                }
            }
            rows = items.values.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
            selected = result.defaultSelection
            preview = result
            message = ""
        }
    }
}
