import Foundation
import RollCore
import RollIngest
import RollSync

// MARK: - Another place for one that has the only originals

/// An original that is not on this Mac must stay readable. With another place in the role of its last readable one, it would be
/// lost with the old place. So the engine refuses the change, brings these originals back, and keeps them until the change.
extension Engine {
    /// Why an original did not come back.
    enum NotBack: Sendable {
        case noRoom, noAnswer, failed
    }

    /// The other places that can be read at once. An archive needs hours, and somebody who asks it for each file.
    private func readablePlaces(besides id: String) -> [String] {
        currentConfig.destinations.filter { $0.id != id && $0.isReadableAtOnce }.map(\.id)
    }

    private func originalsOnly(in id: String) throws -> [Int64] {
        try catalog.originalsOnly(in: id, besides: readablePlaces(besides: id))
    }

    /// Throws while the place that `new` replaces has the only readable original of some photos, and starts to bring them back.
    func refuseToLoseOriginals(_ new: DestinationSettings) throws {
        guard let old = currentConfig.destinations.first(where: { $0.id == new.id }), !old.sameLocation(as: new) else { return }
        let count = try originalsOnly(in: old.id).count
        guard count > 0 else { return }
        placeToChange = PlaceToChange(id: old.id, until: currentDate().addingTimeInterval(PlaceToChange.waits))
        spaceWorkWanted()
        throw EngineError.originalsOnlyThere(count: count, place: old.placeName)
    }

    /// The place that waits for its change, with its settings of now.
    private var waitingPlace: DestinationSettings? {
        placeToChange.flatMap { change in
            currentDate() < change.until ? currentConfig.destinations.first { $0.id == change.id } : nil
        }
    }

    /// Without another readable place, the limit would take the same originals away again.
    var placeChangeBlock: SpaceBlock? {
        guard let place = waitingPlace, readablePlaces(besides: place.id).isEmpty else { return nil }
        return .placeChanges(place: place.placeName)
    }

    /// For the settings: how far it is, and when the place can be changed.
    var placeChangeMessage: String? {
        guard let place = waitingPlace, let count = try? originalsOnly(in: place.id).count else { return nil }
        let name = place.placeName
        guard count > 0 else {
            return "You can change \(name) now. No original is only there."
                + (placeChangeBlock == nil ? "" : " Until then, every original stays on this Mac, for 7 days at most.")
        }
        let originals = count == 1 ? "1 original" : "\(count.formatted()) originals"
        let still = "\(originals) \(count == 1 ? "is" : "are") still only in \(name)."
        if currentConfig.uploadsPaused { return "\(still) \(SpaceBlock.uploadsPaused.message)" }
        return switch space.notBack {
        case nil: "Album brings \(originals) back to this Mac, so that you can change \(name)."
        case .noRoom: "\(still) This Mac needs more free space to bring \(count == 1 ? "it" : "them") back."
        case .noAnswer: "\(still) \(SpaceBlock.noAnswer(place: name).message)"
        case .failed: "\(still) Album could not bring \(count == 1 ? "it" : "them") back."
        }
    }

    private func answers(_ place: DestinationSettings) async -> Bool {
        guard let destination = destination(id: place.id) else { return false }
        return (try? await Watchdog.value(engineHooks.watchdog, progressBased: false) { _ in
            try await destination.list(prefix: LibraryInformation.prefix)
        }) != nil
    }

    /// A few at a time, like `bringBackForPlaces`: the other work of a pass gets its turn.
    func bringBackForPlaceChange() async {
        guard placeToChange != nil else { return }
        guard let place = waitingPlace else {
            placeToChange = nil
            return
        }
        guard isActiveMac, !isRecovering, !currentConfig.uploadsPaused, ownDailyIdentity() != nil,
              let photos = try? originalsOnly(in: place.id)
        else { return }
        let before = space.notBack
        var why: NotBack?
        var came = 0
        for id in photos where came < 10 && why != .noAnswer {
            guard spaceGoesOn, let asset = try? catalog.asset(id: id) else { return }
            let free = (engineHooks.freeBytes ?? FreeSpace.bytes)(currentConfig.libraryRoot) ?? .max
            guard FillInSpace.keepsOriginal(byteSize: asset.byteSize, freeBytes: free) else {
                why = .noRoom
                break
            }
            do {
                _ = try await resolveOriginal(assetID: id)
                came += 1
            } catch {
                // One damaged file does not keep the others away. The error can be the one of the archive, which was asked last.
                why = await answers(place) ? .failed : .noAnswer
            }
        }
        space.notBack = why
        if came > 0 || why != before { emitEvent(.spaceChanged) }
    }
}
