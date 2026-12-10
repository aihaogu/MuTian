import Foundation

extension LibraryStore {
    func preferredFile(for book: Book) -> Book {
        let files = editionFiles(for: book)
        return files.filter { $0.lastReadAt != nil }.max { ($0.lastReadAt ?? .distantPast) < ($1.lastReadAt ?? .distantPast) } ?? files[0]
    }

    // All files in a confirmed edition use its reviewed catalogue fields for future matching.
    // Keep their original fields on disk so separating them restores their own records.
    private func matchingFile(_ file: Book) -> Book {
        let primary = editionFiles(for: file)[0]
        guard primary.id != file.id else { return file }
        var record = file
        for field in BookField.allCases { record[keyPath: field.keyPath] = primary[keyPath: field.keyPath] }
        return record
    }

    func formatCandidates(for targets: [Book], includeSeparated: Bool = false) -> [FormatCandidate] {
        let files = editionRows(targets).filter { kind(of: $0) == .modern }.flatMap { editionFiles(for: $0) }
        return EditionCatalog.candidates(files.map(matchingFile), includeSeparated: includeSeparated)
    }

    /// One atomic index change for the checked groups. Validate the current records again at commit.
    func linkFormats(_ groups: [Set<UUID>]) -> Bool {
        guard !groups.isEmpty, loadError == nil, !isScanning else { return false }
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        var groupByFile: [UUID: UUID] = [:]
        var catalogFields: [UUID: [BookField: String]] = [:]
        var volumeByFile: [UUID: Book] = [:]
        for ids in groups {
            let files = ids.compactMap { byID[$0] }
            guard files.count == ids.count, files.allSatisfy({ kind(of: $0) == .modern }),
                  Set(files.map(\.formatName)).count > 1, Set(files.map { $0.editionGroupID ?? $0.id }).count > 1,
                  EditionCatalog.conflicts(in: files.map(matchingFile)).isEmpty,
                  files.allSatisfy({ editionFiles(for: $0).allSatisfy { ids.contains($0.id) } }),
                  ids.allSatisfy({ groupByFile[$0] == nil }) else { return false }
            let primary = EditionCatalog.orderedFiles(files)[0]
            for field in BookField.allCases where primary[keyPath: field.keyPath].isEmpty {
                if let value = files.compactMap({ $0[keyPath: field.keyPath].nilIfEmpty }).first {
                    catalogFields[primary.id, default: [:]][field] = value
                }
            }
            for id in ids {
                groupByFile[id] = primary.id
                volumeByFile[id] = files.first { $0.volumeSetID != nil }
            }
        }
        guard backupLibrary(named: "edition-link") else { return false }
        var updated = books
        for i in updated.indices {
            let id = updated[i].id
            guard let group = groupByFile[id] else { continue }
            for (field, value) in catalogFields[id] ?? [:] { updated[i][keyPath: field.keyPath] = value }
            updated[i].editionGroupID = group
            updated[i].separatedFormatIDs = updated[i].separatedFormatIDs?.filter { groupByFile[$0] != group }
            if let volume = volumeByFile[id] {
                updated[i].volumeSetID = volume.volumeSetID
                updated[i].volumePosition = volume.volumePosition
            }
        }
        books = updated
        if let selectedBookID, let group = groupByFile[selectedBookID] { self.selectedBookID = group }
        syncSelectionWithFilter()
        return true
    }

    func separateFormats(of book: Book) -> Bool {
        guard loadError == nil, !isScanning, let current = books.first(where: { $0.id == book.id }) else { return false }
        let members = editionFiles(for: current)
        let ids = Set(members.map(\.id))
        guard ids.count > 1, backupLibrary(named: "edition-split") else { return false }
        var updated = books
        for i in updated.indices where ids.contains(updated[i].id) {
            let siblings = ids.subtracting([updated[i].id])
            updated[i].separatedFormatIDs = (updated[i].separatedFormatIDs ?? []).union(siblings)
            updated[i].editionGroupID = nil
            if updated[i].id != members[0].id {
                updated[i].volumeSetID = nil
                updated[i].volumePosition = nil
            }
        }
        books = updated
        syncSelectionWithFilter()
        return true
    }

    func volumes(of book: Book) -> [Book] {
        guard let set = book.volumeSetID else { return [] }
        return EditionCatalog.orderedVolumes(editionRows(books.filter { $0.volumeSetID == set && kind(of: $0) == .modern }))
    }

    /// Accept an ordered list of separately readable editions. Retain other sets unless all their members are selected.
    func arrangeVolumes(_ ids: [UUID]) -> Bool {
        guard loadError == nil, !isScanning, ids.count >= 2, Set(ids).count == ids.count else { return false }
        var positions: [UUID: Int] = [:]
        var existingSet: UUID?
        let selected = Set(ids)
        for (position, id) in ids.enumerated() {
            guard let book = books.first(where: { $0.id == id }), kind(of: book) == .modern,
                  editionFiles(for: book)[0].id == id,
                  volumes(of: book).allSatisfy({ selected.contains($0.id) }) else { return false }
            existingSet = existingSet ?? book.volumeSetID
            for file in editionFiles(for: book) { positions[file.id] = position + 1 }
        }
        guard backupLibrary(named: "volume-order") else { return false }
        let set = existingSet ?? UUID()
        var updated = books
        for i in updated.indices {
            if let position = positions[updated[i].id] {
                updated[i].volumeSetID = set
                updated[i].volumePosition = position
            }
        }
        books = updated
        return true
    }

    func dissolveVolumeSet(_ id: UUID) -> Bool {
        guard loadError == nil, !isScanning, books.contains(where: { $0.volumeSetID == id }),
              backupLibrary(named: "volume-split") else { return false }
        var updated = books
        for i in updated.indices where updated[i].volumeSetID == id {
            updated[i].volumeSetID = nil
            updated[i].volumePosition = nil
        }
        books = updated
        return true
    }
}
