import Foundation

struct LibraryRoot: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var path: String
    var createdAt: Date
    var lastScannedAt: Date?

    var catalog: CatalogKind?
    // Relative to this location, including "." for an image sequence at the root itself.
    var includedItems: Set<String>?
    var excludedItems: Set<String>?
    var directories: [String]?

    mutating func setIncluded(_ selected: Bool, for key: String, needsConfirmation: Bool) {
        if selected {
            excludedItems?.remove(key)
            if needsConfirmation {
                if includedItems == nil { includedItems = [] }
                includedItems?.insert(key)
            }
        } else {
            includedItems?.remove(key)
            if excludedItems == nil { excludedItems = [] }
            excludedItems?.insert(key)
        }
    }

    var kind: CatalogKind { catalog ?? .classic }

    func contains(_ candidate: String) -> Bool {
        candidate == path || candidate.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }

    func key(for candidate: String) -> String {
        candidate == path ? "." : String(candidate.dropFirst(path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func owning(_ path: String, in roots: [LibraryRoot]) -> LibraryRoot? {
        roots.filter { $0.contains(path) }.max { $0.path.count < $1.path.count }
    }

    static func new(path: String, inheriting parent: LibraryRoot? = nil) -> LibraryRoot {
        var root = LibraryRoot(id: UUID(), path: path, createdAt: Date(), lastScannedAt: nil)
        if let parent {
            root.catalog = parent.catalog
            func relativeChoices(_ items: Set<String>?) -> Set<String>? {
                items.map { keys in
                    Set(keys.compactMap { key in
                        let candidate = key == "." ? parent.path : URL(fileURLWithPath: parent.path).appendingPathComponent(key).path
                        return root.contains(candidate) ? root.key(for: candidate) : nil
                    })
                }
            }
            root.includedItems = relativeChoices(parent.includedItems)
            root.excludedItems = relativeChoices(parent.excludedItems)
        }
        return root
    }
}
