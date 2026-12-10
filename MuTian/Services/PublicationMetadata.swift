import Foundation
import PDFKit

struct MetadataReviewResult: Sendable {
    var proposals: [BookChangeProposal] = []
    var issues: [String] = []
}

enum PublicationMetadata {
    struct Input: Sendable {
        let book: Book
        let files: [Book]
        let roots: [LibraryRoot]
    }

    static func review(_ inputs: [Input]) -> MetadataReviewResult {
        var result = MetadataReviewResult()
        for input in inputs {
            if Task.isCancelled { break }
            var evidence: [BookField: [FieldEvidence]] = [:]
            var uncertain: Set<BookField> = []
            for file in input.files {
                if Task.isCancelled { break }
                let url = URL(fileURLWithPath: file.localPath)
                let label = url.lastPathComponent
                func add(_ field: BookField, _ text: String?, _ source: String) {
                    guard let value = text?.nilIfEmpty else { return }
                    evidence[field, default: []].append(FieldEvidence(value: value, source: source + " · " + label))
                }
                do {
                    switch file.formatName {
                    case "EPUB":
                        let fields = try epubFields(url)
                        for (field, entries) in fields {
                            for entry in entries {
                                add(field, entry.value, entry.source)
                                if field == .publicationYear && entry.source.contains("未注明") { uncertain.insert(field) }
                            }
                        }
                    case "PDF":
                        guard let document = PDFDocument(url: url), !document.isLocked else { throw CocoaError(.fileReadCorruptFile) }
                        let attributes = document.documentAttributes
                        add(.title, attributes?[PDFDocumentAttribute.titleAttribute] as? String, "PDF 标题")
                        add(.author, attributes?[PDFDocumentAttribute.authorAttribute] as? String, "PDF 作者")
                    default: break
                    }
                } catch is CancellationError {
                    break
                } catch {
                    result.issues.append(label + "：" + error.localizedDescription)
                }
                let name = BookNameParser.parse(name: file.fileName)
                let root = LibraryRoot.owning(file.localPath, in: input.roots).map { URL(fileURLWithPath: $0.path) }
                let context = BookNameParser.parse(itemURL: url, root: root)
                for field in BookField.allCases {
                    let plain = field.value(in: name)
                    add(field, plain, "文件名")
                    let inferred = field.value(in: context)
                    if inferred != plain { add(field, inferred, "文件名与所在目录") }
                }
                if name.edition.range(of: #"^[12][0-9]{3}$"#, options: .regularExpression) != nil {
                    add(.publicationYear, name.edition, "文件名中的年份（待核）")
                    uncertain.insert(.publicationYear)
                }
            }
            if Task.isCancelled { break }
            let changes = BookField.allCases.compactMap { field -> FieldChange? in
                let old = input.book[keyPath: field.keyPath]
                let entries = evidence[field] ?? []
                var choices: [FieldEvidence] = []
                for value in entries.map(\.value) where !choices.contains(where: { $0.value == value }) {
                    var sources: [String] = []
                    for item in entries where item.value == value && !sources.contains(item.source) { sources.append(item.source) }
                    choices.append(FieldEvidence(value: value, source: sources.joined(separator: "；")))
                }
                guard let candidate = choices.first(where: { $0.value != old }) else { return nil }
                return FieldChange(field: field, oldValue: old, newValue: candidate.value,
                                   isAccepted: old.isEmpty && choices.count == 1 && !uncertain.contains(field) && field != .title,
                                   choices: choices)
            }
            if !changes.isEmpty {
                result.proposals.append(BookChangeProposal(bookID: input.book.id, fileName: input.book.displayTitle, changes: changes))
            }
        }
        return result
    }

    /// Read only the ZIP container and the package document, without extracting chapters or covers.
    private static func member(_ path: String, of url: URL) throws -> Data {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("-"),
              !path.split(separator: "/").contains(".."),
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]\\")) == nil else { throw CocoaError(.fileReadInvalidFileName) }
        if Task.isCancelled { throw CancellationError() }
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        task.arguments = ["-p", url.path, path]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let reader = pipe.fileHandleForReading
        defer { try? reader.close(); task.waitUntilExit() }
        var output = Data()
        while let chunk = try reader.read(upToCount: 65536), !chunk.isEmpty {
            if Task.isCancelled {
                task.terminate()
                throw CancellationError()
            }
            guard output.count + chunk.count <= 8 * 1024 * 1024 else {
                task.terminate()
                throw CocoaError(.fileReadTooLarge)
            }
            output.append(chunk)
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0, !output.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return output
    }

    private static func xml(_ data: Data) throws -> XMLDocument {
        try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
    }

    static func epubFields(_ url: URL) throws -> [BookField: [FieldEvidence]] {
        let container = try xml(member("META-INF/container.xml", of: url))
        guard let path = try container.nodes(forXPath: "//*[local-name()='rootfile']/@full-path").first?.stringValue else { throw CocoaError(.fileReadCorruptFile) }
        let package = try xml(member(path, of: url))
        guard let metadata = try package.nodes(forXPath: "/*[local-name()='package']/*[local-name()='metadata']").first else { throw CocoaError(.fileReadCorruptFile) }
        let elements = metadata.children?.compactMap { $0 as? XMLElement } ?? []
        func attribute(_ node: XMLElement, _ name: String) -> String {
            node.attributes?.first { $0.localName == name }?.stringValue ?? ""
        }
        func refinement(_ node: XMLElement, _ property: String) -> String {
            let id = attribute(node, "id")
            guard !id.isEmpty else { return "" }
            return elements.first { $0.localName == "meta" && attribute($0, "refines") == "#" + id && attribute($0, "property") == property }?.stringValue ?? ""
        }
        var fields: [BookField: [FieldEvidence]] = [:]
        var authors: [String] = [], translators: [String] = []
        func add(_ field: BookField, _ value: String, _ source: String) {
            fields[field, default: []].append(FieldEvidence(value: value, source: "EPUB OPF " + source))
        }
        for node in elements {
            guard let value = node.stringValue?.nilIfEmpty else { continue }
            switch node.localName {
            case "title": add(.title, value, "题名")
            case "publisher": add(.publisher, value, "出版者")
            case "creator", "contributor":
                let declared = attribute(node, "role")
                let role = (declared.isEmpty ? refinement(node, "role") : declared).lowercased()
                if role == "trl" { translators.append(value) }
                else if role == "aut" || (role.isEmpty && node.localName == "creator") { authors.append(value) }
            case "identifier":
                let scheme = attribute(node, "scheme").lowercased()
                let type = refinement(node, "identifier-type")
                guard (scheme.isEmpty || scheme == "isbn"), (type.isEmpty || ["02", "15", "ISBN"].contains(type)),
                      let isbn = BookISBN.normalized(value) else { continue }
                // Untyped 10-digit internal IDs can also pass the ISBN checksum.
                guard scheme == "isbn" || !type.isEmpty || value.uppercased().contains("ISBN") || value.hasPrefix("978") || value.hasPrefix("979") else { continue }
                add(.isbn, isbn, "标识符 " + value)
            case "date":
                let event = attribute(node, "event").lowercased()
                guard event == "publication" || event.isEmpty,
                      let year = value.range(of: #"^[12][0-9]{3}(?=$|[-/ T])"#, options: .regularExpression) else { continue }
                add(.publicationYear, String(value[year]), (event.isEmpty ? "日期（未注明用途） " : "出版日期 ") + value)
            default: break
            }
        }
        if !authors.isEmpty { add(.author, authors.joined(separator: "、"), "作者") }
        if !translators.isEmpty { add(.translator, translators.joined(separator: "、"), "译者") }
        return fields
    }
}
