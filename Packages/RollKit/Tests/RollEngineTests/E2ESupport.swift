import Darwin
import Foundation
@testable import RollCore
@testable import RollEngine
@testable import RollIngest
import Synchronization
import XCTest

// What the complete run (`E2ETests`) needs besides the Macs and places of the other tests: its lines, a record of the places,
// real small copies, the scripts of the repository, and a bucket with a browser.

/// Prints one line for each step; `scripts/e2e.sh` shows them. A run ends at its first step that failed.
final class RunSteps {
    struct Failed: Error {}
    struct Stopped: Error, CustomStringConvertible { let description = "stopped before this step" }

    /// Counts the failures of a test. XCTest brings a failure to the test some time after the assertion, so a step could be
    /// "ok" before its failure arrives: `count` sends a mark on the same way and waits for it.
    final class Failures: Sendable {
        private static let mark = "the mark of a step"
        private let state = Mutex((failures: 0, marks: 0))

        /// Returns false for a mark, which is no failure of the test.
        func take(_ issue: XCTIssue) -> Bool {
            let isMark = issue.compactDescription.contains(Self.mark)
            state.withLock { if isMark { $0.marks += 1 } else { $0.failures += 1 } }
            return !isMark
        }

        func count() async throws -> Int {
            let before = state.withLock { $0.marks }, end = ContinuousClock.now + .seconds(30)
            XCTFail(Self.mark)
            while state.withLock({ $0.marks }) == before {
                guard ContinuousClock.now < end else { throw NoMark() }
                try await Task.sleep(for: .milliseconds(5))
            }
            return state.withLock { $0.failures }
        }
    }
    struct NoMark: Error {}

    private let run: String
    private let failures: Failures
    private let start = ContinuousClock.now
    private var count = 0

    init(_ run: String, _ failures: Failures) { (self.run, self.failures) = (run, failures) }

    /// The folder of `scripts/e2e.sh`, which removes it at the end, also after a crash: with the Macs and places, the lock of
    /// the encoder and the wish to stop. Every other test uses the folder for temporary files.
    static var folder: URL {
        ProcessInfo.processInfo.environment["ROLL_E2E_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
    }

    /// `body` returns what the line says after the name.
    func step(_ name: String, _ body: () async throws -> String) async throws {
        count += 1
        let name = "\(count). \(name)", begin = ContinuousClock.now
        say("begin", nil, name)
        do {
            let before = try await failures.count()
            // Ctrl-C ends a run between two steps: no encode is cut off, and the teardown removes the keys and the card.
            if FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent("stop").path) { throw Stopped() }
            let detail = try await body()
            guard try await failures.count() == before else { throw Failed() }
            say("ok", .now - begin, "\(name): \(detail)")
        } catch {
            say("FAILED", .now - begin, error is Failed ? name : "\(name): \(error)")
            throw error
        }
    }

    /// The last line. Without it the run did not reach its end.
    func done() { say("done", .now - start, "\(count) steps") }

    private func say(_ state: String, _ time: Duration?, _ text: String) {
        let seconds = time.map { String(format: "%.1f s", $0 / .seconds(1)) } ?? ""
        let line = ["E2E", run, state, seconds, text.replacingOccurrences(of: "\n", with: " ")].joined(separator: "\t")
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

/// Every object of both places as it was at the last look. An object that was written again has another file number, also with
/// the same bytes.
final class PlaceRecord {
    private struct Object: Equatable {
        var size: Int
        var sha256: String
        var file: Int
        var changed: Date
    }

    private let clouds: TestClouds
    private var known: [String: Object] = [:]
    /// The objects that a delete of the run took away, as "hot 2025/06/x.age".
    private(set) var removed: Set<String> = []

    init(_ clouds: TestClouds) throws {
        self.clouds = clouds
        known = try look()
    }

    private func look() throws -> [String: Object] {
        var found: [String: Object] = [:]
        for cloud in clouds.all {
            for name in cloud.names() {
                let facts = try FileManager.default.attributesOfItem(atPath: cloud.file(name).path)
                found["\(cloud.id) \(name)"] = Object(
                    size: facts[.size] as? Int ?? -1, sha256: try sha256Hex(of: cloud.file(name)),
                    file: facts[.systemFileNumber] as? Int ?? -1, changed: facts[.modificationDate] as? Date ?? .distantPast)
            }
        }
        return found
    }

    /// The run deleted these. They must be gone at the next look.
    func expectRemoval(of names: [String]) { removed.formUnion(names) }

    /// Every known object is as it was, and only new ones came. Returns how many new ones.
    @discardableResult
    func check(addsNothing: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let now = try look()
        for (name, object) in known where !removed.contains(name) && now[name] != object {
            let what = now[name] == nil ? "was removed" : now[name]?.sha256 != object.sha256 ? "was changed" : "was written again"
            XCTFail("\(name) \(what)", file: file, line: line)
        }
        for name in removed { XCTAssertNil(now[name], "\(name) is still there", file: file, line: line) }
        let new = Set(now.keys).subtracting(known.keys)
        if addsNothing { XCTAssertEqual(new, [], "new objects", file: file, line: line) }
        known = now
        return new.count
    }

    var count: Int { known.count }
}

extension CopyMaker {
    /// The real small copies. Videos are encoded on the processor, and one encode runs at a time on this Mac, also when the
    /// two runs run together.
    static let forTheRun: CopyMaker = {
        var maker = CopyMaker.live
        maker.makePhoto = { original, hash, copy in
            let turn = try EncoderTurn()
            defer { turn.end() }
            try EditingCopy.write(from: original, contentHash: hash, to: copy)
        }
        maker.makeVideo = { original, hash, copy, willEncode in
            let turn = try EncoderTurn()
            defer { turn.end() }
            try await VideoCopy.write(
                from: original, contentHash: hash, to: copy, codec: .hevc, options: .init(usesHardwareEncoder: false),
                willEncode: willEncode, progress: { _ in })
        }
        return maker
    }()
}

/// A lock that both runs know. It also ends when its process ends.
private struct EncoderTurn {
    private let descriptor: Int32

    init() throws {
        let path = RunSteps.folder.appendingPathComponent("encoder.lock").path
        descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func end() { close(descriptor) }
}

// MARK: - Programs

/// The scripts of the repository and the tools that they need, as a person runs them.
enum RunProgram {
    struct Failed: Error, CustomStringConvertible { let description: String }

    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let webTests = repoRoot.appendingPathComponent("Packages/RollKit/Tests/RollShareTests/web-tests", isDirectory: true)

    static func script(_ name: String) -> String { repoRoot.appendingPathComponent("scripts/\(name)").path }

    /// Runs a program and returns what it prints. Fails on a non-zero exit. `withErrors`: also what it prints as errors.
    @discardableResult
    static func run(
        _ program: String, _ arguments: [String], in folder: URL? = nil, environment: [String: String] = [:],
        withErrors: Bool = false
    ) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardOutput = output
        if withErrors { process.standardError = output }
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            print(text)
            let lines = text.split(whereSeparator: \.isNewline), name = ([program] + arguments).joined(separator: " ")
            let reason = lines.first { $0.localizedCaseInsensitiveContains("error:") } ?? lines.last ?? "no output"
            throw Failed(description: "\(name.prefix(120)) ended with \(process.terminationStatus): \(reason)")
        }
        return text
    }

    /// Runs `scripts/restore.sh` with the word `passphrase` in a terminal of its own, and types the passphrase.
    static func restore(from folder: URL, passphrase: String, to out: URL) throws -> String {
        try run("/usr/bin/expect", ["-c", """
            set timeout 120
            spawn {\(script("restore.sh"))} {\(folder.path)} passphrase {\(out.path)}
            expect "nter*passphrase"
            send {\(passphrase)}
            send "\\r"
            expect eof
            catch wait result
            exit [lindex $result 3]
            """])
    }

    static func restore(from folder: URL, identity: URL, to out: URL) throws -> String {
        try run("/bin/bash", [script("restore.sh"), folder.path, identity.path, out.path], withErrors: true)
    }
}

// MARK: - The card

/// The disk image of `scripts/make-test-card.sh`, mounted like a camera card.
enum RunCard {
    static var image: URL { RunProgram.repoRoot.appendingPathComponent(".build/test-card/roll-test-card.dmg") }

    static func mount() throws -> URL {
        let output = try RunProgram.run("/bin/zsh", [RunProgram.script("make-test-card.sh"), "200"])
        return URL(fileURLWithPath: try XCTUnwrap(
            output.split(separator: "\n").last.map(String.init), "make-test-card.sh printed no mount point"), isDirectory: true)
    }

    /// Detaches this image (matched by its path), if it is still attached, and removes it. Never touches another image or volume.
    static func remove() {
        defer { try? FileManager.default.removeItem(at: image) }
        guard let plist = try? RunProgram.run("/usr/bin/hdiutil", ["info", "-plist"]),
              let info = try? PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil) as? [String: Any],
              let images = info["images"] as? [[String: Any]]
        else { return }
        let ours = image.resolvingSymlinksInPath().path
        for image in images {
            guard let path = image["image-path"] as? String, URL(fileURLWithPath: path).resolvingSymlinksInPath().path == ours,
                  let entities = image["system-entities"] as? [[String: Any]],
                  let device = entities.compactMap({ $0["dev-entry"] as? String }).min()
            else { continue }
            if (try? RunProgram.run("/usr/bin/hdiutil", ["detach", device, "-quiet"])) == nil {
                _ = try? RunProgram.run("/usr/bin/hdiutil", ["detach", device, "-force", "-quiet"])
            }
        }
    }

    /// Every file and folder under `root`, relative, without the file system's own `.fseventsd` log.
    static func everything(under root: URL) -> Set<String> {
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
        return Set(enumerator.compactMap { $0 as? String }.filter { $0 != ".fseventsd" && !$0.hasPrefix(".fseventsd/") })
    }
}

// MARK: - The bucket and the browser

/// A bucket in a process of its own (`web-tests/support/s3.mjs`). It ends when this object closes its input.
final class RunBucket {
    private struct Address: Decodable { var endpoint: String, address: String }

    static let name = "album-shares"
    let endpoint: String
    let address: String
    private let process = Process(), input = Pipe(), output = Pipe()

    init() throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "support/run-bucket.mjs", Self.name]
        process.currentDirectoryURL = RunProgram.webTests
        (process.standardInput, process.standardOutput) = (input, output)
        try process.run()
        let answer = try JSONDecoder().decode(Address.self, from: Self.line(output))
        (endpoint, address) = (answer.endpoint, answer.address)
    }

    /// The names of all files in it, from the bucket itself and not from the app.
    func names() throws -> Set<String> {
        try input.fileHandleForWriting.write(contentsOf: Data("names\n".utf8))
        return try JSONDecoder().decode(Set<String>.self, from: Self.line(output))
    }

    func close() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    private static func line(_ pipe: Pipe) throws -> Data {
        var line = Data()
        while line.last != UInt8(ascii: "\n") {
            let more = pipe.fileHandleForReading.availableData
            guard !more.isEmpty else { throw CocoaError(.fileReadUnknown) }
            line += more
        }
        return line
    }

    /// Runs one test of `web-tests/run/link.spec.mjs` in Chromium.
    static func browse(_ test: String, link: String, downloads: URL) throws {
        try RunProgram.run(
            "/usr/bin/env",
            ["node", "node_modules/@playwright/test/cli.js", "test", "--config", "playwright.run.config.mjs", "--grep", "\(test)$"],
            in: RunProgram.webTests, environment: ["ROLL_E2E_LINK": link, "ROLL_E2E_DOWNLOADS": downloads.path], withErrors: true)
    }
}
