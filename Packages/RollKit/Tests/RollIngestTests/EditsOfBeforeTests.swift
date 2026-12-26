import CoreImage
import Foundation
import RollCore
@testable import RollIngest
import XCTest

/// An edit from before Album 4 keeps its picture, number for number.
final class EditsOfBeforeTests: XCTestCase {
    /// The text of an edit as Album stored it with version 2, with every slider and the crop section in use.
    private static let version2 = """
        {"version":2,\
        "light":{"enabled":true,"exposure":0.6,"contrast":18,"highlights":-55,"shadows":35,"whites":12,"blacks":-14},\
        "color":{"enabled":true,"temperature":5200,"tint":12,"vibrance":22,"saturation":-9},\
        "detail":{"enabled":true,"sharpness":30,"noiseReduction":20,"enhanced":false},\
        "optics":{"enabled":true,"lensCorrection":true},\
        "crop":{"enabled":true,"flipped":true,"quarterTurns":1,"angle":2.5,"aspect":{"kind":"original"},\
        "rect":{"x":0.1,"y":0.15,"width":0.7,"height":0.7}}}
        """

    /// An edit of version 1 whose tone sliders are at zero.
    private static let version1WithoutTone =
        #"{"version":1,"light":{"exposure":0.4},"color":{"temperature":4600,"vibrance":20},"detail":{"sharpness":25}}"#

    /// The edit with one of each part that came with version 3.
    private func withNewParts(_ edit: EditRecipe) -> EditRecipe {
        var recipe = edit
        recipe.mixer[.orange] = .init(hue: 10, saturation: -30, luminance: 15)
        var values = PresetValues()
        (values.light.shadows, values.warmth, values.look.clarity) = (15, 20, 25)
        recipe.preset = AppliedPreset(Preset(name: "A", values: values), amount: 80)
        var mask = EditMask(parts: [.init(.linear(LinearEdge(from: CGPoint(x: 0.2, y: 0.1), to: CGPoint(x: 0.7, y: 0.8))))])
        (mask.light.exposure, mask.light.highlights, mask.color.saturation) = (-0.8, -40, 30)
        recipe.masks = [mask]
        return recipe
    }

    /// The sums of red, green and blue (sRGB, 8 bits) in 4 × 3 tiles, the top row first.
    private func tiles(_ image: CIImage) -> [Int] {
        let extent = image.extent.integral, width = Int(extent.width), height = Int(extent.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        CIContext(options: [.cacheIntermediates: false]).render(
            image, toBitmap: &pixels, rowBytes: width * 4, bounds: extent, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        var sums = [Int](repeating: 0, count: 36)
        for y in 0..<height {
            for x in 0..<width {
                let tile = (y * 3 / height * 4 + x * 4 / width) * 3
                for channel in 0..<3 { sums[tile + channel] += Int(pixels[(y * width + x) * 4 + channel]) }
            }
        }
        return sums
    }

    /// The decoder's own picture of the RW2 fixture, without the renderer.
    private static let decoder: [Int] = [
        3088721, 2696667, 1831377, 3177113, 2797960, 2040628, 2905246, 2581648, 1824665, 2995708, 2509374, 1838829,
        3524921, 2986631, 2338156, 3122943, 2769794, 1869304, 3181562, 2707359, 1929801, 2983955, 2523697, 1772644,
        3589078, 2982368, 2353606, 3660657, 3112631, 2509607, 3064704, 2711108, 1912233, 2557196, 2514972, 1478186,
    ]

    /// What the renderer of before Album 4 made (commit 77b31b8, macOS 26.1, M1 Max), 600 pixels. The edits with new parts, and
    /// the one without tone: the renderer of commit 50f2963, before the older tone had a key of its own in the text.
    private static let golden: [String: [Int]] = [
        "RW2, none": [
            3088724, 2696668, 1831376, 3177117, 2797960, 2040626, 2905248, 2581649, 1824662, 2995711, 2509375, 1838829,
            3524921, 2986631, 2338149, 3122947, 2769796, 1869304, 3181565, 2707359, 1929799, 2983957, 2523697, 1772642,
            3589080, 2982368, 2353604, 3660659, 3112631, 2509603, 3064706, 2711108, 1912232, 2557198, 2514973, 1478185,
        ],
        "RW2, version 2": [
            3471074, 3092076, 2060355, 3505720, 3022667, 2006069, 3966590, 3153388, 2496134, 4004770, 3296956, 2740330,
            4217173, 3493947, 2933454, 3742529, 3216945, 2231123, 4063485, 3294061, 2626691, 4124288, 3428435, 2869287,
            4277582, 3509118, 2986019, 4146418, 3452195, 2825489, 3917412, 3249204, 2490886, 4058843, 3333324, 2677674,
        ],
        "RW2, version 1": [
            3611397, 3157341, 1978680, 3642491, 3069536, 1907775, 3977002, 2995401, 2224585, 4023341, 3164179, 2500789,
            4199108, 3301268, 2624064, 3818918, 3190715, 2062515, 4053221, 3111676, 2322850, 4114278, 3257384, 2587409,
            4261869, 3304536, 2659803, 4150736, 3292076, 2539998, 3951776, 3137372, 2248799, 4058571, 3169387, 2391679,
        ],
        "RW2, version 1 without tone": [
            3514534, 3116225, 2081849, 3603413, 3218150, 2321091, 3333601, 3002839, 2071102, 3430719, 2914754, 2143043,
            3930856, 3382394, 2679066, 3539584, 3190023, 2108135, 3602637, 3113497, 2211411, 3399472, 2925654, 2036607,
            3992701, 3373196, 2706938, 4062147, 3505123, 2868285, 3482735, 3129724, 2160959, 2949102, 2959671, 1600643,
        ],
        "RW2, version 3": [
            3742274, 3377695, 2294183, 3782341, 3335760, 2266633, 4275646, 3559589, 2798302, 4259595, 3604908, 2911836,
            4511881, 3857866, 3180335, 3898063, 3385509, 2246940, 4200526, 3450960, 2584125, 4157113, 3427831, 2631047,
            4408264, 3640172, 2909581, 4143577, 3402724, 2523213, 3758702, 3037689, 1982521, 3817441, 3021713, 2051811,
        ],
        "RW2, version 1 with new parts": [
            3916188, 3477239, 2230961, 3949399, 3415931, 2188031, 4306580, 3435158, 2539182, 4329215, 3532893, 2704047,
            4510817, 3692023, 2865550, 4050259, 3439505, 2121535, 4279104, 3374882, 2351046, 4275005, 3398432, 2445526,
            4467018, 3523594, 2628919, 4280810, 3387819, 2334486, 4012517, 3162001, 1912095, 4077306, 3140729, 1985076,
        ],
        "JPEG, none": [
            934350, 987094, 991042, 1062183, 1117534, 1188716, 1840443, 1472427, 1328775, 811126, 830260, 796975,
            1569974, 1606544, 1678695, 2773765, 2731880, 2814832, 4496447, 4380184, 4382132, 4199915, 4056606, 4042152,
            916760, 752029, 679829, 2308477, 1648509, 1431930, 3830396, 3559151, 3506704, 3322855, 3326186, 3347075,
        ],
        "JPEG, version 2": [
            4596864, 4361623, 4636685, 5376046, 5451607, 5668236, 5537712, 5403934, 5533068, 2938882, 2643999, 2837419,
            4149683, 3558251, 3584000, 4900677, 4918042, 5222309, 4408768, 4495091, 4853252, 2864280, 2565953, 2908957,
            3128615, 2258601, 2175370, 2117036, 1571838, 1776603, 1964512, 2226736, 2862025, 1781398, 2053750, 2680419,
        ],
        "JPEG, version 1": [
            4538778, 4281373, 4694238, 5277237, 5374010, 5660763, 5437013, 5274043, 5480316, 3227794, 2849382, 3089507,
            4271767, 3548941, 3629495, 4752306, 4801821, 5251462, 4275721, 4411496, 4922463, 3126475, 2703131, 3119230,
            3228923, 2235905, 2182999, 2212379, 1595822, 1865179, 2213056, 2535650, 3321142, 2063250, 2395478, 3160641,
        ],
        "JPEG, version 1 without tone": [
            833991, 1128648, 1436489, 930800, 1270320, 1745714, 1867263, 1680608, 1879975, 750571, 952303, 1144767,
            1404534, 1824848, 2436646, 2653212, 3086264, 3766365, 4513568, 4827925, 5052607, 4184536, 4461545, 4816429,
            916995, 856507, 939292, 2394671, 1875433, 1894744, 3840353, 3980194, 4310947, 3295597, 3739509, 4141934,
        ],
        "JPEG, version 3": [
            4696872, 4407325, 4575855, 5373153, 5425814, 5614800, 5480271, 5332545, 5444194, 2768665, 2442594, 2513014,
            4258934, 3677507, 3614708, 4846681, 4804273, 5073950, 4200090, 4226786, 4629012, 2560007, 2227015, 2420841,
            3215778, 2385941, 2220329, 2120996, 1541807, 1689279, 1767607, 1939807, 2449463, 1483076, 1670730, 2161340,
        ],
        "JPEG, version 1 with new parts": [
            4778839, 4424612, 4676946, 5332544, 5384973, 5624125, 5404917, 5213778, 5412113, 3279624, 2873755, 2978017,
            4478812, 3743638, 3706634, 4813166, 4754585, 5161831, 4126401, 4153009, 4766356, 3050811, 2636498, 2880606,
            3444860, 2479088, 2308096, 2335865, 1666261, 1862892, 2275133, 2492680, 3138985, 2005130, 2244659, 2870303,
        ],
    ]

    /// Core Image of macOS 27 rounds in another way: up to 56 in a sum of some millions. Another tone moves a sum by 40,000
    /// and more.
    private static let rounding = 200

    func testAnEditOfBeforeRendersTheSame() throws {
        // Another version of Apple's decoder, or another graphics chip, has other numbers and says nothing about Album.
        let raw = try XCTUnwrap(CIRAWFilter(imageURL: try Fixtures.require(Fixtures.rw2)))
        raw.scaleFactor = 0.1
        let decoder = tiles(try XCTUnwrap(raw.outputImage))
        try XCTSkipUnless(decoder == Self.decoder, "This system decodes the photo with other numbers: \(decoder)")

        let edit = try JSONDecoder().decode(EditRecipe.self, from: Data(Self.version2.utf8))
        let older = try JSONDecoder().decode(
            EditRecipe.self, from: Data(Self.version2.replacingOccurrences(of: "\"version\":2", with: "\"version\":1").utf8))
        XCTAssertTrue(older.usesOlderTone)
        for (name, url) in [("RW2", Fixtures.rw2), ("JPEG", Fixtures.directory.appendingPathComponent("face-armstrong.jpg"))] {
            let source = try EditRenderSource(url: try Fixtures.require(url))
            for (kind, recipe) in [
                ("none", EditRecipe()), ("version 2", edit), ("version 1", older),
                ("version 1 without tone", try JSONDecoder().decode(EditRecipe.self, from: Data(Self.version1WithoutTone.utf8))),
                ("version 3", withNewParts(edit)), ("version 1 with new parts", withNewParts(older)),
            ] {
                // As it is in the memory, and as the catalog gives it back after a save.
                let stored = try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe))
                for recipe in [recipe, stored] {
                    let now = tiles(source.image(recipe: recipe, maxPixel: 600)), before = try XCTUnwrap(Self.golden["\(name), \(kind)"])
                    let largest = zip(now, before).map { abs($0 - $1) }.max() ?? 0
                    XCTAssertLessThanOrEqual(largest, Self.rounding, "\(name), \(kind): \(now)")
                }
            }
        }
    }
}
