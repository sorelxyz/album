import Foundation
import XCTest
@testable import RollCore

/// The presets here were written by hand for these tests; none is a file by Adobe.
final class LightroomPresetTests: XCTestCase {
    private struct Read: Equatable {
        var name: String
        var group: String?
        var values: PresetValues
        var missing: [String]
    }

    private func read(_ text: String, _ file: String = "File name.xmp") throws -> Read {
        guard case .preset(let name, let group, let values, let missing)? =
            LightroomPreset.read(Data(text.utf8), fileName: file) else { throw NotAPreset() }
        return Read(name: name, group: group, values: values, missing: missing)
    }

    private struct NotAPreset: Error {}

    /// An XMP file with these attributes and child elements in its description.
    private func xmp(_ attributes: String = "", _ elements: String = "") -> String {
        """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Hand made">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" \(attributes)>
           \(elements)
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
    }

    private func words(_ name: String, _ text: String) -> String {
        "<crs:\(name)><rdf:Alt><rdf:li xml:lang=\"x-default\">\(text)</rdf:li></rdf:Alt></crs:\(name)>"
    }

    private func list(_ name: String, _ items: [String]) -> String {
        "<crs:\(name)><rdf:Seq>\(items.map { "<rdf:li>\($0)</rdf:li>" }.joined())</rdf:Seq></crs:\(name)>"
    }

    // MARK: XMP

    func testAnXMPFile() throws {
        let preset = try read(xmp("""
            crs:PresetType="Normal" crs:ProcessVersion="11.0" crs:Exposure2012="+0.50" crs:Contrast2012="-12"
            crs:Highlights2012="-40" crs:Shadows2012="+30" crs:Whites2012="+8" crs:Blacks2012="-6"
            crs:ParametricLights="+10" crs:ParametricDarks="-20" crs:ParametricHighlights="+5" crs:ParametricShadows="-15"
            crs:IncrementalTemperature="+20" crs:IncrementalTint="-6" crs:Vibrance="+14" crs:Saturation="-9"
            crs:Clarity2012="+10" crs:Texture="+20" crs:Dehaze="+7" crs:Sharpness="60" crs:LuminanceSmoothing="25"
            crs:HueAdjustmentRed="+3" crs:SaturationAdjustmentAqua="-30" crs:LuminanceAdjustmentMagenta="+44"
            crs:SplitToningShadowHue="215" crs:SplitToningShadowSaturation="26"
            crs:SplitToningHighlightHue="40" crs:SplitToningHighlightSaturation="12" crs:SplitToningBalance="-20"
            crs:ColorGradeMidtoneHue="30" crs:ColorGradeMidtoneSat="5" crs:ColorGradeGlobalHue="200" crs:ColorGradeGlobalSat="3"
            crs:ColorGradeShadowLum="-4" crs:ColorGradeMidtoneLum="2" crs:ColorGradeHighlightLum="6" crs:ColorGradeGlobalLum="1"
            crs:PostCropVignetteAmount="-18"
            """, """
            \(words("Name", "Cold &amp; clear")) \(words("Group", "Winter"))
            <crs:GrainAmount>22</crs:GrainAmount>
            <crs:ConvertToGrayscale>False</crs:ConvertToGrayscale>
            \(list("ToneCurvePV2012", ["0, 26", "128, 128", "255, 230"]))
            \(list("ToneCurvePV2012Red", ["0, 0", "255, 255"]))
            \(list("ToneCurvePV2012Blue", ["0, 0", "51, 102", "255, 255"]))
            <crs:Look><rdf:Description crs:Name="Adobe Color" crs:Amount="1">
             <crs:Parameters><rdf:Description crs:Exposure2012="+4.00" crs:RGBTable="ABC"/></crs:Parameters>
            </rdf:Description></crs:Look>
            """))
        XCTAssertEqual(preset.name, "Cold & clear")
        XCTAssertEqual(preset.group, "Winter")
        XCTAssertEqual(preset.missing, [])

        var values = PresetValues()
        values.light.exposure = 0.5
        (values.light.contrast, values.light.highlights, values.light.shadows) = (-12, -35, 20)
        (values.light.whites, values.light.blacks) = (10, -12)
        (values.warmth, values.tint, values.vibrance, values.saturation) = (12, -6, 14, -9)
        (values.sharpness, values.noiseReduction) = (14, 25)
        values.mixer[.red].hue = 3
        values.mixer[.aqua].saturation = -30
        values.mixer[.magenta].luminance = 44
        (values.look.clarity, values.look.dehaze, values.look.grain, values.look.vignette) = (20, 7, 22, -18)
        values.look.toning.shadows = .init(hue: 215, saturation: 26, luminance: -4)
        values.look.toning.midtones = .init(hue: 30, saturation: 5, luminance: 2)
        values.look.toning.highlights = .init(hue: 40, saturation: 12, luminance: 6)
        values.look.toning.all = .init(hue: 200, saturation: 3, luminance: 1)
        values.look.toning.balance = -20
        values.look.curve = [.init(x: 0, y: 26.0 / 255), .init(x: 128.0 / 255, y: 128.0 / 255), .init(x: 1, y: 230.0 / 255)]
        values.look.blueCurve = [.init(x: 0, y: 0), .init(x: 0.2, y: 0.4), .init(x: 1, y: 1)]
        XCTAssertEqual(preset.values, values)
    }

    /// All values as child elements, another prefix, and a second description: the same thing in XML.
    func testOtherWaysToWriteTheSameXML() throws {
        let text = """
            <?xml version="1.0" encoding="UTF-8"?>
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:a="http://ns.adobe.com/camera-raw-settings/1.0/"
              xmlns:crs="http://example.com/something-else">
             <r:Description><a:Exposure2012> +1.25 </a:Exposure2012><crs:Contrast2012>50</crs:Contrast2012></r:Description>
             <r:Description a:Saturation="-20"><a:Look r:parseType="Resource"><a:Name>Adobe Standard</a:Name></a:Look></r:Description>
            </r:RDF>
            """
        var values = PresetValues()
        (values.light.exposure, values.saturation) = (1.25, -20)
        let expected = Read(name: "File name", group: nil, values: values, missing: [])
        XCTAssertEqual(try read(text), expected)
        XCTAssertEqual(try read("\u{FEFF}" + text), expected)
        let wide = try XCTUnwrap(text.replacingOccurrences(of: "UTF-8", with: "UTF-16").data(using: .utf16))
        XCTAssertEqual(
            LightroomPreset.read(wide, fileName: "File name.xmp"),
            .preset(name: "File name", group: nil, values: values, missing: []))
    }

    func testBlackAndWhite() throws {
        let grey = try read(xmp("""
            crs:ConvertToGrayscale="True" crs:GrayMixerRed="+10" crs:GrayMixerBlue="-35" crs:SaturationAdjustmentRed="+80"
            """)).values
        XCTAssertEqual(grey.look.blackAndWhite, .init(bands: [10, 0, 0, 0, 0, -35, 0, 0]))
        XCTAssertTrue(grey.mixer.isDefault, "Lightroom has one of the two mixers at a time")
        let profile = try read(xmp("", "<crs:Look crs:Name=\"Adobe Monochrome\"/>"))
        XCTAssertEqual(profile.values.look.blackAndWhite, .init())
        XCTAssertEqual(profile.missing, [])
        XCTAssertNil(try read(xmp("crs:ConvertToGrayscale=\"False\" crs:GrayMixerRed=\"+10\" crs:Vibrance=\"1\"")).values.look.blackAndWhite)
    }

    func testAnOlderProcess() throws {
        let old = try read(xmp("crs:ProcessVersion=\"5.7\" crs:Exposure=\"+0.75\" crs:Contrast=\"+40\" crs:Clarity=\"+16\"")).values
        XCTAssertEqual([old.light.exposure, old.light.contrast, old.look.clarity], [0.75, 15, 16])
        // Only what the file has: no contrast is not "25 less".
        XCTAssertEqual(try read(xmp("crs:ProcessVersion=\"5.7\" crs:Exposure=\"+0.75\"")).values.light.contrast, 0)
        XCTAssertEqual(try read(xmp("crs:Contrast=\"50\"")).values.light.contrast, 25)
        // A new file can have the old keys beside its own.
        let new = try read(xmp("crs:ProcessVersion=\"11.0\" crs:Exposure=\"+3\" crs:Contrast=\"+90\" crs:Contrast2012=\"+7\"")).values
        XCTAssertEqual([new.light.exposure, new.light.contrast], [0, 7])
        // The curve that every older file had is what "no curve" is now.
        let curve = list("ToneCurve", ["0, 0", "64, 40", "255, 255"])
        XCTAssertEqual(try read(xmp("crs:ProcessVersion=\"5.7\"", curve)).values.look.curve.count, 3)
        XCTAssertNil(LightroomPreset.read(
            Data(xmp("crs:ProcessVersion=\"5.7\" crs:ToneCurveName=\"Medium Contrast\"", curve).utf8), fileName: "a.xmp"))
    }

    /// The names of the settings count only when the file does not say how old it is.
    func testTheProcessVersionDecidesAlone() throws {
        let old = "crs:ProcessVersion=\"5.7\" crs:Exposure=\"+0.75\" crs:Contrast=\"+40\""
        let named = try read(xmp("\(old) crs:ToneCurveName2012=\"Linear\"")).values
        XCTAssertEqual([named.light.exposure, named.light.contrast], [0.75, 15])
        let straight = try read(xmp("\(old) crs:Vibrance=\"5\"", list("ToneCurvePV2012", ["0, 0", "255, 255"]))).values
        XCTAssertEqual([straight.light.exposure, straight.light.contrast, straight.vibrance], [0.75, 15, 5])
        // Then Lightroom does not use the newer settings either.
        let both = try read(xmp("""
            \(old) crs:Exposure2012="+3" crs:Highlights2012="-50" crs:Shadows2012="50" crs:Whites2012="9" crs:Blacks2012="9"
            crs:Clarity2012="9"
            """, list("ToneCurvePV2012", ["0, 20", "255, 255"]) + list("ToneCurvePV2012Red", ["0, 20", "255, 255"]))).values
        var expected = PresetValues()
        (expected.light.exposure, expected.light.contrast) = (0.75, 15)
        XCTAssertEqual(both, expected)
        XCTAssertEqual(try read(xmp("crs:Exposure=\"1\" crs:Exposure2012=\"2\"")).values.light.exposure, 2, "no version")
    }

    func testValuesOutOfRangeOrNoNumbers() throws {
        let values = try read(xmp("""
            crs:Exposure2012="+99" crs:Contrast2012="-500" crs:Highlights2012="80" crs:ParametricLights="+100"
            crs:Shadows2012="nan" crs:Whites2012="inf" crs:Blacks2012="a lot" crs:Sharpness="150" crs:GrainAmount="-5"
            crs:SplitToningShadowHue="900" crs:SplitToningShadowSaturation="400"
            """, list("ToneCurvePV2012", ["255, 300", "0, -20", "0, 12", "90"])
                + list("ToneCurvePV2012Green", ["0, 0", "x, 7"]) + list("ToneCurvePV2012Red", ["9, 12"]))).values
        XCTAssertEqual([values.light.exposure, values.light.contrast, values.light.highlights], [5, -100, 100])
        XCTAssertEqual([values.light.shadows, values.light.whites, values.light.blacks], [0, 0, 0])
        XCTAssertEqual(values.sharpness, 77, accuracy: 1e-9)
        XCTAssertEqual(values.look.grain, 0)
        XCTAssertEqual(values.look.toning.shadows, .init(hue: 360, saturation: 100))
        XCTAssertEqual(values.look.curve, [], "a curve with half a point is none")
        XCTAssertEqual(values.look.greenCurve, [])
        XCTAssertEqual(values.look.redCurve, [])
        let curve = try read(xmp("", list("ToneCurvePV2012", ["255, 300", "0, -20", "128, 40", "128, 90"]))).values.look.curve
        XCTAssertEqual(curve, [.init(x: 0, y: 0), .init(x: 128.0 / 255, y: 90.0 / 255), .init(x: 1, y: 1)], "rising, in range")
    }

    // MARK: Lua

    func testAnLrtemplateFile() throws {
        let preset = try read(#"""
            s = {
            	id = "2F1C6A0E-0000-4000-8000-000000000001", -- a comment
            	internalName = "Old film",
            	title = "$$$/My/Presets/OldFilm=Old \"film\"",
            	type = "Develop",
            	value = {
            		settings = {
            			ConvertToGrayscale = false,
            			Exposure2012 = -0.35,
            			Contrast2012 = 1.5e1,
            			["Highlights2012"] = -20,
            			ProcessVersion = "6.7",
            			HueAdjustmentOrange = 5,
            			ToneCurvePV2012 = {
            				0,
            				20,
            				255,
            				240,
            			},
            			ToneCurvePV2012Red = { 0, 0, 255, 255 },
            		},
            		uuid = "5D2C",
            	},
            	version = 0,
            }

            """#, "Folder/Another name.lrtemplate")
        var values = PresetValues()
        (values.light.exposure, values.light.contrast, values.light.highlights) = (-0.35, 15, -20)
        values.mixer[.orange].hue = 5
        values.look.curve = [.init(x: 0, y: 20.0 / 255), .init(x: 1, y: 240.0 / 255)]
        XCTAssertEqual(preset, Read(name: "Old \"film\"", group: nil, values: values, missing: []))
    }

    /// A template is data. What Lua would run is no preset.
    func testAnLrtemplateIsNeverRun() {
        let good = "s = { title = \"A\", value = { settings = { Vibrance = 5 } } }"
        XCTAssertNotNil(LightroomPreset.read(Data(good.utf8), fileName: "a.lrtemplate"))
        for text in [
            "s = { title = \"A\", value = { settings = { Vibrance = os.execute(\"rm\") } } }",
            "s = { value = { settings = { Vibrance = 2 + 3 } } }",
            "s = { value = { settings = (function() return { Vibrance = 5 } end)() } }",
            good + "\nos.exit()", "x = 1 " + good, "return " + good,
            "s = { value = { settings = { Vibrance = 5 } }", "s = { value = { settings = { Vibrance = \"5 } } }", "s = ", "s",
            "s = " + String(repeating: "{", count: 500_000),
            "s = { type = \"Export\", value = { format = \"JPEG\" } }",
        ] {
            XCTAssertNil(LightroomPreset.read(Data(text.utf8), fileName: "a.lrtemplate"), String(text.prefix(80)))
        }
    }

    // MARK: What Album leaves out

    func testWhatIsMissing() throws {
        let one = "crs:Vibrance=\"5\""
        func missing(_ attributes: String = "", _ elements: String = "") throws -> [String] {
            try read(xmp("\(one) \(attributes)", elements)).missing
        }
        XCTAssertEqual(try missing(), [])
        XCTAssertEqual(try missing("", "<crs:Look crs:Name=\"Vintage 07\"/>"), ["an Adobe profile"])
        XCTAssertEqual(try missing("", "<crs:Look><rdf:Description crs:Name=\"Camera Portrait\"/></crs:Look>"), ["an Adobe profile"])
        for name in ["Adobe Color", "Adobe Standard", "Adobe Monochrome", ""] {
            XCTAssertEqual(try missing("", "<crs:Look crs:Name=\"\(name)\"/>"), [], name)
        }
        let mask = "<rdf:Description crs:CorrectionAmount=\"1\" crs:LocalExposure2012=\"0.4\"/>"
        XCTAssertEqual(try missing("", list("MaskGroupBasedCorrections", [mask])), ["a mask"])
        XCTAssertEqual(try missing("", list("GradientBasedCorrections", [mask])), ["a mask"])
        XCTAssertEqual(try missing("", "<crs:MaskGroupBasedCorrections><rdf:Seq/></crs:MaskGroupBasedCorrections>"), [])
        XCTAssertEqual(try missing("", list("PointColors", ["12.5, 0.4, 0.3, 1.0"])), ["point colour"])
        XCTAssertEqual(try missing("", list("PointColors", ["-1.000000, -1.000000"])), [])
        XCTAssertEqual(try missing("crs:ShadowTint=\"0\" crs:RedHue=\"0\" crs:BlueSaturation=\"0\""), [])
        for key in ["ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"] {
            XCTAssertEqual(try missing("crs:\(key)=\"-7\""), ["camera calibration"], key)
        }
        XCTAssertEqual(
            try missing("crs:RedHue=\"3\"", list("PointColors", ["1, 2"]) + list("MaskGroupBasedCorrections", [mask])
                + "<crs:Look crs:Name=\"Vintage 07\"/>"),
            ["an Adobe profile", "a mask", "point colour", "camera calibration"])
        // The change of a mask is not one of the photo.
        XCTAssertEqual(try read(xmp(one, list("MaskGroupBasedCorrections", [mask]))).values.light.exposure, 0)
        // A preset of which nothing is left says why.
        let nothing = try read(xmp("", list("MaskGroupBasedCorrections", [mask])))
        XCTAssertTrue(nothing.values.isDefault)
        XCTAssertEqual(nothing.missing, ["a mask"])
    }

    /// Alone in a file, each of these gives a preset that does nothing and says why.
    func testSettingsWithoutAPlaceInAlbumAreNamed() throws {
        func missing(_ attributes: String, _ elements: String = "") throws -> [String] {
            let preset = try read(xmp(attributes, elements))
            XCTAssertTrue(preset.values.isDefault, attributes)
            return preset.missing
        }
        func changesNothing(_ attributes: String) {
            XCTAssertNil(LightroomPreset.read(Data(xmp(attributes).utf8), fileName: "a.xmp"), attributes)
        }
        let profile = ["an Adobe profile"], balance = ["a fixed white balance"], sliders = ["sliders of an old Lightroom version"]
        XCTAssertEqual(try missing("crs:CameraProfile=\"Camera Vivid\""), profile)
        XCTAssertEqual(try missing("crs:CameraProfile=\"Camera Vivid\"", "<crs:Look crs:Name=\"Vintage 07\"/>"), profile, "once")
        for name in ["Adobe Standard", "Adobe Color", "Embedded", ""] { changesNothing("crs:CameraProfile=\"\(name)\"") }
        XCTAssertEqual(try read(xmp("crs:CameraProfile=\"Adobe Monochrome\"")).values.look.blackAndWhite, .init())

        XCTAssertEqual(try missing("crs:WhiteBalance=\"Custom\" crs:Temperature=\"4800\" crs:Tint=\"+6\""), balance)
        XCTAssertEqual(try missing("crs:WhiteBalance=\"Daylight\" crs:Tint=\"+6\""), balance)
        XCTAssertEqual(try missing("crs:Temperature=\"4800\""), balance)
        changesNothing("crs:WhiteBalance=\"As Shot\" crs:Temperature=\"4800\" crs:Tint=\"+6\"")
        changesNothing("crs:WhiteBalance=\"Custom\"")

        for slider in ["FillLight=\"20\"", "HighlightRecovery=\"15\"", "Brightness=\"80\"", "Brightness=\"0\"", "Shadows=\"12\""] {
            XCTAssertEqual(try missing("crs:ProcessVersion=\"5.0\" crs:\(slider)"), sliders, slider)
            XCTAssertEqual(try missing("crs:\(slider)"), sliders, "\(slider), a file without a version")
            changesNothing("crs:ProcessVersion=\"11.0\" crs:\(slider)")
        }
        changesNothing("""
            crs:ProcessVersion="5.0" crs:FillLight="0" crs:HighlightRecovery="0" crs:Brightness="+50" crs:Shadows="5" crs:Contrast="+25"
            """)
        XCTAssertEqual(
            try missing("""
                crs:ProcessVersion="5.0" crs:FillLight="9" crs:Shadows="9" crs:CameraProfile="Camera Vivid" crs:WhiteBalance="Custom"
                crs:Temperature="4800" crs:RedHue="3"
                """),
            ["an Adobe profile", "camera calibration", "a fixed white balance", "sliders of an old Lightroom version"])
    }

    func testAProfileIsRefused() {
        for (attributes, elements, name) in [
            ("crs:PresetType=\"Look\" crs:Vibrance=\"5\"", words("Name", "Modern 03"), "Modern 03"),
            ("crs:RGBTable=\"0A1B\" crs:Vibrance=\"5\"", "", "File"),
        ] {
            XCTAssertEqual(
                LightroomPreset.read(Data(xmp(attributes, elements).utf8), fileName: "File.xmp"), .profile(name: name))
        }
    }

    // MARK: Names

    func testNames() throws {
        XCTAssertEqual(try read(xmp("crs:Vibrance=\"5\""), "/a/b/My look 2.0.XMP").name, "My look 2.0")
        XCTAssertEqual(try read(xmp("crs:Vibrance=\"5\"", words("Name", " \n ") + words("Group", " "))).name, "File name")
        XCTAssertNil(try read(xmp("crs:Vibrance=\"5\"", words("Group", " "))).group)
        XCTAssertEqual(try read(xmp("crs:Vibrance=\"5\"", words("Name", "Two\n   lines"))).name, "Two lines")
        XCTAssertEqual(try read(xmp("crs:Vibrance=\"5\"", words("Name", String(repeating: "a", count: 5000)))).name.count, 100)
    }

    // MARK: Files that are no presets

    func testFilesThatAreNoPresets() throws {
        let good = xmp("crs:Vibrance=\"5\"", words("Name", "A") + list("ToneCurvePV2012", ["0, 9", "255, 250"]))
        XCTAssertNotNil(LightroomPreset.read(Data(good.utf8), fileName: "a.xmp"))
        func isNone(_ data: Data, _ what: String, line: UInt = #line) {
            XCTAssertNil(LightroomPreset.read(data, fileName: "a.xmp"), what, line: line)
        }
        isNone(Data(), "empty")
        isNone(Data("   \n".utf8), "blank")
        // Cut anywhere: never a preset with only the first part.
        let bytes = Data(good.utf8)
        for length in stride(from: 1, to: bytes.count - 1, by: 3) { isNone(bytes.prefix(length), "cut at \(length)") }
        isNone(Data(xmp().utf8), "a sidecar without values")
        let camera = "xmlns:tiff=\"http://ns.adobe.com/tiff/1.0/\" tiff:Make=\"Panasonic\""
        isNone(Data(xmp("\(camera) crs:Sharpness=\"40\" crs:Exposure2012=\"0.00\"").utf8), "a sidecar whose values change nothing")
        isNone(Data("<html><body>Vibrance 5</body></html>".utf8), "another XML file")
        isNone(Data((0..<100_000).map { _ in UInt8.random(in: 0...255) }), "noise")
        isNone(Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 0, count: 5000)), "a picture")
        isNone(Data(xmp("crs:Vibrance=\"5\"", String(repeating: " ", count: 10_000_000)).utf8), "10 MB")
        let deep = String(repeating: "<a>", count: 100_000) + String(repeating: "</a>", count: 100_000)
        isNone(Data(xmp("crs:Vibrance=\"5\"", deep).utf8), "very deep")
    }

    /// A file can name another file or an address: neither is ever opened.
    func testAnEntityInTheXMLIsNoPreset() throws {
        let folder = try temporaryFolder()
        let secret = folder.appendingPathComponent("secret.txt")
        try Data("77".utf8).write(to: secret)
        let listener = try Listener()
        defer { listener.stop() }
        let body = xmp("", "<crs:Vibrance>5</crs:Vibrance><crs:Saturation>&e;</crs:Saturation>")
        // Each word is ten times the one before it.
        let bomb = zip("abcdfghij", "bcdfghije").map { before, name -> String in
            let ten = String(repeating: "&\(before);", count: 10)
            return "<!ENTITY \(name) \"\(ten)\">"
        }.joined()
        for (what, type) in [
            ("a file", "<!DOCTYPE x [<!ENTITY e SYSTEM \"\(secret.absoluteString)\">]>"),
            ("an address", "<!DOCTYPE x [<!ENTITY e SYSTEM \"http://127.0.0.1:\(listener.port)/e\">]>"),
            ("a type from an address", "<!DOCTYPE x SYSTEM \"http://127.0.0.1:\(listener.port)/x.dtd\">"),
            ("a parameter", "<!DOCTYPE x [<!ENTITY % p SYSTEM \"http://127.0.0.1:\(listener.port)/p\"> %p;]>"),
            ("a word of its own", "<!DOCTYPE x [<!ENTITY e \"9\">]>"),
            ("a bomb", "<!DOCTYPE x [<!ENTITY a \"99999999\">\(bomb)]>"),
        ] {
            let start = ContinuousClock.now
            XCTAssertNil(LightroomPreset.read(Data((type + body).utf8), fileName: "a.xmp"), what)
            XCTAssertNil(LightroomPreset.read(try XCTUnwrap((type + body).data(using: .utf16)), fileName: "a.xmp"), what)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), what)
        }
        XCTAssertEqual(listener.connections, 0)
    }

    /// Text in which the bytes of "<!DOCTYPE" are others. Without a document type, too: only UTF-8 and UTF-16 are XMP.
    func testAnEntityInARareEncodingIsNoPreset() throws {
        let body = xmp("", "<crs:Vibrance>5</crs:Vibrance><crs:Saturation>&e;</crs:Saturation>")
        for type in ["<!DOCTYPE x [<!ENTITY e \"9\">]>", "<!DOCTYPE x [<!ENTITY e SYSTEM \"file:///etc/hosts\">]>"] {
            func isNone(_ data: Data?, _ what: String) throws {
                XCTAssertNil(LightroomPreset.read(try XCTUnwrap(data), fileName: "a.xmp"), "\(what) \(type)")
            }
            let ibm = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EBCDIC_CP037.rawValue))
            try isNone(
                ("<?xml version=\"1.0\" encoding=\"IBM037\"?>" + type + body).data(using: String.Encoding(rawValue: ibm)), "IBM037")
            let seven = (type + body).replacingOccurrences(of: "&", with: "+ACY-").replacingOccurrences(of: "<", with: "+ADw-")
            let head = "<?xml version=\"1.0\" encoding=\"UTF-7\"?>"
            try isNone(Data((head + seven).utf8), "UTF-7")
            try isNone(Data(("<?xml version=\"1.0\"?>" + head + seven).utf8), "UTF-7, said second")
            try isNone((type + body).data(using: .utf16LittleEndian), "UTF-16 without its mark")
        }
    }

    /// The time of the parser grows with the square of the number of attributes in a tag: 22 seconds for a file full of them.
    func testATagWithVeryManyAttributesIsNoPreset() {
        func attributes(_ count: Int) -> String { (0..<count).map { "a\($0)=\"\"" }.joined(separator: " ") }
        // A ">" in a text does not end the tag.
        let first = "crs:Vibrance=\"5\" crs:Note='\">'"
        for count in [6000, 60_000, 250_000] {
            let start = ContinuousClock.now
            XCTAssertNil(LightroomPreset.read(Data(xmp("\(first) \(attributes(count))").utf8), fileName: "a.xmp"), "\(count)")
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "\(count)")
        }
        XCTAssertNotNil(LightroomPreset.read(Data(xmp("\(first) \(attributes(1000))").utf8), fileName: "a.xmp"))
    }

    /// A profile has its table in one attribute, and a preset that is built on a profile has it in its `Look`.
    func testAVeryLongValueIsNoProblem() throws {
        // As in a real table, "=" and ">" are in the text.
        let table = "crs:Table_0A1B=\"\(String(repeating: "k3=/'>x", count: 150_000))\""
        XCTAssertGreaterThan(table.utf8.count, 1_000_000)
        let profile = xmp("crs:PresetType=\"Look\" crs:RGBTable=\"0A1B\" \(table)", words("Name", "Modern 03"))
        XCTAssertEqual(LightroomPreset.read(Data(profile.utf8), fileName: "a.xmp"), .profile(name: "Modern 03"))

        // The same table as an element.
        let element = "<crs:Table_0A1B>\(String(repeating: "k3=/'x", count: 150_000))</crs:Table_0A1B>"
        XCTAssertEqual(
            LightroomPreset.read(Data(xmp("crs:PresetType=\"Look\"", element).utf8), fileName: "File.xmp"), .profile(name: "File"))

        let preset = try read(xmp("crs:PresetType=\"Normal\" crs:Exposure2012=\"+0.50\"", """
            <crs:Look><rdf:Description crs:Name="Vintage 07" crs:Amount="1">
             <crs:Parameters><rdf:Description crs:Exposure2012="+4.00" crs:RGBTable="0A1B" \(table)/></crs:Parameters>
            </rdf:Description></crs:Look>
            """))
        XCTAssertEqual(preset.values.light.exposure, 0.5)
        XCTAssertEqual(preset.missing, ["an Adobe profile"])
    }

    // MARK: Finding the files

    func testFilesInFolders() throws {
        let folder = try temporaryFolder()
        func add(_ path: String, _ size: Int = 10) throws {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: url)
        }
        try add("Pack/Film 10.xmp")
        try add("Pack/Film 2.XMP")
        try add("Pack/Deep/er/Old.lrtemplate")
        try add("Pack/Read me.txt")
        try add("Pack/._Film 2.xmp")
        try add("Pack/Large.xmp", LightroomPreset.mostBytes + 1)
        try add("Pack/Full.xmp", LightroomPreset.mostBytes)
        try add("Single.xmp")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Pack/Folder.xmp"), withIntermediateDirectories: true)

        func names(_ paths: [String]) -> [String] {
            LightroomPreset.files(in: paths.map { folder.appendingPathComponent($0) }).map(\.lastPathComponent)
        }
        let pack = ["Old.lrtemplate", "Film 2.XMP", "Film 10.xmp", "Full.xmp"]
        XCTAssertEqual(names(["Pack"]), pack)
        XCTAssertEqual(names(["Single.xmp", "Pack", "Pack/Film 10.xmp"]), pack + ["Single.xmp"], "each file once")
        XCTAssertEqual(names(["Pack/Read me.txt", "Pack/Large.xmp", "Nowhere", "Nowhere.xmp"]), [])

        for index in 0..<2010 { try add("Many/\(index).xmp", 0) }
        XCTAssertEqual(names(["Many"]).count, 2000)
        try add("A.xmp")
        XCTAssertEqual(names(["A.xmp", "Many"]).first, "A.xmp")
        XCTAssertFalse(names(["Many", "A.xmp"]).contains("A.xmp"), "it looks no further than the limit")
    }

    func testFindingFilesStopsWithItsTask() async throws {
        let folder = try temporaryFolder()
        try Data(count: 10).write(to: folder.appendingPathComponent("A.xmp"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return LightroomPreset.files(in: [folder])
        }
        let found = await task.value
        XCTAssertEqual(found, [])
        XCTAssertEqual(LightroomPreset.files(in: [folder]).count, 1)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lightroom-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}

/// A port on this Mac that counts who connects.
private final class Listener {
    let port: UInt16
    private let socket: Int32

    init() throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let handle = socket
        let isOpen = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(handle, $0, length) == 0 && listen(handle, 8) == 0 && getsockname(handle, $0, &length) == 0
            }
        }
        guard isOpen, fcntl(handle, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
    }

    /// The connections since the last look.
    var connections: Int {
        var count = 0
        while case let handle = accept(socket, nil, nil), handle >= 0 {
            count += 1
            close(handle)
        }
        return count
    }

    func stop() { close(socket) }
}
