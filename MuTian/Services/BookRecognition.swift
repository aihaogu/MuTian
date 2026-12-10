import Foundation

/// One editable bibliographic field, shared by recognition, batch editing, online lookup and CSV.
enum BookField: String, CaseIterable, Identifiable, Sendable {
    case title = "书名"
    case volume = "卷册"
    case author = "作者"
    case dynasty = "朝代"
    case publisher = "出版社"
    case edition = "版本"
    case series = "丛书"

    case translator = "译者"
    case publicationYear = "出版年"
    case isbn = "ISBN"

    var id: String { rawValue }

    var keyPath: WritableKeyPath<Book, String> {
        switch self {
        case .title: return \.title
        case .volume: return \.volumeText
        case .author: return \.author
        case .dynasty: return \.dynasty
        case .publisher: return \.publisherText
        case .edition: return \.edition
        case .series: return \.seriesText
        case .translator: return \.translatorText
        case .publicationYear: return \.publicationYearText
        case .isbn: return \.isbnText
        }
    }

    func value(in parsed: ParsedBookName) -> String {
        switch self {
        case .title: return parsed.title
        case .volume: return parsed.volume
        case .author: return parsed.author
        case .dynasty: return parsed.dynasty
        case .publisher: return parsed.publisher
        case .edition: return parsed.edition
        case .series: return parsed.series
        case .translator, .publicationYear, .isbn: return ""
        }
    }
}

struct FieldEvidence: Hashable, Sendable {
    var value: String
    var source: String
}

struct FieldChange: Identifiable, Hashable, Sendable {
    var field: BookField
    var oldValue: String
    var newValue: String
    var isAccepted: Bool
    var choices: [FieldEvidence] = []

    var id: String { field.rawValue }
}

struct BookChangeProposal: Identifiable, Hashable, Sendable {
    var bookID: UUID
    var fileName: String
    var changes: [FieldChange]

    var id: UUID { bookID }
    var acceptedCount: Int { changes.filter(\.isAccepted).count }
}

enum BookRecognition {
    /// Compares what the file name says with what the book currently holds.
    /// A change is pre-accepted only when the current value still looks machine-made:
    /// empty, or a fragment of the file name (the v1.0 importer copied pieces of it verbatim).
    static func proposal(for book: Book, parsed: ParsedBookName) -> BookChangeProposal? {
        let fileName = book.fileName
        var changes: [FieldChange] = []
        for field in BookField.allCases {
            let newValue = field.value(in: parsed).trimmingCharacters(in: .whitespacesAndNewlines)
            let oldValue = book[keyPath: field.keyPath]
            guard !newValue.isEmpty, newValue != oldValue else { continue }
            changes.append(FieldChange(
                field: field,
                oldValue: oldValue,
                newValue: newValue,
                isAccepted: looksGenerated(oldValue, fileName: fileName, field: field)
            ))
        }
        return changes.isEmpty ? nil : BookChangeProposal(bookID: book.id, fileName: fileName, changes: changes)
    }

    static func looksGenerated(_ value: String, fileName: String, field: BookField) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        // Also pieces of the name joined by spaces, e.g. 花间集全译 1997.
        return trimmed.split(separator: " ").allSatisfy { fileName.contains($0) }
    }

    static func apply(_ proposal: BookChangeProposal, to book: inout Book) -> Bool {
        var changed = false
        for change in proposal.changes where change.isAccepted {
            guard change.oldValue != change.newValue, book[keyPath: change.field.keyPath] == change.oldValue else { continue }
            book[keyPath: change.field.keyPath] = change.newValue
            if let choice = change.choices.first(where: { $0.value == change.newValue }) {
                if book.publicationSources == nil { book.publicationSources = [:] }
                book.publicationSources?[change.field.rawValue] = PublicationFieldSource(value: choice.value, previousValue: change.oldValue, source: choice.source)
            } else {
                book.publicationSources?.removeValue(forKey: change.field.rawValue)
            }
            changed = true
        }
        return changed
    }
}

extension BookRecognition {
    /// 古籍今注今译丛刊：孟子今注今译 → 古籍今注今译丛刊；中国历代名著全译丛书050 → 中国历代名著全译丛书 (+ 第50册)。
    static func normalizedSeries(_ name: String) -> (series: String, serial: String) {
        var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = base.firstIndex(where: { $0 == "：" || $0 == ":" }) {
            let left = String(base[..<colon]).trimmingCharacters(in: .whitespaces)
            if BookNameParser.containsSeriesKeyword(left) { base = left }
        }
        return BookNameParser.splitSeriesSerial(base)
    }

    /// Key that treats 繁/简 forms and spacing as the same series.
    static func seriesKey(_ name: String) -> String {
        let simplified = name.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? name
        return simplified.filter { !$0.isWhitespace }
    }

    /// Groups series names that are really one series and proposes a single name for each group.
    /// The name used by most books wins; a serial number cut from the name moves into 卷册 when that is empty.
    static func seriesMergeProposals(for books: [Book]) -> [BookChangeProposal] {
        var groups: [String: [String: Int]] = [:]
        for book in books {
            guard let name = book.seriesName else { continue }
            let normalized = normalizedSeries(name).series
            groups[seriesKey(normalized), default: [:]][normalized, default: 0] += 1
        }
        let canonical = groups.mapValues { names in
            names.max { lhs, rhs in
                lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key.count > rhs.key.count
            }!.key
        }

        return books.compactMap { book in
            guard let name = book.seriesName else { return nil }
            let (normalized, serial) = normalizedSeries(name)
            guard let target = canonical[seriesKey(normalized)], target != name else { return nil }
            var changes = [FieldChange(field: .series, oldValue: name, newValue: target, isAccepted: true)]
            if !serial.isEmpty, book.volumeText.isEmpty {
                changes.append(FieldChange(field: .volume, oldValue: "", newValue: serial, isAccepted: true))
            }
            return BookChangeProposal(bookID: book.id, fileName: book.fileName, changes: changes)
        }
    }
}
