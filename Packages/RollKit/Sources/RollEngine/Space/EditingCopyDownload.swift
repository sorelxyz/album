import Foundation
import RollCore
import RollCrypto
import RollSync

/// Gets the editing copy of a photo from a place. It deletes nothing and changes nothing in a cloud.
struct EditingCopyDownload: Sendable {
    let catalog: Catalog
    let reader: BackupReader
    let copies: LocalCopies
    let daily: AgeIdentity

    /// True when the copy is on this Mac now. False: no place has a usable one. Throws when a place that should have it did
    /// not give it.
    func fetch(_ asset: Asset) async throws -> Bool {
        guard let assetID = asset.id, asset.kind == .photo else { return false }
        let jobs = try catalog.jobs(assetID: assetID).filter {
            $0.role == .editing && ($0.status == .verified || $0.status == .unchecked)
        }
        guard !jobs.isEmpty else { return false }
        var failure: (any Error)?
        // The copies in an archive are stored so that they can be read at once, but another place comes first.
        for place in reader.places.sorted(by: { !$0.isArchive && $1.isArchive }) {
            for job in jobs where job.destinationID == place.id {
                let work = reader.scratch.appendingPathComponent("copy-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: work) }
                do {
                    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                    let encrypted = work.appendingPathComponent("object.age"), plain = work.appendingPathComponent("copy.heic")
                    try await reader.download(job.remoteKey, from: place, to: encrypted)
                    // A damaged object is no reason to ask for it again: the next place, or the original.
                    guard (try? Age.decrypt(file: encrypted, to: plain, identities: [daily])) != nil else { continue }
                    if try await copies.adopt(plain, for: asset) { return true }
                } catch let error as CancellationError {
                    throw error
                } catch {
                    failure = error
                }
            }
        }
        if let failure { throw failure }
        return false
    }
}
