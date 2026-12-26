import Foundation

/// What a recovery test was made with. After a change of any of it, the test says nothing about today's backup.
struct TestedSetup: Codable, Sendable, Equatable {
    /// The public keys: the daily one and the one of the paper key.
    var recipients: [String]
    /// The number of the passphrase copy: each new passphrase has the next one.
    var passphrase: Int?
    var places: [String]
    var placeChanges: Int?
}

extension RecoveryTestResult.Ending {
    /// An empty backup is something that the test found. The other endings say nothing about the backup.
    var reason: RecoveryTestReason { self == .nothingToRecover ? .lastTestFailed : .lastTestStopped }
}

extension Engine {
    /// A recovery test counts for this long. The page of the keys asks for a new one earlier.
    static let recoveryTestLasts: TimeInterval = 180 * 86_400

    var currentTestSetup: TestedSetup {
        TestedSetup(
            recipients: currentConfig.recipients, passphrase: currentConfig.wrappedKeys().first?.number,
            places: currentConfig.destinations.map(Self.location).sorted(), placeChanges: libraryState.placeChanges)
    }

    /// The fields of `DestinationSettings.sameLocation`.
    private static func location(_ place: DestinationSettings) -> String {
        [
            place.id, place.kind.rawValue, place.host, place.port.map(String.init), place.username, place.path, place.endpoint,
            place.region, place.bucket, place.volumeID,
        ].map { $0 ?? "" }.joined(separator: "\n")
    }

    /// The one rule for a recovery test: it was good, it was made with the keys in use now, it is not too old, and nothing
    /// that it proves changed after it. It does not matter whether the passphrase or the paper key was typed. Nil: it counts.
    var recoveryTestReason: RecoveryTestReason? {
        let state = libraryState
        // A test of other keys says nothing about these.
        guard let test = state.lastTest, let recipient = currentConfig.recipients.first, state.lastTestRecipient == recipient
        else { return .neverTested }
        guard test.ok else { return test.isTooEarly ? .lastTestStopped : test.ending?.reason ?? .lastTestFailed }
        guard let tested = state.lastTestSetup else { return .neverTested }
        let setup = currentTestSetup
        guard tested.passphrase == setup.passphrase else { return .passphraseChanged }
        guard tested.recipients == setup.recipients else { return .paperKeyChanged }
        guard tested.places == setup.places, tested.placeChanges == setup.placeChanges else { return .placeChanged }
        let now = currentDate()
        // A small step back is a clock that was set right.
        guard now > test.date.addingTimeInterval(-86_400),
              max(now, state.latestDate ?? now).timeIntervalSince(test.date) < Self.recoveryTestLasts
        else { return .tooOld }
        return nil
    }

    /// Once a day is enough for a rule that counts days.
    func noteDateForRecoveryTest() {
        guard let test = libraryState.lastTest else { return }
        let now = currentDate()
        guard now.timeIntervalSince(libraryState.latestDate ?? test.date) >= 86_400 else { return }
        changeLibraryState { $0.latestDate = now }
    }

    /// Before the settings with the new place count.
    func notePlaceChanged() {
        changeLibraryState { $0.placeChanges = ($0.placeChanges ?? 0) + 1 }
    }
}
