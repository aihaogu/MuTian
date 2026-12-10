import Foundation

enum BookISBN {
    /// Accept complete ISBNs only; reject arbitrary identifiers, ASINs and internal numeric keys.
    static func normalized(_ value: String) -> String? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        for prefix in ["URN:ISBN:", "ISBN-13:", "ISBN-10:", "ISBN:", "ISBN "] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
            break
        }
        let chars = Array(text.filter { !$0.isWhitespace && !"-‐‑–".contains($0) })
        guard chars.count == 10 || chars.count == 13 else { return nil }
        let digits = chars.enumerated().compactMap { index, char -> Int? in
            if chars.count == 10 && index == 9 && char == "X" { return 10 }
            return char.isASCII ? char.wholeNumberValue : nil
        }
        guard digits.count == chars.count else { return nil }
        if digits.count == 10 {
            let sum = digits.enumerated().reduce(0) { $0 + (10 - $1.offset) * $1.element }
            guard sum % 11 == 0 else { return nil }
            let base = [9, 7, 8] + Array(digits.prefix(9))
            return base.map(String.init).joined() + String(checkDigit(base))
        }
        let prefix = String(chars.prefix(3))
        guard ["978", "979"].contains(prefix),
              checkDigit(Array(digits.prefix(12))) == digits.last else { return nil }
        return String(chars)
    }

    private static func checkDigit(_ firstTwelve: [Int]) -> Int {
        let sum = firstTwelve.enumerated().reduce(0) { $0 + $1.element * ($1.offset.isMultiple(of: 2) ? 1 : 3) }
        return (10 - sum % 10) % 10
    }
}

struct FormatCandidate: Identifiable {
    let files: [Book]
    let reason: String
    let conflicts: [String]
    let wasSeparated: Bool
    var id: UUID { files[0].id }
    var ids: Set<UUID> { Set(files.map(\.id)) }
}

enum EditionCatalog {
    static func orderedFiles(_ files: [Book]) -> [Book] {
        let priority = ["EPUB": 0, "PDF": 1, "TXT": 2]
        return files.sorted {
            if ($0.id == $0.editionGroupID) != ($1.id == $1.editionGroupID) { return $0.id == $0.editionGroupID }
            let left = priority[$0.formatName] ?? 3
            let right = priority[$1.formatName] ?? 3
            return left == right ? $0.localPath.localizedStandardCompare($1.localPath) == .orderedAscending : left < right
        }
    }

    private static func key(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func conflicts(in files: [Book]) -> [String] {
        var result: [String] = []
        for field in [BookField.title, .author, .translator, .publisher, .publicationYear, .edition, .volume, .isbn] {
            let values = Set(files.compactMap { book -> String? in
                let raw = book[keyPath: field.keyPath]
                guard let text = raw.nilIfEmpty else { return nil }
                return field == .isbn ? BookISBN.normalized(text) ?? text : key(text)
            })
            if values.count > 1 { result.append(field.rawValue + "：" + values.sorted().joined(separator: " / ")) }
        }
        let markers = Set(files.compactMap { volumeMarker($0.fileName) })
        if markers.count > 1 {
            result.append("文件名册次：" + markers.sorted().joined(separator: " / "))
        }
        if Set(files.compactMap(\.volumeSetID)).count > 1 || Set(files.compactMap(\.volumePosition)).count > 1 {
            result.append("已编入不同套书或册序")
        }
        return result
    }

    /// Prefer co-located filenames, then checked ISBNs, then titles. Never chain weak matches.
    static func candidates(_ files: [Book], includeSeparated: Bool = false) -> [FormatCandidate] {
        var remaining = files.filter { [.pdf, .ebook, .text, .document].contains($0.fileType) }
        let existing = Dictionary(grouping: remaining, by: { $0.editionGroupID ?? $0.id })
        var candidates: [FormatCandidate] = []
        func collect(reason: String, by groupKey: (Book) -> String?) {
            var buckets: [String: [Book]] = [:]
            for book in remaining {
                if let value = groupKey(book) { buckets[value, default: []].append(book) }
            }
            var consumed: Set<UUID> = []
            for bucket in buckets.keys.sorted() {
                guard let matches = buckets[bucket] else { continue }
                let editions = Set(matches.map { $0.editionGroupID ?? $0.id })
                let group = editions.flatMap { existing[$0] ?? [] }
                guard group.allSatisfy({ !consumed.contains($0.id) }) else { continue }
                guard Set(group.map(\.formatName)).count > 1,
                      Set(group.map { $0.editionGroupID ?? $0.id }).count > 1 else { continue }
                let ids = Set(group.map(\.id))
                let separated = group.contains { !($0.separatedFormatIDs ?? []).isDisjoint(with: ids) }
                consumed.formUnion(ids)
                guard !separated || includeSeparated else { continue }
                candidates.append(FormatCandidate(files: orderedFiles(group), reason: reason,
                                                   conflicts: conflicts(in: group), wasSeparated: separated))
            }
            remaining.removeAll { consumed.contains($0.id) }
        }
        collect(reason: "同目录、同文件名") {
            let url = URL(fileURLWithPath: $0.localPath)
            return url.deletingLastPathComponent().path + "/" + key($0.fileName)
        }
        collect(reason: "ISBN 一致") { BookISBN.normalized($0.isbnText) }
        collect(reason: "题名一致，请核对版本") { key($0.title).nilIfEmpty }
        return candidates.sorted { $0.files[0].localPath.localizedStandardCompare($1.files[0].localPath) == .orderedAscending }
    }

    private static func volumeMarker(_ raw: String) -> String? {
        let text = raw.replacingOccurrences(of: "冊", with: "册")
        guard let range = text.range(of: #"(?:全|共|第)?[0-9〇零一二三四五六七八九十百]{1,8}[册卷部]|[上中下][册卷部]"#, options: .regularExpression) else { return nil }
        let marker = String(text[range])
        let number = marker.filter { "0123456789〇零一二三四五六七八九十百".contains($0) }
        if let value = BookNameParser.chineseNumber(number), let unit = marker.last {
            return (marker.hasPrefix("全") || marker.hasPrefix("共") ? "全" : "第") + String(value) + String(unit)
        }
        return marker
    }

    static func orderedVolumes(_ books: [Book]) -> [Book] {
        func position(_ book: Book) -> Int? {
            if let position = book.volumePosition { return position }
            let text = (book.volumeText.isEmpty ? book.fileName : book.volumeText).replacingOccurrences(of: "冊", with: "册")
            if let match = text.range(of: #"第?[0-9〇零一二三四五六七八九十百]{1,8}(?=[册卷部集])"#, options: .regularExpression) {
                return BookNameParser.chineseNumber(String(text[match]).replacingOccurrences(of: "第", with: ""))
            }
            for (n, token) in ["上", "中", "下"].enumerated() where text == token || text.contains(token + "册") || text.contains(token + "卷") { return n + 1 }
            return nil
        }
        return books.sorted {
            let a = position($0) ?? .max, b = position($1) ?? .max
            return a == b ? $0.localPath.localizedStandardCompare($1.localPath) == .orderedAscending : a < b
        }
    }
}
