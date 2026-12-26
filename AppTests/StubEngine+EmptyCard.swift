import RollEngine
@testable import Roll

// MARK: - Empty card

extension StubEngine {
    func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult { throw Unused() }
}
