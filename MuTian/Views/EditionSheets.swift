import SwiftUI

struct EditionSheetRequest: Identifiable {
    enum Mode { case formats, volumes, metadata }
    let id = UUID()
    let mode: Mode
    let targets: [Book]
    var manualSelection = false
}

struct EditionSheet: View {
    let request: EditionSheetRequest

    var body: some View {
        switch request.mode {
        case .formats: FormatReviewSheet(request: request)
        case .volumes: VolumeOrderSheet(targets: request.targets)
        case .metadata: PublicationReviewSheet(targets: request.targets)
        }
    }
}

private struct FormatReviewSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let request: EditionSheetRequest
    @State private var candidates: [FormatCandidate] = []
    @State private var checked: Set<UUID> = []
    @State private var includeSeparated = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("关联同版格式").font(.title2)
            HStack {
                Text("\(candidates.count) 组候选，已选 \(checked.count) 组")
                Spacer()
                Toggle("显示已拆开的组合", isOn: $includeSeparated).toggleStyle(.checkbox)
            }
            if candidates.isEmpty {
                ContentUnavailableView("没有多格式候选", systemImage: "doc.on.doc", description: Text("可按住 ⌘ 选中同一版本的文件，再打开关联窗口。"))
            } else {
                List(candidates) { group in
                    VStack(alignment: .leading, spacing: 5) {
                        Toggle(group.files[0].displayTitle, isOn: Binding(get: { checked.contains(group.id) }, set: {
                            if $0 { checked.insert(group.id) } else { checked.remove(group.id) }
                        })).toggleStyle(.checkbox).disabled(!group.conflicts.isEmpty)
                        Text(group.reason + (group.wasSeparated ? " · 曾手动拆开" : "")).font(.caption)
                        ForEach(group.conflicts, id: \.self) { Text($0).foregroundStyle(.orange).textSelection(.enabled) }
                        ForEach(group.files) { file in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(file.formatName).font(.caption.monospaced()).frame(width: 40, alignment: .leading)
                                    Text(file.localPath).lineLimit(1).truncationMode(.head).help(file.localPath)
                                }
                                let details = [file.author, file.translator.map { $0 + " 译" } ?? "", file.publisherText, file.publicationYearText, file.edition, file.volumeText, file.isbnText].filter { !$0.isEmpty }
                                if !details.isEmpty { Text(details.joined(separator: " · ")).textSelection(.enabled) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.secondary) }
            HStack {
                Button("勾选同目录同名组") {
                    checked.formUnion(candidates.filter { $0.reason == "同目录、同文件名" && $0.conflicts.isEmpty && !$0.wasSeparated }.map(\.id))
                }
                Button("清空") { checked.removeAll() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认关联") {
                    if store.linkFormats(candidates.filter { checked.contains($0.id) }.map(\.ids)) { dismiss() }
                    else { error = store.lastImportMessage.contains("备份") ? store.lastImportMessage : "书目或分组已变化，请重新打开核对。" }
                }.disabled(checked.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(minWidth: 640, minHeight: 400)
        .task(id: includeSeparated) {
            checked.removeAll()
            candidates = store.formatCandidates(for: request.targets, includeSeparated: includeSeparated)
            if candidates.isEmpty && request.manualSelection {
                let files = request.targets.flatMap { store.editionFiles(for: $0) }
                let ids = Set(files.map(\.id))
                let separated = files.contains { !($0.separatedFormatIDs ?? []).isDisjoint(with: ids) }
                if (!separated || includeSeparated), Set(files.map(\.formatName)).count > 1, request.targets.count > 1 {
                    candidates = [FormatCandidate(files: EditionCatalog.orderedFiles(files), reason: "手动选择，请核对版本",
                                                  conflicts: EditionCatalog.conflicts(in: files), wasSeparated: separated)]
                }
            }
        }
    }
}

private struct VolumeOrderSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let targets: [Book]
    @State private var ordered: [Book] = []
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("编排分册").font(.title2)
            List {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, book in
                    HStack {
                        Text("\(index + 1)").monospacedDigit().frame(width: 28)
                        Text(book.displayTitle).lineLimit(2).help(book.localPath)
                        Spacer()
                        Button { ordered.swapAt(index, index - 1) } label: { Image(systemName: "chevron.up") }.disabled(index == 0).help("提前一册")
                        Button { ordered.swapAt(index, index + 1) } label: { Image(systemName: "chevron.down") }.disabled(index == ordered.count - 1).help("推后一册")
                    }.buttonStyle(.borderless)
                }
            }
            if !error.isEmpty { Text(error) }
            HStack {
                if let set = targets.first?.volumeSetID, targets.allSatisfy({ $0.volumeSetID == set }) {
                    Button("解除分册关联") {
                        if store.dissolveVolumeSet(set) { dismiss() } else { error = "无法解除分册关联，请检查备份或扫描状态。" }
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存册序") {
                    if store.arrangeVolumes(ordered.map(\.id)) { dismiss() }
                    else { error = "无法保存。请确认已选中原套书全部分册，并检查备份或扫描状态。" }
                }.disabled(ordered.count < 2).keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(minWidth: 520, minHeight: 340)
        .onAppear { ordered = EditionCatalog.orderedVolumes(targets) }
    }
}

private struct PublicationReviewSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let targets: [Book]
    @State private var review: ProposalReview?

    var body: some View {
        VStack {
            if let review { ProposalReviewSheet(review: review) }
            else {
                VStack(spacing: 16) {
                    ProgressView("正在读取 \(targets.count) 条书目的出版信息…")
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                }.frame(width: 460, height: 220)
            }
        }.task {
            let inputs = targets.map { PublicationMetadata.Input(book: $0, files: store.editionFiles(for: $0), roots: store.roots) }
            let work = Task.detached(priority: .userInitiated) { PublicationMetadata.review(inputs) }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            review = ProposalReview(kind: .publication, proposals: result.proposals, issues: result.issues)
        }
    }
}
