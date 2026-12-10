import AppKit
import SwiftUI

struct LibraryMaintenanceView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var section = "扫描记录"
    @State private var category = "新增"
    @State private var selectedReport: UUID?
    @State private var groups: [SuspectedCopies] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("核对内容", selection: $section) {
                ForEach(["扫描记录", "失联书目", "疑似副本"], id: \.self) { Text($0) }
            }.pickerStyle(.segmented)
            switch section {
            case "扫描记录":
                if let report = store.scanHistory.first(where: { $0.id == selectedReport }) ?? store.scanReport {
                    Picker("扫描批次", selection: Binding(get: { report.id }, set: { selectedReport = $0 })) {
                        ForEach(store.scanHistory) { item in
                            let roots = item.locations.map { URL(fileURLWithPath: $0).lastPathComponent }
                            Text(item.date.formatted(date: .abbreviated, time: .standard) + " · " + roots.joined(separator: "、")).tag(item.id)
                        }
                    }
                    Text("可见文件 \(report.fileCount) 个 · 本次收录 \(report.includedCount) · 待确认 \(report.deferred.count) · 跳过 \(report.skipped.count)")
                    let categories = reportCategories(report)
                    Picker("明细", selection: $category) {
                        ForEach(categories, id: \.name) { group in
                            Text("\(group.name)（\(group.rows.count)）").tag(group.name)
                        }
                    }
                    let rows = categories.first(where: { $0.name == category })?.rows ?? [:]
                    if rows.isEmpty { placeholder("本次没有对应项目") }
                    else {
                        List(rows.sorted { $0.key < $1.key }, id: \.key) { item in
                            pathRow(item.key, detail: item.value)
                        }
                    }
                } else { placeholder("导入或重新扫描后，在这里查看本次结果。") }
            case "失联书目":
                let missing = store.books.filter { $0.fileMissing == true }
                if missing.isEmpty { placeholder("当前没有标记为失联的书目") }
                else {
                    List(missing) { book in
                        HStack {
                            pathRow(book.localPath, detail: book.title)
                            Spacer()
                            Button("重新定位…") { store.relocateFile(for: book) }
                        }
                    }
                }
                if !store.lastImportMessage.isEmpty { Text(store.lastImportMessage).font(.caption) }
            default:
                Text("已扫描的同格式、同大小文件列为候选。点“比较内容”可逐份校验 SHA-256。").font(.callout)
                if groups.isEmpty { placeholder("当前没有同格式、同大小的候选文件") }
                else { List(groups) { group in CopyComparisonRow(group: group) } }
            }
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(18)
        .frame(minWidth: 690, minHeight: 440)
        .onChange(of: section, initial: true) { _, value in
            if value == "疑似副本" { groups = SuspectedCopies.groups(in: store.books) }
        }
    }

    private func reportCategories(_ report: ScanReport) -> [(name: String, rows: [String: String])] {
        func paths(_ set: Set<String>) -> [String: String] {
            Dictionary(uniqueKeysWithValues: set.map { ($0, "") })
        }
        return [("新增", paths(report.added)), ("修改", paths(report.modified)), ("失联", paths(report.missing)),
                ("找回", paths(report.restored)), ("移动", report.moved), ("待确认", report.deferred),
                ("跳过", report.skipped), ("跳过的目录或程序包", paths(report.packages)), ("未完整扫描", paths(report.unavailable))]
    }

    private func placeholder(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pathRow(_ path: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(path).textSelection(.enabled)
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
    }
}

private struct CopyComparisonRow: View {
    let group: SuspectedCopies
    @State private var checking = false
    @State private var results: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("\(group.id.format) · \(group.id.bytes.formatted()) 字节 · \(group.files.count) 份")
                Spacer()
                Button(checking ? "校验中…" : "比较内容") { checking = true }.disabled(checking)
            }
            ForEach(group.files) { book in
                HStack {
                    VStack(alignment: .leading) {
                        Text(book.localPath).font(.caption).textSelection(.enabled)
                        if let label = results[book.localPath] { Text(label).font(.caption.bold()) }
                    }
                    Spacer()
                    Button("定位") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: book.localPath)]) }
                }
            }
        }
        .padding(.vertical, 4)
        .task(id: checking) {
            guard checking else { return }
            let task = Task.detached(priority: .utility) { group.compareContents() }
            let labels = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            if !Task.isCancelled { results = labels; checking = false }
        }
    }
}
