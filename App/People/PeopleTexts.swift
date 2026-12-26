import Foundation
import RollCore
import RollEngine

/// The texts of the People page and the order of people in lists, apart from the views so tests can check them.
enum PeopleScan {
    /// "Looking for faces: 120 of 6,204" while photos are left; nil when every photo was looked at or there are none.
    static func line(_ progress: FaceScanProgress) -> String? {
        guard progress.total > 0 else { return nil }
        if !progress.modelReady { return "Getting ready to look for faces" }
        guard progress.done < progress.total else { return nil }
        return "Looking for faces: \(progress.done.formatted()) of \(progress.total.formatted())"
    }

    static func isScanning(_ progress: FaceScanProgress) -> Bool { line(progress) != nil }

    /// Why the scan waits or stopped (low battery, an error).
    static func note(_ progress: FaceScanProgress) -> String? {
        // The engine's words for its first step; `line` has shorter ones.
        progress.message == "Downloading the face model" ? nil : progress.message
    }

    /// The text next to the headline: "6 people", then how far the search for faces is, or why it waits.
    static func detail(named: Int, unnamed: Int, progress: FaceScanProgress?) -> String {
        let count: String? = named > 0 ? (named == 1 ? "1 person" : "\(named.formatted()) people")
            : (unnamed > 0 ? "\(Formats.count(unnamed, "face")) without a name" : nil)
        let scan = progress.flatMap { current in line(current).map { note(current) ?? $0 } }
        return [count, scan].compactMap { $0 }.joined(separator: ". ")
    }

    /// Everyone else: named people by name, then the others, most photos first.
    static func mergeTargets(for person: PersonSummary, in people: [PersonSummary]) -> [PersonSummary] {
        let others = people.filter { $0.id != person.id }
        let named = others.filter { $0.name != nil }.sorted {
            ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
        }
        let unnamed = others.filter { $0.name == nil }.sorted { $0.count > $1.count || ($0.count == $1.count && $0.id < $1.id) }
        return named + unnamed
    }

    /// The name, or "No name".
    static func menuLabel(_ person: PersonSummary) -> String {
        person.name ?? "No name"
    }
}

/// A row of the name and join lists. Pure, for tests.
enum PersonChoice: Hashable, Identifiable {
    case save(String)
    case join(Person)

    var id: String {
        switch self {
        case .save: "save"
        case .join(let person): "join \(person.id)"
        }
    }

    /// The other person who has this name (upper and lower case are the same).
    static func owner(of name: String, in people: [Person], except id: Int64) -> Person? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return people.first { $0.id != id && $0.name?.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// People whose name holds the text, those that start with it first.
    static func matches(_ text: String, in people: [Person], except id: Int64, limit: Int = .max) -> [Person] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let hits = people.filter { $0.id != id && $0.name?.range(of: text, options: options) != nil }
        let first = hits.filter { $0.name?.range(of: text, options: options.union(.anchored)) != nil }
        return Array((first + hits.filter { !first.contains($0) }).prefix(limit))
    }

    /// The rows while a person gets a name. The typed name comes first, so Return never joins two people by accident;
    /// a name that someone has offers only the join.
    /// A hidden person who has the name counts too: the engine joins them, and that cannot be undone.
    static func naming(_ person: Person, text: String, in people: [Person], hidden: [Person] = []) -> [PersonChoice] {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != person.name else { return [] }
        let hits = matches(name, in: people, except: person.id)
        if let owner = owner(of: name, in: people + hidden, except: person.id) {
            return ([owner] + hits.filter { $0.id != owner.id }).map(PersonChoice.join)
        }
        return [.save(name)] + hits.map(PersonChoice.join)
    }

    /// The rows of "Join with…": everyone else, or those whose name holds the text.
    static func joining(_ person: Person, text: String, in people: [Person]) -> [PersonChoice] {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return matches(text, in: people, except: person.id).map(PersonChoice.join)
        }
        let byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        return PeopleScan.mergeTargets(for: person.summary, in: people.map(\.summary))
            .compactMap { byID[$0.id] }.map(PersonChoice.join)
    }
}
