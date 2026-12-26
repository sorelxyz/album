import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The bar of the backup page: its numbers are the numbers of the headline and the circle.
final class BackupBarTests: XCTestCase {
    private func progress(safe: Int, total: Int, speeds: (Double, Double) = (0, 0)) -> BackupProgress {
        func stage(_ speed: Double) -> StageProgress {
            StageProgress(done: 0, total: 1, bytesDone: 0, bytesTotal: 1_000_000_000, bytesPerSecond: speed)
        }
        return BackupProgress(
            local: .idle, hot: stage(speeds.0), cold: stage(speeds.1), files: [], pause: nil, filesTotal: total, filesSafe: safe)
    }

    private func status(_ health: Health, paused: Bool = false) -> EngineStatus {
        EngineStatus(health: health, pendingUploads: 3, lastSnapshotAt: nil, destinations: [], uploadsPaused: paused)
    }

    private func bar(
        _ status: EngineStatus?, _ progress: BackupProgress = .idle, copy: ImportProgress? = nil,
        library: BackupBar.Counts = .init(), count: Int = 0
    ) -> (title: String, parts: [String])? {
        let words = BackupWords.make(status: status, progress: progress, importProgress: copy, libraryCount: count)
        return BackupBar.make(words: words, progress: progress, importProgress: copy, library: library, libraryCount: count)
            .map { bar in (words.title, bar.parts.map { "\(bar.number($0)) \($0.words)" }) }
    }

    func testThreeTones() throws {
        let library = BackupBar.Counts(inBothClouds: 5_000, inOneCloud: 41, onlyOnThisMac: 162)
        let running = try XCTUnwrap(bar(status(.backingUp), progress(safe: 109, total: 312), library: library))
        XCTAssertEqual(running.title, "109 of 312 backed up")
        XCTAssertEqual(running.parts, ["109 in both backups", "41 in one backup", "162 only on this Mac"])
        for other in [status(.backingUp, paused: true), status(.attention("One file failed."))] {
            XCTAssertEqual(bar(other, progress(safe: 109, total: 312), library: library)?.parts, running.parts)
        }
    }

    /// The catalog is read a moment later than the progress: the parts are still the total of the headline.
    func testTheCatalogNeverChangesTheTotal() {
        let library = BackupBar.Counts(inBothClouds: 0, inOneCloud: 400, onlyOnThisMac: 9)
        XCTAssertEqual(
            bar(status(.backingUp), progress(safe: 300, total: 312), library: library)?.parts,
            ["300 in both backups", "12 in one backup"])
        XCTAssertEqual(
            bar(status(.backingUp), progress(safe: 0, total: 312), library: .init(inBothClouds: 312))?.parts,
            ["All 312 only on this Mac"])
    }

    func testAllSafeAndNothingYet() {
        XCTAssertEqual(bar(status(.safe), count: 312)?.parts, ["All 312 in both backups"])
        XCTAssertEqual(bar(status(.safe), count: 1)?.parts, ["1 in both backups"])
        XCTAssertNil(bar(status(.safe)))
        XCTAssertNil(bar(nil, library: .init(inBothClouds: 3)))
        // Before the first numbers, the catalog has them.
        XCTAssertEqual(
            bar(status(.backingUp), library: .init(inBothClouds: 3, inOneCloud: 0, onlyOnThisMac: 2))?.parts,
            ["3 in both backups", "2 only on this Mac"])
    }

    func testTheCopyFromACard() {
        let copy = ImportProgress(cardID: "c", copied: 12, total: 64, bytesCopied: 1, bytesTotal: 2, currentFile: nil)
        let copying = bar(status(.backingUp), progress(safe: 0, total: 12), copy: copy)
        XCTAssertEqual(copying?.title, "12 of 64 copied")
        XCTAssertEqual(copying?.parts, ["12 on this Mac", "52 to copy"])
    }

    /// Several files go up at the same time: the speed is of all of them, to both places.
    func testTheSpeedIsTheSum() {
        func line(_ hot: Double, _ cold: Double) -> String? {
            BackupWords.speed(progress(safe: 0, total: 3, speeds: (hot, cold)), locale: Locale(identifier: "en_US"))
        }
        XCTAssertEqual(line(16_200_000, 8_100_000), "24 MB/s")
        XCTAssertEqual(line(1_000_000, 440_000), "1.4 MB/s")
        XCTAssertEqual(line(2_000_000, 0), "2 MB/s")
        XCTAssertEqual(line(40_000, 0), "40 KB/s")
        XCTAssertNil(line(0, 0))
        let words = BackupWords.make(
            status: status(.backingUp), progress: progress(safe: 0, total: 3, speeds: (16_000_000, 8_000_000)),
            importProgress: nil, libraryCount: 3)
        XCTAssertEqual(words.line, "\(words.detail!), \(words.speed!)")
        // A paused backup sends nothing.
        let paused = BackupWords.make(
            status: status(.backingUp, paused: true), progress: progress(safe: 0, total: 3, speeds: (16_000_000, 0)),
            importProgress: nil, libraryCount: 3)
        XCTAssertEqual(paused.line, "Paused")
    }

    func testQuietLines() {
        XCTAssertEqual(BackupTexts.stuckLine(1), "1 file did not go through yet.")
        XCTAssertEqual(BackupTexts.deletedLine(3), "3 files are in Recently Deleted.")
        let status = CardImportStatus(
            kept: 0, localVerified: 0, fullyBackedUp: 0, deletableNow: 2, olderBackedUp: 10, olderBackedUpSince: nil)
        XCTAssertEqual(BackupTexts.cleanLine(status, cardName: "LUMIX S5IIX"), "12 files on LUMIX S5IIX are in both backups.")
    }
}

/// The photos on the wall.
@MainActor
final class BackupWallTests: XCTestCase {
    private func photos(_ states: [BackupPhoto.State]) -> [BackupPhoto] {
        states.enumerated().map { BackupPhoto(assetID: Int64($0 + 1), contentHash: "h\($0)", ratio: 1.5, state: $1) }
    }

    private func wall(_ states: [BackupPhoto.State]) -> BackupWall {
        let wall = BackupWall(pause: .zero)
        let photos = photos(states)
        wall.show(photos, .init(
            inBothClouds: states.count { $0 == .inBothClouds }, inOneCloud: states.count { $0 == .inOneCloud },
            onlyOnThisMac: states.count { $0 == .onlyOnThisMac }))
        return wall
    }

    func testAnUploadChangesOnlyItsPhoto() {
        let wall = wall([.inBothClouds, .inOneCloud, .onlyOnThisMac, .onlyOnThisMac])
        let (version, changes) = (wall.version, wall.changes)
        wall.apply([2: .inBothClouds, 3: .inOneCloud, 1: .inBothClouds, 99: .inBothClouds])
        XCTAssertEqual(wall.photos.map(\.state), [.inBothClouds, .inBothClouds, .inOneCloud, .onlyOnThisMac])
        XCTAssertEqual(wall.counts, .init(inBothClouds: 2, inOneCloud: 1, onlyOnThisMac: 1))
        XCTAssertEqual(wall.version, version, "no photo moves")
        XCTAssertEqual(wall.changes, changes + 1)
        wall.apply([2: .inBothClouds])
        XCTAssertEqual(wall.changes, changes + 1, "nothing changed")
        // The library is read again with only other states: no photo moves.
        wall.show(photos([.inBothClouds, .inBothClouds, .inBothClouds, .onlyOnThisMac]), .init(inBothClouds: 3, onlyOnThisMac: 1))
        XCTAssertEqual(wall.version, version)
        XCTAssertEqual(wall.changes, changes + 2)
    }

    /// The page shows the place where the backup works.
    func testTheFrontOfTheWork() {
        XCTAssertNil(BackupWall().front)
        XCTAssertEqual(wall([.inBothClouds, .inBothClouds, .inBothClouds]).front, 2, "the newest photo")
        XCTAssertEqual(wall([.onlyOnThisMac, .onlyOnThisMac]).front, 0)
        XCTAssertEqual(wall([.inBothClouds, .inBothClouds, .inOneCloud, .onlyOnThisMac]).front, 2)
        // An old photo that does not go through does not hold the page.
        XCTAssertEqual(wall([.inBothClouds, .inOneCloud, .inBothClouds, .inBothClouds, .inOneCloud, .onlyOnThisMac]).front, 4)
    }

    /// The oldest import is first; after an upload only the changed photos are read.
    func testItReadsTheLibraryAndThenFollows() async throws {
        let catalog = try Catalog.inMemory()
        var ids: [Int64] = []
        for n in 0..<3 {
            let asset = Asset(
                contentHash: "h\(n)", originalName: "\(n)", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "r\(n)")
            ids.append(try catalog.insertAsset(asset, subjects: [], collections: []).id!)
        }
        func upload(_ id: Int64, to cloud: String) throws {
            for role in [ObjectRole.original, .sidecar] {
                _ = try catalog.enqueue(UploadJob(
                    assetID: id, role: role, destinationID: cloud, remoteKey: "\(cloud)-\(id)-\(role.rawValue)", localFile: "x",
                    byteCount: 1, sha256Hex: "", crc64: 0, status: .verified))
            }
        }
        for cloud in BackupWall.clouds { try upload(ids[0], to: cloud) }
        let wall = BackupWall(pause: .milliseconds(1))
        wall.read(catalog)
        try await until { wall.version == 1 }
        XCTAssertEqual(wall.photos.map(\.assetID), ids)
        XCTAssertEqual(wall.photos.map(\.state), [.inBothClouds, .onlyOnThisMac, .onlyOnThisMac])

        for cloud in BackupWall.clouds { try upload(ids[1], to: cloud) }
        wall.follow(catalog)
        try await until { wall.photos[1].state == .inBothClouds }
        XCTAssertEqual(wall.counts, .init(inBothClouds: 2, inOneCloud: 0, onlyOnThisMac: 1))
        XCTAssertEqual(wall.version, 1)
    }

    private func until(_ passes: () -> Bool) async throws {
        for _ in 0..<400 where !passes() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(passes())
    }

    // MARK: The view

    private func show(_ wall: BackupWall, height: Double = 400) -> WallScrollView {
        let folder = FileManager.default.temporaryDirectory.appending(path: "no-thumbnails")
        let view = WallScrollView(wall: wall, pictures: WallPictures(thumbnails: ThumbnailLoader(directory: folder)))
        view.frame = CGRect(x: 0, y: 0, width: 860, height: height)
        view.update(rowHeight: 40, version: wall.version, changes: wall.changes, pictures: 0)
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// 20,000 photos: only the ones on screen have a layer, and the work is on screen without scrolling.
    func testTwentyThousandPhotos() throws {
        let states = (0..<20_000).map { $0 < 12_000 ? BackupPhoto.State.inBothClouds : .onlyOnThisMac }
        let wall = wall(states)
        let clock = ContinuousClock()
        var view: WallScrollView!
        let time = clock.measure { view = show(wall) }
        print("the wall of 20,000 photos: \(time)")
        XCTAssertLessThan(time, .milliseconds(500))
        XCTAssertLessThan(view.content.cellCount, 500)
        let front = try XCTUnwrap(view.content.frame(of: 12_000))
        XCTAssertTrue(view.contentView.bounds.contains(front), "the front is on screen")

        var slowest = Duration.zero
        for step in 0..<200 {
            let place = CGFloat(step) / 199 * (view.content.frame.height - 400)
            slowest = max(slowest, clock.measure {
                view.contentView.setBoundsOrigin(NSPoint(x: 0, y: place))
                view.content.showVisible()
            })
            XCTAssertLessThan(view.content.cellCount, 500)
        }
        print("the slowest jump over the wall: \(slowest)")
        XCTAssertLessThan(slowest, .milliseconds(50))
        let last = try XCTUnwrap(view.content.frame(of: 19_999))
        XCTAssertTrue(view.contentView.bounds.contains(last))
    }

    func testAClickOpensThePhoto() throws {
        let wall = wall(Array(repeating: .inBothClouds, count: 60))
        let view = show(wall)
        let window = NSWindow(
            contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        var opened: [Int64] = []
        view.content.open = { opened.append($0) }
        func click(_ point: CGPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: view.content.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { view.content.mouseDown(with: event) } else { view.content.mouseUp(with: event) }
            }
        }
        let frame = try XCTUnwrap(view.content.frame(of: 20))
        try click(CGPoint(x: frame.midX, y: frame.midY))
        XCTAssertEqual(opened, [21])
        try click(CGPoint(x: frame.maxX + 1.5, y: frame.midY))
        XCTAssertEqual(opened, [21], "between two photos is no photo")

        let first = try XCTUnwrap(view.content.accessibilityChildren()?.first as? NSAccessibilityElement)
        XCTAssertEqual(first.accessibilityLabel(), "Photo 1 of 60, in both backups")
        XCTAssertTrue(first.accessibilityPerformPress())
        XCTAssertEqual(opened, [21, 1])
        view.removeFromSuperview()
    }

    /// The picture of a photo that waits has no colour.
    func testAWaitingPhotoIsGrey() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 256, height: 192, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 192))
        let pair = try XCTUnwrap(WallPictures.pair(try XCTUnwrap(context.makeImage())))
        XCTAssertEqual(pair.colour.height, WallPictures.height)
        XCTAssertEqual(pair.colour.width, 128)
        XCTAssertEqual(pair.grey.colorSpace?.model, .monochrome)
        XCTAssertEqual(pair.colour.colorSpace?.model, .rgb)
    }
}
