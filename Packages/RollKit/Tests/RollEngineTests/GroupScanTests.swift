import CoreGraphics
import Foundation
import RollCore
@testable import RollEngine
@testable import RollIngest
import Synchronization
import XCTest

/// The scan that finds the photos that belong together. It compares real pictures, as Vision sees them.
final class GroupScanTests: XCTestCase {
    private enum Scene: String { case ochoa = "face-ochoa.jpg", armstrong = "face-armstrong.jpg" }

    private final class Battery: Sendable { let isLow = Mutex(false) }
    private final class Gate: Sendable { let reached = Mutex(false) }

    private var harness: EngineHarness!
    private var engine: Engine!
    /// The names of the photos whose print was made, in order.
    private let looked = LockedList<String>()
    private let battery = Battery()
    private let start = Date(timeIntervalSince1970: 1_797_000_000)

    override func setUp() async throws {
        harness = try EngineHarness(self, withKeys: false)
        engine = try makeEngine()
    }

    override func tearDown() async throws {
        await engine.stop()
        engine = nil
        harness = nil
    }

    private func makeEngine(print: (@Sendable (Asset, URL) -> PhotoLikeness.Print?)? = nil) throws -> Engine {
        let looked = self.looked, battery = self.battery
        return try harness.makeEngine(start: false) { hooks in
            hooks.looksForGroups = true
            hooks.groupScanBatteryLow = { battery.isLow.withLock { $0 } }
            hooks.photoPrint = print ?? { asset, thumbs in
                looked.append(asset.originalName)
                return Self.print(asset, thumbs)
            }
        }
    }

    private static func print(_ asset: Asset, _ thumbs: URL) -> PhotoLikeness.Print? {
        let url = ImportPipeline.thumbnailURL(root: thumbs, contentHash: asset.contentHash, tier: .medium)
        return (try? FaceDetector.image(contentsOf: url, maxPixelSize: 512)).flatMap { try? PhotoLikeness.print($0) }
    }

    /// A photo `seconds` after the first one, with thumbnails of the scene. Each shows a little less than the one before.
    @discardableResult
    private func add(_ name: String, _ seconds: Double, _ scene: Scene?, serial: String? = "A") throws -> Int64 {
        let count = try engine.catalog.allAssets().count
        let hash = String(format: "%064x", count + 1)
        let asset = try engine.catalog.insertAsset(
            Asset(
                contentHash: hash, originalName: name, kind: .photo, captureDate: start.addingTimeInterval(seconds), byteSize: 1,
                cameraModel: "DC-S5M2X", cameraSerial: serial, remoteID: RemoteID.make()),
            subjects: [], collections: [])
        if let scene { try addThumbnails(hash, scene, less: count) }
        return try XCTUnwrap(asset.id)
    }

    private func addThumbnails(_ hash: String, _ scene: Scene, less: Int) throws {
        let picture = try FaceDetector.image(
            contentsOf: Fixtures.require(Fixtures.directory.appendingPathComponent(scene.rawValue)), maxPixelSize: 1_024)
        let edge = 6 * (less + 1)
        let seen = try XCTUnwrap(picture.cropping(to: CGRect(
            x: edge, y: edge, width: picture.width - 2 * edge, height: picture.height - 2 * edge)))
        for tier in [ThumbTier.medium, .large] {
            let url = ImportPipeline.thumbnailURL(root: harness.config.thumbsURL, contentHash: hash, tier: tier)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Thumbnailer.jpegData(seen).write(to: url)
        }
    }

    private func groups() throws -> [[Int64]] {
        try Dictionary(grouping: engine.catalog.groups().values, by: \.id).values.map { $0[0].members }.sorted { $0[0] < $1[0] }
    }

    func testTenSecondsAndAlike() async throws {
        let first = try add("1", 0, .ochoa), second = try add("2", 10, .ochoa)
        try add("3", 20.5, .ochoa)
        try add("4", 25, .armstrong)
        let events = engine.events()
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [[second, first]], "ten and a half seconds are too long, and another scene is another photo")
        XCTAssertEqual(looked.values, ["2", "1", "4", "3"], "one print of each that has a neighbour")
        let event = await events.first { _ in true }
        XCTAssertEqual(event, .assetsChanged)
    }

    func testAChainOfPhotosIsOneGroup() async throws {
        let ids = try (0..<4).map { try add("\($0)", Double($0) * 9, .ochoa) }
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [ids.reversed()], "27 seconds from the first to the last")
    }

    /// A print takes the most time of all, and most photos of a library stand alone.
    func testAPhotoWithoutANeighbourGetsNoPrint() async throws {
        let ids = try (0..<3).map { try add("\($0)", Double($0) * 60, .ochoa) }
        await engine.waitForGroupScan()
        XCTAssertEqual(looked.values, [])
        XCTAssertEqual(try engine.catalog.assetsNeedingLikeness(limit: 9), [], "but it is done, with its sharpness")

        // The neighbour that comes later still finds it.
        let late = try add("late", 63, .ochoa)
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [[late, ids[1]]])
        XCTAssertEqual(looked.values, ["late", "1"])
    }

    func testTwoCamerasDoNotMix() async throws {
        let mine = try add("1", 0, .ochoa, serial: "A"), other = try add("2", 1, .ochoa, serial: "B")
        let mineToo = try add("3", 2, .ochoa, serial: "A"), otherToo = try add("4", 3, .ochoa, serial: "B")
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [[mineToo, mine], [otherToo, other]])
    }

    /// A second card with photos from between those that are here.
    func testAPhotoThatComesLaterJoins() async throws {
        let first = try add("1", 0, .ochoa), last = try add("3", 14, .ochoa)
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [])
        let between = try add("2", 7, .ochoa)
        let before = try add("0", -5, .ochoa)
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [[last, between, first, before]])
    }

    func testWhatTheUserDidStays() async throws {
        let ids = try (0..<3).map { try add("\($0)", Double($0), .ochoa) }
        let far = try add("far", 500, .armstrong)
        await engine.waitForGroupScan()
        try await engine.takeOutOfGroup(ids: [ids[1]])
        try await engine.groupPhotos(ids: [ids[0], far])
        try await engine.putOnTop(assetID: far)
        let late = try add("late", 1.5, .ochoa)
        await engine.waitForGroupScan()
        let group = try XCTUnwrap(engine.catalog.groups()[far])
        XCTAssertEqual(group.members, [far, ids[2], late, ids[0]], "its other photos came with the first one")
        XCTAssertEqual(group.top, far)
        XCTAssertNil(try engine.catalog.groups()[ids[1]])
    }

    /// Quit in the middle: the next start goes on with the photo that was not done, and looks at none twice.
    func testAScanGoesOnAfterARestart() async throws {
        let ids = try (0..<4).map { try add("\($0)", Double($0), .ochoa) }
        await engine.stop()
        let looked = self.looked, gate = Gate()
        engine = try makeEngine { asset, thumbs in
            looked.append(asset.originalName)
            if asset.originalName == "2" { gate.reached.withLock { $0 = true }; Thread.sleep(forTimeInterval: 0.3) }
            return Self.print(asset, thumbs)
        }
        let first = engine!
        await first.groups.schedule()
        try await harness.wait(timeout: 30, "the third photo") { gate.reached.withLock { $0 } }
        await first.stop()
        XCTAssertEqual(try first.catalog.assetsNeedingLikeness(limit: 9).map(\.id), [ids[3]], "the photo in work is done")
        XCTAssertEqual(looked.values, ["1", "0", "2"])

        engine = try makeEngine()
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [ids.reversed()])
        XCTAssertEqual(looked.values, ["1", "0", "2", "3", "2"], "the one before it is compared again")
    }

    func testALowBatteryWaits() async throws {
        try add("1", 0, .ochoa)
        battery.isLow.withLock { $0 = true }
        await engine.groups.schedule()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(looked.values, [])
        // It does not hold up the end of the engine.
        let asked = Date()
        await engine.stop()
        XCTAssertLessThan(Date().timeIntervalSince(asked), 10)
    }

    /// Without its thumbnails a photo is not done: a later scan finds it, and compares it with both neighbours.
    func testAPhotoWithoutAPictureIsTriedAgain() async throws {
        let first = try add("1", 0, .ochoa), second = try add("2", 9, nil), third = try add("3", 18, .ochoa)
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [])
        XCTAssertEqual(try engine.catalog.assetsNeedingLikeness(limit: 9).map(\.id), [second])
        try addThumbnails(XCTUnwrap(engine.catalog.asset(id: second)).contentHash, .ochoa, less: 1)
        await engine.waitForGroupScan()
        XCTAssertEqual(try groups(), [[third, second, first]])
    }

    /// The engine starts the scan by itself, and after an import.
    func testAnImportStartsAScan() async throws {
        await engine.start()
        try await harness.importCard(harness.makeCard(names: ["P1000001.RW2"]), into: engine)
        let catalog = engine.catalog
        try await harness.wait(timeout: 30, "the scan") {
            try catalog.assetsNeedingLikeness(limit: 1).isEmpty && catalog.search(SearchQuery()).count == 1
        }
        XCTAssertEqual(looked.values, [], "it has no neighbour")
    }
}
