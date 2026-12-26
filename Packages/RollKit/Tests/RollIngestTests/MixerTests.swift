import CoreImage
import RollCore
@testable import RollIngest
import XCTest

final class MixerTests: XCTestCase {
    /// Eight fields, one for each colour of the mixer.
    private let fields = EditRenderSource(image: TestPictures.image(width: 320, height: 40) { x, _ in
        TestPictures.colour(degrees: MixerHue(rawValue: x / 40)!.degrees)
    })

    private func look(_ recipe: EditRecipe, _ source: EditRenderSource? = nil) -> ColorDifference.Pixels {
        ColorDifference.pixels((source ?? fields).image(recipe: recipe, maxPixel: nil))
    }

    private func field(_ hue: MixerHue, _ pixels: ColorDifference.Pixels) -> SIMD3<Float> { pixels[hue.rawValue * 40 + 20, 20] }

    private func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { max((a - b).max(), (b - a).max()) }

    private func saturation(_ c: SIMD3<Float>) -> Float { (c.max() - c.min()) / c.max() }

    func testOneColourAlone() {
        let before = look(EditRecipe())
        for band in [ColourMixer.Band(hue: 80), .init(saturation: -100), .init(luminance: -60), .init(luminance: 60)] {
            for hue in MixerHue.allCases {
                let after = look(.with { $0.mixer[hue] = band })
                let own = distance(field(hue, before), field(hue, after))
                XCTAssertGreaterThan(own, 0.08, "\(hue) \(band)")
                for other in MixerHue.allCases where other != hue {
                    let gap = abs(other.degrees - hue.degrees), apart = min(gap, 360 - gap)
                    let moved = distance(field(other, before), field(other, after))
                    if apart > 60 {
                        XCTAssertLessThan(moved, 0.004, "\(hue) moves \(other), \(band)")
                    } else {
                        XCTAssertLessThan(moved, own * 0.5, "\(hue) moves \(other), \(band)")
                    }
                }
            }
        }
    }

    func testEachSliderDoesWhatItSays() {
        let before = field(.blue, look(EditRecipe()))
        let pale = field(.blue, look(.with { $0.mixer[.blue].saturation = -100 }))
        XCTAssertLessThan(saturation(pale), 0.15)
        XCTAssertGreaterThan(saturation(field(.blue, look(.with { $0.mixer[.blue].saturation = 40 }))), saturation(before) + 0.1)
        XCTAssertGreaterThan(field(.blue, look(.with { $0.mixer[.blue].luminance = 50 })).max(), before.max() + 0.1)
        XCTAssertLessThan(field(.blue, look(.with { $0.mixer[.blue].luminance = -50 })).max(), before.max() - 0.1)
        // Green towards aqua: more blue in it.
        let green = field(.green, look(EditRecipe())), turned = field(.green, look(.with { $0.mixer[.green].hue = 100 }))
        XCTAssertGreaterThan(turned.z, green.z + 0.1)
        XCTAssertEqual(turned.max(), green.max(), accuracy: 0.01)
    }

    func testGreyAndLightAboveWhiteStay() {
        let greys = EditRenderSource(image: TestPictures.image(width: 150, height: 4) { x, _ in SIMD3(repeating: Float(x) / 100) })
        let all = EditRecipe.with { recipe in
            for hue in MixerHue.allCases { recipe.mixer[hue] = .init(hue: 100, saturation: 100, luminance: 100) }
        }
        XCTAssertLessThan(look(all, greys).largestDifference(to: look(EditRecipe(), greys)), 0.003)
    }

    func testAMixerThatIsAtZeroOrHiddenChangesNothing() {
        let before = look(EditRecipe())
        XCTAssertEqual(look(.with { $0.mixer = ColourMixer() }).values, before.values)
        let edit = EditRecipe.with { $0.mixer[.red].saturation = -100 }
        XCTAssertNotEqual(look(edit).values, before.values)
        XCTAssertEqual(look(edit.applying(sectionsVisible: [.light])).values, before.values)
        // A step of one is a small step.
        XCTAssertLessThan(look(.with { $0.mixer[.red] = .init(hue: 1, saturation: 1, luminance: 1) }).largestDifference(to: before), 0.02)
    }
}
