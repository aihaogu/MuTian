import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class LibraryStore: ObservableObject {
    private var isLoading = false
    private let libraryFile: URL
    private let scanner: @Sendable (URL, [LibraryRoot], [String: CatalogKind], [String: Book]) -> ScanResult
    private var importTail: Task<LibraryImportResult, Never>?
    private var importToken: UUID?
    private var activeScan: Task<[ScanResult], Never>?
    @Published private(set) var scanHistory: [ScanReport] = []
    var scanReport: ScanReport? { scanHistory.first }
    private var indexedByPath: [String: Book] {
        Dictionary(books.map { ($0.localPath, $0) }, uniquingKeysWith: { first, _ in first })
    }
    func cancelScan() { activeScan?.cancel() }
    @Published private(set) var loadError: String?
    @Published private(set) var saveError: String?
    private lazy var writer = SnapshotWriter<LibrarySnapshot>(url: libraryFile) { [weak self] error in
        Task { @MainActor [weak self] in self?.saveError = error }
    }
    @Published var books: [Book] = [] {
        didSet {
            invalidateBrowseData()
            if sortOrderChanged(from: oldValue) { sortedIndices = nil }
            save()
        }
    }
    @Published var roots: [LibraryRoot] = [] {
        didSet {
            rootsBySpecificity = roots.sorted { $0.path.count > $1.path.count }
            pathKinds.removeAll()
            invalidateBrowseData()
            save()
        }
    }
    @Published var classifications: [Classification] = ClassificationSeed.all {
        didSet { summaries.removeAll(); filterCache = nil; batchCache = nil }
    }
    @Published var selectedBookID: UUID?
    /// ⌘-click multi-selection for batch editing.
    @Published var checkedBookIDs: Set<UUID> = []
    @Published var isBookDetailVisible: Bool = false
    @Published var sidebarSelection: SidebarSelection = .all
    @Published var catalogScope: CatalogKind? {
        didSet {
            if sidebarSelection != .all { sidebarSelection = .all }
            syncSelectionWithFilter()
        }
    }
    @Published var importRequest: ImportRequest?
    @Published var searchText: String = ""
    @Published var isScanning: Bool = false
    @Published var lastImportMessage: String = ""

    // MARK: Derived-data caches
    // Every @Published change re-renders all views that observe the store, and several of them
    // read the filtered list. These caches keep that to one filter pass per actual change.

    private var booksRevision = 0
    private struct FilterKey: Equatable {
        let revision: Int
        let scope: CatalogKind?
        let selection: SidebarSelection
        let query: String
        let classificationCount: Int
    }
    private var scopeCache: [CatalogKind: [Book]] = [:]
    private var orderedRows: [CatalogKind?: [Book]] = [:]
    private var summaries: [CatalogKind?: LibraryBrowseSummary] = [:]
    private var rootsBySpecificity: [LibraryRoot] = []
    private var pathKinds: [String: CatalogKind] = [:]
    private var directoryCache: (revision: Int, tree: LibraryDirectories)?
    private var batchCache: (filter: FilterKey, checked: Set<UUID>, total: Int, modern: Int)?
    private var filterCache: (key: FilterKey, rows: [Book])?
    private var sortedIndices: [Int]?
    private var publishersCache: (revision: Int, value: [String])?
    private func invalidateBrowseData() {
        booksRevision &+= 1
        orderedRows.removeAll()
        scopeCache.removeAll()
        summaries.removeAll()
    }

    private func sortOrderChanged(from old: [Book]) -> Bool {
        guard old.count == books.count else { return true }
        for (lhs, rhs) in zip(old, books) where lhs.id != rhs.id || lhs.title != rhs.title || lhs.volume != rhs.volume {
            return true
        }
        return false
    }

    private func sortedEditionRows(in scope: CatalogKind?) -> [Book] {
        if let cached = orderedRows[scope] { return cached }
        let rows: [Book]
        if let scope {
            rows = sortedEditionRows(in: nil).filter { kind(of: $0) == scope }
        } else {
            let files = books
            if sortedIndices == nil {
                sortedIndices = files.indices.sorted { left, right in
                    let order = files[left].title.localizedStandardCompare(files[right].title)
                    if order != .orderedSame { return order == .orderedAscending }
                    return files[left].volumeText.localizedStandardCompare(files[right].volumeText) == .orderedAscending
                }
            }
            let groups = editionGroups
            rows = (sortedIndices ?? []).compactMap { index in
                let file = files[index]
                if let id = file.editionGroupID, let primary = groups[id]?.first,
                   primary.id != file.id, kind(of: file) == .modern { return nil }
                return file
            }
        }
        orderedRows[scope] = rows
        return rows
    }

    init(libraryFile: URL? = nil,
         scanner: @escaping @Sendable (URL, [LibraryRoot], [String: CatalogKind], [String: Book]) -> ScanResult = {
             FolderScanner.scan(root: $0, roots: $1, overrides: $2, indexed: $3)
         }) {
        self.scanner = scanner
        self.libraryFile = libraryFile ?? AppPaths.libraryFile
        load()
    }

    func kind(of book: Book) -> CatalogKind {
        if let kind = book.catalogOverride ?? pathKinds[book.localPath] { return kind }
        let kind = rootsBySpecificity.first { $0.contains(book.localPath) }?.kind ?? .classic
        pathKinds[book.localPath] = kind
        return kind
    }

    var scopedFiles: [Book] {
        guard let catalogScope else { return books }
        if let cached = scopeCache[catalogScope] { return cached }
        let rows = books.filter { kind(of: $0) == catalogScope }
        scopeCache[catalogScope] = rows
        return rows
    }

    private var editionCache: (revision: Int, groups: [UUID: [Book]])?
    private var editionGroups: [UUID: [Book]] {
        if let editionCache, editionCache.revision == booksRevision { return editionCache.groups }
        var groups: [UUID: [Book]] = [:]
        for file in books {
            if let id = file.editionGroupID, kind(of: file) == .modern { groups[id, default: []].append(file) }
        }
        groups = groups.mapValues(EditionCatalog.orderedFiles)
        editionCache = (booksRevision, groups)
        return groups
    }

    func editionFiles(for book: Book) -> [Book] {
        guard let id = book.editionGroupID, kind(of: book) == .modern else { return [book] }
        return editionGroups[id] ?? [book]
    }

    func editionRows(_ files: [Book]) -> [Book] {
        guard !editionGroups.isEmpty else { return files }
        var seen: Set<UUID> = []
        return files.compactMap { file in
            let primary = editionFiles(for: file)[0]
            return seen.insert(primary.id).inserted ? primary : nil
        }
    }

    private var catalogRowsCache: (revision: Int, scope: CatalogKind?, rows: [Book])?
    var scopedBooks: [Book] {
        if let cache = catalogRowsCache, cache.revision == booksRevision, cache.scope == catalogScope { return cache.rows }
        let rows = editionRows(scopedFiles)
        catalogRowsCache = (booksRevision, catalogScope, rows)
        return rows
    }

    var catalogCount: Int {
        books.count - editionGroups.values.reduce(0) { $0 + $1.count - 1 }
    }

    func isFavoriteEdition(_ book: Book) -> Bool {
        if book.editionGroupID == nil { return book.isFavorite }
        return editionFiles(for: book).contains(where: \.isFavorite)
    }

    var modernDirectories: LibraryDirectories {
        if let directoryCache, directoryCache.revision == booksRevision { return directoryCache.tree }
        let rows = catalogScope == .modern ? scopedFiles : books.filter { kind(of: $0) == .modern }
        let tree = LibraryDirectories(books: rows, roots: roots)
        directoryCache = (booksRevision, tree)
        return tree
    }

    var selectedBook: Book? {
        guard let selectedBookID else { return nil }
        return filteredBooks.first { $0.id == selectedBookID }
    }

    var browseSummary: LibraryBrowseSummary {
        if let cached = summaries[catalogScope] { return cached }
        let summary = LibraryBrowseSummary(store: self)
        summaries[catalogScope] = summary
        return summary
    }

    var sources: [String] { browseSummary.sources }
    var seriesCounts: [(name: String, count: Int)] { browseSummary.series }

    var publishers: [String] {
        if let publishersCache, publishersCache.revision == booksRevision { return publishersCache.value }
        let value = Array(Set(books.compactMap(\.publisher))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        publishersCache = (booksRevision, value)
        return value
    }

    func classificationName(for id: String) -> String {
        guard let node = classifications.first(where: { $0.id == id }) else { return "未分类" }
        if let parentID = node.parentID, let parent = classifications.first(where: { $0.id == parentID }) {
            return "\(parent.name) / \(node.name)"
        }
        return node.name
    }

    func children(of parentID: String?) -> [Classification] {
        classifications
            .filter { $0.parentID == parentID }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    var filteredBooks: [Book] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = FilterKey(revision: booksRevision, scope: catalogScope, selection: sidebarSelection, query: query, classificationCount: classifications.count)
        if let filterCache, filterCache.key == key { return filterCache.rows }
        let rows = computeFilteredBooks(query: query)
        filterCache = (key, rows)
        return rows
    }

    private func computeFilteredBooks(query: String) -> [Book] {
        var rows = sortedEditionRows(in: catalogScope)
        switch sidebarSelection {
        case .all:
            break
        case .folder(let path):
            rows = rows.filter { editionFiles(for: $0).contains { isPath($0.localPath, insideOrEqualTo: path) } }
        case .favorites:
            rows = rows.filter { isFavoriteEdition($0) }
        case .downloads, .statistics:
            break
        case .status(let status):
            rows = rows.filter { $0.status == status }
        case .classification(let id):
            let ids = Set([id] + classificationDescendants(of: id))
            rows = rows.filter { kind(of: $0) == .classic && ids.contains($0.classificationID) }
        case .source(let source):
            rows = rows.filter { $0.sourceName == source }
        case .series(let series):
            rows = rows.filter { $0.seriesName == series }
        }

        if !query.isEmpty {
            rows = rows.filter { book in
                let haystack = [
                    book.title,
                    book.volumeText,
                    book.author,
                    book.dynasty,
                    book.edition,
                    book.translatorText,
                    book.publicationYearText,
                    book.isbnText,
                    book.publisherText,
                    book.seriesText,
                    book.sourceName,
                    book.localPath,
                    book.notes,
                    book.tags.joined(separator: " ")
                ].joined(separator: " ")
                if haystack.localizedCaseInsensitiveContains(query) { return true }
                guard book.editionGroupID != nil else { return false }
                return editionFiles(for: book).contains {
                    [$0.localPath, $0.title, $0.notes, $0.author, $0.tags.joined(separator: " ")].joined(separator: " ").localizedCaseInsensitiveContains(query)
                }
            }
        }

        return rows
    }

    func chooseImportLocations() -> [URL] {
        guard loadError == nil else { presentRecoveryPanel(); return [] }
        let panel = NSOpenPanel()
        panel.title = "选择图书文件或文件夹"
        panel.prompt = "预览"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls : []
    }

    func makePreview(urls: [URL], kind: CatalogKind) async -> ImportPreview {
        let original = roots
        var proposed = original
        for url in urls {
            let path = url.standardizedFileURL.path
            if let index = proposed.firstIndex(where: { $0.path == path }) {
                proposed[index].catalog = kind
            } else {
                var root = LibraryRoot.new(path: path, inheriting: LibraryRoot.owning(path, in: proposed))
                root.catalog = kind
                proposed.append(root)
            }
        }
        let rules = proposed
        let overrides = bookOverrides
        let indexed = indexedByPath
        let scan = Task.detached(priority: .userInitiated) {
            var results: [ScanResult] = []
            for url in urls {
                if Task.isCancelled { break }
                results.append(FolderScanner.scan(root: url, roots: rules, overrides: overrides, preview: true, indexed: indexed))
            }
            return results
        }
        let results = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        return ImportPreview(originalRoots: original, proposedRoots: proposed, results: results)
    }

    private var bookOverrides: [String: CatalogKind] {
        var result: [String: CatalogKind] = [:]
        for book in books where book.catalogOverride != nil { result[book.localPath] = book.catalogOverride }
        return result
    }

    /// Commit reviewed candidates without pruning existing records. Save inclusion choices for rescans.
    func confirm(_ preview: ImportPreview, selecting paths: Set<String>) -> Bool {
        guard loadError == nil, !isScanning, preview.originalRoots == roots, preview.results.allSatisfy(\.isComplete),
              preview.results.contains(where: { !$0.books.isEmpty || !$0.directories.isEmpty }) else { return false }
        var rules = preview.proposedRoots
        let results = preview.results.map { result in
            var approved = result
            approved.books = result.books.filter { paths.contains($0.localPath) }
            for book in result.books {
                let path = book.localPath
                guard let owner = LibraryRoot.owning(path, in: rules),
                      let index = rules.firstIndex(where: { $0.id == owner.id }) else { continue }
                rules[index].setIncluded(paths.contains(path), for: owner.key(for: path),
                                         needsConfirmation: result.reviewReasons[path] != nil)
            }
            return approved
        }
        _ = applyScan(results, roots: rules, checkMissing: false)
        return true
    }

    @discardableResult
    func importURLs(_ urls: [URL], shouldImport: @escaping @MainActor () -> Bool = { true }) async -> LibraryImportResult {
        guard !urls.isEmpty else { return .empty }
        let previous = importTail
        let token = UUID()
        importToken = token
        let operation = Task {
            if let previous { _ = await previous.value }
            guard shouldImport() else { return LibraryImportResult.empty }
            return await self.performImport(urls, shouldImport: shouldImport)
        }
        importTail = operation
        let result = await operation.value
        if importToken == token { importTail = nil; importToken = nil }
        return result
    }

    private func performImport(_ urls: [URL], shouldImport: @MainActor () -> Bool) async -> LibraryImportResult {
        guard loadError == nil else { return .empty }
        isScanning = true
        lastImportMessage = "正在扫描 \(urls.count) 个位置…"
        defer { activeScan = nil; isScanning = false }
        let scan = scanner
        let rules = roots
        let indexed = indexedByPath
        let overrides = bookOverrides
        let task = Task.detached(priority: .userInitiated) {
            var results: [ScanResult] = []
            for url in urls {
                if Task.isCancelled { break }
                results.append(scan(url, rules, overrides, indexed))
            }
            return results
        }
        activeScan = task
        let results = await task.value
        guard !task.isCancelled, shouldImport(), rules == roots else {
            lastImportMessage = "扫描已中止，本批次未写入。"
            return .empty
        }
        return applyScan(results, roots: roots, checkMissing: true)
    }

    private func applyScan(_ results: [ScanResult], roots initialRoots: [LibraryRoot], checkMissing: Bool) -> LibraryImportResult {
        var report = ScanReport()
        var updatedBooks = books
        var byPath = Dictionary(books.indices.map { (books[$0].localPath, $0) }, uniquingKeysWith: { first, _ in first })
        var updatedRoots = initialRoots
        let complete = results.filter(\.isComplete)
        var observed: Set<String> = []
        let accepted = Set(complete.flatMap { $0.books.map(\.localPath) })
        let newFiles = complete.flatMap(\.books).filter { byPath[$0.localPath] == nil && $0.fileType != .imageSequence }
        let newIdentity = Dictionary(grouping: newFiles, by: { $0.scanStamp?.identity })
        let previousIdentity = Dictionary(grouping: books.indices.filter { books[$0].fileType != .imageSequence },
                                          by: { books[$0].scanStamp?.identity })

        for result in results {
            report.account(for: result)
            guard result.isComplete else { continue }
            let location = LibraryRoot.owning(result.scannedPath, in: updatedRoots)
            if location?.path != result.scannedPath {
                updatedRoots.append(.new(path: result.scannedPath, inheriting: location))
            }
            for i in updatedRoots.indices where isPath(updatedRoots[i].path, insideOrEqualTo: result.scannedPath) {
                let root = updatedRoots[i]
                let dirs = result.directories.filter(root.contains).map(root.key(for:))
                updatedRoots[i].directories = dirs.isEmpty ? nil : dirs.sorted()
                updatedRoots[i].lastScannedAt = Date()
            }
            observed.formUnion(result.fileOwners.values)
            for candidate in result.books {
                let path = candidate.localPath
                if let index = byPath[path] {
                    if updatedBooks[index].fileMissing == true { report.restored.insert(path) }
                    updatedBooks[index].fileMissing = nil
                    if !result.reused.contains(path), mergeScannedBook(candidate, into: &updatedBooks[index]) {
                        report.modified.insert(path)
                    }
                } else if let identity = candidate.scanStamp?.identity, candidate.fileType != .imageSequence,
                          Set(newIdentity[identity, default: []].map(\.localPath)).count == 1,
                          let old = previousIdentity[identity], old.count == 1,
                          let index = old.first, updatedBooks[index].fileType == candidate.fileType,
                          (updatedBooks[index].fileMissing == true || complete.contains(where: { isPath(updatedBooks[index].localPath, insideOrEqualTo: $0.scannedPath) })),
                          !FileManager.default.fileExists(atPath: updatedBooks[index].localPath) {
                    let oldPath = updatedBooks[index].localPath
                    report.moved[oldPath] = path
                    byPath.removeValue(forKey: oldPath)
                    byPath[path] = index
                    updatedBooks[index].localPath = path
                    updatedBooks[index].fileMissing = nil
                    _ = mergeScannedBook(candidate, into: &updatedBooks[index])
                } else {
                    byPath[path] = updatedBooks.count
                    updatedBooks.append(candidate)
                    report.added.insert(path)
                }
            }
        }
        if checkMissing {
            for index in updatedBooks.indices {
                let path = updatedBooks[index].localPath
                guard !observed.contains(path), !accepted.contains(path) else { continue }
                let exists = FileManager.default.fileExists(atPath: path)
                let covered = complete.contains(where: { isPath(path, insideOrEqualTo: $0.scannedPath) })
                let unavailableFile = report.unavailable.contains(path) && !exists && updatedBooks[index].fileType != .imageSequence &&
                    FileManager.default.isReadableFile(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path)
                guard unavailableFile || (covered && (!exists || updatedBooks[index].fileType == .imageSequence)) else { continue }
                updatedBooks[index].fileMissing = true
                report.missing.insert(path)
            }
        }
        report.finish()
        scanHistory = [report] + scanHistory.prefix(7)
        if !complete.isEmpty || books != updatedBooks {
            isLoading = true
            roots = updatedRoots
            if books != updatedBooks { books = updatedBooks }
            isLoading = false
            syncSelectionWithFilter()
        }
        save()
        lastImportMessage = "新增 \(report.added.count) · 修改 \(report.modified.count) · 移动 \(report.moved.count) · 失联 \(report.missing.count) · 找回 \(report.restored.count)"
        if !report.unavailable.isEmpty { lastImportMessage += " · \(report.unavailable.count) 个位置未完整扫描，保留原索引" }
        return LibraryImportResult(bookIDs: updatedBooks.filter { accepted.contains($0.localPath) }.map(\.id))
    }

    func rescanKnownRoots() async {
        let outermost = roots.filter { root in !roots.contains { $0.path != root.path && $0.contains(root.path) } }
        await importURLs(outermost.map { URL(fileURLWithPath: $0.path) })
    }

    func rescan(_ root: LibraryRoot) async {
        await importURLs([URL(fileURLWithPath: root.path)])
    }

    func bookCount(in root: LibraryRoot) -> Int {
        editionRows(books.filter { root.contains($0.localPath) }).count
    }

    /// Books that would leave the library if these roots were removed; books still covered by another root stay.
    func booksRemoved(withRoots ids: Set<UUID>) -> [Book] {
        let remaining = roots.filter { !ids.contains($0.id) }
        let removedRoots = roots.filter { ids.contains($0.id) }
        return books.filter { book in
            removedRoots.contains { isPath(book.localPath, insideOrEqualTo: $0.path) }
                && !remaining.contains { isPath(book.localPath, insideOrEqualTo: $0.path) }
        }
    }

    /// Removes roots and their books from the index only; files on disk are never touched.
    @discardableResult
    func removeRoots(_ ids: Set<UUID>) -> Bool {
        guard loadError == nil, !isScanning, !ids.isEmpty, flush() else { return false }
        let removedBookIDs = Set(booksRemoved(withRoots: ids).map(\.id))
        if FileManager.default.fileExists(atPath: libraryFile.path) {
            do {
                let backup = libraryFile.deletingLastPathComponent().appendingPathComponent("library-before-folder-removal-\(UUID().uuidString).json")
                try FileManager.default.copyItem(at: libraryFile, to: backup)
            } catch {
                lastImportMessage = "无法备份资料库，未移除文件夹：\(error.localizedDescription)"
                return false
            }
        }
        let removedCount = roots.filter { ids.contains($0.id) }.count
        var remainingBooks = books.filter { !removedBookIDs.contains($0.id) }
        pruneDanglingEditionLinks(in: &remainingBooks, removedBookIDs: removedBookIDs)
        isLoading = true
        roots.removeAll { ids.contains($0.id) }
        books = remainingBooks
        isLoading = false
        save()
        syncSelectionWithFilter()
        lastImportMessage = "已移除 \(removedCount) 个文件夹，移出 \(removedBookIDs.count) 条文件记录；磁盘上的文件未改动。"
        return true
    }

    private func pruneDanglingEditionLinks(in books: inout [Book], removedBookIDs: Set<UUID>) {
        for i in books.indices {
            if let separated = books[i].separatedFormatIDs {
                let remaining = separated.subtracting(removedBookIDs)
                books[i].separatedFormatIDs = remaining.isEmpty ? nil : remaining
            }
        }
        let byEdition = Dictionary(
            grouping: books.indices.filter { books[$0].editionGroupID != nil },
            by: { books[$0].editionGroupID! }
        )
        for (_, indices) in byEdition {
            if indices.count <= 1 {
                for i in indices { books[i].editionGroupID = nil }
            } else {
                let newPrimary = EditionCatalog.orderedFiles(indices.map { books[$0] })[0].id
                for i in indices { books[i].editionGroupID = newPrimary }
            }
        }
        let byVolumeSet = Dictionary(
            grouping: books.indices.filter { books[$0].volumeSetID != nil },
            by: { books[$0].volumeSetID! }
        )
        for (_, indices) in byVolumeSet {
            let distinctEditions = Set(indices.map { books[$0].editionGroupID ?? books[$0].id })
            if distinctEditions.count < 2 {
                for i in indices {
                    books[i].volumeSetID = nil
                    books[i].volumePosition = nil
                }
            }
        }
    }

    func update(_ book: Book) {
        guard loadError == nil, let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        var updated = book
        if let sources = updated.publicationSources {
            updated.publicationSources = sources.filter { key, evidence in
                guard let field = BookField(rawValue: key) else { return true }
                return updated[keyPath: field.keyPath] == evidence.value
            }
        }
        updated.updatedAt = Date()
        books[index] = updated
    }

    // MARK: Bibliographic editing

    /// Books a batch action applies to: the ⌘-clicked ones, otherwise everything in the current list.
    var batchTargetBooks: [Book] {
        guard !checkedBookIDs.isEmpty else { return filteredBooks }
        return books.filter { checkedBookIDs.contains($0.id) }
    }

    /// Toolbar actions keep the selection as IDs and only materialize their target files when invoked.
    var batchAvailability: (total: Int, modern: Int) {
        let rows = filteredBooks
        guard let key = filterCache?.key else { return (0, 0) }
        if let cached = batchCache, cached.filter == key, cached.checked == checkedBookIDs {
            return (cached.total, cached.modern)
        }
        let selected = !checkedBookIDs.isEmpty
        let targets = selected ? batchTargetBooks : rows
        let modern: Int
        if !selected, catalogScope == .modern { modern = targets.count }
        else if !selected, catalogScope == .classic { modern = 0 }
        else if !selected, key.selection == .all, key.query.isEmpty { modern = browseSummary.modernCount }
        else { modern = targets.reduce(0) { $0 + (kind(of: $1) == .modern ? 1 : 0) } }
        batchCache = (key, checkedBookIDs, targets.count, modern)
        return (targets.count, modern)
    }

    func toggleChecked(_ book: Book) {
        if checkedBookIDs.contains(book.id) {
            checkedBookIDs.remove(book.id)
        } else {
            checkedBookIDs.insert(book.id)
        }
    }

    /// Re-reads file and folder names and proposes field changes for review.
    func recognitionProposals(for targets: [Book]) -> [BookChangeProposal] {
        let rootURLs = roots.map { URL(fileURLWithPath: $0.path) }
        return targets.compactMap { book in
            let url = URL(fileURLWithPath: book.localPath)
            let root = rootURLs
                .filter { isPath(book.localPath, insideOrEqualTo: $0.path) }
                .max { $0.path.count < $1.path.count }
            return BookRecognition.proposal(for: book, parsed: BookNameParser.parse(itemURL: url, root: root))
        }
    }

    /// Applies reviewed changes in one step, after backing up library.json.
    @discardableResult
    func apply(_ proposals: [BookChangeProposal], backupName: String?) -> Int {
        let accepted = proposals.filter { $0.acceptedCount > 0 }
        guard loadError == nil, !accepted.isEmpty else { return 0 }
        if let backupName, !backupLibrary(named: backupName) { return 0 }
        var updated = books
        var count = 0
        let indexByID = Dictionary(uniqueKeysWithValues: updated.enumerated().map { ($1.id, $0) })
        for proposal in accepted {
            guard let index = indexByID[proposal.bookID] else { continue }
            if BookRecognition.apply(proposal, to: &updated[index]) {
                updated[index].updatedAt = Date()
                count += 1
            }
        }
        books = updated
        if backupName != nil {
            lastImportMessage = "已更新 \(count) 部书目；修改前的资料库已备份。"
        }
        return count
    }

    /// Sets the same values on several books; empty values in `values` clear the field.
    @discardableResult
    func batchUpdate(_ ids: Set<UUID>, values: [BookField: String]) -> Int {
        let proposals = books.filter { ids.contains($0.id) }.compactMap { book -> BookChangeProposal? in
            let changes = values.compactMap { field, value -> FieldChange? in
                let newValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard book[keyPath: field.keyPath] != newValue, !(field == .title && newValue.isEmpty) else { return nil }
                return FieldChange(field: field, oldValue: book[keyPath: field.keyPath], newValue: newValue, isAccepted: true)
            }
            return changes.isEmpty ? nil : BookChangeProposal(bookID: book.id, fileName: book.fileName, changes: changes)
        }
        return apply(proposals, backupName: "batch-edit")
    }

    @discardableResult
    func renameSeries(_ oldName: String, to newName: String) -> Int {
        let ids = Set(scopedBooks.filter { $0.seriesName == oldName }.map(\.id))
        let count = batchUpdate(ids, values: [.series: newName])
        if count > 0, sidebarSelection == .series(oldName) {
            sidebarSelection = newName.nilIfEmpty.map { .series($0) } ?? .all
        }
        return count
    }

    func exportCSV(_ targets: [Book]) {
        let panel = NSSavePanel()
        panel.title = "导出书目表格"
        panel.nameFieldStringValue = "木天书目.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try LibraryCSV.export(targets).write(to: url, options: .atomic)
            lastImportMessage = "已导出 \(targets.count) 部书目到“\(url.lastPathComponent)”。"
        } catch {
            lastImportMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    /// Reads an edited spreadsheet and returns the differences for review, or nil when cancelled.
    func proposalsFromCSV() -> [BookChangeProposal]? {
        let panel = NSOpenPanel()
        panel.title = "导入书目表格"
        panel.message = "选择由木天导出、修改后的 CSV 表格；按 ID 列对应书目。"
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            return try LibraryCSV.proposals(from: Data(contentsOf: url), books: books)
        } catch {
            lastImportMessage = "无法导入表格：\(error.localizedDescription)"
            return nil
        }
    }

    func backupLibrary(named name: String) -> Bool {
        guard flush() else { return false }
        guard FileManager.default.fileExists(atPath: libraryFile.path) else { return true }
        do {
            let backup = libraryFile.deletingLastPathComponent()
                .appendingPathComponent("library-before-\(name)-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: libraryFile, to: backup)
            return true
        } catch {
            lastImportMessage = "无法备份资料库，未修改书目：\(error.localizedDescription)"
            return false
        }
    }

    func toggleFavorite(_ book: Book) {
        guard loadError == nil else { return }
        let ids = Set(editionFiles(for: book).map(\.id))
        let favorite = !isFavoriteEdition(book)
        var updated = books
        for index in updated.indices where ids.contains(updated[index].id) {
            updated[index].isFavorite = favorite
            updated[index].updatedAt = Date()
        }
        books = updated
    }

    func recordPDFPageCount(_ count: Int, for book: Book) {
        guard count > 0, let index = books.firstIndex(where: { $0.id == book.id }),
              books[index].fileType == .pdf, books[index].localPath == book.localPath,
              books[index].scanStamp == book.scanStamp, books[index].pageCount != count else { return }
        books[index].pageCount = count
    }

    func updateReadProgress(bookID: UUID, page: Int) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        guard books[index].lastReadPage != max(0, page) else { return }
        var updated = books[index]
        updated.lastReadPage = max(0, page)
        updated.lastReadAt = Date()
        update(updated)
    }

    func selectBook(_ book: Book) {
        selectedBookID = editionFiles(for: book)[0].id
        isBookDetailVisible = true
    }

    func setBookDetailVisible(_ isVisible: Bool) {
        guard selectedBookID != nil || !isVisible else { return }
        isBookDetailVisible = isVisible
    }

    func revealInFinder(_ book: Book) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: book.localPath)])
    }

    func relocateFile(for book: Book) {
        let panel = NSOpenPanel()
        panel.title = book.fileType == .imageSequence ? "定位图片所在文件夹" : "定位原文件"
        panel.canChooseDirectories = book.fileType == .imageSequence
        panel.canChooseFiles = book.fileType != .imageSequence
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = relocate(book, to: url)
    }

    @discardableResult
    func relocate(_ book: Book, to url: URL) -> Bool {
        let target = url.standardizedFileURL
        guard loadError == nil, !isScanning, let index = books.firstIndex(where: { $0.id == book.id }),
              books[index].localPath == book.localPath, !FileManager.default.fileExists(atPath: book.localPath),
              FileManager.default.isReadableFile(atPath: target.path) else { return false }
        guard !books.contains(where: { $0.localPath == target.path }) else {
            lastImportMessage = "目标路径已有独立书目，请核对两条记录。"
            return false
        }
        var directory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: target.path, isDirectory: &directory)
        if book.fileType == .imageSequence {
            guard directory.boolValue, let entries = try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil),
                  entries.contains(where: FileTypeDetector.isImage) else { return false }
        } else if directory.boolValue || target.pathExtension.lowercased() != URL(fileURLWithPath: book.localPath).pathExtension.lowercased() {
            lastImportMessage = "请选择相同格式的原文件。"
            return false
        }
        let oldKind = kind(of: books[index])
        var snapshot = LibrarySnapshot(books: [books[index]], roots: roots.filter { $0.path == book.localPath })
        guard LibraryPathRepair.repair(&snapshot, from: URL(fileURLWithPath: book.localPath), to: target) > 0,
              backupLibrary(named: "relocation") else { return false }
        var locations = roots.filter { $0.path != book.localPath }
        let owner = LibraryRoot.owning(target.path, in: locations)
        if owner?.path != target.path, let relocatedRoot = snapshot.roots.first { locations.append(relocatedRoot) }
        else if owner == nil {
            var root = LibraryRoot.new(path: target.path)
            root.catalog = oldKind
            locations.append(root)
        }
        if LibraryRoot.owning(target.path, in: locations)?.kind != oldKind { snapshot.books[0].catalogOverride = oldKind }
        snapshot.books[0].scanStamp = nil
        snapshot.books[0].fileMissing = nil
        isLoading = true
        books[index] = snapshot.books[0]
        roots = locations
        isLoading = false
        save()
        lastImportMessage = "已重新定位《\(book.title)》。"
        return true
    }

    func countsByTopClassification() -> [(String, Int)] {
        let counts = browseSummary.classificationCounts
        let topNodes = children(of: nil).filter { $0.id != Classification.defaultUnclassifiedID }
        return topNodes.map { ($0.name, counts[$0.id, default: 0]) }
            + [("未分类", counts[Classification.defaultUnclassifiedID, default: 0])]
    }

    func syncSelectionWithFilter() {
        guard selectedBookID != nil || !checkedBookIDs.isEmpty else { return }
        let rows = filteredBooks
        if !checkedBookIDs.isEmpty {
            checkedBookIDs.formIntersection(rows.map(\.id))
        }
        guard let selectedBookID else {
            return
        }
        if !rows.contains(where: { $0.id == selectedBookID }) {
            self.selectedBookID = nil
            isBookDetailVisible = false
        }
    }

    private func classificationDescendants(of id: String) -> [String] {
        let childIDs = classifications.filter { $0.parentID == id }.map(\.id)
        return childIDs + childIDs.flatMap { classificationDescendants(of: $0) }
    }

    private func mergeScannedBook(_ scanned: Book, into current: inout Book) -> Bool {
        var changed = false

        func fill(_ keyPath: WritableKeyPath<Book, String>, with value: String) {
            guard current[keyPath: keyPath].isEmpty, !value.isEmpty else { return }
            current[keyPath: keyPath] = value
            changed = true
        }

        if let stamp = scanned.scanStamp {
            if let previous = current.scanStamp, stamp.identity != previous.identity ||
                stamp.bytes != previous.bytes || stamp.modified != previous.modified {
                changed = true
                if current.fileType == .pdf { current.pageCount = 0 }
            }
            current.scanStamp = stamp
        }
        if current.pageCount <= 0, scanned.pageCount > 0 {
            current.pageCount = scanned.pageCount
            changed = true
        }
        if current.classificationID == Classification.defaultUnclassifiedID,
           scanned.classificationID != Classification.defaultUnclassifiedID {
            current.classificationID = scanned.classificationID
            changed = true
        }
        fill(\.author, with: scanned.author)
        fill(\.dynasty, with: scanned.dynasty)
        fill(\.edition, with: scanned.edition)
        fill(\.sourceName, with: scanned.sourceName)
        fill(\.sourceURL, with: scanned.sourceURL)
        fill(\.publisherText, with: scanned.publisherText)
        fill(\.seriesText, with: scanned.seriesText)
        fill(\.volumeText, with: scanned.volumeText)

        if scanned.fileType == .imageSequence {
            changed = PageRecordMerger.merge(scanned.pageRecords, into: &current) || changed
        }

        if changed {
            current.updatedAt = Date()
        }
        return changed
    }

    private func isPath(_ path: String, insideOrEqualTo rootPath: String) -> Bool {
        if path == rootPath { return true }
        let normalizedRoot = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(normalizedRoot)
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: libraryFile.path) else { return }
        do {
            let data = try Data(contentsOf: libraryFile)
            var snapshot = try JSONDecoder.muTian.decode(LibrarySnapshot.self, from: data)
            let home = FileManager.default.homeDirectoryForCurrentUser
            let changes = LibraryPathRepair.repair(&snapshot,
                from: home.appendingPathComponent("得古测试"),
                to: home.appendingPathComponent("木天测试"))
            if changes > 0 {
                let backup = libraryFile.deletingLastPathComponent().appendingPathComponent("library-before-path-repair-\(UUID().uuidString).json")
                do { try data.write(to: backup, options: [.atomic]) }
                catch {
                    snapshot = try JSONDecoder.muTian.decode(LibrarySnapshot.self, from: data)
                    lastImportMessage = "路径修复前无法备份资料库：\(error.localizedDescription)"
                }
            }
            isLoading = true
            books = snapshot.books
            roots = snapshot.roots
            scanHistory = snapshot.scans ?? []
            isLoading = false
            if changes > 0 { save() }
        } catch {
            loadError = "无法读取资料库，原索引已保护：\(error.localizedDescription)"
            lastImportMessage = loadError ?? ""
        }
    }

    func presentRecoveryPanel() {
        let panel = NSOpenPanel()
        panel.title = "从备份恢复资料库"
        panel.message = "选择有效的 library.json 备份。替换前会保留当前索引副本。"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try restore(from: url) }
        catch { lastImportMessage = "恢复失败，原索引未替换：\(error.localizedDescription)" }
    }

    func restore(from backupURL: URL) throws {
        let data = try Data(contentsOf: backupURL)
        let snapshot = try JSONDecoder.muTian.decode(LibrarySnapshot.self, from: data)
        try writer.flush()
        if FileManager.default.fileExists(atPath: libraryFile.path) {
            let preserved = libraryFile.deletingLastPathComponent().appendingPathComponent("library-before-recovery-\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: libraryFile, to: preserved)
        }
        try data.write(to: libraryFile, options: [.atomic])
        isLoading = true
        books = snapshot.books
        roots = snapshot.roots
        scanHistory = snapshot.scans ?? []
        isLoading = false
        loadError = nil
        saveError = nil
        lastImportMessage = "已从备份恢复资料库。"
        syncSelectionWithFilter()
    }

    @discardableResult
    func flush() -> Bool {
        do { try writer.flush(); saveError = nil; return true }
        catch { saveError = "资料库保存失败：\(error.localizedDescription)"; return false }
    }

    private func save() {
        guard !isLoading, loadError == nil else { return }
        writer.schedule(LibrarySnapshot(books: books, roots: roots, scans: scanHistory.isEmpty ? nil : scanHistory))
    }
}

struct LibraryImportResult: Sendable {
    let bookIDs: [UUID]
    static let empty = LibraryImportResult(bookIDs: [])
}
