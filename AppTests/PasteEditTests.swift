import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// ⌘C and ⌘V in the library, on a page in a window that never shows.
@MainActor
final class PasteEditTests: XCTestCase {
    private var engine: StubEngine!
    private var environment: AppEnvironment!
    private var library: LibraryViewController!
    private var window: MainWindow!

    private var toast: String? { environment.toasts.current?.text }
    private var edits: [Int64: EditRecipe] { engine.state.withLock { $0.edits } }
    private var saves: [Int] { engine.state.withLock { $0.savedEdits } }

    private func photo(_ id: Int64, kind: MediaKind = .photo) -> Asset {
        Asset(
            id: id, contentHash: "hash\(id)", originalName: "P\(id).RW2", kind: kind,
            captureDate: Date(timeIntervalSince1970: 1_797_000_000 - Double(id) * 3600), timeZoneOffsetSeconds: 0, byteSize: 1,
            pixelWidth: 3000, pixelHeight: 2000, durationSeconds: kind == .video ? 12 : nil, remoteID: "r\(id)", localPath: "/x")
    }

    private func open(_ assets: [Asset], edits: [Int64: EditRecipe] = [:], query: SearchQuery = SearchQuery()) async throws {
        engine = StubEngine()
        engine.state.withLock { $0.edits = edits }
        environment = AppEnvironment(engine: engine)
        library = LibraryViewController(environment: environment, query: query)
        library.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        window = MainWindow(contentRect: library.view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        (window.toasts, window.pastes) = (environment.toasts, environment.pastes)
        window.contentView = library.view
        library.view.layoutSubtreeIfNeeded()
        // The page reads the empty catalog first; that must not take the photos away later.
        try await waitFor { library.emptyTitle != nil }
        library.show(LibraryContent(assets: assets))
        library.view.layoutSubtreeIfNeeded()
    }

    private func choose(_ items: Int...) {
        library.clearSelection()
        for item in items { library.gridClicked(item, onCheck: true, modifiers: []) }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    private func exposure(_ value: Double, turned: Bool = false) -> EditRecipe {
        var recipe = EditRecipe()
        recipe.light.exposure = value
        if turned { recipe.crop.quarterTurns = 1 }
        return recipe
    }

    /// Edit > Copy and Edit > Paste, as the menu sends them: to the grid, and up from there.
    private func canPress(_ action: Selector) -> Bool {
        guard let target = library.gridView.supplementalTarget(forAction: action, sender: nil) as? NSObject
            ?? sequence(first: library.gridView as NSResponder, next: \.nextResponder).first(where: { $0.responds(to: action) })
        else { return false }
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        return (target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
    }

    private func press(_ action: Selector) { library.gridView.tryToPerform(action, with: nil) }
    private let copy = #selector(NSText.copy(_:)), paste = #selector(NSText.paste(_:))

    // MARK: Copy

    func testCopyTakesTheEditOfTheClickedPhoto() async throws {
        try await open((1...4).map { photo($0) }, edits: [1: exposure(1), 3: exposure(3, turned: true)])
        XCTAssertFalse(canPress(copy))
        choose(0)
        XCTAssertTrue(canPress(copy))
        XCTAssertFalse(canPress(paste), "nothing is copied yet")
        press(copy)
        try await waitFor { toast == "Edit copied" }
        XCTAssertEqual(environment.editClipboard.recipe, exposure(1))
        XCTAssertTrue(canPress(paste))

        environment.toasts.dismiss()
        choose(0, 2)
        press(copy)
        try await waitFor { toast == "Edit copied" }
        XCTAssertEqual(environment.editClipboard.recipe, exposure(3), "the one that was clicked last, without its crop")
    }

    func testNothingToCopy() async throws {
        var turned = EditRecipe()
        turned.crop.quarterTurns = 1
        try await open([photo(1), photo(2), photo(3, kind: .video)], edits: [2: turned])
        environment.editClipboard.recipe = exposure(1)
        for item in 0..<2 {
            environment.toasts.dismiss()
            choose(item)
            press(copy)
            try await waitFor { toast == "This photo has no edit to copy" }
        }
        choose(2)
        press(copy)
        try await waitFor { toast == "Videos have no edits." }
        XCTAssertEqual(environment.editClipboard.recipe, exposure(1), "what was copied before stays")
    }

    // MARK: Paste

    func testPasteOnManyAndBack() async throws {
        let before = [2: exposure(-1, turned: true), 3: exposure(2)] as [Int64: EditRecipe]
        try await open((1...5).map { photo($0) } + [photo(6, kind: .video)], edits: before)
        environment.editClipboard.recipe = exposure(1)
        choose(0, 1, 5)
        press(paste)
        try await waitFor { toast == "Edit pasted on 2 photos. Videos have no edits." }
        XCTAssertEqual(edits, [1: exposure(1), 2: exposure(1, turned: true), 3: exposure(2)], "each keeps its crop")
        XCTAssertEqual(saves, [2], "all in one step")

        // The Undo of the message, once.
        library.gridUndo()
        try await waitFor { edits == before }
        XCTAssertNil(toast)
        XCTAssertFalse(library.gridCanUndo)

        // ⌘Z when the message is gone; the paste before it comes after that.
        for item in 2...3 {
            choose(item)
            press(paste)
            try await waitFor { saves.count == item + 1 && toast == "Edit pasted on 1 photo" }
            environment.toasts.dismiss()
        }
        XCTAssertTrue(library.gridCanUndo)
        library.gridUndo()
        try await waitFor { edits[4] == nil }
        XCTAssertEqual(edits[3], exposure(1))
        library.gridUndo()
        try await waitFor { edits == before }
        XCTAssertFalse(library.gridCanUndo)
    }

    // MARK: ⌘Z without a message

    /// Pastes on the first `count` photos, and waits until its message is gone.
    private func pasteAndWait(_ count: Int) async throws {
        environment.editClipboard.recipe = exposure(1)
        library.clearSelection()
        for item in 0..<count { library.gridClicked(item, onCheck: true, modifiers: []) }
        press(paste)
        try await waitFor { toast == "Edit pasted on \(count == 1 ? "1 photo" : "\(count) photos")" }
        environment.toasts.dismiss()
    }

    /// The word of the message, as a click on it does.
    private func click(_ title: String) throws {
        let action = try XCTUnwrap(environment.toasts.current?.action)
        XCTAssertEqual(action.title, title)
        environment.toasts.dismiss()
        action.run()
    }

    func testCommandZWithoutAMessageSaysWhatItDidAndHasAWayBack() async throws {
        let before = [2: exposure(-1, turned: true)] as [Int64: EditRecipe]
        try await open((1...12).map { photo($0) }, edits: before)
        try await pasteAndWait(12)
        let pasted = edits
        for _ in 0..<2 {
            library.gridUndo()
            try await waitFor { toast == "The edit is taken back on 12 photos" }
            XCTAssertEqual(edits, before)
            XCTAssertFalse(library.gridCanUndo)
            try click("Put it back")
            // As after a paste: the message has an Undo, and ⌘Z does the same later.
            try await waitFor { toast == "Edit pasted on 12 photos" }
            XCTAssertEqual(edits, pasted)
            environment.toasts.dismiss()
        }
        library.gridUndo()
        try await waitFor { edits == before }

        // Only the photos that lost their edit count, and only they get it again.
        try await pasteAndWait(2)
        engine.state.withLock { $0.edits[2] = exposure(4) }
        library.gridUndo()
        try await waitFor { toast == "The edit is taken back on 1 photo" }
        try click("Put it back")
        try await waitFor { toast == "Edit pasted on 1 photo" }
        XCTAssertEqual(edits, [1: exposure(1), 2: exposure(4)])
    }

    /// ⌘Z is for the last thing that the user did. When its message is gone, it must not take an old paste back.
    /// A text field without steps of its own passes ⌘Z on to the window. The user undoes letters, and not a paste.
    func testCommandZInATextFieldLeavesThePaste() async throws {
        try await open((1...12).map { photo($0) })
        try await pasteAndWait(12)
        let pasted = edits
        let undo = Selector(("undo:")), item = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        library.view.addSubview(field)
        for target in [MainWindow.UndoTarget.window, .photo(nil)] {
            window.undoTarget = { target }
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
            for _ in 0..<3 { NSApp.sendAction(undo, to: window, from: nil) }
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(edits, pasted)
            XCTAssertNil(toast)
            window.makeFirstResponder(nil)
        }
        XCTAssertFalse(window.validateMenuItem(item), "a photo is open: it is about that one")

        // On the page of the library, with the keys on anything but text.
        window.undoTarget = { .window }
        XCTAssertTrue(window.validateMenuItem(item))
        NSApp.sendAction(undo, to: window, from: nil)
        try await waitFor { toast == "The edit is taken back on 12 photos" }
        XCTAssertEqual(edits, [:])
        XCTAssertFalse(window.validateMenuItem(item))
    }

    func testALaterActionEndsTheStepsOfThePastes() async throws {
        let actions: [(String, (LibraryViewController, [Asset]) -> Void)] = [
            ("delete 1,2,3", { $0.delete($1) }),
            ("remove 1,2,3 from Dogs", { $0.removeFromAlbum($1) }),
            ("add 1,2,3 to Cats", { $0.environment.addToAlbum($1.compactMap(\.id), name: "Cats") }),
            ("favourite 1,2,3", { $0.setFavourite($1, true) }),
            ("favourite 1", { $0.setFavourite([$1[0]], true) }),
        ]
        for (call, act) in actions {
            try await open((1...12).map { photo($0) }, query: SearchQuery(tokens: [.collection("Dogs")]))
            try await pasteAndWait(2)
            try await pasteAndWait(12)
            XCTAssertTrue(library.gridCanUndo)
            let pasted = edits
            act(library, Array(library.content.assets.prefix(3)))
            try await waitFor { engine.state.withLock { $0.libraryCalls } == [call] && !environment.pastes.canUndo }
            environment.toasts.dismiss()
            library.gridUndo()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(edits, pasted, call)
            XCTAssertNil(toast, call)
        }
    }

    /// Wherever it comes from: a person that is ignored, an AI edit or a preset that is deleted.
    func testEveryMessageWithAnUndoEndsTheStepsOfThePastes() async throws {
        try await open((1...4).map { photo($0) })
        try await pasteAndWait(2)
        environment.toasts.show("Backed up")
        XCTAssertTrue(library.gridCanUndo, "nothing to take back")
        var undone = 0
        environment.toasts.show("Nora is ignored") { undone += 1 }
        library.gridUndo()
        XCTAssertEqual(undone, 1)
        XCTAssertFalse(library.gridCanUndo)
    }

    func testAGroupEndsTheStepsOfThePastes() async throws {
        for (title, call) in [("Group", "group 1,2"), ("Put on top", "top 2"), ("Take out of the group", "take out 2")] {
            try await open((1...6).map { photo($0) })
            library.show(LibraryContent(assets: (1...6).map { photo($0) }, groups: title == "Group" ? [:] : [
                2: PhotoGroup(id: 1, members: [2, 3], top: 3), 3: PhotoGroup(id: 1, members: [2, 3], top: 3),
            ]))
            library.setOpenGroups([1])
            try await pasteAndWait(6)
            let assets = library.content.assets, pasted = edits
            let items = library.groupItems(for: title == "Group" ? Array(assets.prefix(2)) : [assets[1]])
            let item = try XCTUnwrap(items.first { $0.title == title })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            try await waitFor { engine.state.withLock { $0.libraryCalls } == [call] && !library.gridCanUndo }
            library.gridUndo()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(edits, pasted, title)
        }
    }

    func testAnUndoThatFailsCanBeTriedAgain() async throws {
        try await open((1...4).map { photo($0) })
        environment.editClipboard.recipe = exposure(1)
        choose(0, 1, 2)
        press(paste)
        try await waitFor { toast == "Edit pasted on 3 photos" }
        let pasted = edits
        engine.state.withLock { $0.saveEditsFailure = CocoaError(.fileWriteOutOfSpace) }
        // The Undo of the message, and then ⌘Z without one.
        for _ in 0..<2 {
            library.gridUndo()
            try await waitFor { toast == CocoaError(.fileWriteOutOfSpace).localizedDescription }
            XCTAssertEqual(edits, pasted)
            environment.toasts.dismiss()
        }
        engine.state.withLock { $0.saveEditsFailure = nil }
        XCTAssertTrue(library.gridCanUndo)
        library.gridUndo()
        try await waitFor { toast == "The edit is taken back on 3 photos" }
        XCTAssertEqual(edits, [:])

        // The way forward does not get lost either.
        engine.state.withLock { $0.saveEditsFailure = CocoaError(.fileWriteOutOfSpace) }
        try click("Put it back")
        try await waitFor { toast == CocoaError(.fileWriteOutOfSpace).localizedDescription }
        engine.state.withLock { $0.saveEditsFailure = nil }
        try click("Put it back")
        try await waitFor { edits == pasted }
    }

    /// The photo was edited after the paste: its new edit is worth more than the undo.
    func testUndoLeavesAPhotoThatWasEditedSince() async throws {
        try await open((1...3).map { photo($0) })
        environment.editClipboard.recipe = exposure(1)
        choose(0, 1)
        press(paste)
        try await waitFor { toast != nil }
        engine.state.withLock { $0.edits[2] = exposure(4) }
        library.gridUndo()
        try await waitFor { saves.count == 2 }
        XCTAssertEqual(edits, [2: exposure(4)])
    }

    func testOnlyVideosAndNothingChosen() async throws {
        try await open([photo(1), photo(2, kind: .video)])
        environment.editClipboard.recipe = exposure(1)
        XCTAssertFalse(canPress(paste))
        press(paste)
        XCTAssertNil(toast)
        choose(1)
        press(paste)
        XCTAssertEqual(toast, "Videos have no edits.")
        XCTAssertEqual(saves, [])
    }

    func testMoreThan200Asks() async throws {
        try await open((1...201).map { photo($0) })
        environment.editClipboard.recipe = exposure(1)
        var asked: [Int] = [], answer: (@MainActor () -> Void)?
        library.confirmPaste = { count, _, confirmed in
            asked.append(count)
            answer = confirmed
        }
        library.gridChooseAll()
        press(paste)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(asked, [201])
        XCTAssertEqual(saves, [], "not before the answer")
        XCTAssertEqual(EditPasteWords.question(201), "Paste the edit on 201 photos?")
        answer?()
        try await waitFor { toast == "Edit pasted on 201 photos" }
        XCTAssertEqual(saves, [201])

        library.gridClicked(0, onCheck: true, modifiers: [])
        press(paste)
        try await waitFor { saves == [201, 200] }
        XCTAssertEqual(asked, [201], "200 do not ask")
    }
}
