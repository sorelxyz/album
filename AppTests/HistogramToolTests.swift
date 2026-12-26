import RollCore
import SwiftUI
import XCTest
@testable import Roll

/// The histogram as a tool: five zones, each moves its slider.
@MainActor
final class HistogramToolTests: XCTestCase {
    private func model() async -> EditPanelModel {
        let model = EditPanelModel(assetID: 7, service: EditPanelModelTests.FakeEdits(), defaults: nil)
        await model.load()
        return model
    }

    func testTheZones() {
        let places: [(Double, HistogramZone)] = [
            (-0.1, .blacks), (0, .blacks), (0.09, .blacks), (0.11, .shadows), (0.29, .shadows), (0.31, .exposure), (0.5, .exposure),
            (0.69, .exposure), (0.71, .highlights), (0.89, .highlights), (0.91, .whites), (1, .whites), (1.2, .whites),
        ]
        for (x, zone) in places { XCTAssertEqual(HistogramZone.at(x), zone, "\(x)") }
        XCTAssertEqual(HistogramZone.allCases.map(\.title), ["Blacks", "Shadows", "Exposure", "Highlights", "Whites"])
    }

    /// 100 points are 50, and one stop of exposure.
    func testDragInEachZone() async {
        for (x, keyPath, expected) in [
            (0.05, \EditRecipe.light.blacks, 50.0), (0.2, \.light.shadows, 50), (0.5, \.light.exposure, 1),
            (0.8, \.light.highlights, 50), (0.95, \.light.whites, 50),
        ] {
            let model = await model()
            var drag = HistogramDrag(at: x, model: model)
            drag.move(by: 40, model: model)
            drag.move(by: 100, model: model)
            XCTAssertEqual(model.recipe[keyPath: keyPath], expected, "\(x)")
            XCTAssertEqual(model.recipe.changeCount(.light), 1, "only this slider moves")
            // Out of the zone it stays the slider of the start, and it starts from the value that was there.
            drag.end(model: model)
            var second = HistogramDrag(at: x, model: model)
            second.move(by: -200, model: model)
            second.end(model: model)
            XCTAssertEqual(model.recipe[keyPath: keyPath], -expected)
            model.undo()
            XCTAssertEqual(model.recipe[keyPath: keyPath], expected, "one drag is one step")
            // It ends at the end of the slider.
            var far = HistogramDrag(at: x, model: model)
            far.move(by: 5000, model: model)
            far.end(model: model)
            XCTAssertEqual(model.recipe[keyPath: keyPath], expected == 1 ? 5 : 100)
            HistogramZone.at(x).reset(model)
            XCTAssertEqual(model.recipe, EditRecipe())
        }
    }

    func testTheShapeOfTheBins() {
        let size = CGRect(x: 0, y: 0, width: 260, height: 88)
        XCTAssertTrue(HistogramShape(bins: []).path(in: size).isEmpty)
        let path = HistogramShape(bins: [0, 1, 0.5, 2]).path(in: size)
        XCTAssertEqual(path.boundingRect.width, 260, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(path.boundingRect.minY, 0, "a spike stays inside")
        XCTAssertTrue(path.contains(CGPoint(x: 87, y: 60)), "the high bin")
        XCTAssertFalse(path.contains(CGPoint(x: 2, y: 60)), "the empty one")
    }

    func testTheMarksOfWhatIsLost() {
        XCTAssertFalse(HistogramView.isLost(0.002))
        XCTAssertTrue(HistogramView.isLost(0.01))
    }
}
