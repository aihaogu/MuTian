import Foundation

struct ImportRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
    let initialKind: CatalogKind
}

struct ImportPreview: Sendable {
    let originalRoots: [LibraryRoot]
    var proposedRoots: [LibraryRoot]
    let results: [ScanResult]

    var defaultSelection: Set<String> {
        results.reduce(into: []) { $0.formUnion($1.defaultSelection) }
    }
}

/// Display indexed directories up to their outermost imported location, including loose books.
struct LibraryDirectories {
    let children: [String: [String]]
    let counts: [String: Int]

    init(books: [Book], roots: [LibraryRoot]) {
        // Library paths have already been standardized by the scanner. Build the tree from the
        // index, without asking the filesystem whether each path is a directory.
        let bySpecificity = roots.sorted { $0.path.count > $1.path.count }
        let outerRoots = bySpecificity.reversed().filter { root in
            !roots.contains { $0.path != root.path && $0.contains(root.path) }
        }
        var branches: [String: Set<String>] = [:]
        var editions: [String: Set<UUID>] = [:]
        struct Branch: Hashable {
            let directory: String
            let top: String
        }
        var ancestors: [Branch: [String]] = [:]
        func branch(from directory: String, upTo top: String) -> [String] {
            let key = Branch(directory: directory, top: top)
            if let cached = ancestors[key] { return cached }
            var path = directory
            var chain = [path]
            while path != top {
                let parent = (path as NSString).deletingLastPathComponent
                guard parent != path, !parent.isEmpty else { break }
                branches[parent, default: []].insert(path)
                chain.append(parent)
                path = parent
            }
            branches["", default: []].insert(path)
            ancestors[key] = chain
            return chain
        }
        for root in roots {
            let top = outerRoots.first { $0.contains(root.path) }?.path ?? root.path
            for key in root.directories ?? [] {
                let path = key == "." ? root.path : (root.path as NSString).appendingPathComponent(key)
                guard bySpecificity.first(where: { $0.contains(path) })?.kind == .modern else { continue }
                for ancestor in branch(from: path, upTo: top) where editions[ancestor] == nil {
                    editions[ancestor] = []
                }
            }
        }
        for book in books {
            let path = book.localPath
            let directory = book.fileType == .imageSequence ? path : (path as NSString).deletingLastPathComponent
            let outer = outerRoots.first { $0.contains(path) }?.path
            let top = outer == path ? directory : (outer ?? directory)
            for ancestor in branch(from: directory, upTo: top) {
                editions[ancestor, default: []].insert(book.editionGroupID ?? book.id)
            }
        }
        children = branches.mapValues { $0.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
        counts = editions.mapValues(\.count)
    }
}
