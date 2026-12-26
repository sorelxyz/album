import Foundation
import XCTest
@testable import RollCore

/// A preset under the sliders of an edit: `EditRecipe.resolved`, "Save as preset" and the presets of Album itself.
final class PresetTests: XCTestCase {
    /// A preset with something in every value.
    private var full: PresetValues {
        var values = PresetValues()
        (values.light.exposure, values.light.contrast, values.light.highlights) = (1, 20, -30)
        (values.light.shadows, values.light.whites, values.light.blacks) = (40, -10, 6)
        (values.warmth, values.tint, values.vibrance, values.saturation) = (30, 10, 24, -16)
        (values.sharpness, values.noiseReduction) = (50, 20)
        values.mixer[.blue] = .init(hue: -10, saturation: 30, luminance: -50)
        values.look.curve = [.init(x: 0, y: 0.2), .init(x: 0.5, y: 0.5), .init(x: 1, y: 0.8)]
        values.look.redCurve = [.init(x: 0, y: 0), .init(x: 0.5, y: 0.7), .init(x: 1, y: 1)]
        values.look.toning.shadows = .init(hue: 215, saturation: 26, luminance: -8)
        values.look.toning.highlights = .init(hue: 40, saturation: 10)
        values.look.toning.balance = 20
        values.look.blackAndWhite = .init(bands: [10, -20])
        (values.look.dehaze, values.look.clarity, values.look.vignette, values.look.grain) = (20, -14, -30, 40)
        return values
    }

    private func applied(_ values: PresetValues, amount: Double = 100) -> AppliedPreset {
        AppliedPreset(Preset(name: "A", values: values), amount: amount)
    }

    private func resolved(_ recipe: EditRecipe) -> EditRecipe.Resolved {
        recipe.resolved(asShotTemperature: 5000, asShotTint: 4)
    }

    // MARK: The amount

    func testAmountMovesEveryValue() throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 0.5
        recipe.light.blacks = 1
        recipe.color.saturation = 6
        recipe.color.tint = -3
        recipe.detail.sharpness = 10
        recipe.mixer[.blue].hue = 25
        recipe.mixer[.red].hue = 7
        recipe.preset = applied(full, amount: 50)
        let (result, look) = (resolved(recipe).recipe, resolved(recipe).look)

        XCTAssertEqual(result.light.exposure, 1)
        XCTAssertEqual(result.light.contrast, 10)
        XCTAssertEqual(result.light.highlights, -15)
        XCTAssertEqual(result.light.shadows, 20)
        XCTAssertEqual(result.light.whites, -5)
        XCTAssertEqual(result.light.blacks, 4)
        XCTAssertEqual(result.color.vibrance, 12)
        XCTAssertEqual(result.color.saturation, -2)
        XCTAssertEqual(try XCTUnwrap(result.color.temperature), EditRecipe.warmer(5000, by: 15), accuracy: 1e-6)
        XCTAssertEqual(result.color.tint, 2)
        XCTAssertEqual(result.detail.sharpness, 35)
        XCTAssertEqual(result.detail.noiseReduction, 10)
        XCTAssertEqual(result.mixer[.blue], .init(hue: 20, saturation: 15, luminance: -25))
        XCTAssertEqual(result.mixer[.red], .init(hue: 7))
        XCTAssertNil(result.preset)

        XCTAssertEqual(look.curve.map(\.x), [0, 0.5, 1])
        for (point, y) in zip(look.curve, [0.1, 0.5, 0.9]) { XCTAssertEqual(point.y, y, accuracy: 1e-9) }
        XCTAssertEqual(look.redCurve[1].y, 0.6, accuracy: 1e-9)
        XCTAssertEqual(look.greenCurve, [])
        XCTAssertEqual(look.toning.shadows, .init(hue: 215, saturation: 13, luminance: -4))
        XCTAssertEqual(look.toning.highlights, .init(hue: 40, saturation: 5))
        XCTAssertEqual(look.toning.balance, 20)
        XCTAssertEqual(look.blackAndWhite, .init(bands: [10, -20], strength: 0.5))
        XCTAssertEqual([look.dehaze, look.clarity, look.vignette, look.grain], [10, -7, -15, 20])
    }

    func testAllOfItAndNothingOfIt() {
        var recipe = EditRecipe()
        recipe.light.contrast = 12
        let own = recipe
        recipe.preset = applied(full)
        XCTAssertEqual(resolved(recipe).look, full.look)
        XCTAssertEqual(resolved(recipe).recipe.light.contrast, 32)
        recipe.preset = applied(full, amount: 0)
        XCTAssertEqual(resolved(recipe).recipe, own)
        XCTAssertTrue(resolved(recipe).look.isDefault)
        XCTAssertEqual(resolved(own).recipe, own)
    }

    func testTheSumStaysInTheRanges() {
        var values = full
        values.light.exposure = 4
        (values.light.contrast, values.sharpness, values.tint) = (80, 90, 140)
        var recipe = EditRecipe()
        recipe.light.exposure = 3
        recipe.light.contrast = 70
        recipe.color.tint = 100
        recipe.detail.sharpness = 60
        recipe.mixer[.blue].luminance = -80
        recipe.preset = applied(values)
        let result = resolved(recipe).recipe
        XCTAssertEqual(result.light.exposure, 5)
        XCTAssertEqual(result.light.contrast, 100)
        XCTAssertEqual(result.color.tint, 150)
        XCTAssertEqual(result.detail.sharpness, 100)
        XCTAssertEqual(result.mixer[.blue].luminance, -100)
    }

    // MARK: White balance

    func testAPresetMakesItWarmerFromAnyTemperature() throws {
        var values = PresetValues()
        values.warmth = 20
        for own in [nil, 2500.0, 5000, 9000] {
            var recipe = EditRecipe()
            recipe.color.temperature = own
            recipe.preset = applied(values)
            let result = resolved(recipe).recipe.color
            let before = own ?? 5000, after = try XCTUnwrap(result.temperature)
            XCTAssertGreaterThan(after, before)
            XCTAssertEqual(1e6 / before - 1e6 / after, 20, accuracy: 1e-6, "the same step at \(before) K")
            XCTAssertNil(result.tint, "the preset says nothing about the tint")
        }
    }

    func testAPresetWithoutWarmthKeepsTheCamerasWhiteBalance() {
        var values = PresetValues()
        values.light.exposure = 1
        var recipe = EditRecipe()
        recipe.preset = applied(values)
        XCTAssertNil(resolved(recipe).recipe.color.temperature)
        XCTAssertNil(resolved(recipe).recipe.color.tint)
    }

    func testAPhotoWithoutARecordedWhiteBalanceStartsAtDaylight() throws {
        var values = PresetValues()
        (values.warmth, values.tint) = (-20, 5)
        var recipe = EditRecipe()
        recipe.preset = applied(values)
        let result = recipe.resolved(asShotTemperature: nil, asShotTint: nil).recipe.color
        XCTAssertEqual(try XCTUnwrap(result.temperature), EditRecipe.warmer(6500, by: -20), accuracy: 1e-6)
        XCTAssertEqual(result.tint, 5)
    }

    // MARK: Sections and versions

    func testADisabledSectionStaysDisabled() {
        var recipe = EditRecipe()
        recipe.preset = applied(full)
        let shown = resolved(recipe.applying(sectionsVisible: [.preset, .crop])).recipe
        for section in [EditSection.light, .color, .mixer, .detail] { XCTAssertFalse(shown.isEnabled(section), "\(section)") }
        XCTAssertTrue(shown.isIdentity)
        XCTAssertEqual(resolved(recipe.applying(sectionsVisible: [.preset])).look, full.look)
    }

    func testAnOlderEditKeepsItsToneUnderAPreset() throws {
        var recipe = try JSONDecoder().decode(
            EditRecipe.self, from: Data(#"{"version": 1, "light": {"contrast": 20, "shadows": 5}}"#.utf8))
        var values = PresetValues()
        // On the way to the sum, a value is zero: this alone must not make it a new edit.
        (values.light.contrast, values.light.shadows, values.light.whites) = (-20, -5, 30)
        recipe.preset = applied(values)
        let result = resolved(recipe).recipe
        XCTAssertTrue(result.usesOlderTone)
        XCTAssertEqual(result.light.whites, 30)
        XCTAssertFalse(result.light.contrast != 0 || result.light.shadows != 0)
    }

    // MARK: Using presets

    func testAPresetNeverAddsUp() {
        var other = PresetValues()
        other.light.exposure = -0.5
        other.look.grain = 10
        var once = EditRecipe(), twice = EditRecipe()
        once.light.exposure = 0.3
        twice.light.exposure = 0.3
        let b = applied(other)
        once.preset = b
        twice.preset = applied(full)
        twice.preset = b
        XCTAssertEqual(twice, once)
        XCTAssertEqual(resolved(twice), resolved(once))
        XCTAssertEqual(twice.light.exposure, 0.3, "the sliders are the user's own")
        // Drawing it does not change it either.
        XCTAssertEqual(resolved(resolved(once).recipe).recipe, resolved(once).recipe)
    }

    // MARK: Save as preset

    func testSavingAnEditAndUsingItGivesTheSameEdit() throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 0.4
        recipe.light.whites = 12
        recipe.color.temperature = 6200
        recipe.color.tint = -9
        recipe.color.vibrance = 18
        recipe.detail.noiseReduction = 30
        recipe.mixer[.green].saturation = -40
        recipe.preset = applied(full, amount: 60)
        recipe.optics.lensCorrection = false
        recipe.crop.quarterTurns = 1
        recipe.masks = [EditMask()]

        let saved = PresetValues(recipe, asShotTemperature: 5000, asShotTint: 4)
        var used = EditRecipe()
        used.preset = applied(saved)
        let (before, after) = (resolved(recipe), resolved(used))
        XCTAssertEqual(after.look, before.look)
        XCTAssertEqual(after.recipe.light, before.recipe.light)
        XCTAssertEqual(after.recipe.detail, before.recipe.detail)
        XCTAssertEqual(after.recipe.mixer, before.recipe.mixer)
        XCTAssertEqual(try XCTUnwrap(after.recipe.color.temperature), try XCTUnwrap(before.recipe.color.temperature), accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(after.recipe.color.tint), try XCTUnwrap(before.recipe.color.tint), accuracy: 1e-9)
        XCTAssertEqual(after.recipe.color.vibrance, before.recipe.color.vibrance, accuracy: 1e-9)
        // Not the crop, the masks and the lens.
        XCTAssertTrue(after.recipe.crop.isDefault)
        XCTAssertTrue(after.recipe.masks.isEmpty)
        XCTAssertTrue(after.recipe.optics.lensCorrection)

        // On another photo it is a step from the white balance of that one.
        let onAnother = try XCTUnwrap(used.resolved(asShotTemperature: 3000, asShotTint: 0).recipe.color.temperature)
        XCTAssertEqual(1e6 / 3000 - 1e6 / onAnother, saved.warmth, accuracy: 1e-6)
    }

    func testALargeStepOfTheWhiteBalanceIsSavedWhole() throws {
        for (asShot, own) in [(2800.0, 4600.0), (5500, 3300), (2000, 50_000), (50_000, 2000)] {
            var recipe = EditRecipe()
            recipe.color.temperature = own
            let saved = PresetValues(recipe, asShotTemperature: asShot, asShotTint: nil)
            let stored = try JSONDecoder().decode(PresetValues.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(stored, saved)
            var used = EditRecipe()
            used.preset = applied(stored)
            let result = used.resolved(asShotTemperature: asShot, asShotTint: nil).recipe.color.temperature
            XCTAssertEqual(try XCTUnwrap(result), own, accuracy: 1e-3, "\(asShot) K to \(own) K")
        }
        let wild = try JSONDecoder().decode(PresetValues.self, from: Data(#"{"warmth": -9000}"#.utf8))
        XCTAssertEqual(wild.warmth, PresetValues.warmthRange.lowerBound)
    }

    func testAnEditOfOnlyCropAndMasksHasNothingToSave() {
        var recipe = EditRecipe()
        recipe.crop.angle = 4
        recipe.masks = [EditMask()]
        recipe.optics.lensCorrection = false
        XCTAssertTrue(PresetValues(recipe, asShotTemperature: 5000, asShotTint: 4).isDefault)
        recipe.light.exposure = 1
        recipe.light.enabled = false
        XCTAssertTrue(PresetValues(recipe, asShotTemperature: 5000, asShotTint: 4).isDefault, "a hidden section is not saved")
    }

    // MARK: The presets of Album

    func testThePresetsOfAlbum() throws {
        XCTAssertEqual(
            AlbumPresets.all.map(\.name), ["Soft", "Film", "Warm", "Cool", "Rich", "Black and white", "Hard black and white"])
        XCTAssertEqual(Set(AlbumPresets.all.map(\.id)).count, 7)
        // Fixed: an edit knows the preset that it uses by its id.
        XCTAssertEqual(AlbumPresets.all.first?.id, UUID(uuidString: "A1B00000-0000-4000-8000-000000000001"))
        for preset in AlbumPresets.all {
            XCTAssertFalse(preset.values.isDefault, preset.name)
            XCTAssertEqual(preset.group, "Album")
            XCTAssertEqual(preset.missing, [])
            XCTAssertEqual(preset.values.look.blackAndWhite != nil, preset.name.lowercased().contains("black and white"))
            let curve = preset.values.look.curve
            XCTAssertEqual(curve, curve.sorted { $0.x < $1.x })
            XCTAssertTrue(zip(curve, curve.dropFirst()).allSatisfy { $0.y < $1.y }, "\(preset.name): darker stays darker")
            let stored = try JSONDecoder().decode(Preset.self, from: JSONEncoder().encode(preset))
            XCTAssertEqual(stored, preset)
        }
    }
}
