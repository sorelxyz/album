import AppKit
import RollCore

/// What the library shows, as a sentence for the bar: "Photos of Nora in Constanța". Pure, for tests.
struct SearchSentence: Equatable {
    struct Part: Equatable {
        var text: String
        /// The names are bold, and the small words around them are quiet.
        var isName = false
        /// The row of the search that says the same. A name that somebody picks there flies to this part.
        var target: SearchRow.Target?
    }

    private(set) var parts: [Part] = []

    var text: String { parts.map(\.text).joined() }

    /// First what it is, then who, what is in it, where, which album, when, and with what it was taken.
    init(_ query: SearchQuery, names: [Int64: String] = [:]) {
        var people: [Part] = [], things: [Part] = [], places: [Part] = [], albums: [Part] = [], months: [Part] = []
        var cameras: [Part] = [], lenses: [Part] = [], kinds: [MediaKind] = [], isFavourites = false
        for token in query.tokens {
            func name(_ text: String) -> Part { Part(text: text, isName: true, target: .token(token)) }
            switch token {
            case .person(let id): people.append(name(names[id] ?? "someone"))
            case .subject(let label): things.append(name(SubjectWords.inSentence(label)))
            case .place(let place): places.append(name(place))
            case .collection(let album): albums.append(name(album))
            case .month(let year, let month): months.append(name(Formats.monthTitle(year: year, month: month)))
            case .camera(let camera): cameras.append(name(camera))
            case .lens(let lens): lenses.append(name(lens))
            case .kind(let kind): kinds.append(kind)
            case .favourites: isFavourites = true
            }
        }
        let typed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if SearchQuery(text: typed).isSearch {
            things.append(Part(text: "“\(typed)”", isName: true, target: .all(text: typed)))
        }

        start(kind: kinds.first, isFavourites: isFavourites, isAlone: query.tokens.count == 1 && things.isEmpty)
        add("of", people)
        add("with", things)
        add("in", places)
        add("from", albums)
        // "from Sea trip in May 2026" reads better than two times "from".
        add(albums.isEmpty ? "from" : "in", months)
        add("taken with", cameras + lenses)
    }

    /// "Photos", "Videos", "Favourites" or "Favourite videos". A kind is a small word, except when it is all that there is.
    private mutating func start(kind: MediaKind?, isFavourites: Bool, isAlone: Bool) {
        let noun = kind == .video ? "Videos" : "Photos"
        let target = kind.map { SearchRow.Target.token(.kind($0)) }
        guard isFavourites else {
            parts.append(Part(text: noun, isName: kind != nil && isAlone, target: target))
            return
        }
        parts.append(Part(text: kind == nil ? "Favourites" : "Favourite", isName: true, target: .token(.favourites)))
        if kind != nil { parts.append(Part(text: " " + noun.lowercased(), target: target)) }
    }

    /// " of Nora, Milo and Ines".
    private mutating func add(_ word: String, _ names: [Part]) {
        for (index, name) in names.enumerated() {
            let before = index == 0 ? " \(word) " : index == names.count - 1 ? " and " : ", "
            parts.append(Part(text: before))
            parts.append(name)
        }
    }
}

// MARK: - The place in the bar

extension SearchSentence {
    static let fontSize: CGFloat = 14.5
    /// The room at the ends of the bar: the round end at the left, and the × at the right.
    static let leading: CGFloat = 16
    static let trailing: CGFloat = 38
    private static let lineHeight: CGFloat = 18

    static func width(_ text: String, isName: Bool) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize, weight: isName ? .bold : .regular)
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// A sentence of this width in a bar: in the middle of it, or a little to the left when it would be under the ×. When
    /// it does not fit, it starts at the left and gets a "…".
    static func place(width: CGFloat, in bar: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let room = max(0, bar - leading - trailing)
        guard width < room else { return (leading, room) }
        return (min((bar - width) / 2, bar - trailing - width), width)
    }

    func name(of target: SearchRow.Target) -> String? { parts.first { $0.target == target }?.text }

    /// Where the words of a row are when the sentence is in this bar. Nil: it does not say them, or they are cut off.
    func place(of target: SearchRow.Target, in bar: CGRect) -> CGRect? {
        guard let index = parts.firstIndex(where: { $0.target == target }) else { return nil }
        let widths = parts.map { Self.width($0.text, isName: $0.isName) }
        let whole = widths.reduce(0, +)
        let place = Self.place(width: whole, in: bar.width)
        let start = widths[..<index].reduce(0, +)
        // The "…" takes the place of some letters before the end.
        let end = whole > place.width ? place.width - Self.width("…", isName: true) : place.width
        guard start + widths[index] <= end + 0.5 else { return nil }
        return CGRect(
            x: bar.minX + place.x + start, y: bar.midY - Self.lineHeight / 2, width: widths[index], height: Self.lineHeight)
    }
}
