import Foundation
import RollCore
@testable import RollEngine
import RollIngest
import XCTest

final class LocationTests: XCTestCase {
    /// The location is the user's own note: the search has it, and nothing that leaves Album.
    func testALocationIsFoundAndNotExported() async throws {
        let place = "Casa Bunicii"
        let share = try ShareHarness(self)
        let engine = try share.start()
        let photo = try share.add("A.JPG", ShareHarness.jpeg(shade: 0.3))
        let video = try share.add("B.MP4", Data("a video".utf8), kind: .video, to: nil)
        let events = engine.events()
        try await engine.setLocation(assetIDs: [photo, video], place: " \(place) ")
        let event = await events.first { _ in true }
        XCTAssertEqual(event, .assetsChanged)
        XCTAssertEqual(try Set(engine.catalog.search(SearchQuery(text: "bunicii")).compactMap(\.id)), [photo, video])

        // The JPG export, with the location of the camera in it.
        let original = try XCTUnwrap(engine.catalog.asset(id: photo)?.localPath)
        let exported = try await PhotoExporter(url: URL(fileURLWithPath: original))
            .jpeg(recipe: EditRecipe(), longEdge: nil, keepsLocation: true)
        XCTAssertFalse(contains(exported, place))

        // Everything that a visitor of a link can read.
        let opened = try await share.open(share.share().url)
        let item = try XCTUnwrap(opened.list.items.first)
        XCTAssertEqual(item.name, "A.jpg")
        for data in try [JSONEncoder().encode(opened.list), opened.file(item.preview), opened.file(item.jpg)] {
            XCTAssertFalse(contains(data, place))
        }

        try await engine.setLocation(assetIDs: [photo], place: "")
        XCTAssertNil(try engine.catalog.asset(id: photo)?.place)
    }

    private func contains(_ data: Data, _ text: String) -> Bool {
        data.range(of: Data(text.utf8)) != nil || data.range(of: text.data(using: .utf16LittleEndian)!) != nil
    }
}
