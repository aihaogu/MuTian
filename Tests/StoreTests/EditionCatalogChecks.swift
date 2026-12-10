import Foundation
import PDFKit
import AppKit

extension StoreRegressionChecks {
    @MainActor
    static func testEditions(_ base: URL) async throws {
        let index = base.appendingPathComponent("editions.json")
        let store = LibraryStore(libraryFile: index)
        var root = LibraryRoot.new(path: base.path)
        root.catalog = .modern
        store.roots = [root]
        var epub = Book.new(title: "同版书", localPath: base.appendingPathComponent("甲/同版书.epub").path, fileType: .ebook, pageCount: 0)
        var pdf = Book.new(title: epub.title, localPath: base.appendingPathComponent("乙/别名.pdf").path, fileType: .pdf, pageCount: 9)
        epub.isbn = "7-02-002580-3"; pdf.isbn = BookISBN.normalized(epub.isbnText)
        epub.notes = "EPUB 章节笔记"; pdf.notes = "PDF 第七页笔记"; pdf.isFavorite = true
        epub.lastReadPage = 2; pdf.lastReadPage = 6; pdf.lastReadAt = Date()
        store.books = [epub, pdf]; store.catalogScope = .modern
        try require(BookISBN.normalized(epub.isbnText) == "9787020025800" && BookISBN.normalized("9787020025801") == nil, "ISBN checksum/conversion failed")
        var groups = store.formatCandidates(for: store.scopedBooks)
        try require(groups.count == 1 && groups[0].reason == "ISBN 一致" && groups[0].conflicts.isEmpty, "Equivalent ISBN formats did not match")
        pdf.translator = "乙"; epub.translator = "甲"; store.books = [epub, pdf]
        try require(!store.linkFormats([groups[0].ids]), "Stale candidate merged conflicting translations")
        groups = store.formatCandidates(for: store.scopedBooks)
        try require(groups[0].conflicts.contains { $0.contains("译者") }, "Conflict was not surfaced")
        pdf.translator = nil; store.books = [epub, pdf]
        try require(store.linkFormats([groups[0].ids]), "Confirmed formats failed")
        let primary = try unwrap(store.scopedBooks.first, "Missing edition")
        try require(store.scopedBooks.count == 1 && store.scopedFiles.count == 2 && store.editionFiles(for: primary).count == 2, "Edition/file totals wrong")
        try require(store.browseSummary.total == 1 && store.browseSummary.favoriteCount == 1 &&
                    store.browseSummary.physicalFileCount == 2, "Sidebar/statistics edition totals disagree")
        try require(store.modernDirectories.counts[base.path] == 1, "Shared parent counted one edition twice")
        store.sidebarSelection = .folder(base.appendingPathComponent("乙").path)
        try require(store.filteredBooks.map(\.id) == [primary.id], "Cross-directory format unreachable")
        store.sidebarSelection = .favorites; store.searchText = "第七页笔记"
        try require(store.filteredBooks.map(\.id) == [primary.id] && store.preferredFile(for: primary).id == pdf.id, "Alternate notes/favorite/resume lost")
        try require(store.flush(), "Edition did not persist")
        let restored = LibraryStore(libraryFile: index)
        let group = try unwrap(restored.scopedBooks.first, "Missing restored edition")
        let copies = restored.editionFiles(for: group)
        try require(copies.first { $0.id == epub.id }?.lastReadPage == 2 && copies.first { $0.id == pdf.id }?.notes == pdf.notes, "File-specific state changed")
        try require(restored.separateFormats(of: group) && restored.scopedBooks.count == 2, "Unable to separate")
        try require(restored.formatCandidates(for: restored.scopedBooks).isEmpty && restored.formatCandidates(for: restored.scopedBooks, includeSeparated: true).count == 1, "Split decision forgotten")
        let invalid = Book.new(title: "损坏", localPath: base.appendingPathComponent("missing.epub").path, fileType: .ebook, pageCount: 0)
        let broken = PublicationMetadata.review([.init(book: invalid, files: [invalid], roots: [root])])
        try require(broken.issues.count == 1, "Unreadable metadata was treated as success")

        let pdfURL = base.appendingPathComponent("新书.pdf")
        let doc = PDFDocument()
        let img = NSImage(size: NSSize(width: 72, height: 72), flipped: false) { rect in NSColor.white.setFill(); rect.fill(); return true }
        if let page = PDFPage(image: img) { doc.insert(page, at: 0) }
        doc.documentAttributes = [PDFDocumentAttribute.titleAttribute: "属性书名", PDFDocumentAttribute.authorAttribute: "属性作者", PDFDocumentAttribute.creationDateAttribute: Date()]
        try require(doc.write(to: pdfURL), "Could not create metadata PDF")
        var sample = Book.new(title: "手录书名", localPath: pdfURL.path, fileType: .pdf, pageCount: 1)
        let review = PublicationMetadata.review([.init(book: sample, files: [sample], roots: [root])])
        let changes = try unwrap(review.proposals.first, "Missing PDF metadata").changes
        try require(changes.first { $0.field == .author }?.newValue == "属性作者" && !changes.contains { $0.field == .publicationYear }, "PDF author/date extraction wrong")
        let title = try unwrap(changes.first { $0.field == .title }, "No title choices")
        try require(!title.isAccepted && Set(title.choices.map(\.value)) == ["属性书名","新书"], "Title alternatives were not preserved")
        var accepted = title; accepted.isAccepted = true
        sample.title = "核对窗口打开后手改"
        try require(!BookRecognition.apply(.init(bookID: sample.id, fileName: "", changes: [accepted]), to: &sample), "Stale review overwrote manual edit")

        let cancelledTask = Task { () -> (MetadataReviewResult, Bool) in
            withUnsafeCurrentTask { $0?.cancel() }
            let cancelledReview = PublicationMetadata.review([.init(book: sample, files: [sample, invalid], roots: [root])])
            var threwCancellation = false
            do { _ = try PublicationMetadata.epubFields(invalid.localPath.isEmpty ? pdfURL : URL(fileURLWithPath: invalid.localPath)) }
            catch is CancellationError { threwCancellation = true }
            catch { threwCancellation = false }
            return (cancelledReview, threwCancellation)
        }
        let (cancelledReview, threwCancellation) = await cancelledTask.value
        try require(threwCancellation && cancelledReview.issues.isEmpty && cancelledReview.proposals.isEmpty,
                    "Cancelled metadata review reported false issues or partial proposals")

        print("PASS: edition ISBN/conflicts, alternate path/search/notes/progress, split decisions, PDF evidence")
    }

    static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw NSError(domain: "EditionChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        return value
    }
}
