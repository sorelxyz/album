import Foundation

extension AppEnvironment {
    /// "Save as JPG" for photos of the library: opens the panel at the right of the window, or closes it.
    func exportPhotos(assetIDs: [Int64]) {
        photosToExport = photosToExport.isEmpty ? assetIDs : []
    }
}
