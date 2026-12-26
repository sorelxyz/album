import Foundation

/// The text of a Lightroom preset file as names and values, from either format. Nil for every file that is not whole.
struct LightroomFile {
    enum Value {
        case text(String)
        case list([Value])
        case fields([String: Value])

        var text: String? { if case .text(let text) = self { text } else { nil } }
        var fields: [String: Value] { if case .fields(let fields) = self { fields } else { [:] } }

        var number: Double? {
            text.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0.isFinite ? $0 : nil }
        }

        /// The numbers of a list, whose entries can have several ("0, 26"); nil when one of them is no number.
        var numbers: [Double]? {
            guard case .list(let items) = self else { return nil }
            var result: [Double] = []
            for item in items {
                for part in (item.text ?? "").split(separator: ",", omittingEmptySubsequences: false) {
                    guard let number = Value.text(String(part)).number else { return nil }
                    result.append(number)
                }
            }
            return result
        }

        var isEmpty: Bool {
            switch self {
            case .text(let text): text.allSatisfy(\.isWhitespace)
            case .list(let items): items.allSatisfy(\.isEmpty)
            case .fields(let fields): fields.values.allSatisfy(\.isEmpty)
            }
        }
    }

    var name: String?
    var group: String?
    var settings: [String: Value]
}

// MARK: - XMP

extension LightroomFile {
    init?(xmp data: Data) {
        guard let root = XMPReader.read(data),
              let rdf = root.isRDF("RDF") ? root : root.children.first(where: { $0.isRDF("RDF") })
        else { return nil }
        // One description, or several that belong together.
        settings = rdf.children.filter { $0.isRDF("Description") }.reduce(into: [:]) { all, description in
            all.merge(description.fields) { $1 }
        }
        name = Self.words(settings["Name"])
        group = Self.words(settings["Group"])
    }

    /// A name is one text, or a list of one text for each language.
    private static func words(_ value: Value?) -> String? {
        if case .list(let items)? = value { return items.first?.text }
        return value?.text
    }
}

/// An element of an XMP file. `name` and the attributes are without their prefix; only Adobe's settings and RDF count.
private struct XMPElement {
    enum Space { case settings, rdf, other }

    var space: Space
    var name: String
    var attributes: [String: String]
    var children: [XMPElement] = []
    var text = ""

    func isRDF(_ name: String) -> Bool { space == .rdf && self.name == name }

    /// The settings in this element: attributes, child elements, or in a description inside of it.
    var fields: [String: LightroomFile.Value] {
        var result = attributes.mapValues(LightroomFile.Value.text)
        for child in children {
            if child.isRDF("Description") {
                result.merge(child.fields) { $1 }
            } else if child.space == .settings {
                result[child.name] = child.value
            }
        }
        return result
    }

    private var value: LightroomFile.Value {
        if let list = children.first(where: { $0.isRDF("Seq") || $0.isRDF("Alt") || $0.isRDF("Bag") }) {
            return .list(list.children.filter { $0.isRDF("li") }.map(\.value))
        }
        let fields = fields
        return fields.isEmpty ? .text(text) : .fields(fields)
    }
}

private final class XMPReader: NSObject, XMLParserDelegate {
    /// Deeper than any mask of a preset.
    private static let mostDepth = 100
    /// The parser compares each attribute of a tag with all the others: the time grows with the square of their number. Only
    /// the number counts: the table of a profile is one attribute of a megabyte.
    private static let mostAttributes = 5000

    /// The elements that are open now, the root first.
    private var open: [XMPElement] = []
    private var root: XMPElement?
    /// The addresses that each prefix has now, the newest last.
    private var prefixes: [String: [String]] = [:]

    /// The root element of a whole XML file.
    ///
    /// The parser never opens what a file names. It leaves out such a value without an error and without a word to its
    /// delegate, so a file with a document type, which no XMP file has, is refused before.
    static func read(_ data: Data) -> XMPElement? {
        guard let text = utf8(data), text.range(of: Data("<!DOCTYPE".utf8)) == nil, !hasCrowdedTag(text) else { return nil }
        let reader = XMPReader(), parser = XMLParser(data: text)
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        return parser.parse() ? reader.root : nil
    }

    /// The file in UTF-8, with a first line that says so. XMP is UTF-8 or UTF-16; with the other encodings that the parser
    /// knows (UTF-7, IBM037), a check of the bytes would see another text than the parser.
    private static func utf8(_ data: Data) -> Data? {
        let isWide = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
        guard var text = String(data: data, encoding: isWide ? .utf16 : .utf8), !text.utf8.contains(0) else { return nil }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        if text.hasPrefix("<?xml") {
            guard let end = text.range(of: "?>") else { return nil }
            text.removeSubrange(..<end.upperBound)
        }
        return Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\(text)".utf8)
    }

    /// Each attribute has one "=" outside of its quotes. A "<" is never inside a tag, and a ">" in quotes does not end one.
    private static func hasCrowdedTag(_ text: Data) -> Bool {
        text.withUnsafeBytes { bytes in
            var isInTag = false
            var count = 0
            var quote: UInt8?
            for byte in bytes {
                switch byte {
                case UInt8(ascii: "<"): (isInTag, count, quote) = (true, 0, nil)
                case _ where !isInTag: break
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    if quote == nil { quote = byte } else if quote == byte { quote = nil }
                case _ where quote != nil: break
                case UInt8(ascii: ">"): isInTag = false
                case UInt8(ascii: "="):
                    count += 1
                    if count > mostAttributes { return true }
                default: break
                }
            }
            return false
        }
    }

    private static func space(_ address: String?) -> XMPElement.Space {
        switch address {
        case "http://ns.adobe.com/camera-raw-settings/1.0/": .settings
        case "http://www.w3.org/1999/02/22-rdf-syntax-ns#": .rdf
        default: .other
        }
    }

    // A second lock: `read` lets no file with a document type come here.

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI address: String) {
        prefixes[prefix, default: []].append(address)
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        _ = prefixes[prefix]?.popLast()
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String]
    ) {
        guard open.count < Self.mostDepth else { return parser.abortParsing() }
        var settings: [String: String] = [:]
        for (key, value) in attributes {
            // The parser gives an attribute with its prefix.
            let parts = key.split(separator: ":", maxSplits: 1)
            if parts.count == 2, Self.space(prefixes[String(parts[0])]?.last) == .settings { settings[String(parts[1])] = value }
        }
        open.append(XMPElement(space: Self.space(namespaceURI), name: name, attributes: settings))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !open.isEmpty else { return }
        open[open.count - 1].text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let element = open.popLast() else { return }
        if open.isEmpty { root = element } else { open[open.count - 1].children.append(element) }
    }
}

// MARK: - Templates

extension LightroomFile {
    /// `s = { … }`: a table in the language Lua, read as data.
    init?(template data: Data) {
        var reader = TemplateReader(data)
        guard reader.word() == "s", reader.skip("="), case .fields(let fields)? = reader.value(), reader.isAtEnd,
              case .fields(let settings)? = fields["value"]?.fields["settings"]
        else { return nil }
        self.settings = settings
        // Adobe's own names have a key for the translation before them: "$$$/Path/Of/Name=Name".
        name = fields["title"]?.text.map { title in
            title.hasPrefix("$$$") ? title.split(separator: "=", maxSplits: 1).last.map(String.init) ?? title : title
        }
    }
}

/// Reads tables, texts, numbers, true and false. Everything else that Lua has (a call, a sum, a function) ends the reading.
private struct TemplateReader {
    private static let mostDepth = 100
    /// Letters, digits and what else a name or a number can have.
    private static let wordBytes = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-+".utf8)

    private let bytes: [UInt8]
    private var place = 0
    private var depth = 0

    init(_ data: Data) {
        bytes = Array(data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data)
    }

    private var next: UInt8? { place < bytes.count ? bytes[place] : nil }

    /// Spaces, line ends and comments.
    private mutating func skipSpace() {
        while let byte = next {
            if byte == UInt8(ascii: " ") || (9...13).contains(byte) {
                place += 1
            } else if byte == UInt8(ascii: "-"), place + 1 < bytes.count, bytes[place + 1] == byte {
                while let byte = next, byte != UInt8(ascii: "\n") { place += 1 }
            } else {
                return
            }
        }
    }

    var isAtEnd: Bool {
        mutating get {
            skipSpace()
            return next == nil
        }
    }

    /// True when `sign` was next; it is behind the reader then.
    mutating func skip(_ sign: Unicode.Scalar) -> Bool {
        skipSpace()
        guard next == UInt8(ascii: sign) else { return false }
        place += 1
        return true
    }

    /// A name, a number, true or false.
    mutating func word() -> String? {
        skipSpace()
        let start = place
        while let byte = next, Self.wordBytes.contains(byte) { place += 1 }
        return place > start ? String(decoding: bytes[start..<place], as: UTF8.self) : nil
    }

    private mutating func quoted() -> String? {
        guard skip("\"") else { return nil }
        var text: [UInt8] = []
        while let byte = next {
            place += 1
            switch byte {
            case UInt8(ascii: "\""): return String(decoding: text, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard let escaped = next else { return nil }
                place += 1
                text.append(escaped == UInt8(ascii: "n") ? UInt8(ascii: "\n") : escaped)
            default: text.append(byte)
            }
        }
        return nil
    }

    mutating func value() -> LightroomFile.Value? {
        skipSpace()
        switch next {
        case UInt8(ascii: "{"): return table()
        case UInt8(ascii: "\""): return quoted().map { .text($0) }
        default:
            guard let word = word(), Double(word) != nil || word == "true" || word == "false" else { return nil }
            return .text(word)
        }
    }

    /// `{ name = value, ["name"] = value }` or `{ value, value }`; an empty one is a list.
    private mutating func table() -> LightroomFile.Value? {
        guard skip("{"), depth < Self.mostDepth else { return nil }
        depth += 1
        defer { depth -= 1 }
        var fields: [String: LightroomFile.Value] = [:]
        var items: [LightroomFile.Value] = []
        while !skip("}") {
            if let name = fieldName() {
                guard let value = value() else { return nil }
                fields[name] = value
            } else {
                guard let value = value() else { return nil }
                items.append(value)
            }
            guard skip(",") || skip(";") || nextIsEnd() else { return nil }
        }
        return fields.isEmpty ? .list(items) : .fields(fields)
    }

    private mutating func nextIsEnd() -> Bool {
        skipSpace()
        return next == UInt8(ascii: "}")
    }

    /// The name before a "="; the reader stays where it is when there is none.
    private mutating func fieldName() -> String? {
        let start = place
        if skip("[") {
            if let name = quoted(), skip("]"), skip("=") { return name }
        } else if let name = word(), skip("=") {
            return name
        }
        place = start
        return nil
    }
}
