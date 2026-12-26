import Foundation
import RollCore

// MARK: - Places that a recovery did not hear

/// A recovery does not wait for a silent place: it can be gone for good. The user hears that Album did not look there. When the
/// place answers later, Album looks for newer work of the Mac from before, and says when there is some. It loads nothing by itself.
extension Engine {
    func noteUnheard(_ places: Set<String>) {
        let known = libraryState.unheard ?? [], new = places.subtracting(known.map(\.place))
        guard !new.isEmpty else { return }
        changeLibraryState { $0.unheard = known + new.sorted().map { LibraryState.Unheard(place: $0) } }
    }

    /// Another place has this id now.
    func forgetUnheard(_ place: String) {
        guard libraryState.unheard?.contains(where: { $0.place == place }) == true else { return }
        changeLibraryState { $0.unheard?.removeAll { $0.place == place } }
    }

    /// Only while this Mac is the active one: before that, its claim looks for newer work.
    func lookInUnheardPlaces(_ reading: InformationReading) async {
        for entry in libraryState.unheard ?? [] where entry.savedAt == nil {
            guard let row = (try? catalog.libraryRow()) ?? nil, !row.mustClaim, isActiveMac, !Task.isCancelled else { return }
            guard let place = placesToAsk().first(where: { $0.id == entry.place }),
                  let (copy, _) = try? await newerCopy(than: row, in: [place], reading: reading),
                  libraryState.unheard?.contains(entry) == true
            else { continue }
            guard let copy else { forgetUnheard(entry.place); continue }
            changeLibraryState { state in
                guard let index = state.unheard?.firstIndex(of: entry) else { return }
                state.unheard?[index].savedAt = RemoteKeys.snapshotDate(copy.name) ?? currentDate()
                state.unheard?[index].macName = copy.macName
            }
        }
    }

    var unheardMessage: String? {
        let places = currentConfig.destinations, entries = (libraryState.unheard ?? []).filter { entry in places.contains { $0.id == entry.place } }
        let silent = entries.filter { $0.savedAt == nil }.map(\.place)
        let sentences = (silent.isEmpty ? [] : [Self.unheardMessage(LibraryFinder.names(of: silent, name: places.placeName))])
            + entries.compactMap { entry in
                entry.savedAt.map { Self.newerWorkMessage(name: entry.macName, place: places.placeName(entry.place), date: $0) }
            }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    static func unheardMessage(_ places: String) -> String {
        "Album did not look in \(places) when your library came back. Newer work can be there."
    }

    static func newerWorkMessage(name: String?, place: String, date: Date) -> String {
        "\(name.map { "“\($0)”" } ?? "Another Mac") saved newer work in \(place) on \(date.formatted(date: .abbreviated, time: .omitted)). It is still there."
    }
}
