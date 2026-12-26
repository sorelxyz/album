import Foundation
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The rows of the details: what they say, and what they say when something is not known.
@MainActor
final class PhotoFactsTests: XCTestCase {
    // MARK: Cloud

    private func words(
        mac: BackupLine.State = .done, hot: BackupLine.State, cold: BackupLine.State
    ) -> CloudWords {
        CloudWords([
            BackupLine(place: .mac, title: "On this Mac", detail: "", state: mac),
            BackupLine(place: .cloud("hot"), title: "Cloud copy 1", detail: "", state: hot),
            BackupLine(place: .cloud("cold"), title: "Cloud copy 2", detail: "", state: cold),
        ])
    }

    /// Its details say where the file is, and never that it opens from a backup.
    func testAPhotoThatWaitsForItsFileSaysWhy() throws {
        let asset = Asset(
            id: 1, contentHash: "ab", originalName: "P1055388.RW2", kind: .photo, captureDate: Date(), timeZoneOffsetSeconds: 0,
            byteSize: 10, remoteID: "0123456789abcdefghjkmnpqrs", localPath: nil, localVerified: false, importedAt: Date())
        let retired = UploadJob(
            assetID: 1, role: .original, destinationID: "hot", remoteKey: "2026/12/a.age", localFile: "", byteCount: 1, sha256Hex: "",
            crc64: 0, status: .retired)
        let details = PhotoDetails(
            asset: asset, subjects: [], people: [], collections: [], jobs: [retired], personCovers: [:], collectionCovers: [:])
        let places = [
            DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 0),
            DestinationStatus(id: "cold", kind: .s3, reachable: true, verifiedBytes: 0),
        ]
        for reason in [WaitingPhoto.Reason.missing, .neverUploaded, .otherCopy, .archived] {
            let model = details.drawerModel(destinations: places, waits: reason)
            XCTAssertEqual(model.cloudRow?.title, "Not on this Mac")
            XCTAssertEqual(model.cloudRow?.detail, RecoveryTexts.reason(reason, places: 2))
            XCTAssertFalse(model.copies.contains("opens from a backup"), model.copies)
            XCTAssertEqual(model.canDownload, reason == .otherCopy || reason == .archived, "no place has the file")
        }
        let missing = details.backupLines(destinations: places, waits: .missing)
        XCTAssertEqual(missing.map(\.state), [.absent, .absent, .absent])
        XCTAssertEqual(missing.map(\.detail), ["missing", "no copy", "no copy"])
        XCTAssertEqual(details.drawerModel(destinations: places).cloudRow?.title, "Not backed up yet")
        XCTAssertTrue(details.drawerModel(destinations: places).canDownload)
    }

    /// Its original left this Mac to make room. It is not missing, and it comes back.
    func testAPhotoWhoseOriginalLeftIsOnlyInTheBackup() {
        func model(_ places: [String]) -> InfoDrawerModel {
            let asset = Asset(
                id: 1, contentHash: "ab", originalName: "P1055388.RW2", kind: .photo, captureDate: Date(), timeZoneOffsetSeconds: 0,
                byteSize: 10, remoteID: "0123456789abcdefghjkmnpqrs", localPath: nil, localVerified: false, importedAt: Date())
            let jobs = places.flatMap { place in
                [ObjectRole.original, .sidecar].map {
                    UploadJob(
                        assetID: 1, role: $0, destinationID: place, remoteKey: "2026/12/a.\($0.rawValue)", localFile: "", byteCount: 1,
                        sha256Hex: "", crc64: 0, status: .verified)
                }
            }
            return PhotoDetails(
                asset: asset, subjects: [], people: [], collections: [], jobs: jobs, personCovers: [:], collectionCovers: [:]
            ).drawerModel(destinations: [
                DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 0),
                DestinationStatus(id: "cold", kind: .s3, reachable: true, verifiedBytes: 0),
            ])
        }
        XCTAssertEqual(model(["hot", "cold"]).cloudRow?.title, "Only in the backup")
        XCTAssertEqual(model(["hot", "cold"]).cloudRow?.detail, "In two backups")
        XCTAssertTrue(model(["hot", "cold"]).canDownload)
        XCTAssertEqual(model(["hot"]).cloudRow?.title, "Not safe yet", "one copy is what matters more")
    }

    func testSafeOnlyWithBothVerifiedCopies() {
        XCTAssertEqual(words(hot: .done, cold: .done).title, "Safe")
        XCTAssertEqual(words(hot: .done, cold: .done).detail, "On this Mac and in two backups")
        XCTAssertEqual(words(mac: .absent, hot: .done, cold: .done).detail, "In two backups")
        for other in [BackupLine.State.pending, .failed, .absent] {
            XCTAssertNotEqual(words(hot: .done, cold: other).title, "Safe")
            XCTAssertNotEqual(words(hot: other, cold: .done).title, "Safe")
            XCTAssertNotEqual(words(hot: other, cold: other).title, "Safe")
        }
        XCTAssertNotEqual(CloudWords([]).title, "Safe")
        // Two lines of the same place are one place.
        let twice = CloudWords([
            BackupLine(place: .cloud("hot"), title: "", detail: "", state: .done),
            BackupLine(place: .cloud("hot"), title: "", detail: "", state: .done),
        ])
        XCTAssertNotEqual(twice.title, "Safe")
        XCTAssertEqual(twice.detail, "In one backup")
    }

    func testTheWordsOnTheWayToSafe() {
        XCTAssertEqual(words(hot: .pending, cold: .pending).title, "Not backed up yet")
        XCTAssertEqual(words(hot: .pending, cold: .pending).detail, "Only on this Mac")
        XCTAssertEqual(words(hot: .done, cold: .pending).title, "Not safe yet")
        XCTAssertEqual(words(hot: .done, cold: .pending).detail, "On this Mac and in one backup")
        XCTAssertEqual(words(hot: .done, cold: .failed).title, "Trying again")
        XCTAssertNil(words(mac: .absent, hot: .pending, cold: .pending).detail)
    }

    // MARK: Rows

    private func photo(_ change: (inout InfoDrawerModel) -> Void = { _ in }) -> InfoDrawerModel {
        var model = InfoDrawerModel(
            kind: .photo, captureDate: Date(timeIntervalSince1970: 1_797_779_047), offsetSeconds: 7200,
            fileName: "P1055415.RW2", byteSize: 36_700_000, camera: "LUMIX S5IIX", lens: "LUMIX S 35mm F1.8",
            focalLength: 35, aperture: 1.4, shutterSeconds: 0.004, iso: 800)
        change(&model)
        return model
    }

    func testTheRowsOfAPhoto() {
        let model = photo()
        XCTAssertEqual(model.dateRow, .init(.calendar, "20 December 2026", "17:04"))
        XCTAssertEqual(model.exposureRow, .init(.camera, "35 mm, f/1.4", "1/250 s, ISO 800"))
        XCTAssertEqual(model.lensRow, .init(.lens, "LUMIX S 35mm F1.8", "LUMIX S5IIX"))
        XCTAssertEqual(model.fileRow, .init(.file, "P1055415.RW2", "\(Formats.bytes(36_700_000)), RAW"))
        XCTAssertNil(model.cloudRow, "a file on a card has no backup to speak of")
    }

    func testAnAIEditSaysWhatWasAsked() {
        let edit = photo { $0.aiPrompt = "make the tent red"; $0.place = "Sinaia" }
        XCTAssertEqual(edit.sentence().text, "AI edit: make the tent red")
        XCTAssertEqual(edit.dateRow, .init(.calendar, "20 December 2026", "17:04"), "the location has its own row")
    }

    func testARowMovesUpOrGoesWhenItsWordsAreMissing() {
        XCTAssertEqual(
            photo { $0.focalLength = nil; $0.aperture = nil }.exposureRow, .init(.camera, "1/250 s, ISO 800", nil))
        XCTAssertNil(photo {
            $0.focalLength = nil; $0.aperture = nil; $0.shutterSeconds = nil; $0.iso = nil
        }.exposureRow)
        XCTAssertEqual(photo { $0.lens = nil }.lensRow, .init(.lens, "LUMIX S5IIX", nil))
        XCTAssertEqual(photo { $0.lens = "" }.lensRow, .init(.lens, "LUMIX S5IIX", nil))
        XCTAssertNil(photo { $0.lens = nil; $0.camera = nil }.lensRow)
        XCTAssertNil(photo { $0.captureDate = nil }.dateRow)
    }

    func testAVideoSaysItsSizeAndLength() {
        let video = photo { $0.kind = .video; $0.longEdge = 3840; $0.durationSeconds = 42; $0.fileName = "P1.MOV" }
        XCTAssertEqual(video.exposureRow, .init(.camera, "4K, \(Formats.duration(42))", "ISO 800"))
        XCTAssertEqual(video.fileRow?.detail, "\(Formats.bytes(36_700_000)), MOV")
    }

    func testShutterTimesAsOnTheCamera() {
        XCTAssertEqual(InfoDrawerModel.shutter(0.004), "1/250 s")
        XCTAssertEqual(InfoDrawerModel.shutter(1.0 / 3), "1/3 s")
        XCTAssertEqual(InfoDrawerModel.shutter(0.4), "0.4 s")
        XCTAssertEqual(InfoDrawerModel.shutter(2), "2 s")
        XCTAssertNil(InfoDrawerModel.shutter(0))
    }

    func testFormatsInUsualWords() {
        XCTAssertEqual(InfoDrawerModel.format("a.rw2"), "RAW")
        XCTAssertEqual(InfoDrawerModel.format("a.JPG"), "JPEG")
        XCTAssertEqual(InfoDrawerModel.format("a.mp4"), "MP4")
        XCTAssertNil(InfoDrawerModel.format("a"))
    }
}
