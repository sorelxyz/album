import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

/// A key must open a file that is already in the backup. A file that is empty or cut says nothing about a key: with one of those the
/// owner would throw the right paper away.
final class RecoveryProofTests: XCTestCase {
    private enum Damage: CaseIterable { case empty, cutInTheHeader }

    private func damage(_ name: String, in cloud: TestCloud, _ damage: Damage) throws {
        let bytes = try Data(contentsOf: cloud.file(name))
        // The header of a file for two keys has about 340 bytes.
        try bytes.prefix(damage == .empty ? 0 : 150).write(to: cloud.file(name))
    }

    private func keys(of old: OldLibrary) -> [RecoveryKey] {
        [old.passphrase, old.paperKey, .both(passphrase: old.keys.passphrase, paperKey: old.keys.recovery)]
    }

    private func error(_ work: () async throws -> Void) async -> EngineError? {
        do {
            try await work()
            return nil
        } catch { return error as? EngineError ?? .invalidDestination("\(error)") }
    }

    /// An updated library with three copies of its catalog. The oldest one was the only proof before.
    private func library() async throws -> (old: OldLibrary, copies: [String]) {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        for _ in 0..<2 {
            old.mac.clock.advance(days: 1)
            try await old.copyCatalog()
        }
        try await old.mac.settle()
        let copies = old.clouds.hot.names("catalog/").sorted()
        XCTAssertGreaterThan(copies.count, 2)
        XCTAssertEqual(old.clouds.cold.names("catalog/").sorted(), copies)
        return (old, copies)
    }

    /// The oldest copy is damaged in one place, or in both. Every right key is right, for a new Mac, a test and "Restore keys".
    func testADamagedOldCopySaysNothingAboutAKey() async throws {
        let (old, copies) = try await library()
        let whole = try Data(contentsOf: old.clouds.hot.file(copies[0]))
        for kind in Damage.allCases {
            for clouds in [[old.clouds.hot], old.clouds.all] {
                for cloud in old.clouds.all { try whole.write(to: cloud.file(copies[0])) }
                for cloud in clouds { try damage(copies[0], in: cloud, kind) }
                let words = "\(kind) in \(clouds.count)"
                let engine = try XCTUnwrap(old.mac.engine)
                let new = try old.newMac(self)
                let newEngine = try await new.open()
                for key in keys(of: old) {
                    let find = await error { _ = try await newEngine.findLibrary(key: key) }
                    XCTAssertNil(find, words)
                    let test = await error { _ = try await engine.testRecovery(key: key) }
                    XCTAssertNil(test, words)
                }
                // A wrong key stays a wrong key.
                let other = AgeIdentity.generate().bech32
                let wrongPaper = await error {
                    _ = try await newEngine.findLibrary(key: .both(passphrase: old.keys.passphrase, paperKey: other))
                }
                XCTAssertEqual(wrongPaper, .recoveryKeyDoesNotMatch, words)
                let wrongRestore = await error { try await newEngine.restoreKeys(passphrase: old.keys.passphrase, recoveryIdentity: other) }
                XCTAssertEqual(wrongRestore, .recoveryKeyDoesNotMatch, words)
                let restore = await error {
                    try await newEngine.restoreKeys(passphrase: old.keys.passphrase, recoveryIdentity: old.keys.recovery)
                }
                XCTAssertNil(restore, words)
                await new.quit()
            }
        }
    }

    /// No copy of the catalog is whole: the details file of a photo says whether a key is right.
    func testTheDetailsOfAPhotoAreTheProofWithoutAWholeCopy() async throws {
        let (old, copies) = try await library()
        for cloud in old.clouds.all {
            for (index, name) in copies.enumerated() { try damage(name, in: cloud, index == 1 ? .empty : .cutInTheHeader) }
        }
        let new = try old.newMac(self)
        let engine = try await new.open()
        for key in keys(of: old) {
            let find = await error {
                let found = try await engine.findLibrary(key: key)
                XCTAssertEqual(found.copies.map(\.id), [LibraryCopy.detailsOnlyID])
            }
            XCTAssertNil(find)
        }
        let wrong = await error {
            _ = try await engine.findLibrary(key: .both(passphrase: old.keys.passphrase, paperKey: AgeIdentity.generate().bech32))
        }
        XCTAssertEqual(wrong, .recoveryKeyDoesNotMatch)
        try await new.recover(old.passphrase)
        XCTAssertTrue(try Set(new.names()).isSuperset(of: OldLibrary.names))
    }

    /// Nothing in the backup can prove a key. Album says that, and does not call the key wrong. It saves nothing on this Mac: a backup
    /// with damaged files is no empty one.
    func testWithoutAnyWholeFileAKeyIsNotCalledWrong() async throws {
        let (old, _) = try await library()
        for cloud in old.clouds.all {
            for name in cloud.names() where name.hasPrefix("catalog/") || name.hasSuffix(".json.age") && !name.hasPrefix("library/") {
                try damage(name, in: cloud, .cutInTheHeader)
            }
        }
        let expected = EngineError.keyNotChecked(KeyGuard.noWholeFile(in: "Cloud copy 1 and cloud copy 2"))
        let new = try old.newMac(self)
        let engine = try await new.open(), oldEngine = try XCTUnwrap(old.mac.engine)
        for key in keys(of: old) {
            let find = await error { _ = try await engine.findLibrary(key: key) }
            XCTAssertEqual(find, expected)
            let test = await error { _ = try await oldEngine.testRecovery(key: key) }
            XCTAssertEqual(test, expected)
        }
        for allows in [false, true] {
            let restore = await error {
                try await engine.restoreKeys(
                    passphrase: old.keys.passphrase, recoveryIdentity: old.keys.recovery, allowUnverifiedRecovery: allows)
            }
            XCTAssertEqual(restore, expected)
        }
        let hasKeys = await engine.setupState().hasKeys
        XCTAssertFalse(hasKeys)
        XCTAssertEqual(new.config.wrappedKeys().count, 0)
        // The key files are whole, so a wrong passphrase is a wrong one.
        let wrong = await error { _ = try await engine.findLibrary(key: .passphrase("wrong")) }
        XCTAssertEqual(wrong, .passphraseDoesNotMatch)
        // One place does not answer: that is said first.
        old.clouds.cold.isDown = true
        let down = await error { _ = try await engine.findLibrary(key: old.passphrase) }
        XCTAssertEqual(down, .backupCheckFailed("Cloud copy 2"))
    }

    /// The same for the files with the daily key, which a typed key opens first. A cut can be after the header there.
    func testADamagedKeyFileIsNoWrongKey() async throws {
        let (old, _) = try await library()
        let recipient = try old.daily.recipient.bech32
        let files = [KeyObjects.passphraseCopy(recipient: recipient, number: 1), KeyObjects.paperCopy(recipient: recipient)]
        let new = try old.newMac(self)
        let engine = try await new.open()
        let whole = try files.map { try Data(contentsOf: old.clouds.hot.file($0)) }
        for size in [0, 60, whole.map(\.count).min()! - 20] {
            for (name, bytes) in zip(files, whole) { try bytes.prefix(size).write(to: old.clouds.hot.file(name)) }
            for key in [old.passphrase, old.paperKey] {
                for (name, bytes) in zip(files, whole) { try bytes.write(to: old.clouds.cold.file(name)) }
                let other = await error { _ = try await engine.findLibrary(key: key) }
                XCTAssertNil(other, "the other place has a whole one (\(size))")
                for (name, bytes) in zip(files, whole) { try bytes.prefix(size).write(to: old.clouds.cold.file(name)) }
                let find = await error { _ = try await engine.findLibrary(key: key) }
                XCTAssertEqual(find, .keyNotChecked(KeyGuard.damagedKeyFile(in: "Cloud copy 1 and cloud copy 2")), "\(size)")
            }
            let restore = await error {
                try await engine.restoreKeys(passphrase: old.keys.passphrase, recoveryIdentity: old.keys.recovery)
            }
            XCTAssertEqual(restore, .keyNotChecked(KeyGuard.damagedKeyFile(in: "Cloud copy 1 and cloud copy 2")), "\(size)")
        }
    }
}
