import RollCore

/// The words in the bar: the name of the file, then where it is: "12 of 6,204", "3 of 40 in Sea trip".
enum PhotoTitle {
    static func name(_ fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else { return fileName }
        return String(fileName[..<dot])
    }

    /// Nil until the list is known, and for a photo that is not in it any more.
    static func place(position: Int?, count: Int, context: SearchQuery, personName: String?) -> String? {
        guard let position else { return nil }
        let words = "\(position.formatted()) of \(count.formatted())"
        guard context.text.isEmpty, context.tokens.count == 1 else { return words }
        switch context.tokens[0] {
        case .collection(let name): return "\(words) in \(name)"
        case .person: return personName.map { "\(words) with \($0)" } ?? words
        default: return words
        }
    }
}
