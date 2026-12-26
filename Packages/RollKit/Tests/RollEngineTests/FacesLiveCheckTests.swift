import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
import RollSync
import XCTest

/// A manual check on a real library, never run by CI. It reads the RW2 files under
/// `ROLL_LIVE_FACES_LIBRARY` (read only: their embedded previews and metadata), makes the 2560 px
/// previews in a temporary app-support folder (under `ROLL_LIVE_FACES_WORKDIR` when set), and runs the real face scan with the AuraFace model
/// from `ROLL_FACE_MODEL` (copied into the temporary folder). Nothing is written to the library.
///
///     ROLL_LIVE_FACES_LIBRARY="$HOME/Pictures/Roll Library" \
///     ROLL_FACE_MODEL="$HOME/Library/Caches/RollDev/models/glintr100.onnx" \
///     swift test --filter FacesLiveCheckTests
final class FacesLiveCheckTests: XCTestCase {
    func testLiveScanOfLibraryCopy() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let libraryPath = env["ROLL_LIVE_FACES_LIBRARY"], let modelPath = env["ROLL_FACE_MODEL"] else {
            throw XCTSkip("Set ROLL_LIVE_FACES_LIBRARY and ROLL_FACE_MODEL to run the live face check.")
        }
        let library = URL(fileURLWithPath: libraryPath, isDirectory: true)
        let base = env["ROLL_LIVE_FACES_WORKDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let work = base
            .appendingPathComponent("RollFacesLive-\(UUID().uuidString)", isDirectory: true)
        let appSupport = work.appendingPathComponent("AppSupport", isDirectory: true)
        // The engine's library root is a temporary folder too: the engine never sees the real library.
        let config = EngineConfig(appSupport: appSupport, libraryRoot: work.appendingPathComponent("Library", isDirectory: true))
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let model = FaceModelStore.modelURL(appSupport: appSupport)
        try FileManager.default.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: modelPath), to: model)

        var hooks = EngineTestHooks(policyFactory: neverPause)
        hooks.faceModel = .live
        hooks.faceScanBatteryLow = { false }
        let engine = try Engine(
            config: config, keyVault: KeyVault(service: "app.roll.keys.facelive", useDataProtectionKeychain: false),
            destinationFactory: nil, clock: Date.init, watchCards: false, testHooks: hooks)

        // Assets with previews, as an import makes them (no original is copied; localPath stays nil).
        let files = (FileManager.default.enumerator(at: library, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? [])
            .filter { $0.pathExtension.uppercased() == "RW2" }
            .sorted { $0.path < $1.path }
        XCTAssertFalse(files.isEmpty)
        let previewStart = Date()
        for file in files {
            let metadata = try await MetadataReader.read(file, kind: .photo)
            let hash = try sha256Hex(of: file)
            let thumbs = try await Thumbnailer.thumbnails(for: file, kind: .photo, tiers: [.preview])
            let url = ImportPipeline.thumbnailURL(root: config.thumbsURL, contentHash: hash, tier: .preview)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try XCTUnwrap(thumbs[.preview]).write(to: url)
            _ = try engine.catalog.insertAsset(
                Asset(contentHash: hash, originalName: file.lastPathComponent, kind: .photo,
                      captureDate: metadata.captureDate, byteSize: 1, remoteID: RemoteID.make()),
                subjects: [], collections: [])
        }
        let previewSeconds = Date().timeIntervalSince(previewStart)

        let scanStart = Date()
        await engine.start()
        await engine.waitForFaceScan()
        let scanSeconds = Date().timeIntervalSince(scanStart)
        let progress = await engine.faceScanProgress()
        let faces = try engine.catalog.faceCount()
        let allPeople = try await engine.catalog.database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM person") ?? 0 }
        let shown = try engine.catalog.people()
        let withFaces = try await engine.catalog.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT assetID) FROM face") ?? 0
        }
        // How close the shown people are to each other (mean faces): pairs near the threshold may be
        // one person split in two.
        var means: [(id: Int64, mean: [Float])] = []
        for person in shown {
            let records = try engine.catalog.faces(personID: person.id)
                .map { FaceRecord(id: $0.id, embedding: $0.embedding, captureDate: $0.captureDate) }
            if let mean = FaceClusterer.meanDirection(records) { means.append((person.id, mean)) }
        }
        var pairs: [Float] = []
        for i in means.indices { for j in means.indices where j > i { pairs.append(FaceClusterer.cosine(means[i].mean, means[j].mean)) } }
        pairs.sort(by: >)
        let closest = pairs.prefix(8).map { String(format: "%.2f", $0) }.joined(separator: ", ")
        let nearThreshold = pairs.filter { $0 >= 0.35 }.count
        await engine.stop()

        let report = """
            LIVE FACE CHECK
            photos: \(files.count), scanned: \(progress.done) of \(progress.total), message: \(progress.message ?? "none")
            faces found: \(faces) in \(withFaces) photos
            people (all clusters): \(allPeople); shown (3+ faces): \(shown.count); sizes: \(shown.map(\.count))
            closest shown pairs (cosine of mean faces): \(closest); pairs at 0.35 or more: \(nearThreshold)
            previews: \(String(format: "%.1f", previewSeconds)) s (\(String(format: "%.3f", previewSeconds / Double(files.count))) s/photo, import work, not the scan)
            scan incl. model load: \(String(format: "%.1f", scanSeconds)) s (\(String(format: "%.3f", scanSeconds / Double(files.count))) s/photo)
            """
        print(report)
        if let out = env["ROLL_LIVE_FACES_REPORT"] { try report.write(toFile: out, atomically: true, encoding: .utf8) }
        XCTAssertEqual(progress.done, files.count)
    }
}
