import CoreGraphics
import Foundation
import XCTest
@testable import RollCore

/// The mixer, the preset and the masks in an edit (version 3).
final class EditRecipeContentTests: XCTestCase {
    private func text(_ recipe: EditRecipe) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(recipe), as: UTF8.self)
    }

    private func decoded(_ text: String) throws -> EditRecipe {
        try JSONDecoder().decode(EditRecipe.self, from: Data(text.utf8))
    }

    func testAnEditWithoutNewContentHasNoNewKeys() throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 1
        let json = try text(recipe)
        for key in ["mixer", "preset", "masks"] { XCTAssertFalse(json.contains(key), key) }
    }

    func testAnEditOfVersion2EqualsOneOfNow() throws {
        XCTAssertEqual(try decoded(#"{"version": 2}"#), EditRecipe())
        var recipe = EditRecipe()
        recipe.light.contrast = 20
        XCTAssertEqual(try decoded(#"{"version": 2, "light": {"contrast": 20}}"#), recipe)
    }

    /// Its text is a part of what a link knows a photo by, and an Album without masks shares only version 2.
    func testAnEditWithoutNewContentIsStoredAsBefore() throws {
        let stored = """
            {"color":{"enabled":true,"saturation":0,"vibrance":10},"crop":{"angle":0,"aspect":{"kind":"original"},"enabled":true,\
            "flipped":false,"quarterTurns":0,"rect":{"height":1,"width":1,"x":0,"y":0}},"detail":{"enabled":true,"enhanced":false,\
            "noiseReduction":0,"sharpness":0},"light":{"blacks":0,"contrast":20,"enabled":true,"exposure":0,"highlights":0,\
            "shadows":0,"whites":0},"optics":{"enabled":true,"lensCorrection":true},"version":2}
            """
        XCTAssertEqual(try text(try decoded(stored)), stored)
        XCTAssertTrue(try text(try decoded(#"{"version": 1, "light": {"contrast": 20}}"#)).contains(#""version":1}"#))
        XCTAssertTrue(try text(try decoded(#"{"version": 7}"#)).contains(#""version":7}"#))

        var mixer = EditRecipe(), hidden = EditRecipe(), preset = EditRecipe(), masks = EditRecipe()
        mixer.mixer[.red].hue = 5
        hidden.mixer.enabled = false
        preset.preset = AppliedPreset(Preset(name: "A", values: PresetValues()))
        masks.masks = [EditMask()]
        for recipe in [mixer, hidden, preset, masks] { XCTAssertTrue(try text(recipe).contains(#""version":3}"#)) }
        masks.masks = []
        XCTAssertTrue(try text(masks).contains(#""version":2}"#))
    }

    /// The texts of edits that are in a library today: read and written again, each one is the same text.
    func testTheTextOfEveryOldEditStays() throws {
        func stored(_ version: Int, contrast: Int = 20, _ newParts: String = "") -> String {
            """
            {"color":{"enabled":true,"saturation":0,"vibrance":10},"crop":{"angle":0,"aspect":{"kind":"original"},"enabled":true,\
            "flipped":false,"quarterTurns":0,"rect":{"height":1,"width":1,"x":0,"y":0}},"detail":{"enabled":true,"enhanced":false,\
            "noiseReduction":0,"sharpness":0},"light":{"blacks":0,"contrast":\(contrast),"enabled":true,"exposure":0.5,"highlights":0,\
            "shadows":0,"whites":0},\(newParts)"optics":{"enabled":true,"lensCorrection":true},"version":\(version)}
            """
        }
        let mask = #""masks":[{"color":{"saturation":0,"temperature":0,"tint":0,"vibrance":0},"#
            + #""detail":{"enabled":true,"enhanced":false,"noiseReduction":0,"sharpness":0},"id":"00000000-0000-0000-0000-000000000001","#
            + #""isInverted":false,"light":{"blacks":0,"contrast":0,"enabled":true,"exposure":-1,"highlights":0,"shadows":0,"whites":0},"#
            + #""parts":[{"adds":true,"shape":{"linear":{"_0":{"from":[0,0],"to":[0,1]}}}}]}],"#
        for (what, text, usesOlderTone) in [
            ("version 1", stored(1), true), ("version 2", stored(2), false), ("version 3", stored(3, mask), false),
            ("a newer one", stored(7), false),
        ] {
            let recipe = try decoded(text)
            XCTAssertEqual(recipe.usesOlderTone, usesOlderTone, what)
            XCTAssertEqual(try self.text(recipe), text, what)
            XCTAssertEqual(EditRecipe(whole: text), recipe, what)
        }
        // Without a tone slider nothing in it looks another way: as before, the next save makes it version 2.
        let plain = try decoded(stored(1, contrast: 0))
        XCTAssertFalse(plain.usesOlderTone)
        XCTAssertEqual(try text(plain), stored(2, contrast: 0))
    }

    func testAnEditOfVersion1KeepsItsToneWithNewContent() throws {
        var recipe = try decoded(#"{"version": 1, "light": {"contrast": 20}}"#)
        recipe.mixer[.blue].saturation = -40
        recipe.masks = [EditMask(parts: [.init(.linear(LinearEdge(from: .zero, to: CGPoint(x: 0, y: 1))))])]
        XCTAssertTrue(recipe.usesOlderTone)
        XCTAssertEqual(try decoded(try text(recipe)), recipe)
    }

    /// An Album without masks takes version 1 and 2 for whole, and would share the photo without its mask.
    func testAnEditOfVersion1WithNewContentIsStoredAsVersion3() throws {
        let older = try decoded(#"{"version": 1, "light": {"contrast": 20}}"#)
        var mixer = older, preset = older, masks = older
        mixer.mixer[.red].hue = 5
        preset.preset = AppliedPreset(Preset(name: "A", values: PresetValues()))
        masks.masks = [EditMask()]
        for (what, recipe) in [("mixer", mixer), ("preset", preset), ("masks", masks)] {
            let stored = try text(recipe)
            XCTAssertTrue(stored.contains(#""version":3}"#), what)
            XCTAssertTrue(stored.contains(#""olderTone":true"#), what)
            let read = try decoded(stored)
            XCTAssertEqual(read, recipe, what)
            XCTAssertTrue(read.usesOlderTone, what)
            XCTAssertEqual(EditRecipe(whole: stored), recipe, what)
            XCTAssertEqual(try text(read), stored, what)
        }

        // Without its new part it is the edit of before again.
        var back = try decoded(try text(masks))
        back.masks = []
        XCTAssertEqual(back, older)
        XCTAssertEqual(try text(back), try text(older))
        // And with the new sliders it has nothing of the older ones.
        var current = try decoded(try text(masks))
        current.useCurrentTone()
        XCTAssertFalse(try text(current).contains("olderTone"))
        var byHand = try decoded(try text(masks))
        byHand.light.contrast = 0
        XCTAssertFalse(byHand.usesOlderTone)
        XCTAssertFalse(try text(byHand).contains("olderTone"))
    }

    /// A newer Album can store the older tone too. This one keeps what it reads.
    func testTheOlderToneOfANewerVersionIsKept() throws {
        var newer = try decoded(#"{"version": 7, "olderTone": true, "light": {"contrast": 20}}"#)
        XCTAssertTrue(newer.usesOlderTone)
        newer.color.vibrance = 5
        XCTAssertTrue(try text(newer).contains(#""olderTone":true"#))
        XCTAssertTrue(try text(newer).contains(#""version":7}"#))
        let broken = #"{"version": 3, "olderTone": "yes", "light": {"contrast": 20}}"#
        XCTAssertEqual(try decoded(broken).light.contrast, 20)
        XCTAssertNil(EditRecipe(whole: broken))
    }

    func testEverythingComesBackFromTheText() throws {
        var recipe = EditRecipe()
        recipe.mixer[.magenta] = .init(hue: 10, saturation: -20, luminance: 30)
        var values = PresetValues()
        values.light.exposure = 0.4
        values.look.curve = [.init(x: 0, y: 0.1), .init(x: 1, y: 0.9)]
        values.look.blackAndWhite = .init(bands: [1, 2, 3])
        values.look.toning.shadows = .init(hue: 215, saturation: 26)
        recipe.preset = AppliedPreset(Preset(name: "Cold", values: values), amount: 60)
        var mask = EditMask(parts: [
            .init(.picture(MaskPicture(png: Data([1, 2, 3])))),
            .init(.brush(BrushStroke(points: [CGPoint(x: 0.12345678, y: 0.5)], size: 0.1)), adds: false),
            .init(.radial(RadialEdge(centre: CGPoint(x: 0.5, y: 0.5), radiusX: 0.2, radiusY: 0.1, angle: 12))),
        ])
        mask.isInverted = true
        mask.light.exposure = -1
        mask.color.temperature = 25
        recipe.masks = [mask]
        XCTAssertEqual(try decoded(try text(recipe)), recipe)
    }

    func testAMaskWithoutAChangeIsKept() {
        var recipe = EditRecipe()
        XCTAssertTrue(recipe.isIdentity)
        recipe.masks = [EditMask()]
        XCTAssertFalse(recipe.isIdentity)
    }

    func testBeforeHasNothingOfIt() {
        var recipe = EditRecipe()
        recipe.mixer[.red].hue = 5
        recipe.masks = [EditMask()]
        recipe.preset = AppliedPreset(Preset(name: "A", values: PresetValues()))
        XCTAssertTrue(recipe.applying(sectionsVisible: []).isIdentity)
        XCTAssertEqual(recipe.applying(sectionsVisible: Set(EditSection.allCases)), recipe)
    }

    func testPastingKeepsCropAndMasks() {
        var from = EditRecipe(), onto = EditRecipe()
        from.light.exposure = 1
        from.crop.quarterTurns = 1
        from.masks = [EditMask()]
        onto.light.contrast = 30
        onto.crop.angle = 3
        onto.masks = [EditMask(), EditMask()]
        let result = onto.pasting(from.copied)
        XCTAssertEqual(result.light, from.light)
        XCTAssertEqual(result.crop, onto.crop)
        XCTAssertEqual(result.masks, onto.masks)
        XCTAssertTrue(from.copied.crop.isDefault)
        XCTAssertTrue(from.copied.masks.isEmpty)
    }

    func testWarmerIsTheSameStepEverywhere() {
        XCTAssertEqual(EditRecipe.warmer(5000, by: 0), 5000, accuracy: 0.01)
        XCTAssertEqual(EditRecipe.warmer(5000, by: 100), 10_000, accuracy: 0.01)
        XCTAssertEqual(EditRecipe.warmer(10_000, by: -100), 5000, accuracy: 0.01)
        XCTAssertEqual(EditRecipe.warmer(12_000, by: 100), 50_000)
    }

    // MARK: Parts that cannot be read

    private typealias Fields = [String: Any]

    private func fields(_ value: some Encodable) throws -> Fields {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? Fields)
    }

    /// The text of an edit with a contrast of 20 and these parts.
    private func stored(_ parts: Fields) throws -> String {
        let all = parts.merging(["version": 3, "light": ["contrast": 20]]) { part, _ in part }
        return String(decoding: try JSONSerialization.data(withJSONObject: all), as: UTF8.self)
    }

    private func mask(_ shape: EditMask.Shape = .linear(LinearEdge(from: .zero, to: CGPoint(x: 0, y: 1)))) -> EditMask {
        var mask = EditMask(parts: [.init(shape, adds: false)])
        mask.isInverted = true
        mask.light.exposure = -1
        mask.color.tint = 7
        mask.detail.sharpness = 9
        return mask
    }

    func testOnlyAMaskThatCannotBeReadIsLeftOut() throws {
        let (first, last) = (mask(), mask(.picture(MaskPicture(png: Data([1, 2])))))
        func bad(_ change: (inout Fields) -> Void) throws -> Fields {
            var result = try fields(mask())
            change(&result)
            return result
        }
        let cases: [(String, Any)] = [
            ("an unknown shape", try bad { $0["parts"] = [["adds": true, "shape": ["star": ["_0": ["points": 5]]]]] }),
            ("one unknown shape of two", try bad {
                $0["parts"] = ($0["parts"] as? [Any] ?? []) + [["adds": true, "shape": ["star": ["_0": Fields()]]]]
            }),
            ("a part without a shape", try bad { $0["parts"] = [["adds": true]] }),
            ("a bad PNG text", try bad { $0["parts"] = [["adds": true, "shape": ["picture": ["_0": ["png": "%%%"]]]]] }),
            ("a word for a number", try bad { $0["light"] = ["exposure": "much"] }),
            ("no mask", 7), ("nothing", NSNull()),
        ]
        for (what, mask) in cases {
            let text = try stored(["masks": [try fields(first), mask, try fields(last)]])
            let recipe = try decoded(text)
            XCTAssertEqual(recipe.masks, [first, last], what)
            XCTAssertEqual(recipe.light.contrast, 20, what)
            XCTAssertNil(EditRecipe(whole: text), what)
        }
        let noList = try stored(["masks": "none"])
        XCTAssertEqual(try decoded(noList).masks, [])
        XCTAssertNil(EditRecipe(whole: noList))
        let good = try stored(["masks": [try fields(first), try fields(last)]])
        XCTAssertEqual(EditRecipe(whole: good), try decoded(good))
        XCTAssertNotNil(EditRecipe(whole: good))
    }

    /// The user goes on with the default. For others it is not good enough: the mask can cover something.
    func testAMaskWithoutAValueHasItsDefault() throws {
        func without(_ key: String, _ expected: (inout EditMask) -> Void) throws {
            var mask = mask(), stored = try fields(mask)
            XCTAssertNotNil(stored.removeValue(forKey: key), key)
            expected(&mask)
            let text = try self.stored(["masks": [stored]])
            XCTAssertEqual(try decoded(text).masks, [mask], key)
            XCTAssertNil(EditRecipe(whole: text), key)
        }
        try without("isInverted") { $0.isInverted = false }
        try without("parts") { $0.parts = [] }
        try without("light") { $0.light = .init() }
        try without("color") { $0.color = .init() }
        try without("detail") { $0.detail = .init() }

        func shape(_ name: String, _ values: Fields) throws -> EditMask.Shape? {
            var stored = try fields(mask())
            stored["parts"] = [["shape": [name: ["_0": values]]]]
            let text = try self.stored(["masks": [stored]])
            XCTAssertNil(EditRecipe(whole: text), name)
            let part = try decoded(text).masks.first?.parts.first
            XCTAssertEqual(part?.adds, true, name)
            return part?.shape
        }
        XCTAssertEqual(
            try shape("linear", [:]), .linear(LinearEdge(from: CGPoint(x: 0.5, y: 0), to: CGPoint(x: 0.5, y: 1))))
        XCTAssertEqual(
            try shape("radial", ["radiusX": 0.1]),
            .radial(RadialEdge(centre: CGPoint(x: 0.5, y: 0.5), radiusX: 0.1, radiusY: 0.25, angle: 0, softness: 0.5)))
    }

    func testMasksWithoutAnIDAreStillTwoAndTheSameAtEveryReading() throws {
        var stored = try fields(mask())
        stored["id"] = nil
        let text = try self.stored(["masks": [stored, stored]])
        let masks = try decoded(text).masks
        XCTAssertEqual(Set(masks.map(\.id)).count, 2)
        XCTAssertEqual(try decoded(text).masks, masks)
    }

    func testValuesOfAMaskStayInTheirRanges() throws {
        var stored = try fields(mask())
        stored["color"] = ["temperature": 900, "tint": -900, "vibrance": 101]
        stored["parts"] = [
            ["adds": true, "shape": ["linear": ["_0": ["from": [-1e300, 0.5], "to": [0.5, 1e300]]]]],
            ["adds": true, "shape": ["radial": [
                "_0": ["centre": [1.5, -0.5], "radiusX": -3, "radiusY": 1e300, "angle": 1e300, "softness": 7],
            ]]],
        ]
        let mask = try XCTUnwrap(decoded(try self.stored(["masks": [stored]])).masks.first)
        XCTAssertEqual([mask.color.temperature, mask.color.tint, mask.color.vibrance, mask.color.saturation], [100, -100, 100, 0])
        XCTAssertEqual(mask.parts.map(\.shape), [
            .linear(LinearEdge(from: CGPoint(x: -100, y: 0.5), to: CGPoint(x: 0.5, y: 100))),
            // The middle of a radial can be outside of the photo.
            .radial(RadialEdge(centre: CGPoint(x: 1.5, y: -0.5), radiusX: 0, radiusY: 100, angle: 360, softness: 1)),
        ])
    }

    func testAPresetWithoutAValueHasItsDefault() throws {
        var values = PresetValues()
        values.look.toning.highlights = .init(hue: 40, saturation: 10)
        let preset = AppliedPreset(Preset(name: "Cold", values: values), amount: 60)
        func read(_ change: (inout Fields) -> Void) throws -> AppliedPreset? {
            var stored = try fields(preset)
            change(&stored)
            return try decoded(try self.stored(["preset": stored])).preset
        }
        func toning(_ toning: Fields) throws -> PhotoLook.Toning? {
            try read { $0["values"] = ["look": ["toning": toning]] }?.values.look.toning
        }
        var expected = preset
        expected.amount = 100
        XCTAssertEqual(try read { $0["amount"] = nil }, expected)
        XCTAssertEqual(try read { $0["amount"] = 900 }, expected)
        XCTAssertEqual(try read { $0["values"] = nil }?.values, PresetValues())
        XCTAssertEqual(try read { $0["name"] = nil }?.values, values)
        XCTAssertEqual(try read { $0["id"] = nil }?.values, values)
        XCTAssertEqual(try read { $0["id"] = nil }, try read { $0["id"] = nil })

        XCTAssertEqual(try toning(["highlights": ["hue": 40, "saturation": 10]]), values.look.toning, "no shadows")
        let wild = try toning(["all": ["hue": 900, "saturation": -4, "luminance": -400], "balance": 400])
        XCTAssertEqual(wild?.all, .init(hue: 360, saturation: 0, luminance: -100))
        XCTAssertEqual(wild?.balance, 100)
        let curve = try read { $0["values"] = ["look": ["curve": [["x": -1, "y": 0.2], ["x": 1, "y": 7]]]] }?.values.look.curve
        XCTAssertEqual(curve, [.init(x: 0, y: 0.2), .init(x: 1, y: 1)])
    }

    func testAPresetOrAMixerThatCannotBeReadIsLeftOutAlone() throws {
        let mask = mask()
        var stored = try fields(AppliedPreset(Preset(name: "Cold", values: PresetValues())))
        stored["amount"] = "all"
        for (key, value) in [("preset", stored), ("mixer", ["bands": [["hue": 5], ["hue": "red"]]])] as [(String, Any)] {
            let text = try self.stored([key: value, "masks": [try fields(mask)]])
            var expected = EditRecipe()
            expected.light.contrast = 20
            expected.masks = [mask]
            XCTAssertEqual(try decoded(text), expected, key)
            XCTAssertNil(EditRecipe(whole: text), key)
        }
    }

    func testAWholeEditHasACropThatCanBeRead() throws {
        let text = try stored(["crop": "a square"])
        XCTAssertTrue(try decoded(text).crop.isDefault)
        XCTAssertNil(EditRecipe(whole: text), "nobody knows what was cut off")
        XCTAssertEqual(EditRecipe(whole: "{}"), EditRecipe())
        XCTAssertNil(EditRecipe(whole: "{"))
    }

    // MARK: Places

    private let size = CGSize(width: 6000, height: 4000)

    func testPlacesOfATurnedAndFlippedPhoto() {
        var crop = EditRecipe.Crop()
        XCTAssertEqual(crop.photoPlace(ofShown: CGPoint(x: 0.2, y: 0.3), sourceSize: size), CGPoint(x: 0.2, y: 0.3))
        // A quarter turn clockwise: the top left of what is shown was the bottom left of the photo.
        crop.quarterTurns = 1
        let corner = crop.photoPlace(ofShown: .zero, sourceSize: size)
        XCTAssertEqual(corner.x, 0, accuracy: 1e-9)
        XCTAssertEqual(corner.y, 1, accuracy: 1e-9)
        crop = EditRecipe.Crop()
        crop.flipped = true
        XCTAssertEqual(crop.photoPlace(ofShown: .zero, sourceSize: size).x, 1, accuracy: 1e-9)
    }

    func testPlacesGoThereAndBack() {
        for turns in 0..<4 {
            for flipped in [false, true] {
                for (angle, vertical) in [(0.0, 0.0), (7.0, 0.0), (-4.0, 20.0)] {
                    var crop = EditRecipe.Crop()
                    (crop.quarterTurns, crop.flipped, crop.angle, crop.vertical) = (turns, flipped, angle, vertical)
                    crop.setPixelRect(CGRect(x: 900, y: 800, width: 2000, height: 1500), sourceSize: size)
                    for wholeFrame in [false, true] {
                        let place = CGPoint(x: 0.4, y: 0.45)
                        let shown = crop.shownPlace(ofPhoto: place, sourceSize: size, wholeFrame: wholeFrame)
                        let back = crop.photoPlace(ofShown: shown, sourceSize: size, wholeFrame: wholeFrame)
                        XCTAssertEqual(back.x, place.x, accuracy: 1e-6, "\(turns) \(flipped) \(angle) \(wholeFrame)")
                        XCTAssertEqual(back.y, place.y, accuracy: 1e-6, "\(turns) \(flipped) \(angle) \(wholeFrame)")
                    }
                }
            }
        }
    }
}
