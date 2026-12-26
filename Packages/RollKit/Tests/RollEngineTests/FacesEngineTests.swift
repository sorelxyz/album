import CoreGraphics
import Foundation
import ImageIO
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
import RollSync
import Synchronization
import XCTest

extension Fixtures {
    /// A public-domain NASA portrait (see `scripts/fetch-fixtures.sh`).
    static var faceOchoa: URL { directory.appendingPathComponent("face-ochoa.jpg") }
}

/// Counts embedder calls across engines.
private final class EmbedCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func add(_ n: Int) { value.withLock { $0 += n } }
}

/// Every face gets the same vector, so every face is one person.
private final class FakeEmbedder: FaceEmbedding {
    let counter: EmbedCounter
    init(counter: EmbedCounter) { self.counter = counter }

    func embed(_ crops: [CGImage]) throws -> [[Float]] {
        counter.add(crops.count)
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        return crops.map { _ in vector }
    }
}

final class FacesEngineTests: XCTestCase {
    private let keyVault = KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false)

    private func makeEngine(
        _ harness: EngineHarness, counter: EmbedCounter, start: Bool = true,
        adjust: (inout EngineTestHooks) -> Void = { _ in }
    ) async throws -> Engine {
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100))
        hooks.faceModel = FaceModelProvider(
            isReady: { _ in true },
            prepare: { appSupport in appSupport.appendingPathComponent("fake-model.onnx") },
            makeEmbedder: { _ in FakeEmbedder(counter: counter) })
        hooks.faceScanBatteryLow = { false }
        adjust(&hooks)
        let engine = try Engine(
            config: harness.config, keyVault: keyVault,
            destinationFactory: { settings, _ in
                LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            clock: Date.init, watchCards: false, testHooks: hooks)
        addTeardownBlock { await engine.stop() }
        if start { await engine.start() }
        return engine
    }

    private static let start = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01

    /// Photo assets (no original on disk). With `preview`, each gets that JPEG as its 2560 px preview.
    private func addPhotos(_ count: Int, to engine: Engine, harness: EngineHarness, preview: Data? = nil) throws -> [Int64] {
        try (0..<count).map { index in
            let hash = String(format: "%064x", Int.random(in: 0..<Int.max))
            let asset = try engine.catalog.insertAsset(
                Asset(contentHash: hash, originalName: "P10\(index).RW2", kind: .photo,
                      captureDate: Self.start.addingTimeInterval(Double(index) * 86_400),
                      byteSize: 1, remoteID: RemoteID.make()),
                subjects: [], collections: [])
            if let preview {
                let url = ImportPipeline.thumbnailURL(root: harness.config.thumbsURL, contentHash: hash, tier: .preview)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try preview.write(to: url)
            }
            return try XCTUnwrap(asset.id)
        }
    }

    private func faces(_ embedding: [Float] = [1], person: Int64?) -> NewFace {
        var vector = [Float](repeating: 0, count: 512)
        for (index, value) in embedding.enumerated() { vector[index] = value }
        return NewFace(rect: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), quality: 0.5, embedding: vector, personID: person)
    }

    /// Saves one face per asset; the first creates the person. Returns the person id.
    private func person(_ catalog: Catalog, assets: [Int64], axis: Int) throws -> Int64 {
        var embedding = [Float](repeating: 0, count: axis + 1)
        embedding[axis] = 1
        return try person(catalog, assets: assets, embedding: embedding)
    }

    private func person(_ catalog: Catalog, assets: [Int64], embedding: [Float]) throws -> Int64 {
        var personID: Int64?
        for asset in assets {
            let saved = try catalog.saveFaces(assetID: asset, faces: [faces(embedding, person: personID)], scannedAt: Date())
            personID = saved.first?.personID
        }
        return try XCTUnwrap(personID)
    }

    // MARK: - Scan

    func testScanIsResumableAndIdempotent() async throws {
        let portrait = try Fixtures.require(Fixtures.faceOchoa)
        let thumbnails = try await Thumbnailer.thumbnails(for: portrait, kind: .photo, tiers: [.preview])
        let preview = try XCTUnwrap(thumbnails[.preview])
        let harness = try EngineHarness(self, withKeys: false)
        let counter = EmbedCounter()

        let first = try await makeEngine(harness, counter: counter, start: false)
        let photos = try addPhotos(3, to: first, harness: harness, preview: preview)
        // A video is never scanned and does not count.
        _ = try first.catalog.insertAsset(
            Asset(contentHash: String(repeating: "f", count: 64), originalName: "P1.MOV", kind: .video,
                  captureDate: Self.start, byteSize: 1, remoteID: RemoteID.make()),
            subjects: [], collections: [])
        var progress = await first.faceScanProgress()
        XCTAssertEqual(progress.total, 3)
        XCTAssertEqual(progress.done, 0)

        await first.start()
        await first.waitForFaceScan()
        progress = await first.faceScanProgress()
        XCTAssertEqual(progress.done, 3)
        XCTAssertEqual(progress.total, 3)
        XCTAssertTrue(progress.modelReady)
        let faceCount = try first.catalog.faceCount()
        XCTAssertGreaterThanOrEqual(faceCount, 3)
        let embedded = counter.count
        XCTAssertEqual(embedded, faceCount)

        // One person, in every photo, with a cover face and a face crop on disk.
        let people = try first.catalog.people()
        XCTAssertEqual(people.count, 1)
        XCTAssertEqual(people.first?.count, 3)
        let cover = try XCTUnwrap(people.first?.coverFaceID)
        // The scan already wrote the cover's picture (the photo details read it from disk).
        let coverFile = FaceScanner.cropFile(thumbsRoot: harness.config.thumbsURL, faceID: cover)
        XCTAssertTrue(FileManager.default.fileExists(atPath: coverFile.path))
        let crop = try await first.faceCropURL(faceID: cover)
        XCTAssertEqual(crop, coverFile)
        XCTAssertTrue(crop.path.contains("/thumbs/faces/"))
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(crop as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(max(image.width, image.height), 256)
        for photo in photos {
            XCTAssertEqual(try first.catalog.people(assetID: photo).map(\.id), [people[0].id])
        }

        // Restart: nothing is scanned again.
        await first.stop()
        let second = try await makeEngine(harness, counter: counter)
        await second.waitForFaceScan()
        XCTAssertEqual(try second.catalog.faceCount(), faceCount)
        XCTAssertEqual(counter.count, embedded)
        progress = await second.faceScanProgress()
        XCTAssertEqual(progress.done, 3)

        // A new photo after an import is scanned and joins the same person.
        _ = try addPhotos(1, to: second, harness: harness, preview: preview)
        await second.scheduleFaceScan()
        await second.waitForFaceScan()
        XCTAssertEqual(try second.catalog.people().map(\.count), [4])
    }

    func testPhotoWithoutPreviewOrOriginalIsMarkedScanned() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false)
        _ = try addPhotos(2, to: engine, harness: harness)
        await engine.start()
        await engine.waitForFaceScan()
        let progress = await engine.faceScanProgress()
        XCTAssertEqual(progress.done, 2)
        XCTAssertEqual(try engine.catalog.faceCount(), 0)
    }

    func testWithoutAModelNothingIsScanned() async throws {
        // Engines made by tests have no model provider: no download, no scan.
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try harness.makeEngine(start: false)
        _ = try addPhotos(1, to: engine, harness: harness)
        await engine.start()
        await engine.waitForFaceScan()
        let progress = await engine.faceScanProgress()
        XCTAssertEqual(progress.done, 0)
        XCTAssertFalse(progress.modelReady)
    }

    // MARK: - People

    func testRenameToExistingNameMerges() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false)
        let assets = try addPhotos(6, to: engine, harness: harness)
        let nora = try person(engine.catalog, assets: Array(assets[0..<3]), axis: 0)
        let other = try person(engine.catalog, assets: Array(assets[3..<6]), axis: 1)
        XCTAssertEqual(try engine.catalog.people().count, 2)

        try await engine.renamePerson(id: nora, name: "Nora")
        try await engine.renamePerson(id: other, name: "  nora ")

        let people = try engine.catalog.people()
        XCTAssertEqual(people.map(\.id), [nora])
        XCTAssertEqual(people.first?.name, "Nora")
        XCTAssertEqual(people.first?.count, 6)
        XCTAssertEqual(try engine.catalog.faces(personID: nora).count, 6)
        for asset in assets {
            XCTAssertEqual(try engine.catalog.people(assetID: asset).map(\.id), [nora])
        }
        // Search finds the merged photos by the name.
        XCTAssertEqual(try engine.catalog.search(SearchQuery(text: "nora"), limit: 10).count, 6)

        // Merge: a third person's faces move to Nora, and the third person is gone. (`saveFaces` replaces
        // an asset's faces, so the third person gets photos of their own.)
        let more = try addPhotos(3, to: engine, harness: harness)
        let third = try person(engine.catalog, assets: more, axis: 2)
        try await engine.mergePeople([third], into: nora)
        XCTAssertEqual(try engine.catalog.people().map(\.id), [nora])
        XCTAssertEqual(try engine.catalog.people().first?.count, 9)
        XCTAssertEqual(try engine.catalog.faces(personID: nora).count, 9)
        XCTAssertEqual(try engine.catalog.faces(personID: third).count, 0)
    }

    func testHiddenPersonNotListed() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false)
        let assets = try addPhotos(8, to: engine, harness: harness)
        let shown = try person(engine.catalog, assets: Array(assets[0..<4]), axis: 0)
        let hidden = try person(engine.catalog, assets: Array(assets[4..<7]), axis: 1)
        // Fewer than 3 faces: never shown.
        let few = try person(engine.catalog, assets: [assets[7]], axis: 2)

        XCTAssertEqual(try engine.catalog.people().map(\.id), [shown, hidden])
        try await engine.setPersonHidden(id: hidden, hidden: true)
        XCTAssertEqual(try engine.catalog.people().map(\.id), [shown])
        XCTAssertEqual(try engine.catalog.people(assetID: assets[4]).map(\.id), [])
        XCTAssertEqual(try engine.catalog.people(assetID: assets[7]).map(\.id), [])
        XCTAssertFalse(try engine.catalog.people().contains { $0.id == few })

        try await engine.setPersonHidden(id: hidden, hidden: false)
        XCTAssertEqual(try engine.catalog.people().map(\.id), [shown, hidden])
        do {
            try await engine.setPersonHidden(id: 9999, hidden: true)
            XCTFail("an unknown person must throw")
        } catch {}
    }

    // MARK: - Ignored people

    /// Gives each scanned photo the face vector that the test put in the queue, in the order of the scan.
    private final class QueuedEmbedder: FaceEmbedding, Sendable {
        let queue: Mutex<[[Float]]>
        init(_ vectors: [[Float]]) { queue = Mutex(vectors) }
        func embed(_ crops: [CGImage]) throws -> [[Float]] {
            crops.map { _ in
                let next = queue.withLock { $0.isEmpty ? [1] : $0.removeFirst() }
                return next + [Float](repeating: 0, count: 512 - next.count)
            }
        }
    }

    /// New photos of an ignored person, as they come in with the next imports: some look like the faces before, and some
    /// look different enough that the scan starts somebody new for them. Nobody may come back for naming.
    func testAnIgnoredPersonDoesNotComeBackWithMorePhotos() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        // Cosine to the ignored person: 0.9 and 0.7 join them at once. 0.4 is under the threshold and starts somebody new,
        // and the faces after it (0.62 to the ignored person) are nearer to that new one.
        let near: [[Float]] = [[0.9, 0.436], [0.7, 0.714]]
        let far: [[Float]] = [[0.4, 0, 0.917]] + Array(repeating: [0.62, 0, 0.785], count: 4)
        let embedder = QueuedEmbedder(near + far)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false) { hooks in
            hooks.faceDetector = { _ in [Self.face(quality: 0.9)] }
            hooks.faceModel = FaceModelProvider(
                isReady: { _ in true },
                prepare: { $0.appendingPathComponent("fake-model.onnx") },
                makeEmbedder: { _ in embedder })
        }
        let first = try addPhotos(3, to: engine, harness: harness)
        let ignored = try person(engine.catalog, assets: first, axis: 0)
        try await engine.setPersonHidden(id: ignored, hidden: true)
        XCTAssertTrue(try engine.catalog.people().isEmpty)

        let more = try addPhotos(7, to: engine, harness: harness, preview: try Self.greyJPEG())
        await engine.start()
        await engine.waitForFaceScan()

        let progress = await engine.faceScanProgress()
        XCTAssertEqual(progress.done, 10)
        XCTAssertEqual(try engine.catalog.people().map(\.id), [], "nobody comes back for naming")
        let hidden = try engine.catalog.hiddenPeople()
        XCTAssertEqual(hidden.map(\.id), [ignored])
        XCTAssertEqual(hidden.first?.count, 10, "all their photos are there when the user brings them back")
        XCTAssertEqual(try engine.catalog.people(assetID: more[6]).map(\.id), [])
    }

    /// The scan started somebody new for an ignored person before this rule, or before the user ignored them.
    func testTheScanJoinsSplitsWithTheirIgnoredPersonAndLeavesTheOthers() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false)
        let assets = try addPhotos(16, to: engine, harness: harness)
        let ignored = try person(engine.catalog, assets: Array(assets[0..<3]), embedding: [1, 0, 0])
        let split = try person(engine.catalog, assets: Array(assets[3..<8]), embedding: [0.6, 0.8, 0])
        let stranger = try person(engine.catalog, assets: Array(assets[8..<12]), embedding: [0, 0, 1])
        // As near to the ignored person as the split, and nearer to Nora.
        let nora = try person(engine.catalog, assets: Array(assets[12..<14]), embedding: [0.6, 0, 0, 0.8])
        let likeNora = try person(engine.catalog, assets: Array(assets[14..<16]), embedding: [0.7, 0, 0, 0.714])
        try await engine.renamePerson(id: nora, name: "Nora")
        try await engine.setPersonHidden(id: ignored, hidden: true)

        let merges = try await engine.faces.consolidate()
        XCTAssertEqual(merges, 1)
        XCTAssertEqual(try engine.catalog.people().map(\.id), [stranger])
        XCTAssertEqual(try engine.catalog.hiddenPeople().map(\.count), [8])
        XCTAssertTrue(try engine.catalog.faces(personID: split).isEmpty)
        XCTAssertEqual(try engine.catalog.faces(personID: likeNora).count, 2)
        XCTAssertEqual(try engine.catalog.faces(personID: nora).count, 2)

        try await engine.setPersonHidden(id: ignored, hidden: false)
        XCTAssertEqual(try engine.catalog.people().first?.count, 8)
    }

    // MARK: - API over XPC and in the preview engine

    func testFaceRequestsRoundTripAndPreviewAnswers() async throws {
        let requests: [EngineRequest] = [
            .faceScanProgress, .mergePeople(ids: [2, 3], into: 1), .setPersonHidden(id: 4, hidden: true),
            .faceCropURL(faceID: 5),
        ]
        XCTAssertEqual(try JSONDecoder().decode([EngineRequest].self, from: JSONEncoder().encode(requests)), requests)
        XCTAssertEqual(
            requests.map(\.method), ["faceScanProgress", "mergePeople", "setPersonHidden", "faceCropURL"])
        let responses: [EngineResponse] = [
            .faceScanProgress(FaceScanProgress(done: 120, total: 442, modelReady: true, message: nil)),
            .faceScanProgress(FaceScanProgress(done: 0, total: 0, modelReady: false, message: "Downloading the face model")),
        ]
        XCTAssertEqual(try JSONDecoder().decode([EngineResponse].self, from: JSONEncoder().encode(responses)), responses)

        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        defer { server.invalidate() }
        let client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
        defer { client.invalidate() }
        let progress = await client.faceScanProgress()
        let direct = await engine.faceScanProgress()
        XCTAssertEqual(progress, direct)
        try await client.mergePeople([2], into: 1)
        try await client.setPersonHidden(id: 1, hidden: true)
        let url = try await client.faceCropURL(faceID: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}

// MARK: - Fix round 1

/// Counts calls and remembers values across tasks.
private final class Recorder<T: Sendable>: Sendable {
    private let values = Mutex<[T]>([])
    var all: [T] { values.withLock { $0 } }
    func add(_ value: T) { values.withLock { $0.append(value) } }
}

private struct DownloadFailed: Error {}

extension FacesEngineTests {
    /// A flat grey 400 × 400 JPEG, for scans with an injected detector.
    private static func greyJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// One face in the middle of the image, with plausible landmarks.
    private static func face(quality: Float) -> DetectedFace {
        DetectedFace(
            rect: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4),
            landmarks5: [
                CGPoint(x: 0.42, y: 0.58), CGPoint(x: 0.58, y: 0.58), CGPoint(x: 0.5, y: 0.5),
                CGPoint(x: 0.44, y: 0.4), CGPoint(x: 0.56, y: 0.4),
            ],
            quality: quality)
    }

    func testLowQualityLoneFaceCreatesNoPerson() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false) { hooks in
            hooks.faceDetector = { _ in [Self.face(quality: 0.1)] }
        }
        _ = try addPhotos(1, to: engine, harness: harness, preview: try Self.greyJPEG())
        await engine.start()
        await engine.waitForFaceScan()
        let progress = await engine.faceScanProgress()
        XCTAssertEqual(progress.done, 1)
        XCTAssertEqual(try engine.catalog.faceCount(), 1)
        let people = try await engine.catalog.database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM person") }
        XCTAssertEqual(people, 0)
    }

    func testDetectionErrorLeavesPhotosUnscannedAndTheScanEnds() async throws {
        struct VisionFailed: Error {}
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false) { hooks in
            hooks.faceDetector = { _ in throw VisionFailed() }
        }
        _ = try addPhotos(2, to: engine, harness: harness, preview: try Self.greyJPEG())
        await engine.start()
        await engine.waitForFaceScan()
        let progress = await engine.faceScanProgress()
        XCTAssertEqual(progress.done, 0, "the photos are tried again in the next scan")
        XCTAssertEqual(progress.total, 2)
        XCTAssertEqual(try engine.catalog.faceCount(), 0)
    }

    func testPhotoDeletedDuringTheScanIsSkipped() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let calls = Recorder<Int>()
        let firstPhoto = Mutex<Int64?>(nil)
        let catalogBox = Mutex<Catalog?>(nil)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false) { hooks in
            hooks.faceDetector = { _ in
                calls.add(1)
                // The first photo is deleted while it is scanned.
                if calls.all.count == 1, let id = firstPhoto.withLock({ $0 }), let catalog = catalogBox.withLock({ $0 }) {
                    try catalog.database.write { db in try db.execute(sql: "DELETE FROM asset WHERE id = ?", arguments: [id]) }
                }
                return [Self.face(quality: 0.9)]
            }
        }
        let photos = try addPhotos(3, to: engine, harness: harness, preview: try Self.greyJPEG())
        firstPhoto.withLock { $0 = photos[0] }
        catalogBox.withLock { $0 = engine.catalog }
        await engine.start()
        await engine.waitForFaceScan()
        let progress = await engine.faceScanProgress()
        XCTAssertEqual(progress.total, 2)
        XCTAssertEqual(progress.done, 2, "the other photos are scanned")
        XCTAssertNil(progress.message)
    }

    func testFailedDownloadRetriesWithBackoff() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let attempts = Recorder<Int>()
        let waits = Recorder<Duration>()
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false) { hooks in
            hooks.faceModel?.isReady = { _ in false }
            hooks.faceModel?.prepare = { appSupport in
                attempts.add(1)
                if attempts.all.count <= 3 { throw DownloadFailed() }
                return appSupport.appendingPathComponent("fake-model.onnx")
            }
            // The injected clock: every wait ends at once and is recorded.
            hooks.faceRetrySleep = { waits.add($0) }
        }
        _ = try addPhotos(1, to: engine, harness: harness)
        await engine.start()
        try await harness.wait(timeout: 20, "the scan after three failed downloads") {
            await engine.faceScanProgress().done == 1
        }
        XCTAssertEqual(attempts.all.count, 4)
        XCTAssertEqual(waits.all, [.seconds(300), .seconds(1800), .seconds(7200)])
        let progress = await engine.faceScanProgress()
        XCTAssertNil(progress.message)
    }

    func testNetworkChangeRetriesTheDownloadAtOnce() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let attempts = Recorder<Int>()
        let waits = Recorder<Duration>()
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false) { hooks in
            hooks.faceModel?.isReady = { _ in false }
            hooks.faceModel?.prepare = { appSupport in
                attempts.add(1)
                if attempts.all.count == 1 { throw DownloadFailed() }
                return appSupport.appendingPathComponent("fake-model.onnx")
            }
            // A wait that would last an hour.
            hooks.faceRetrySleep = { duration in
                waits.add(duration)
                try await Task.sleep(for: .seconds(3600))
            }
        }
        _ = try addPhotos(1, to: engine, harness: harness)
        await engine.start()
        try await harness.wait(timeout: 20, "the first failed download") { waits.all.count == 1 }
        var progress = await engine.faceScanProgress()
        XCTAssertFalse(progress.modelReady)
        XCTAssertNotNil(progress.message)
        await engine.faces.networkChanged()
        try await harness.wait(timeout: 20, "the scan after the network change") {
            await engine.faceScanProgress().done == 1
        }
        progress = await engine.faceScanProgress()
        XCTAssertEqual(attempts.all.count, 2)
        XCTAssertTrue(progress.modelReady)
    }

    func testScanMergesUnnamedSplitsButNeverNamedPeople() async throws {
        let harness = try EngineHarness(self, withKeys: false)
        let engine = try await makeEngine(harness, counter: EmbedCounter(), start: false)
        let assets = try addPhotos(12, to: engine, harness: harness)
        func vector(_ a: Float, _ b: Float, _ c: Float) -> [Float] { [a, b, c] }
        // Unnamed A and unnamed B at cosine 0.6: one person split in two.
        let a = try person(engine.catalog, assets: Array(assets[0..<3]), embedding: vector(1, 0, 0))
        let b = try person(engine.catalog, assets: Array(assets[3..<6]), embedding: vector(0.6, 0.8, 0))
        // Named C at cosine 0.8 to A, and unnamed D at 0.8 to C only... C stays apart from both.
        let c = try person(engine.catalog, assets: Array(assets[6..<9]), embedding: vector(0.8, 0, 0.6))
        try await engine.renamePerson(id: c, name: "Nora")
        // Unnamed D is far from everyone.
        let d = try person(engine.catalog, assets: Array(assets[9..<12]), embedding: [0, 0, 0, 1])

        let merges = try await engine.faces.consolidate()
        XCTAssertEqual(merges, 1)
        let people = try engine.catalog.people()
        XCTAssertEqual(Set(people.map(\.id)), [a, c, d])
        XCTAssertEqual(people.first { $0.id == a }?.count, 6)
        XCTAssertEqual(people.first { $0.id == c }?.name, "Nora")
        XCTAssertEqual(people.first { $0.id == c }?.count, 3, "a named person never takes faces by itself")
        XCTAssertFalse(people.contains { $0.id == b })
    }
}

// MARK: - Fix round 2

final class NetworkTransitionTests: XCTestCase {
    func testFirstUpdateNeverRetries() {
        // NWPathMonitor sends the current path at once after start: that must not cut the backoff short.
        var satisfiedFirst = NetworkTransition()
        XCTAssertFalse(satisfiedFirst.update(satisfied: true))
        var unsatisfiedFirst = NetworkTransition()
        XCTAssertFalse(unsatisfiedFirst.update(satisfied: false))
    }

    func testRetriesOnlyWhenTheNetworkComesBack() {
        var transition = NetworkTransition()
        let updates = [true, true, false, false, true, true, false, true]
        let fired = updates.map { transition.update(satisfied: $0) }
        XCTAssertEqual(fired, [false, false, false, false, true, false, false, true])
    }
}
