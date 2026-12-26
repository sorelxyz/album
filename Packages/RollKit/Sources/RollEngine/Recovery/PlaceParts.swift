import Foundation
import RollCrypto
import RollSync

// MARK: - What one place has

/// What a new Mac reads first, in one place. When it is the only place that is left, the library comes back only with all of it.
struct PlaceParts: Sendable {
    /// The object names under `keys/` and `library/`.
    var names: Set<String>
    /// Not there, or of no use.
    var missing: [PlaceGap.Part]
}

extension BackupReader {
    /// Reads the small files in the place: a name says nothing about what is in a file. The saved copies of the library are only
    /// compared with the lists of all places (`catalogs`), because each one is a long download. Throws when the place does not answer.
    func parts(in place: BackupPlace, key: RecoveryKey, keys: UnlockedKeys, catalogs: ObjectList) async throws -> PlaceParts {
        let recipient = keys.daily.recipient.bech32
        let files = try await list(place, prefix: KeyGuard.prefix).map(\.key)
        let information = try await list(place, prefix: LibraryInformation.prefix)
        var missing: [PlaceGap.Part] = []
        if let text = key.passphrase, let opened = keys.passphraseCopy,
           try await !hasPassphraseCopy(files, in: place, passphrase: text, opened: opened, recipient: recipient) {
            missing.append(.passphraseCopy)
        }
        if let paper = key.paperIdentity, try await !opensPaperCopy(in: place, paper: paper, recipient: recipient) {
            missing.append(.paperKeyCopy)
        }
        if try await !hasInformation(information, in: place, daily: keys.daily) { missing.append(.libraryInformation) }
        let hasCopy = catalogs.stored.contains { name, sizes in
            RemoteKeys.snapshotDate(name) != nil && sizes[place.id].map { $0 > 0 && $0 == catalogs.size(of: name) } == true
        }
        if !hasCopy { missing.append(.catalogCopy) }
        return PlaceParts(names: Set(files + information.map(\.key)), missing: missing)
    }

    /// The typed passphrase opens a file here, or a file for a newer one took its place. `opened` is the copy that it opened before.
    private func hasPassphraseCopy(
        _ files: [String], in place: BackupPlace, passphrase: String, opened: (number: Int, data: Data), recipient: String
    ) async throws -> Bool {
        let copies = files.compactMap { name in KeyObjects.number(of: name, recipient: recipient).map { (name: name, number: $0) } }
        if copies.contains(where: { $0.number > opened.number && $0.number <= KeyObjects.largestNumber / 2 }) { return true }
        var others: [Data] = []
        for name in KeyObjects.newestFirst(copies.map(\.name)) {
            let file = try await data(name, from: place)
            if file == opened.data { return true }
            others.append(file)
        }
        let text = passphrase.precomposedStringWithCanonicalMapping
        for file in others {
            // A second of work on purpose (scrypt).
            let plain = await Task.detached { try? Age.decrypt(file, passphrase: text) }.value
            if let plain, KeyObjects.identity(in: plain)?.recipient.bech32 == recipient { return true }
        }
        return false
    }

    private func hasInformation(_ objects: [RemoteObject], in place: BackupPlace, daily: AgeIdentity) async throws -> Bool {
        let readable = objects.filter { LibraryInformation.parse(remoteKey: $0.key) != nil && $0.size <= Self.largestInformation }
        // The number is first in the name.
        for object in readable.sorted(by: { $0.key > $1.key }) {
            let file = try await data(object.key, from: place)
            if (try? LibraryInformation.open(file, remoteKey: object.key, daily: daily)) != nil { return true }
        }
        return false
    }
}

extension RecoveryKey {
    fileprivate var passphrase: String? {
        switch self {
        case .passphrase(let text), .both(passphrase: let text, paperKey: _): text
        case .paperKey: nil
        }
    }

    fileprivate var paperIdentity: AgeIdentity? {
        switch self {
        case .passphrase: nil
        case .paperKey(let text), .both(passphrase: _, paperKey: let text):
            Self.paperKey(in: text).flatMap { try? AgeIdentity(bech32: $0) }
        }
    }
}

extension PlaceGap {
    /// The gaps of one place, each with its sentence. `states` has the missing parts in the order of `Part`.
    static func gaps(_ states: [(part: Part, state: State)], place: String, name: String) -> [PlaceGap] {
        func parts(_ state: State, _ among: [Part] = Part.allCases) -> [Part] {
            states.filter { $0.state == state && among.contains($0.part) }.map(\.part)
        }
        var gaps: [PlaceGap] = []
        for (part, state) in states where state != .onItsWay {
            let problem: String? = switch part {
            case .passphraseCopy: "Your passphrase does not open your backup in \(name)."
            case .paperKeyCopy: "Your paper key does not open your backup in \(name)."
            case .libraryInformation: state == .stays ? "The library information in \(name) is damaged." : nil
            case .catalogCopy: nil
            }
            if let problem { gaps.append(PlaceGap(place: place, parts: [part], state: state, problem: problem)) }
        }
        let gone = parts(.lost, [.libraryInformation, .catalogCopy])
        if !gone.isEmpty {
            let words = gone.map { $0 == .catalogCopy ? "no saved copy of your library" : "no library information" }
            gaps.append(PlaceGap(place: place, parts: gone, state: .lost, problem: "\(name) has \(words.joined(separator: " and "))."))
        }
        let waiting = parts(.onItsWay)
        if !waiting.isEmpty {
            let words = waiting.map { part in
                switch part {
                case .passphraseCopy: "the key file for your passphrase"
                case .paperKeyCopy: "the key file for your paper key"
                case .libraryInformation: "the library information"
                case .catalogCopy: "a saved copy of your library"
                }
            }
            let list = words.count == 1 ? words[0] : words.dropLast().joined(separator: ", ") + " and " + words[words.count - 1]
            gaps.append(PlaceGap(
                place: place, parts: waiting, state: .onItsWay,
                problem: "\(name) does not have \(list) yet. This Mac still has to send \(words.count == 1 ? "it" : "them")."))
        }
        return gaps
    }
}
