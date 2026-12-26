import RollCore
import SwiftUI

/// The heart of an open photo. It changes at once; the engine follows, one change after the other. Until the catalog has
/// the last one, a photo that is loaded again keeps the heart that the user sees.
@MainActor
final class FavouriteHeart {
    private let change: @Sendable (_ assetID: Int64, _ isFavourite: Bool) async throws -> Void
    /// The engine did not do it.
    var onFailure: ((_ assetID: Int64, _ message: String) -> Void)?
    private var wanted: [Int64: (isFavourite: Bool, number: Int)] = [:]
    private var number = 0
    private(set) var work: Task<Void, Never>?

    init(change: @escaping @Sendable (_ assetID: Int64, _ isFavourite: Bool) async throws -> Void) {
        self.change = change
    }

    /// The asset as the user knows it.
    func updated(_ asset: Asset) -> Asset {
        guard let id = asset.id, let wish = wanted[id] else { return asset }
        var asset = asset
        asset.isFavourite = wish.isFavourite
        return asset
    }

    func set(_ assetID: Int64, isFavourite: Bool) {
        number += 1
        let this = number
        wanted[assetID] = (isFavourite, this)
        work = Task { [change, before = work, weak self] in
            await before?.value
            var problem: String?
            do {
                try await change(assetID, isFavourite)
            } catch {
                problem = error.localizedDescription
            }
            guard let self, wanted[assetID]?.number == this else { return }
            wanted[assetID] = nil
            if let problem { onFailure?(assetID, problem) }
        }
    }
}

/// The heart in the bar of the photo page. It pops once when the photo becomes a favourite, and never because another photo
/// came.
struct HeartButton: View {
    struct Heart: Equatable {
        var assetID: Int64?
        var isFavourite: Bool

        func pops(after before: Heart) -> Bool { isFavourite && !before.isFavourite && assetID == before.assetID }
    }

    /// The pop starts with a heart of this size.
    static let smallest: CGFloat = 0.35

    var heart: Heart
    var action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pops = 0

    var body: some View {
        KeyframeAnimator(initialValue: CGFloat(1), trigger: pops) { scale in
            IconButton(
                glyph: heart.isFavourite ? .heartFilled : .heart,
                help: heart.isFavourite ? "Remove from Favourites (F)" : "Add to Favourites (F)", iconScale: scale, action: action)
        } keyframes: { _ in
            MoveKeyframe(Self.smallest)
            SpringKeyframe(1, spring: Motion.toss.spring ?? Spring())
        }
        .onChange(of: heart) { before, heart in
            if heart.pops(after: before), !reduceMotion { pops += 1 }
        }
    }
}
