import Foundation
import RollCrypto
import RollSync

/// The library information of every place that answered.
struct InformationReading: Sendable {
    /// Objects that pass the check. The first that counts is `LibraryInformation.current`.
    var valid: [LibraryInformation] = []
    /// Names under which every place that has the object answered, and none has a valid one. They never count.
    var invalid: [String] = []
    var answered: Set<String> = []
    /// Places that did not answer, or did not give an object that they list.
    var failed: [String] = []
    /// Those of them that refused the user name or the password.
    var refused: Set<String> = []
    /// Places with an object that nobody can read (somebody made it, or it was damaged) and whose name counts before
    /// everything that was read: it could have named another Mac.
    var damaged: Set<String> = []

    var current: LibraryInformation? { LibraryInformation.current(valid) }

    /// The places that said everything that they know. Only there, and only when all of them did, may something be deleted.
    var understood: Set<String> { answered.subtracting(damaged) }

    static let invalidMessage =
        "The backup has library information that was not made with your keys. Album does not use it."
}

extension BackupReader {
    /// Library information has a few hundred bytes. Something larger is none, and it is not downloaded.
    static let largestInformation: Int64 = 64 * 1024

    /// Lists `library/` in every place and reads what is new. `known` holds what was read before: a valid object never
    /// changes. One that did not open is read again the next time, from every place that has it: a damaged copy in one
    /// place says nothing about the copy in the other one.
    func information(
        daily: AgeIdentity, known: [String: LibraryInformation] = [:]
    ) async -> (reading: InformationReading, known: [String: LibraryInformation]) {
        var known = known
        var reading = InformationReading()
        let listed = await listEverywhere(prefix: LibraryInformation.prefix)
        var failed = Set(listed.failed)
        var damagedCopies: [String: Set<String>] = [:]
        for (key, sizes) in listed.stored.sorted(by: { $0.key < $1.key }) where LibraryInformation.parse(remoteKey: key) != nil {
            var damaged = Set<String>()
            var isSilent = false
            for place in places {
                guard known[key] == nil, let size = sizes[place.id] else { continue }
                guard size <= Self.largestInformation else { damaged.insert(place.id); continue }
                do {
                    let data = try await data(key, from: place)
                    known[key] = try? LibraryInformation.open(data, remoteKey: key, daily: daily)
                    if known[key] == nil { damaged.insert(place.id) }
                } catch {
                    failed.insert(place.id)
                    isSilent = true
                }
            }
            if let information = known[key] {
                reading.valid.append(information)
            } else {
                damagedCopies[key] = damaged
                if !isSilent { reading.invalid.append(key) }
            }
        }
        let current = reading.current.map { (number: $0.number, suffix: $0.suffix) }
        for (key, places) in damagedCopies
        where LibraryInformation.counts(LibraryInformation.parse(remoteKey: key), beforeOptional: current) {
            reading.damaged.formUnion(places)
        }
        (reading.failed, reading.refused) = (failed.sorted(), listed.refused)
        reading.answered = Set(places.map(\.id)).subtracting(failed)
        return (reading, known)
    }
}
