import Foundation

extension StoreRegressionChecks {
    @MainActor
    static func testModernCatalog(_ base: URL) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("modern")
        let ancient = root.appendingPathComponent("04 古籍原本")
        let topic = root.appendingPathComponent("地理")
        let package = root.appendingPathComponent("Reader.app")
        let distFolder = root.appendingPathComponent("dist")
        let empty = root.appendingPathComponent("空目录")
        for folder in [ancient, topic, package, distFolder, empty] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let loose = root.appendingPathComponent("根目录书.chm")
        let novel = topic.appendingPathComponent("小说.txt")
        let ancillary = topic.appendingPathComponent("作品目录.txt")
        let omitted = topic.appendingPathComponent("暂缓.epub")
        let distBook = distFolder.appendingPathComponent("普通书.pdf")
        let pages = ancient.appendingPathComponent("01.jpg")
        for file in [loose, novel, ancillary, omitted, distBook, pages, topic.appendingPathComponent("cover.jpg"),
                     package.appendingPathComponent("book.txt"), topic.appendingPathComponent("课程.mp4")] {
            try Data("fixture".utf8).write(to: file)
        }
        let index = base.appendingPathComponent("modern.json")
        let store = LibraryStore(libraryFile: index)
        let classic = await store.makePreview(urls: [ancient], kind: .classic)
        try require(store.confirm(classic, selecting: classic.defaultSelection), "Could not confirm classical exception")
        let old = store.books
        try require(store.flush(), "Could not persist classical fixture")
        let savedOld = LibraryStore(libraryFile: index).books
        let preview = await store.makePreview(urls: [root], kind: .modern)
        try require(store.roots.count == 1 && old == store.books, "Preview mutated library")
        try require(preview.defaultSelection == [loose.path, novel.path, omitted.path, ancient.path, distBook.path], "Modern defaults or nested rule incorrect")
        try require(preview.results.first?.reviewReasons[topic.path] != nil && preview.results.first?.skipped[package.path] != nil, "Image group or package not reported")
        var chosen = preview.defaultSelection
        chosen.remove(omitted.path)
        chosen.insert(ancillary.path)
        try require(store.confirm(preview, selecting: chosen), "Modern confirmation failed")
        store.catalogScope = .modern
        try require(Set(store.scopedBooks.map(\.localPath)) == [loose.path, novel.path, ancillary.path, distBook.path], "Modern scope is wrong")
        try require(store.modernDirectories.counts[empty.path] == 0 && store.modernDirectories.counts[root.path] == 4, "Missing empty folder or wrong recursive count")
        store.sidebarSelection = .folder(topic.path)
        try require(store.filteredBooks.count == 2, "Folder selection is wrong")
        guard var edited = store.filteredBooks.first(where: { $0.localPath == novel.path }) else { throw CocoaError(.fileReadUnknown) }
        try require(edited.classificationID == Classification.defaultUnclassifiedID, "Modern 地理 was classified as 四库")
        edited.title = "手动书名"; edited.translatorText = "译者甲"; edited.publicationYearText = "2001"; edited.isbnText = "123"; edited.isFavorite = true
        store.update(edited)
        store.updateReadProgress(bookID: edited.id, page: 3)
        store.searchText = "译者甲"
        try require(store.filteredBooks.map(\.id) == [edited.id], "Translator search failed")
        store.searchText = ""
        let child = await store.makePreview(urls: [topic], kind: .modern)
        try require(!child.defaultSelection.contains(omitted.path) && child.defaultSelection.contains(ancillary.path), "Nested root lost prior choices")
        try require(store.confirm(child, selecting: child.defaultSelection), "Nested import failed")
        await store.rescanKnownRoots()
        try require(store.books.count == 5 && store.flush(), "Overlapping rescan added an unchecked file or duplicated books")
        let reloaded = LibraryStore(libraryFile: index)
        reloaded.catalogScope = .modern
        reloaded.sidebarSelection = .favorites
        try require(reloaded.filteredBooks.first?.lastReadPage == 3 && reloaded.filteredBooks.first?.title == "手动书名", "Reload lost edits or progress")
        reloaded.catalogScope = .classic
        try require(reloaded.scopedBooks == savedOld, "Classic exception lost its identity or content")
        print("PASS: modern preview, nested catalog rules, directory tree, exclusions, metadata and progress")
    }
}
