import CoreGraphics
import Foundation
@testable import RollCore
import XCTest

final class CropTests: XCTestCase {
    private let frame = CGSize(width: 6000, height: 4000)

    private func assertRect(
        _ rect: CGRect, _ expected: CGRect, accuracy: Double = 0.5, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(rect.minX, expected.minX, accuracy: accuracy, "x", file: file, line: line)
        XCTAssertEqual(rect.minY, expected.minY, accuracy: accuracy, "y", file: file, line: line)
        XCTAssertEqual(rect.width, expected.width, accuracy: accuracy, "width", file: file, line: line)
        XCTAssertEqual(rect.height, expected.height, accuracy: accuracy, "height", file: file, line: line)
    }

    // MARK: Recipe

    func testDefaultCropIsIdentityAndPartOfTheSections() {
        let recipe = EditRecipe()
        XCTAssertTrue(EditSection.allCases.contains(.crop))
        XCTAssertEqual(EditSection.allCases.first, .crop, "Crop is the first section of the panel")
        XCTAssertTrue(recipe.isDefault(.crop))
        XCTAssertTrue(recipe.isEnabled(.crop))
        XCTAssertEqual(recipe.crop.quarterTurns, 0)
        XCTAssertEqual(recipe.crop.angle, 0)
        XCTAssertEqual(recipe.crop.aspect, .original)
        XCTAssertNil(recipe.crop.orientation)
        XCTAssertEqual(recipe.crop.rect, .full)
        XCTAssertEqual(recipe.outputSize(sourceSize: frame), frame)

        var turned = EditRecipe()
        turned.crop.quarterTurns = 1
        XCTAssertFalse(turned.isIdentity)
        XCTAssertEqual(turned.outputSize(sourceSize: frame), CGSize(width: 4000, height: 6000))
        // A hidden crop renders the original geometry.
        XCTAssertTrue(turned.applying(sectionsVisible: []).isIdentity)
        XCTAssertEqual(turned.applying(sectionsVisible: []).outputSize(sourceSize: frame), frame)
        XCTAssertFalse(turned.applying(sectionsVisible: [.light]).crop.enabled)
        XCTAssertTrue(turned.applying(sectionsVisible: [.crop]).crop.enabled)

        turned.reset(.crop)
        XCTAssertEqual(turned, EditRecipe())
    }

    func testCropRoundTripsAndOldRecipesDecodeUnchanged() throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 0.5
        recipe.crop.quarterTurns = 3
        recipe.crop.angle = -7.5
        recipe.crop.aspect = .ratio(width: 4, height: 5)
        recipe.crop.orientation = .portrait
        recipe.crop.rect = CropRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
        let data = try JSONEncoder().encode(recipe)
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: data), recipe)

        for aspect in [CropAspect.original, .free] + CropAspect.presets {
            var other = EditRecipe()
            other.crop.aspect = aspect
            let decoded = try JSONDecoder().decode(EditRecipe.self, from: try JSONEncoder().encode(other))
            XCTAssertEqual(decoded.crop.aspect, aspect)
        }

        // A recipe saved before crop existed.
        let old = #"""
            {"version": 1, "light": {"enabled": true, "exposure": 1.5, "contrast": 0, "highlights": 0, "shadows": 0,
             "whites": 0, "blacks": 0}, "color": {"enabled": true, "vibrance": 10, "saturation": 0},
             "detail": {"enabled": true, "sharpness": 20, "noiseReduction": 0},
             "optics": {"enabled": true, "lensCorrection": false}}
            """#
        let decoded = try JSONDecoder().decode(EditRecipe.self, from: Data(old.utf8))
        var expected = EditRecipe()
        expected.light.exposure = 1.5
        expected.color.vibrance = 10
        expected.detail.sharpness = 20
        expected.optics.lensCorrection = false
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.crop, EditRecipe.Crop())
        // No tone slider is set, so nothing in it renders differently today.
        XCTAssertEqual(decoded.version, EditRecipe.currentVersion)
    }

    func testCropDecodingIsTolerant() throws {
        func crop(_ json: String) throws -> EditRecipe.Crop {
            try JSONDecoder().decode(EditRecipe.self, from: Data(#"{"crop": \#(json)}"#.utf8)).crop
        }
        XCTAssertEqual(try crop("{}"), EditRecipe.Crop())
        XCTAssertEqual(try crop(#""not a crop""#), EditRecipe.Crop())

        let wild = try crop(#"{"enabled": false, "quarterTurns": 7, "angle": 90, "futureField": 1}"#)
        XCTAssertFalse(wild.enabled)
        XCTAssertEqual(wild.quarterTurns, 3, "turns wrap around")
        XCTAssertEqual(wild.angle, 45, "the angle is clamped")
        XCTAssertEqual(try crop(#"{"quarterTurns": -1, "angle": -400}"#).quarterTurns, 3)
        XCTAssertEqual(try crop(#"{"angle": -400}"#).angle, -45)

        // Invalid rectangles give the full frame.
        XCTAssertEqual(try crop(#"{"rect": {"x": 0.5, "y": 0, "width": 0, "height": 1}}"#).rect, .full)
        XCTAssertEqual(try crop(#"{"rect": {"x": 2, "y": 2, "width": 0.5, "height": 0.5}}"#).rect, .full)
        XCTAssertEqual(try crop(#"{"rect": {"x": 0.1}}"#).rect, .full)
        XCTAssertEqual(try crop(#"{"rect": [1, 2]}"#).rect, .full)
        // A rectangle a little outside the frame is cut to it.
        XCTAssertEqual(
            try crop(#"{"rect": {"x": -0.25, "y": 0.5, "width": 0.75, "height": 0.75}}"#).rect,
            CropRect(x: 0, y: 0.5, width: 0.5, height: 0.5))

        // Unknown or broken aspects fall back to Original.
        XCTAssertEqual(try crop(#"{"aspect": {"kind": "golden"}}"#).aspect, .original)
        XCTAssertEqual(try crop(#"{"aspect": {"kind": "ratio", "width": -4, "height": 5}}"#).aspect, .original)
        XCTAssertEqual(try crop(#"{"aspect": {"kind": "ratio", "width": 1, "height": 500}}"#).aspect, .original)
        XCTAssertEqual(try crop(#"{"aspect": {"kind": "free"}, "orientation": "sideways"}"#).aspect, .free)
        XCTAssertNil(try crop(#"{"orientation": "sideways"}"#).orientation)
    }

    // MARK: Geometry

    func testConstrainKeepsTheCropInsideTheStraightenedPhoto() {
        let straight = CropGeometry(frame: frame, angle: 0)
        let full = CGRect(origin: .zero, size: frame)
        XCTAssertTrue(straight.contains(full))
        XCTAssertEqual(straight.constrained(full), full)

        let tilted = CropGeometry(frame: frame, angle: 10)
        XCTAssertFalse(tilted.contains(full))
        let fitted = tilted.constrained(full)
        XCTAssertTrue(tilted.contains(fitted))
        // Same centre and aspect, smaller.
        XCTAssertEqual(fitted.midX, 3000, accuracy: 0.01)
        XCTAssertEqual(fitted.midY, 2000, accuracy: 0.01)
        XCTAssertEqual(fitted.width / fitted.height, 1.5, accuracy: 0.0001)
        XCTAssertLessThan(fitted.width, 6000)
        // The largest such rectangle: a little larger leaves the photo.
        XCTAssertFalse(tilted.contains(fitted.insetBy(dx: -3, dy: -2)))
        // Every corner of the fitted rectangle is inside the rotated photo.
        for corner in [CGPoint(x: fitted.minX, y: fitted.minY), CGPoint(x: fitted.maxX, y: fitted.minY),
                       CGPoint(x: fitted.minX, y: fitted.maxY), CGPoint(x: fitted.maxX, y: fitted.maxY)] {
            XCTAssertTrue(tilted.photoContains(corner), "\(corner)")
        }
        // The same for the other direction.
        let other = CropGeometry(frame: frame, angle: -10).constrained(full)
        assertRect(other, fitted, accuracy: 0.01)

        // An off-centre crop shrinks around its own centre.
        let corner = CGRect(x: 0, y: 0, width: 1500, height: 1000)
        let shrunk = tilted.constrained(corner)
        XCTAssertTrue(tilted.contains(shrunk))
        XCTAssertEqual(shrunk.width / shrunk.height, 1.5, accuracy: 0.0001)
        XCTAssertLessThan(shrunk.width, 1500)
    }

    func testLargestRectWithAnAspect() {
        let geometry = CropGeometry(frame: frame, angle: 0)
        assertRect(geometry.largest(ratio: 1, centre: CGPoint(x: 3000, y: 2000)), CGRect(x: 1000, y: 0, width: 4000, height: 4000))
        assertRect(geometry.largest(ratio: nil, centre: CGPoint(x: 3000, y: 2000)), CGRect(origin: .zero, size: frame))
        let portrait = geometry.largest(ratio: 4.0 / 5.0, centre: CGPoint(x: 3000, y: 2000))
        assertRect(portrait, CGRect(x: 1400, y: 0, width: 3200, height: 4000))
        let tilted = CropGeometry(frame: frame, angle: 20)
        let square = tilted.largest(ratio: 1, centre: CGPoint(x: 3000, y: 2000))
        XCTAssertTrue(tilted.contains(square))
        XCTAssertEqual(square.width, square.height, accuracy: 0.01)
    }

    func testOneToOneCropOfALandscapeFrame() {
        var crop = EditRecipe.Crop()
        crop.setAspect(.ratio(width: 1, height: 1), sourceSize: frame)
        XCTAssertEqual(crop.aspect, .ratio(width: 1, height: 1))
        assertRect(crop.pixelRect(sourceSize: frame), CGRect(x: 1000, y: 0, width: 4000, height: 4000))
        XCTAssertEqual(crop.outputSize(sourceSize: frame), CGSize(width: 4000, height: 4000))
    }

    func testAspectFollowsThePhotoOrientationUnlessSet() {
        var crop = EditRecipe.Crop()
        crop.setAspect(.ratio(width: 2, height: 3), sourceSize: frame)
        // A landscape photo: 2 × 3 is 3:2 wide.
        XCTAssertEqual(crop.pixelRatio(sourceSize: frame)!, 1.5, accuracy: 0.0001)
        crop.toggleOrientation(sourceSize: frame)
        XCTAssertEqual(crop.orientation, .portrait)
        XCTAssertEqual(crop.pixelRatio(sourceSize: frame)!, 2.0 / 3.0, accuracy: 0.0001)
        let rect = crop.pixelRect(sourceSize: frame)
        XCTAssertEqual(rect.width / rect.height, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(rect.height, 4000, accuracy: 0.5)

        // Original keeps the photo's own ratio; the orientation toggle turns it.
        var original = EditRecipe.Crop()
        XCTAssertEqual(original.pixelRatio(sourceSize: frame)!, 1.5, accuracy: 0.0001)
        original.toggleOrientation(sourceSize: frame)
        XCTAssertEqual(original.pixelRatio(sourceSize: frame)!, 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertNil(EditRecipe.Crop(aspect: .free).pixelRatio(sourceSize: frame))
    }

    func testQuarterTurnsTurnTheCropWithThePhoto() {
        var crop = EditRecipe.Crop()
        crop.setAspect(.ratio(width: 1, height: 1), sourceSize: frame)
        crop.rect = CropRect(x: 0, y: 0, width: 4000.0 / 6000.0, height: 1)
        crop.rotate(clockwise: true, sourceSize: frame)
        XCTAssertEqual(crop.quarterTurns, 1)
        XCTAssertEqual(crop.turnedSize(sourceSize: frame), CGSize(width: 4000, height: 6000))
        // The left part of the photo is now its top part.
        assertRect(crop.pixelRect(sourceSize: frame), CGRect(x: 0, y: 0, width: 4000, height: 4000))
        crop.rotate(clockwise: false, sourceSize: frame)
        XCTAssertEqual(crop.quarterTurns, 0)
        assertRect(crop.pixelRect(sourceSize: frame), CGRect(x: 0, y: 0, width: 4000, height: 4000))
        crop.rotate(clockwise: false, sourceSize: frame)
        XCTAssertEqual(crop.quarterTurns, 3)
        // The left part of the photo is now its bottom part.
        assertRect(crop.pixelRect(sourceSize: frame), CGRect(x: 0, y: 2000, width: 4000, height: 4000))

        // A set orientation turns with the photo.
        var set = EditRecipe.Crop()
        set.setAspect(.ratio(width: 16, height: 9), sourceSize: frame)
        set.toggleOrientation(sourceSize: frame)
        XCTAssertEqual(set.orientation, .portrait)
        set.rotate(clockwise: true, sourceSize: frame)
        XCTAssertEqual(set.orientation, .landscape)
        let rect = set.pixelRect(sourceSize: frame)
        XCTAssertEqual(rect.width / rect.height, 16.0 / 9.0, accuracy: 0.01)
    }

    func testFlipMirrorsWhatIsOnTheScreen() throws {
        var crop = EditRecipe.Crop(quarterTurns: 1, angle: 5, rect: CropRect(x: 0.2, y: 0.3, width: 0.4, height: 0.5))
        let before = crop
        crop.flip()
        XCTAssertTrue(crop.flipped)
        XCTAssertFalse(crop.isDefault)
        XCTAssertEqual(crop.quarterTurns, 3, "the mirror comes before the turns")
        XCTAssertEqual(crop.angle, -5)
        XCTAssertEqual(crop.rect.x, 0.4, accuracy: 1e-9)
        XCTAssertEqual(crop.rect.y, 0.3, accuracy: 1e-9)
        XCTAssertEqual(crop.outputSize(sourceSize: frame), before.outputSize(sourceSize: frame))

        var recipe = EditRecipe()
        recipe.crop = crop
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe)), recipe)
        // A recipe from before the flip is not mirrored.
        let old = Data(#"{"quarterTurns": 1}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(EditRecipe.Crop.self, from: old).flipped)

        crop.flip()
        XCTAssertFalse(crop.flipped)
        XCTAssertEqual(crop.quarterTurns, before.quarterTurns)
        XCTAssertEqual(crop.angle, before.angle)
        XCTAssertEqual(crop.rect.x, before.rect.x, accuracy: 1e-9)
    }

    func testStraightenShrinksFromTheBaseAndGrowsBack() {
        var crop = EditRecipe.Crop()
        crop.straighten(to: 10, base: crop.rect, sourceSize: frame)
        XCTAssertEqual(crop.angle, 10)
        let tilted = crop.pixelRect(sourceSize: frame)
        XCTAssertTrue(CropGeometry(frame: frame, angle: 10).contains(tilted))
        XCTAssertLessThan(tilted.width, 6000)
        XCTAssertNotEqual(crop.rect, .full, "the stored rectangle is the fitted one")
        crop.straighten(to: 0, base: .full, sourceSize: frame)
        XCTAssertEqual(crop.rect, .full)
        XCTAssertEqual(crop, EditRecipe.Crop())

        crop.straighten(to: 80, base: .full, sourceSize: frame)
        XCTAssertEqual(crop.angle, 45)

        // A stored full rectangle with an angle (a hand-written recipe) still renders inside the photo.
        var raw = EditRecipe.Crop()
        raw.angle = 10
        XCTAssertTrue(CropGeometry(frame: frame, angle: 10).contains(raw.pixelRect(sourceSize: frame)))
    }

    func testSetPixelRectIsConstrained() {
        var crop = EditRecipe.Crop()
        crop.setPixelRect(CGRect(x: -100, y: 100, width: 3000, height: 2000), sourceSize: frame)
        let rect = crop.pixelRect(sourceSize: frame)
        XCTAssertTrue(CropGeometry(frame: frame, angle: 0).contains(rect))
        XCTAssertGreaterThanOrEqual(rect.minX, 0)
    }
}

final class CropCatalogTests: XCTestCase {
    func testEditedAspectRatiosFollowTheCrop() throws {
        let catalog = try Catalog.inMemory()
        func insert(_ hash: String) throws -> Int64 {
            try XCTUnwrap(catalog.insertAsset(
                Asset(contentHash: hash, originalName: "\(hash).RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
                      byteSize: 1, pixelWidth: 6000, pixelHeight: 4000, remoteID: hash, importedAt: Date(timeIntervalSince1970: 0)),
                subjects: [], collections: []).id)
        }
        let square = try insert("square")
        let turned = try insert("turned")
        let exposure = try insert("exposure")
        let hidden = try insert("hidden")
        let size = CGSize(width: 6000, height: 4000)

        var recipe = EditRecipe()
        recipe.crop.setAspect(.ratio(width: 1, height: 1), sourceSize: size)
        try catalog.saveEdit(assetID: square, recipe: recipe, now: Date())
        var turn = EditRecipe()
        turn.crop.rotate(clockwise: true, sourceSize: size)
        try catalog.saveEdit(assetID: turned, recipe: turn, now: Date())
        var light = EditRecipe()
        light.light.exposure = 1
        try catalog.saveEdit(assetID: exposure, recipe: light, now: Date())
        var off = recipe
        off.crop.enabled = false
        try catalog.saveEdit(assetID: hidden, recipe: off, now: Date())

        let aspects = try catalog.editedAspectRatios()
        XCTAssertEqual(Set(aspects.keys), [square, turned])
        XCTAssertEqual(try XCTUnwrap(aspects[square]), 1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(aspects[turned]), 4000.0 / 6000.0, accuracy: 0.001)

        // Only those that the caller asks for.
        XCTAssertEqual(try catalog.editedAspectRatios(of: [turned, exposure]), [turned: aspects[turned]])
        XCTAssertEqual(try catalog.editedAspectRatios(of: []), [:])
    }
}

/// Fix round 1: an aspect lock alone is no edit; Free's shape; straighten reset in a later session.
final class CropFixTests: XCTestCase {
    private let frame = CGSize(width: 6000, height: 4000)

    func testAnAspectLockWithTheWholePhotoIsNoEdit() throws {
        var free = EditRecipe()
        free.crop.setAspect(.free, sourceSize: frame)
        XCTAssertEqual(free.crop.rect, .full)
        XCTAssertTrue(free.isDefault(.crop))
        XCTAssertTrue(free.isIdentity)

        var twice = EditRecipe()
        twice.crop.toggleOrientation(sourceSize: frame)
        XCTAssertFalse(twice.isIdentity, "a portrait crop of a landscape photo is an edit")
        twice.crop.toggleOrientation(sourceSize: frame)
        XCTAssertEqual(twice.crop.orientation, .landscape)
        XCTAssertEqual(twice.crop.rect, .full)
        XCTAssertTrue(twice.isIdentity)

        // With a real edit, the aspect choice is kept.
        var mixed = free
        mixed.light.exposure = 1
        let decoded = try JSONDecoder().decode(EditRecipe.self, from: try JSONEncoder().encode(mixed))
        XCTAssertEqual(decoded.crop.aspect, .free)

        let catalog = try Catalog.inMemory()
        let id = try XCTUnwrap(catalog.insertAsset(
            Asset(contentHash: "f", originalName: "f.RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
                  byteSize: 1, pixelWidth: 6000, pixelHeight: 4000, remoteID: "f", importedAt: Date(timeIntervalSince1970: 0)),
            subjects: [], collections: []).id)
        try catalog.saveEdit(assetID: id, recipe: mixed, now: Date())
        XCTAssertEqual(try catalog.editedAspectRatios(), [:])
    }

    func testFreeShapeOrientation() {
        var crop = EditRecipe.Crop(aspect: .free)
        XCTAssertEqual(crop.shapeOrientation(sourceSize: frame), .landscape)
        crop.setPixelRect(CGRect(x: 1000, y: 0, width: 2000, height: 4000), sourceSize: frame)
        XCTAssertEqual(crop.shapeOrientation(sourceSize: frame), .portrait)
        crop.toggleOrientation(sourceSize: frame)
        XCTAssertEqual(crop.shapeOrientation(sourceSize: frame), .landscape)
        // A locked aspect: its own orientation.
        var locked = EditRecipe.Crop()
        locked.setAspect(.ratio(width: 4, height: 5), sourceSize: frame)
        XCTAssertEqual(locked.shapeOrientation(sourceSize: frame), .landscape)
        locked.toggleOrientation(sourceSize: frame)
        XCTAssertEqual(locked.shapeOrientation(sourceSize: frame), .portrait)
    }

    func testStraightenBaseOfALaterSession() {
        // Straightened in an earlier session: the stored crop is the largest one at 10°.
        var crop = EditRecipe.Crop()
        crop.setAspect(.ratio(width: 1, height: 1), sourceSize: frame)
        crop.straighten(to: 10, base: crop.rect, sourceSize: frame)
        let base = crop.straightenBase(sourceSize: frame)
        crop.straighten(to: 0, base: base, sourceSize: frame)
        let square = crop.pixelRect(sourceSize: frame)
        XCTAssertEqual(square.width, 4000, accuracy: 0.5)
        XCTAssertEqual(square.height, 4000, accuracy: 0.5)

        // The whole photo, tilted then reset: the whole photo again.
        var whole = EditRecipe.Crop()
        whole.straighten(to: -7, base: .full, sourceSize: frame)
        whole.straighten(to: 0, base: whole.straightenBase(sourceSize: frame), sourceSize: frame)
        XCTAssertEqual(whole, EditRecipe.Crop())

        // A smaller crop the user made (room left around it) stays as it is.
        var small = EditRecipe.Crop(angle: 10)
        small.setPixelRect(CGRect(x: 2500, y: 1500, width: 1000, height: 1000), sourceSize: frame)
        XCTAssertEqual(small.straightenBase(sourceSize: frame), small.rect)
        // At 0° the base is the crop.
        var flat = EditRecipe.Crop()
        flat.setPixelRect(CGRect(x: 0, y: 0, width: 3000, height: 2000), sourceSize: frame)
        XCTAssertEqual(flat.straightenBase(sourceSize: frame), flat.rect)
    }
}
