import Foundation

extension StoreRegressionChecks {
    @MainActor
    static func testMaintenance(_ base: URL) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("maintenance").standardizedFileURL
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appendingPathComponent("原书.txt")
        let renamed = root.appendingPathComponent("新书名.txt")
        let outside = base.appendingPathComponent("移出资料库.txt").standardizedFileURL
        try Data("测试文本".utf8).write(to: original)
        let index = base.appendingPathComponent("maintenance.json")
        let store = LibraryStore(libraryFile: index, scanner: { url, roots, overrides, cached in
            Thread.sleep(forTimeInterval: 0.05)
            return FolderScanner.scan(root: url, roots: roots, overrides: overrides, indexed: cached)
        })
        let preview = await store.makePreview(urls: [root], kind: .modern)
        try require(store.confirm(preview, selecting: preview.defaultSelection), "Maintenance setup failed")
        var book = store.books[0]
        book.notes = "保留"; book.isFavorite = true; book.lastReadPage = 7
        store.update(book)
        let location = store.roots[0]
        await store.rescan(location)
        try require(store.scanReport?.reused == [original.path] && store.scanReport?.modified.isEmpty == true, "Unchanged scan did not reuse the source")
        try fm.moveItem(at: original, to: renamed)
        await store.rescan(location)
        try require(store.scanReport?.moved[original.path] == renamed.path && store.books.count == 1 &&
                    store.books[0].id == book.id && store.books[0].notes == book.notes, "Rename duplicated or lost the old record")
        try Data("修改后的文本".utf8).write(to: renamed)
        await store.rescan(location)
        try require(store.scanReport?.modified == [renamed.path], "Content change not detected")
        let copy = root.appendingPathComponent("复本.txt")
        try fm.copyItem(at: renamed, to: copy)
        async let cancelled = store.rescan(location)
        try await waitFor("cancellable scan") { store.isScanning }
        store.cancelScan()
        _ = await cancelled
        try require(store.books.count == 1, "Cancelled batch committed")
        await store.rescan(location)
        try require(store.scanReport?.added == [copy.path], "Did not resume cleanly")
        let candidates = SuspectedCopies.groups(in: store.books)
        try require(candidates.count == 1 && candidates[0].compareContents().values.allSatisfy { $0.contains("2 份内容相同") }, "Copy comparison failed")
        try fm.moveItem(at: renamed, to: outside)
        await store.rescan(location)
        try require(store.scanReport?.missing == [renamed.path] && store.books[0].fileMissing == true, "Missing entry not retained")
        try fm.moveItem(at: outside, to: renamed)
        await store.rescan(location)
        try require(store.scanReport?.restored == [renamed.path] && store.books[0].fileMissing == nil, "Recovery not reported")
        let offline = base.appendingPathComponent("offline")
        try fm.moveItem(at: root, to: offline)
        let unchanged = store.books
        await store.rescan(location)
        try require(store.scanReport?.unavailable == [root.path] && store.books == unchanged, "Offline root changed indexed books")
        try fm.moveItem(at: offline, to: root)
        try fm.moveItem(at: renamed, to: outside)
        try require(!store.relocate(store.books[0], to: copy), "Relocation accepted an occupied target")
        try require(store.relocate(store.books[0], to: outside) && store.flush(), "Manual relocation failed")
        let loaded = LibraryStore(libraryFile: index)
        let repaired = loaded.books.first { $0.id == book.id }
        try require(repaired?.localPath == outside.path && repaired?.lastReadPage == 7 && repaired?.notes == "保留" &&
                    repaired?.isFavorite == true && repaired.map(loaded.kind(of:)) == .modern, "Relocation lost reading state or catalog")
        print("PASS: incremental stamps, moved/changed/missing/restored, cancellation/retry, offline roots, duplicate comparison and manual relocation")
    }
}
