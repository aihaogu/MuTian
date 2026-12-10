import Foundation

/// Counts for the sidebar and statistics page. Edition counts use the primary record;
/// format counts include each member file and each indexed image page.
struct LibraryBrowseSummary {
    let total: Int
    var modernCount = 0
    var favoriteCount = 0
    var statusCounts: [BookStatus: Int] = [:]
    var classificationCounts: [String: Int] = [:]
    var fileCounts: [BookFileType: Int] = [:]
    var physicalFileCount = 0
    let sources: [String]
    let sourcesByCount: [(name: String, count: Int)]
    let series: [(name: String, count: Int)]

    @MainActor
    init(store: LibraryStore) {
        let rows = store.scopedBooks
        total = rows.count
        var sourceCounts: [String: Int] = [:]
        var seriesCounts: [String: Int] = [:]
        var direct: [String: Int] = [:]
        for book in rows {
            if store.isFavoriteEdition(book) { favoriteCount += 1 }
            statusCounts[book.status, default: 0] += 1
            if !book.sourceName.isEmpty { sourceCounts[book.sourceName, default: 0] += 1 }
            if let name = book.seriesName { seriesCounts[name, default: 0] += 1 }
            if store.kind(of: book) == .classic { direct[book.classificationID, default: 0] += 1 }
            else { modernCount += 1 }
        }
        let parents = Dictionary(uniqueKeysWithValues: store.classifications.compactMap { node in
            node.parentID.map { (node.id, $0) }
        })
        for (id, count) in direct {
            var branch: String? = id
            while let current = branch {
                classificationCounts[current, default: 0] += count
                branch = parents[current]
            }
        }
        for file in store.scopedFiles {
            let count = file.indexedFileCount
            physicalFileCount += count
            fileCounts[file.fileType, default: 0] += count
        }
        sources = sourceCounts.keys.sorted()
        sourcesByCount = sources.map { ($0, sourceCounts[$0, default: 0]) }.sorted { $0.1 > $1.1 }
        series = seriesCounts.map { ($0.key, $0.value) }.sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
    }
}
