import Foundation
import RollCore

/// The headline of the details: "Nora in Bucharest, on a Sunday morning in December."
///
/// What makes the photo itself (who, where, which day and month) is filled; the words between are pale. A part that is
/// not known is left out, and the rest is still a sentence.
struct PhotoSentence: Equatable {
    /// Where a filled word goes.
    enum Link: Hashable {
        case person(Int64)
        case place(String)
        case month(year: Int, month: Int)
        case subject(String)
        case videos
    }

    struct Part: Equatable {
        var text: String
        var isFilled = false
        var link: Link?
    }

    private(set) var parts: [Part] = []

    var text: String { parts.map(\.text).joined() }

    /// - Parameters:
    ///   - people: everybody in the photo; the ones without a name are not in the sentence.
    ///   - subjects: what is in it, the surest first.
    ///   - date: nil when the file has none.
    ///   - now: the year of today is not said.
    init(
        people: [(id: Int64, name: String?)] = [], subjects: [String] = [], kind: MediaKind = .photo, place: String? = nil,
        date: Date? = nil, timeZone: TimeZone = .current, now: Date = Date()
    ) {
        addHead(people: people, subjects: subjects, kind: kind)
        let place = place?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !place.isEmpty {
            pale(" in ")
            fill(place, .place(place))
        }
        if let date { addDate(date, timeZone: timeZone, now: now, afterPlace: !place.isEmpty) }
        pale(".")
    }

    /// "AI edit: make the tent red": what was asked is filled.
    init(aiPrompt: String) {
        let words = aiPrompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        pale(words.isEmpty ? "An AI edit." : "AI edit: ")
        if !words.isEmpty { fill(words) }
    }

    private mutating func addHead(people: [(id: Int64, name: String?)], subjects: [String], kind: MediaKind) {
        let named = people.compactMap { person in
            person.name.map { (id: person.id, name: $0.trimmingCharacters(in: .whitespaces)) }
        }.filter { !$0.name.isEmpty }
        if !named.isEmpty {
            // Three names still fit; a "1 more" would be longer than the name.
            let shown = named.count > 3 ? Array(named.prefix(2)) : named
            let more = named.count - shown.count
            for (index, person) in shown.enumerated() {
                if index > 0 { pale(index == shown.count - 1 && more == 0 ? " and " : ", ") }
                fill(person.name, .person(person.id))
            }
            if more > 0 { pale(" and \(more) more") }
        } else if let (subject, words) = subjects.lazy.compactMap({ s in SubjectWords.headline(s).map { (s, $0) } }).first {
            fill(words, .subject(subject))
        } else if kind == .video {
            fill("A video", .videos)
        } else {
            pale("A photo")
        }
    }

    private mutating func addDate(_ date: Date, timeZone: TimeZone, now: Date, afterPlace: Bool) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        calendar.timeZone = timeZone
        let day = calendar.dateComponents([.year, .month, .weekday, .hour], from: date)
        guard let year = day.year, let month = day.month, let weekday = day.weekday, let hour = day.hour else { return }
        pale(afterPlace ? ", on a " : " on a ")
        fill(calendar.standaloneWeekdaySymbols[weekday - 1])
        pale(" \(Self.partOfDay(hour)) in ")
        let name = calendar.standaloneMonthSymbols[month - 1]
        fill(year == calendar.component(.year, from: now) ? name : "\(name) \(year)", .month(year: year, month: month))
    }

    static func partOfDay(_ hour: Int) -> String {
        switch hour {
        case 5..<12: "morning"
        case 12..<17: "afternoon"
        case 17..<22: "evening"
        default: "night"
        }
    }

    private mutating func fill(_ text: String, _ link: Link? = nil) {
        parts.append(Part(text: text, isFilled: true, link: link))
    }

    private mutating func pale(_ text: String) {
        parts.append(Part(text: text))
    }
}
