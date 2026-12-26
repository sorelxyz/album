import SwiftUI

/// A thumbnail from the `thumbs/` folder that fills its frame (aspect fill, square corners
/// unless the caller clips it). Shows the flat fill while it loads or when it is missing.
struct ThumbnailImage: View {
    var hash: String?
    var tier: Int = 512
    var loader: ThumbnailLoader

    @State private var image: CGImage?

    var body: some View {
        Rectangle()
            .fill(Color.rollFill)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            }
            .clipped()
            .task(id: hash) {
                guard let hash else {
                    image = nil
                    return
                }
                image = loader.cachedImage(hash: hash, tier: tier)
                if image == nil {
                    image = await loader.image(hash: hash, tier: tier)
                }
            }
    }
}
