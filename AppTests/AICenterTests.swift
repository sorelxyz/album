import CoreGraphics
import Foundation
import ImageIO
import RollAI
import RollCore
import RollEngine
import Synchronization
import UniformTypeIdentifiers
import XCTest
@testable import Roll

/// From the question to the call of the engine: the start picture, the file, and what is told.
@MainActor
final class AICenterTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "AICenterTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: folder) }

    private func jpeg(_ name: String, width: Int, height: Int, space: CFString = CGColorSpace.sRGB) throws -> URL {
        let url = folder.appending(path: name)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: space)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(colorSpace: CGColorSpace(name: space)!, components: [0.8, 0.3, 0.2, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    // MARK: Start picture

    func testTheStartPictureHasTheCropAtFullSize() async throws {
        let url = try jpeg("a.jpg", width: 1200, height: 800)
        let whole = try await AIStartPicture.load(url: url, recipe: EditRecipe())
        XCTAssertEqual([whole.width, whole.height], [1200, 800])
        XCTAssertEqual(whole.colorSpace?.name, CGColorSpace.sRGB)

        var recipe = EditRecipe()
        recipe.crop.enabled = true
        recipe.crop.rect = CropRect(x: 0.25, y: 0, width: 0.5, height: 1)
        let part = try await AIStartPicture.load(url: url, recipe: recipe)
        XCTAssertEqual([part.width, part.height], [600, 800])
    }

    func testAPhotoWithWideColoursStaysInDisplayP3() async throws {
        let url = try jpeg("p3.jpg", width: 600, height: 400, space: CGColorSpace.displayP3)
        let picture = try await AIStartPicture.load(url: url, recipe: EditRecipe())
        XCTAssertEqual(picture.colorSpace?.name, CGColorSpace.displayP3)
    }

    func testAFileThatIsNoPicture() async throws {
        let url = folder.appending(path: "b.jpg")
        try Data("no picture".utf8).write(to: url)
        do {
            _ = try await AIStartPicture.load(url: url, recipe: EditRecipe())
            XCTFail("it has no picture")
        } catch {
            XCTAssertEqual(error as? AIEditError, .unreadablePicture)
        }
    }

    // MARK: Through the engine

    /// A catalog file with one photo, and an engine that records its calls.
    private func environment(key: String? = "sk-or-test-0123456789-4f2a") async throws -> (AppEnvironment, StubEngine, Int64) {
        let file = folder.appending(path: "catalog.sqlite")
        let catalog = try Catalog(path: file)
        let photo = try catalog.insertAsset(Asset(
            contentHash: "h1", originalName: "A.JPG", kind: .photo, captureDate: Date(timeIntervalSince1970: 1_700_000_000),
            byteSize: 10, pixelWidth: 1200, pixelHeight: 800, remoteID: "r1"), subjects: [], collections: [])
        let engine = StubEngine()
        let original = try jpeg("original.jpg", width: 1200, height: 800)
        engine.state.withLock { $0.original = original }
        let environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: file, thumbnails: folder.appending(path: "thumbs")))
        environment.ai = AICenter(
            environment: environment, keys: InMemoryKeyStore(key: key.flatMap(OpenRouterKey.init)),
            model: { _ in PreviewImageModel(delay: .milliseconds(1)) })
        return (environment, engine, try XCTUnwrap(photo.id))
    }

    private func calls(_ engine: StubEngine, _ start: String) -> [String] {
        engine.state.withLock { $0.libraryCalls }.filter { $0.hasPrefix(start) }
    }

    func testAQuestionGoesToTheEngineAndLeavingReleasesIt() async throws {
        let (environment, engine, id) = try await environment()
        let session = try XCTUnwrap(environment.ai.open(assetID: id))
        XCTAssertEqual(session.pictures.map(\.id), [id])
        await session.lookForKey()
        XCTAssertTrue(session.hasKey)
        session.text = "make it red"
        session.send()
        await session.settle()
        XCTAssertEqual(calls(engine, "AI edit"), ["AI edit of \(id): make it red"])
        XCTAssertTrue(environment.ai.holdsEdits)
        environment.ai.close(session)
        await session.settle()
        XCTAssertEqual(calls(engine, "release"), ["release \(id + 1_000)"])
        XCTAssertFalse(environment.ai.holdsEdits)
    }

    func testTheEndOfTheAppReleasesWhatIsHeld() async throws {
        let (environment, engine, id) = try await environment()
        let session = try XCTUnwrap(environment.ai.open(assetID: id))
        session.text = "make it red"
        session.send()
        await session.settle()
        XCTAssertTrue(environment.ai.holdsEdits)
        await environment.ai.releaseAll()
        XCTAssertEqual(calls(engine, "release"), ["release \(id + 1_000)"])
        XCTAssertFalse(environment.ai.holdsEdits)
    }

    func testAnAnswerAfterLeavingIsAMessageWithShow() async throws {
        let (environment, _, id) = try await environment()
        let session = try XCTUnwrap(environment.ai.open(assetID: id))
        session.text = "make it red"
        session.send()
        environment.ai.close(session)
        await session.settle()
        XCTAssertEqual(environment.toasts.current?.text, "The AI edit is ready")
        XCTAssertEqual(environment.toasts.current?.action?.title, "Show")
        environment.toasts.current?.action?.run()
        guard case .photo(id + 1_000, _) = environment.route else { return XCTFail("\(environment.route)") }
    }

    /// The black screen opens again before the answer: it is the same work.
    func testTheSameSessionWhileItWorks() async throws {
        let (environment, _, id) = try await environment()
        let session = try XCTUnwrap(environment.ai.open(assetID: id))
        session.text = "make it red"
        session.send()
        environment.ai.close(session)
        XCTAssertTrue(try XCTUnwrap(environment.ai.open(assetID: id)) === session)
        XCTAssertTrue(session.isOpen)
        await session.settle()
        XCTAssertNil(environment.toasts.current)
    }

    func testWithoutAKeyNothingIsAsked() async throws {
        let (environment, engine, id) = try await environment(key: nil)
        let session = try XCTUnwrap(environment.ai.open(assetID: id))
        await session.lookForKey()
        XCTAssertEqual(session.question, .needsKey)
        session.text = "make it red"
        session.send()
        await session.settle()
        XCTAssertEqual(calls(engine, "AI edit"), [])
    }

    /// Tests and unknown engines never touch the keychain, and the preview needs no network.
    func testOnlyARealEngineHasTheKeychain() throws {
        XCTAssertTrue(AICenter(environment: AppEnvironment(engine: StubEngine())).keys is InMemoryKeyStore)
        let preview = AICenter(environment: AppEnvironment(engine: PreviewEngine()))
        XCTAssertTrue(preview.keys is InMemoryKeyStore)
        XCTAssertNotNil(try preview.keys.lastFour())
    }
}
