import Foundation
import CryptoKit

struct ScanReport: Identifiable, Codable, Sendable {
    var id = UUID()
    var date = Date()
    var locations: [String] = []
    var includedCount = 0
    // Accepted files are already indexed. Keep counts and exceptions in the saved history.
    enum CodingKeys: String, CodingKey {
        case id, date, locations, includedCount, added, modified, missing, restored, moved, unavailable, deferred, skipped, packages
    }
    var added: Set<String> = []
    var modified: Set<String> = []
    var missing: Set<String> = []
    var restored: Set<String> = []
    var moved: [String: String] = [:]
    var unavailable: Set<String> = []
    var included: Set<String> = []
    var deferred: [String: String] = [:]
    var skipped: [String: String] = [:]
    var packages: Set<String> = []
    var reused: Set<String> = []

    var fileCount: Int { includedCount + deferred.count + skipped.count }

    mutating func finish() {
        // An explicit file and its parent directory may occur in the same request.
        deferred = deferred.filter { !included.contains($0.key) }
        skipped = skipped.filter { !included.contains($0.key) && deferred[$0.key] == nil }
        includedCount = included.count
    }

    mutating func account(for result: ScanResult) {
        locations.append(result.scannedPath)
        guard result.isComplete else { unavailable.insert(result.scannedPath); return }
        let accepted = Set(result.books.map(\.localPath))
        for (file, owner) in result.fileOwners {
            if accepted.contains(owner) { included.insert(file) }
            else { deferred[file] = result.reviewReasons[owner] ?? "导入时未勾选" }
        }
        packages.formUnion(result.packages)
        for (path, reason) in result.skipped where !result.packages.contains(path) { skipped[path] = reason }
        reused.formUnion(result.reused.intersection(accepted))
    }
}

struct SuspectedCopies: Identifiable {
    struct Key: Hashable {
        let format: String
        let bytes: Int64
    }
    let id: Key
    let files: [Book]

    func compareContents() -> [String: String] {
        var digests: [String: [String]] = [:]
        var labels: [String: String] = [:]
        for file in files {
            if Task.isCancelled { return [:] }
            do {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file.localPath))
                defer { try? handle.close() }
                var hash = SHA256()
                while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                    if Task.isCancelled { return [:] }
                    hash.update(data: data)
                }
                let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                digests[digest, default: []].append(file.localPath)
            } catch { labels[file.localPath] = "读取失败" }
        }
        for (digest, paths) in digests {
            for path in paths {
                labels[path] = paths.count > 1 ? "\(paths.count) 份内容相同 · \(digest.prefix(10))" : "组内内容独有"
            }
        }
        return labels
    }

    static func groups(in books: [Book]) -> [Self] {
        var buckets: [Key: [Book]] = [:]
        for book in books where book.fileType != .imageSequence && book.fileMissing != true {
            guard let bytes = book.scanStamp?.bytes, bytes > 0 else { continue }
            buckets[Key(format: book.formatName, bytes: bytes), default: []].append(book)
        }
        return buckets.compactMap { key, files in
            guard files.count > 1 else { return nil }
            return Self(id: key, files: files.sorted { $0.localPath < $1.localPath })
        }.sorted { $0.files[0].localPath < $1.files[0].localPath }
    }
}
