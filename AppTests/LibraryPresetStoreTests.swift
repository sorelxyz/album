import Foundation
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The presets of a real catalog, and real files (`PresetListTests` has the list itself).
@MainActor
final class LibraryPresetStoreTests: XCTestCase {
    private var folder: URL!
    private var environment: AppEnvironment!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "presets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "pack/deep"), withIntermediateDirectories: true)
        let sample = folder.appending(path: "sample.sqlite")
        _ = try Catalog(path: sample)
        environment = AppEnvironment(engine: PreviewEngine(
            library: try PreviewLibrary(copying: sample, thumbnails: folder, to: folder.appending(path: "library"))))
    }

    override func tearDown() async throws {
        environment = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func write(_ settings: String, name: String, to path: String) throws {
        let text = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:ProcessVersion="11.0" \(settings)>
        <crs:Name><rdf:Alt><rdf:li xml:lang="x-default">\(name)</rdf:li></rdf:Alt></crs:Name>
        </rdf:Description></rdf:RDF></x:xmpmeta>
        """
        try Data(text.utf8).write(to: folder.appending(path: path))
    }

    func testAFolderOfFilesComesIntoTheLibraryAndGoesAgain() async throws {
        try write(#"crs:PresetType="Normal" crs:Exposure2012="+0.50" crs:Contrast2012="+20""#, name: "Harbour", to: "pack/one.xmp")
        try write(#"crs:PresetType="Normal" crs:Vibrance="+30""#, name: "Late sun", to: "pack/deep/two.xmp")
        try write(#"crs:PresetType="Look""#, name: "Portra", to: "pack/profile.xmp")
        try Data("not a preset".utf8).write(to: folder.appending(path: "pack/broken.lrtemplate"))
        let presets = environment.presets

        await presets.importFiles([folder.appending(path: "pack")])
        XCTAssertEqual(environment.toasts.current?.text, "2 presets are in. Album cannot use 2 others.")
        XCTAssertEqual(presets.stored.map(\.name), ["Harbour", "Late sun"])
        XCTAssertEqual(presets.stored.first?.values.light.exposure, 0.5)
        XCTAssertEqual(presets.groups.last?.presets.count, 8, "None and the seven of Album")

        // They are in the catalog, not only in the list.
        let again = PresetsModel(
            store: LibraryPresetStore(catalog: { [environment] in environment?.catalog }, engine: environment.engine),
            toasts: ToastCenter(), defaults: nil)
        await again.load()
        XCTAssertEqual(again.stored, presets.stored)

        await presets.delete(try XCTUnwrap(presets.stored.first))
        await again.load()
        XCTAssertEqual(again.stored.map(\.name), ["Late sun"])
    }

    func testWhatAFileAlsoAsksForIsNamed() async throws {
        try write(
            #"crs:PresetType="Normal" crs:WhiteBalance="Custom" crs:Temperature="5200" crs:Tint="4""#, name: "Fixed", to: "fixed.xmp")
        await environment.presets.importFiles([folder.appending(path: "fixed.xmp")])
        XCTAssertEqual(environment.toasts.current?.text, "This preset has only a fixed white balance. Album cannot use it.")
        XCTAssertTrue(environment.presets.stored.isEmpty)
    }

    func testSavingAnEditGivesTheSamePicture() async throws {
        var recipe = EditRecipe()
        recipe.light.contrast = 20
        recipe.preset = AppliedPreset(try XCTUnwrap(AlbumPresets.all.first), amount: 60)
        let info = EditPreviewRenderer.Info(
            isRAW: true, size: CGSize(width: 6000, height: 4000), asShotTemperature: 5000, asShotTint: 3,
            supportsLensCorrection: true)
        let values = try XCTUnwrap(environment.presets.values(toSave: recipe, info: info))
        await environment.presets.save(name: "Mine", values: values)
        let saved = try XCTUnwrap(environment.presets.stored.first)
        var other = EditRecipe()
        other.preset = AppliedPreset(saved)
        let one = recipe.resolved(asShotTemperature: 5000, asShotTint: 3), two = other.resolved(asShotTemperature: 5000, asShotTint: 3)
        XCTAssertEqual(one.recipe.light.contrast, two.recipe.light.contrast, accuracy: 0.01)
        XCTAssertEqual(one.look, two.look)
    }
}
