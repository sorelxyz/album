import Foundation
import XCTest

@testable import RollCrypto

/// Interoperability with the reference age CLI (filippo.io/age). Runs whenever `/opt/homebrew/bin/age` exists.
final class AgeInteropTests: XCTestCase {
    private static let toolDirectory = "/opt/homebrew/bin"
    private static let sizes = [0, 1, 65_535, 65_536, 65_537, 131_072, 200_000]

    private var directory: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: "\(Self.toolDirectory)/age"),
            "age CLI not installed at \(Self.toolDirectory)/age")
        directory = try makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func testAgeCLIDecryptsOurFiles() throws {
        let (cliIdentityFile, cliRecipient) = try generateCLIKeyPair()
        let ours = AgeIdentity.generate()
        let ourIdentityFile = try write(ours.bech32 + "\n", named: "ours.txt")

        for size in Self.sizes {
            let plaintext = randomData(size)
            let input = try write(plaintext, named: "plain-\(size)")
            let encrypted = directory.appendingPathComponent("ours-\(size).age")
            _ = try Age.encrypt(file: input, to: encrypted, recipients: [ours.recipient, cliRecipient])

            for identityFile in [cliIdentityFile, ourIdentityFile] {
                let output = try run("age", ["--decrypt", "-i", identityFile.path, encrypted.path])
                XCTAssertEqual(output, plaintext, "size \(size), identity \(identityFile.lastPathComponent)")
            }

            // The in-memory API produces files the CLI accepts too.
            let inMemory = try write(try Age.encrypt(plaintext, recipients: [cliRecipient]), named: "mem-\(size).age")
            XCTAssertEqual(try run("age", ["-d", "-i", cliIdentityFile.path, inMemory.path]), plaintext, "size \(size)")
        }
    }

    func testWeDecryptAgeCLIFiles() throws {
        let (cliIdentityFile, cliRecipient) = try generateCLIKeyPair()
        let cliIdentity = try identity(inFile: cliIdentityFile)
        let ours = AgeIdentity.generate()

        for size in Self.sizes {
            let plaintext = randomData(size)
            let input = try write(plaintext, named: "plain-\(size)")
            let encrypted = directory.appendingPathComponent("cli-\(size).age")
            _ = try run("age", ["-r", ours.recipient.bech32, "-r", cliRecipient.bech32, "-o", encrypted.path, input.path])

            let data = try Data(contentsOf: encrypted)
            XCTAssertEqual(try Age.decrypt(data, identities: [ours]), plaintext, "size \(size)")
            XCTAssertEqual(try Age.decrypt(data, identities: [cliIdentity]), plaintext, "size \(size)")

            let restored = directory.appendingPathComponent("restored-\(size)")
            try Age.decrypt(file: encrypted, to: restored, identities: [cliIdentity])
            XCTAssertEqual(try Data(contentsOf: restored), plaintext, "size \(size)")
        }
    }

    func testKeysMatchAgeKeygen() throws {
        // age-keygen's identity gives the same recipient in our code.
        let (cliIdentityFile, cliRecipient) = try generateCLIKeyPair()
        XCTAssertEqual(try identity(inFile: cliIdentityFile).recipient, cliRecipient)

        // age-keygen derives the same recipient from our identity.
        let ours = AgeIdentity.generate()
        let ourIdentityFile = try write(ours.bech32 + "\n", named: "ours-keygen.txt")
        let converted = try run("age-keygen", ["-y", ourIdentityFile.path])
        XCTAssertEqual(String(decoding: converted, as: UTF8.self), ours.recipient.bech32 + "\n")
    }

    func testPassphraseInteropWithBatchpassPlugin() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: "\(Self.toolDirectory)/age-plugin-batchpass"),
            "age-plugin-batchpass not installed")
        // Non-ASCII, already in NFD: Foundation's Process rewrites environment values to NFD, and age
        // (like this implementation) uses the passphrase bytes as given, without normalization.
        let passphrase = "roll interop e\u{0301}te\u{0301} passphrase"

        for size in [0, 1, 65_536, 70_000] {
            let plaintext = randomData(size)
            let input = try write(plaintext, named: "plain-\(size)")

            // Ours → CLI.
            let ours = try write(try Age.encrypt(plaintext, passphrase: passphrase, workFactor: 10), named: "pp-\(size).age")
            let decrypted = try run(
                "age", ["-d", "-j", "batchpass", ours.path], environment: ["AGE_PASSPHRASE": passphrase])
            XCTAssertEqual(decrypted, plaintext, "size \(size)")

            // CLI → ours.
            let cli = directory.appendingPathComponent("cli-pp-\(size).age")
            _ = try run(
                "age", ["-e", "-j", "batchpass", "-o", cli.path, input.path],
                environment: ["AGE_PASSPHRASE": passphrase, "AGE_PASSPHRASE_WORK_FACTOR": "10"])
            XCTAssertEqual(try Age.decrypt(Data(contentsOf: cli), passphrase: passphrase), plaintext, "size \(size)")
        }
    }

    func testAgeInspectReadsOurFiles() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: "\(Self.toolDirectory)/age-inspect"), "age-inspect not installed")
        struct Inspection: Decodable {
            struct Sizes: Decodable {
                let header: Int
                let overhead: Int
                let min_payload: Int
                let max_payload: Int
            }
            let version: String
            let stanza_types: [String]
            let sizes: Sizes
        }
        let recipients = [AgeIdentity.generate().recipient, AgeIdentity.generate().recipient]

        for size in Self.sizes {
            let encrypted = try Age.encrypt(randomData(size), recipients: recipients)
            let file = try write(encrypted, named: "inspect-\(size).age")
            let report = try JSONDecoder().decode(Inspection.self, from: try run("age-inspect", ["--json", file.path]))

            XCTAssertEqual(report.version, "age-encryption.org/v1")
            XCTAssertEqual(report.stanza_types, ["X25519", "X25519"])
            XCTAssertEqual(report.sizes.header, ageHeaderLength(encrypted), "size \(size)")
            XCTAssertEqual(report.sizes.min_payload, size, "size \(size)")
            XCTAssertEqual(report.sizes.max_payload, size, "size \(size)")
            XCTAssertEqual(report.sizes.overhead, expectedPayloadLength(plaintextCount: size) - size, "size \(size)")
        }
    }

    func testAgeCLIRejectsOurTamperedFiles() throws {
        let (cliIdentityFile, cliRecipient) = try generateCLIKeyPair()
        var encrypted = try Age.encrypt(randomData(70_000), recipients: [cliRecipient])
        encrypted[encrypted.count - 100] ^= 0x01
        let tampered = try write(encrypted, named: "tampered.age")
        XCTAssertThrowsError(try run("age", ["-d", "-i", cliIdentityFile.path, tampered.path]))
    }

    // MARK: - Helpers

    private func generateCLIKeyPair() throws -> (identityFile: URL, recipient: AgeRecipient) {
        let identityFile = directory.appendingPathComponent("cli-key-\(UUID().uuidString).txt")
        _ = try run("age-keygen", ["-pq=false", "-o", identityFile.path])
        let recipientLine = try run("age-keygen", ["-y", identityFile.path])
        let recipient = try AgeRecipient(
            bech32: String(decoding: recipientLine, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        return (identityFile, recipient)
    }

    private func identity(inFile url: URL) throws -> AgeIdentity {
        let text = try String(contentsOf: url, encoding: .utf8)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("AGE-SECRET-KEY-1") })
        return try AgeIdentity(bech32: String(line))
    }

    private func write(_ text: String, named name: String) throws -> URL {
        try write(Data(text.utf8), named: name)
    }

    private func write(_ data: Data, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private struct ToolFailed: Error, CustomStringConvertible {
        let description: String
    }

    /// Runs a tool from the age install directory and returns its standard output.
    private func run(_ tool: String, _ arguments: [String], environment: [String: String] = [:]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "\(Self.toolDirectory)/\(tool)")
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(Self.toolDirectory):/usr/bin:/bin"
        env.merge(environment) { _, new in new }
        process.environment = env

        let stdout = directory.appendingPathComponent("stdout-\(UUID().uuidString)")
        let stderr = directory.appendingPathComponent("stderr-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: stdout.path, contents: nil)
        FileManager.default.createFile(atPath: stderr.path, contents: nil)
        let stdoutHandle = try FileHandle(forWritingTo: stdout)
        let stderrHandle = try FileHandle(forWritingTo: stderr)
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        process.standardInput = FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()
        try stdoutHandle.close()
        try stderrHandle.close()
        defer {
            try? FileManager.default.removeItem(at: stdout)
            try? FileManager.default.removeItem(at: stderr)
        }

        guard process.terminationStatus == 0 else {
            let message = String(decoding: (try? Data(contentsOf: stderr)) ?? Data(), as: UTF8.self)
            throw ToolFailed(description: "\(tool) \(arguments) exited \(process.terminationStatus): \(message)")
        }
        return try Data(contentsOf: stdout)
    }
}
