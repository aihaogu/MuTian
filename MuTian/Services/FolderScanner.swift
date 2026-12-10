import Foundation
import CryptoKit

struct ScanResult: Sendable {
    var books: [Book]
    var scannedPath: String
    var isComplete = true
    var reviewReasons: [String: String] = [:]
    var defaultSelection: Set<String> = []
    var directories: [String] = []
    var skipped: [String: String] = [:]
    var packages: Set<String> = []
    // Each visible regular file is either skipped or belongs to exactly one selectable record.
    var fileOwners: [String: String] = [:]
    var reused: Set<String> = []
}

enum FolderScanner {
    static func scan(root: URL, roots: [LibraryRoot] = [], overrides: [String: CatalogKind] = [:],
                     preview: Bool = false, indexed: [String: Book] = [:]) -> ScanResult {
        let root = root.standardizedFileURL
        var result = ScanResult(books: [], scannedPath: root.path)
        let fm = FileManager.default
        func kind(_ path: String) -> CatalogKind {
            overrides[path] ?? LibraryRoot.owning(path, in: roots)?.kind ?? .classic
        }

        func metadata(for url: URL) -> MetadataCandidate {
            let owner = LibraryRoot.owning(url.path, in: roots)
            let context = owner.map { URL(fileURLWithPath: $0.path) } ?? root
            return MetadataParser.parseMetadata(for: url, root: context, kind: kind(url.path))
        }

        // A preview additionally exposes unchecked image sequences, ancillary text and prior exclusions.
        func consider(_ url: URL, reason: String?) -> Bool {
            let path = url.path
            let owner = LibraryRoot.owning(path, in: roots)
            let key = owner?.key(for: path) ?? "."
            let included = owner?.includedItems?.contains(key) == true
            let excluded = owner?.excludedItems?.contains(key) == true
            let selected = !excluded && (included || reason == nil)
            if selected { result.defaultSelection.insert(path) }
            if let reason { result.reviewReasons[path] = reason }
            if excluded && reason == nil { result.reviewReasons[path] = "此前已取消勾选" }
            return selected || preview
        }

        func reportSkip(_ path: String, _ reason: String) {
            result.skipped[path] = reason
        }

        func appendBookFile(_ url: URL) {
            if FileTypeDetector.isImage(url) {
                if FileTypeDetector.isLikelySidecarResource(url) { reportSkip(url.path, "推广或附属图片") }
                return
            }
            guard let fileType = FileTypeDetector.bookFileType(for: url) else {
                let reason: String
                switch url.pathExtension.lowercased() {
                case "mp3", "mp4", "flv", "m4a", "wav", "mkv": reason = "音视频"
                case "ifo", "dict", "idx", "xdx", "syn", "xdf": reason = "词典或专用数据文件"
                case "exe", "ini", "css", "db", "htm", "html": reason = "程序或配套文件"
                default: reason = "附属文件或未支持的格式"
                }
                reportSkip(url.path, reason)
                return
            }
            let modern = kind(url.path) == .modern
            let looksAncillary = fileType == .text && ["目录", "清单", "说明", "未转存资源", "防失联地址"].contains(where: url.lastPathComponent.contains)
            result.fileOwners[url.path] = url.path
            guard consider(url, reason: modern && looksAncillary ? "可能是目录或说明文本" : nil) else { return }
            let stamp = fileStamp(url, kind: kind(url.path),
                                  context: LibraryRoot.owning(url.path, in: roots)?.path ?? root.path)
            // Classic records may inherit a sidecar that changes independently of the book.
            if modern, let stamp, let existing = indexed[url.path], existing.scanStamp == stamp {
                result.books.append(existing)
                result.reused.insert(url.path)
                return
            }
            var book = Book.new(title: url.deletingPathExtension().lastPathComponent,
                                localPath: url.path, fileType: fileType, pageCount: 0)
            book.scanStamp = stamp
            apply(metadata(for: url), to: &book)
            result.books.append(book)
        }

        func appendImageDirectory(_ url: URL) {
            if kind(url.path) == .modern { result.directories.append(url.path) }
            guard let children = try? fm.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
            ) else { result.isComplete = false; return }
            let images = children.filter {
                FileTypeDetector.isImage($0) && !FileTypeDetector.isLikelySidecarResource($0)
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            guard !images.isEmpty else { return }
            for image in images { result.fileOwners[image.standardizedFileURL.path] = url.path }
            let modern = kind(url.path) == .modern
            let reason: String?
            if modern { reason = "目录含 \(images.count) 张图片，勾选可作为影像书" }
            else if images.count == 1, indexed[url.path] == nil, children.contains(where: FileTypeDetector.isPDF) {
                reason = "同目录已有 PDF，单张图片可能是附页"
            } else { reason = nil }
            guard consider(url, reason: reason) else { return }
            var book = Book.new(title: url.lastPathComponent, localPath: url.path,
                                fileType: .imageSequence, pageCount: images.count)
            apply(metadata(for: url), to: &book)
            var digest = SHA256()
            var bytes: Int64 = 0
            let context = LibraryRoot.owning(url.path, in: roots)?.path ?? root.path
            book.pageRecords = NaturalSort.sortURLs(images).enumerated().map { index, imageURL in
                let stamp = fileStamp(imageURL, kind: kind(url.path), context: context)
                bytes += stamp?.bytes ?? 0
                digest.update(data: Data("\(imageURL.lastPathComponent)\u{0}\(stamp?.bytes ?? -1)/\(stamp?.modified ?? 0)/\(stamp?.identity ?? "")\n".utf8))
                return PageRecord(
                    id: UUID(),
                    bookID: book.id,
                    pageIndex: index,
                    imagePath: imageURL.standardizedFileURL.path,
                    ocrText: "",
                    correctedText: "",
                    notes: "",
                    status: "未校对",
                    fileIdentity: stamp?.identity
                )
            }
            book.scanStamp = ScanStamp(bytes: bytes, modified: 0, identity: digest.finalize().map { String(format: "%02x", $0) }.joined(),
                                       catalog: kind(url.path), root: context)
            result.books.append(book)
        }

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), fm.isReadableFile(atPath: root.path) else {
            result.isComplete = false
            return result
        }
        if !isDirectory.boolValue {
            if FileTypeDetector.isImage(root) { reportSkip(root.path, "请选择整组图片所在的文件夹") }
            else { appendBookFile(root) }
            return result
        }
        if FileTypeDetector.shouldSkipDirectory(root) {
            result.packages.insert(root.path)
            reportSkip(root.path, "程序包或系统目录")
            return result
        }
        appendImageDirectory(root)
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isHiddenKey],
                                             options: [], errorHandler: { _, _ in result.isComplete = false; return true }) else {
            result.isComplete = false
            return result
        }
        for case let item as URL in enumerator {
            let url = item.standardizedFileURL
            if Task.isCancelled { result.isComplete = false; break }
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isHiddenKey]) else {
                result.isComplete = false
                continue
            }
            if url.lastPathComponent.hasPrefix(".") {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values.isHidden == true {
                if values.isDirectory == true { enumerator.skipDescendants(); result.packages.insert(url.path) }
                reportSkip(url.path, "系统标记为隐藏的项目")
            } else if values.isDirectory == true {
                if FileTypeDetector.shouldSkipDirectory(url) {
                    enumerator.skipDescendants()
                    result.packages.insert(url.path)
                    reportSkip(url.path, "程序包或系统目录")
                } else {
                    appendImageDirectory(url)
                }
            } else if values.isRegularFile == true {
                appendBookFile(url)
            }
        }
        return result
    }

    private static func apply(_ metadata: MetadataCandidate, to book: inout Book) {
        if let title = metadata.title, !title.isEmpty {
            book.title = title
        }
        if let author = metadata.author {
            book.author = author
        }
        if let dynasty = metadata.dynasty {
            book.dynasty = dynasty
        }
        if let edition = metadata.edition {
            book.edition = edition
        }
        if let classificationID = metadata.classificationID {
            book.classificationID = classificationID
        }
        if let sourceName = metadata.sourceName {
            book.sourceName = sourceName
        }
        if let sourceURL = metadata.sourceURL {
            book.sourceURL = sourceURL
        }
        book.publisher = metadata.publisher
        book.seriesName = metadata.seriesName
        book.volume = metadata.volume
    }

    private static func fileStamp(_ url: URL, kind: CatalogKind, context: String) -> ScanStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, let modified = attrs[.modificationDate] as? Date,
              let identity = PageRecordMerger.fileIdentity(in: attrs) else { return nil }
        return ScanStamp(bytes: size.int64Value, modified: modified.timeIntervalSince1970,
                         identity: identity, catalog: kind, root: context)
    }
}
