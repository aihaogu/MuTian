import Foundation

enum SidebarSelection: Hashable, Codable {
    case all
    case folder(String)
    case favorites
    case downloads
    case statistics
    case status(BookStatus)
    case classification(String)
    case source(String)
    case series(String)
}

extension SidebarSelection {
    var usesBookDetail: Bool {
        switch self {
        case .downloads, .statistics:
            return false
        case .all, .folder, .favorites, .status, .classification, .source, .series:
            return true
        }
    }
}
