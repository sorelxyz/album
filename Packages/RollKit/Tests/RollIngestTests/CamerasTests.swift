import CoreGraphics
import Foundation
import ImageIO
import RollCore
@testable import RollIngest
import UniformTypeIdentifiers
import XCTest

/// Cards of any camera: the folder and file names of Canon, Nikon, Sony, Fujifilm and others, Sony's video folder, and
/// cards of cameras that write no serial number.
final class CamerasTests: XCTestCase {
    /// A JPEG with the EXIF a camera writes; `serial` nil: a camera that writes no serial number.
    private func jpeg(model: String?, serial: String?, date: String = "2026:12:20 07:12:00", shade: CGFloat = 0.5) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var tiff: [CFString: Any] = [:]
        tiff[kCGImagePropertyTIFFModel] = model
        var exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: date, kCGImagePropertyExifSubsecTimeOriginal: "12"]
        exif[kCGImagePropertyExifBodySerialNumber] = serial
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyTIFFDictionary: tiff, kCGImagePropertyExifDictionary: exif,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A card with these files (paths from its root).
    private func card(_ files: [String: Data]) throws -> MountedVolume {
        let root = try makeTemporaryDirectory(self)
        for (path, data) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        return MountedVolume(url: root, name: "CARD", volumeUUID: nil, isRemovable: true)
    }

    // MARK: - Names

    func testEveryCamerasFoldersAndFilesAreFound() throws {
        let names = [
            "DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/_MG_0002.CR2", "DCIM/100EOSR5/0C6A0003.CR3",
            "DCIM/100NIKON/DSC_0001.NEF", "DCIM/101NCZ_6/_DSC0002.NEF", "DCIM/100D7000/DSCN0003.NRW",
            "DCIM/100MSDCF/DSC00001.ARW", "DCIM/10051224/DSC00002.HIF",
            "DCIM/100_FUJI/DSCF0001.RAF", "DCIM/100_FUJI/_DSF0002.RAF",
            "DCIM/100OLYMP/PC200001.ORF", "DCIM/100PENTX/IMGP0001.PEF", "DCIM/100PHOTO/SAM_0001.SRW",
            "DCIM/100LEICA/L1000001.DNG", "DCIM/100HASBL/B0001234.3FR", "DCIM/100GOPRO/GX010001.MP4",
            "DCIM/DJI_001/DJI_20261220071200_0001_D.JPG", "DCIM/DJI_202612200712_002/DJI_20261220071200_0002_D.DNG",
            "DCIM/100APPLE/IMG_E0001.HEIC", "DCIM/100_PANA/P1000001.RW2",
        ]
        let photo = try jpeg(model: "Some camera", serial: "1")
        let volume = try card(Dictionary(uniqueKeysWithValues: names.map { ($0, photo) }))
        let found = try XCTUnwrap(CardIdentifier.identify(volume, allowedModels: []))
        XCTAssertEqual(try CardScanner.scan(found).map(\.relativePath).sorted(), names.sorted())
        XCTAssertEqual(try CardScanner.otherFiles(found), [])
    }

    func testAnyCameraIsACardAndASavedListStillFilters() throws {
        for model in ["Canon EOS R6", "NIKON Z 6_2", "ILCE-7M4", "X-T5"] {
            let volume = try card(["DCIM/100ABCDE/IMG_0001.JPG": jpeg(model: model, serial: "77")])
            let found = CardIdentifier.identify(volume, allowedModels: [])
            XCTAssertEqual(found?.cameraModel, model)
            XCTAssertEqual(found?.cameraSerial, "77")
            XCTAssertNil(CardIdentifier.identify(volume, allowedModels: ["DC-S5M2X"]))
            XCTAssertNotNil(CardIdentifier.identify(volume, allowedModels: [model]))
        }
    }

    func testSonyVideosAreFoundInTheirOwnFolder() throws {
        let clip = Data("video".utf8)
        let files: [String: Data] = [
            "DCIM/100MSDCF/DSC00001.ARW": try jpeg(model: "ILCE-7M4", serial: nil),
            "PRIVATE/M4ROOT/CLIP/C0001.MP4": clip,
            "PRIVATE/M4ROOT/CLIP/C0001M01.XML": clip,
            "PRIVATE/M4ROOT/THMBNL/C0001T01.JPG": clip,
            "PRIVATE/M4ROOT/MEDIAPRO.XML": clip, "PRIVATE/M4ROOT/STATUS.BIN": clip,
            "PRIVATE/SONY/SONYCARD.IND": clip, "AVF_INFO/AVIN0001.BNP": clip,
        ]
        let found = try XCTUnwrap(CardIdentifier.identify(try card(files), allowedModels: []))
        XCTAssertEqual(found.cameraModel, "ILCE-7M4")
        let scanned = try CardScanner.scan(found)
        XCTAssertEqual(
            scanned.map(\.relativePath).sorted(), ["DCIM/100MSDCF/DSC00001.ARW", "PRIVATE/M4ROOT/CLIP/C0001.MP4"])
        XCTAssertEqual(scanned.first { $0.kind == .video }?.url.lastPathComponent, "C0001.MP4")
        // The clip's own notes are not imported, and the card says so. The camera's index files are not counted.
        XCTAssertEqual(try CardScanner.otherFiles(found), ["PRIVATE/M4ROOT/CLIP/C0001M01.XML"])
    }

    func testACardWithOnlyVideosIsACard() throws {
        let clip = Data("video".utf8)
        // Without a DCIM folder too: the camera makes it with the first photo.
        let sony = try XCTUnwrap(CardIdentifier.identify(
            try card(["PRIVATE/M4ROOT/CLIP/C0001.MP4": clip]), allowedModels: []))
        XCTAssertEqual(sony.cameraModel, "Sony")
        XCTAssertNil(sony.cameraSerial)
        XCTAssertEqual(try CardScanner.scan(sony).map(\.relativePath), ["PRIVATE/M4ROOT/CLIP/C0001.MP4"])
        XCTAssertEqual(
            CardIdentifier.identify(try card(["DCIM/100_PANA/P1000001.MP4": clip]), allowedModels: [])?.cameraModel, "LUMIX")
        XCTAssertEqual(
            CardIdentifier.identify(try card(["DCIM/100CANON/MVI_0001.MP4": clip]), allowedModels: [])?.cameraModel, "")
        // A saved list keeps its meaning: only LUMIX folders are taken without a photo.
        let canon = try card(["DCIM/100CANON/MVI_0001.MP4": clip])
        XCTAssertNil(CardIdentifier.identify(canon, allowedModels: ["DC-S5M2X"]))
        XCTAssertNil(CardIdentifier.identify(
            try card(["PRIVATE/M4ROOT/CLIP/C0001.MP4": clip]), allowedModels: ["DC-S5M2X"]))
    }

    func testAVolumeWithoutACamerasFoldersIsNoCard() throws {
        let photo = try jpeg(model: "ILCE-7M4", serial: "1")
        for path in ["Pictures/IMG_0001.JPG", "DCIM/IMG_0001.JPG", "DCIM/Holiday/IMG_0001.JPG", "DCIM/100CANON/.hidden.JPG",
                     "DCIM/100CANON/._IMG_0001.JPG", "DCIM/100CANON/notes.txt", "PRIVATE/M4ROOT/SUB/C0001S03.MP4"] {
            XCTAssertNil(CardIdentifier.identify(try card([path: photo]), allowedModels: []), path)
        }
        // A file that only has a photo's name is none.
        XCTAssertNil(CardIdentifier.identify(try card(["DCIM/100CANON/IMG_0001.CR3": Data("x".utf8)]), allowedModels: []))
    }

    func testAPulledCardFailsTheScan() throws {
        let volume = try card(["PRIVATE/M4ROOT/CLIP/C0001.MP4": Data("video".utf8)])
        let found = try XCTUnwrap(CardIdentifier.identify(volume, allowedModels: []))
        try FileManager.default.removeItem(at: volume.url)
        XCTAssertThrowsError(try CardScanner.scan(found))
        XCTAssertThrowsError(try CardScanner.otherFiles(found))
    }

    // MARK: - Cameras without a serial number

    /// Two cameras without a serial number can give two photos the same quick key, so the key alone says nothing.
    func testAFileOfACameraWithoutASerialNumberSaysSo() throws {
        let one = try jpeg(model: "ILCE-7M4", serial: nil, shade: 0.2)
        var other = try jpeg(model: "ILCE-7M4", serial: nil, shade: 0.8)
        other.append(Data(count: max(0, one.count - other.count)))
        var padded = one
        padded.append(Data(count: max(0, other.count - one.count)))
        func scanned(_ data: Data) throws -> CardMediaFile {
            let found = try XCTUnwrap(CardIdentifier.identify(
                try card(["DCIM/100MSDCF/DSC00001.JPG": data]), allowedModels: []))
            return try XCTUnwrap(try CardScanner.scan(found).first)
        }
        let (a, b) = (try scanned(padded), try scanned(other))
        XCTAssertNotEqual(padded, other)
        XCTAssertEqual(a.quickKey, b.quickKey, "the case this rule is for")
        XCTAssertFalse(a.hasSerial)
        XCTAssertFalse(b.hasSerial)
        XCTAssertTrue(try scanned(jpeg(model: "ILCE-7M4", serial: "0042")).hasSerial)
        // Some cameras write zeros.
        XCTAssertFalse(try scanned(jpeg(model: "ILCE-7M4", serial: "0000000")).hasSerial)
    }

    /// A photo without a serial number on the card of a camera that has one: the key borrows that number.
    func testABorrowedSerialNumberIsNoIdentity() throws {
        let volume = try card([
            "DCIM/100CANON/IMG_0001.JPG": jpeg(model: "Canon EOS R6", serial: "77"),
            "DCIM/101MSDCF/DSC00001.JPG": jpeg(model: "ILCE-7M4", serial: nil),
        ])
        let files = try CardScanner.scan(try XCTUnwrap(CardIdentifier.identify(volume, allowedModels: [])))
        XCTAssertEqual(files.first { $0.relativePath.hasPrefix("DCIM/100CANON") }?.hasSerial, true)
        XCTAssertEqual(files.first { $0.relativePath.hasPrefix("DCIM/101MSDCF") }?.hasSerial, false)
    }

    // MARK: - Types

    func testOneListOfTypesForCardsAndDrops() {
        for ext in ["CR2", "CR3", "NEF", "ARW", "RAF", "ORF", "RW2", "DNG", "PEF", "SRW"] {
            XCTAssertTrue(MediaTypes.rawExtensions.contains(ext), ext)
        }
        XCTAssertTrue(MediaTypes.rawExtensions.isSubset(of: MediaTypes.photoExtensions))
        XCTAssertTrue(MediaTypes.photoExtensions.isDisjoint(with: MediaTypes.videoExtensions))
        XCTAssertEqual(MediaTypes.kind(ofFileName: "img_0001.cr3"), .photo)
        XCTAssertEqual(MediaTypes.kind(ofFileName: "IMG_0001.HIF"), .photo)
        XCTAssertEqual(MediaTypes.kind(ofFileName: "C0001.mp4"), .video)
        XCTAssertNil(MediaTypes.kind(ofFileName: "IMG_0001.XMP"))
        XCTAssertNil(MediaTypes.kind(ofFileName: "CR3"))
        XCTAssertEqual(DroppedFiles.kind(ofFileName: "IMG_0001.CR3"), .photo)
    }

    /// The list has every raw type that this macOS reads, and no other one.
    func testTheRawTypesAreTheOnesThatMacOSReads() throws {
        let known = try XCTUnwrap(CGImageSourceCopyTypeIdentifiers() as? [String])
        let extensions = Set(known.compactMap(UTType.init).filter { $0.conforms(to: .rawImage) }
            .flatMap { $0.tags[.filenameExtension] ?? [] }.map { $0.uppercased() })
        // macOS 27 does not name `ORI` any more (the first frame of a high-resolution shot of Olympus). Album keeps such a file.
        XCTAssertEqual(MediaTypes.rawExtensions.subtracting(extensions).subtracting(["ORI"]), [], "macOS does not read these")
        // `TIF` names a few old Canon raw files, but mostly pictures of other programs. `DXO` is made by a program and
        // not by a camera.
        XCTAssertEqual(extensions.subtracting(MediaTypes.rawExtensions).subtracting(["TIF", "DXO"]), [], "new raw types")
    }

    /// A TIFF is taken, and nobody calls it RAW because of its name.
    func testATIFFIsAPhotoAndNotRawByItsName() {
        for name in ["scan.tif", "IMG_0001.TIFF"] { XCTAssertEqual(MediaTypes.kind(ofFileName: name), .photo) }
        XCTAssertTrue(MediaTypes.rawExtensions.isDisjoint(with: ["TIF", "TIFF", "DXO"]))
        XCTAssertNil(MediaTypes.kind(ofFileName: "P1000001.DXO"))
    }
}
