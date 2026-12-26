import Foundation
import Observation
import RollCore
import RollEngine

/// A person of the catalog and where their best picture is.
struct Person: Identifiable, Hashable, Sendable {
    var summary: PersonSummary
    /// The face to show, and its photo. The box is nil when the photo no longer has the shape it was found in.
    var faceID: Int64?
    var faceRect: CGRect?
    var photoHash: String?
    var photoAspect: CGFloat = 1.5
    /// The photo of the catalog's cover, for a person without a face to show.
    var coverHash: String?

    var id: Int64 { summary.id }
    var name: String? { summary.name }
    var count: Int { summary.count }

    /// - Parameter reshaped: the photos with a crop or a turn. Their thumbnails show the edited photo, and a face box
    ///   belongs to the photo it was found in, so another face of the person is taken when there is one.
    static func make(_ summary: PersonSummary, catalog: Catalog, reshaped: Set<Int64>) throws -> Person {
        var person = Person(summary: summary)
        person.faceID = summary.coverFaceID
        if let id = summary.coverAssetID { person.coverHash = try catalog.asset(id: id)?.contentHash }
        var face = try summary.coverFaceID.flatMap { try catalog.face(id: $0) }
        if face.map({ reshaped.contains($0.assetID) }) ?? true {
            face = try catalog.faces(personID: summary.id)
                .filter { !reshaped.contains($0.assetID) }
                .sorted { $0.quality > $1.quality }
                .first { try catalog.asset(id: $0.assetID)?.deletedAt == nil }
        }
        guard let face, let asset = try catalog.asset(id: face.assetID) else {
            if person.faceID == nil { person.photoHash = person.coverHash }
            return person
        }
        person.faceID = face.id
        person.faceRect = face.rect
        person.photoHash = asset.contentHash
        person.photoAspect = LibraryContent.aspect(asset)
        return person
    }

    static func load(_ summaries: [PersonSummary], from catalog: Catalog) throws -> [Person] {
        let reshaped = Set(try catalog.editedAspectRatios().keys)
        return try summaries.map { try make($0, catalog: catalog, reshaped: reshaped) }
    }
}

/// The people of the library and what the user does with them: name, join, hide. A change shows at once; the read-only
/// catalog has it a moment later.
@MainActor
@Observable
final class PeopleModel {
    private var people: [Person] = []
    /// The people the user hid. They are on no list, but their names are taken.
    private(set) var hidden: [Person] = []
    /// Names saved through the engine that the catalog does not show yet.
    private var pendingNames: [Int64: String] = [:]
    /// People the user hid or joined with someone that the catalog still lists.
    private var removed: Set<Int64> = []
    private(set) var isLoaded = false
    private(set) var failure: String?

    /// Everyone who is not hidden, most photos first.
    var shown: [Person] {
        people.filter { !removed.contains($0.id) }.map { person in
            guard let name = pendingNames[person.id] else { return person }
            var person = person
            person.summary.name = name
            return person
        }
    }

    var named: [Person] { shown.filter { $0.name != nil } }
    var unnamed: [Person] { shown.filter { $0.name == nil } }

    func person(_ id: Int64) -> Person? { shown.first { $0.id == id } }

    func load(_ catalog: Catalog) async {
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                (shown: try Person.load(try catalog.people(), from: catalog),
                 hidden: try Person.load(try catalog.hiddenPeople(), from: catalog))
            }
        }.value
        switch result {
        case .success(let answer):
            let loaded = answer.shown
            people = loaded
            hidden = answer.hidden
            removed = removed.filter { id in loaded.contains { $0.id == id } }
            pendingNames = pendingNames.filter { id, name in loaded.contains { $0.id == id && $0.name != name } }
            failure = nil
        case .failure(let error):
            failure = error.localizedDescription
        }
        isLoaded = true
    }

    /// Names a person. A name that someone else has joins the two. Returns who has the name now; nil when nothing changed.
    @discardableResult
    func rename(_ person: Person, to text: String, engine: any RollEngineAPI, toasts: ToastCenter) async -> Int64? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != self.person(person.id)?.name else { return nil }
        if let other = PersonChoice.owner(of: name, in: shown + hidden, except: person.id) {
            return await join(person, into: other, engine: engine, toasts: toasts)
        }
        let before = pendingNames[person.id]
        pendingNames[person.id] = name
        do {
            try await engine.renamePerson(id: person.id, name: name)
            return person.id
        } catch {
            pendingNames[person.id] = before
            toasts.show(error.localizedDescription)
            return nil
        }
    }

    /// The photos of `person` go to `target`, who shows again if they were hidden. Returns `target`'s id, or nil when it
    /// failed.
    @discardableResult
    func join(_ person: Person, into target: Person, engine: any RollEngineAPI, toasts: ToastCenter) async -> Int64? {
        removed.insert(person.id)
        do {
            if let name = target.name, hidden.contains(where: { $0.id == target.id }) {
                // This call also shows the target again; `mergePeople` does not.
                try await engine.renamePerson(id: person.id, name: name)
            } else {
                try await engine.mergePeople([person.id], into: target.id)
            }
            toasts.show((target.name ?? person.name).map { "Joined with \($0)" } ?? "Joined")
            return target.id
        } catch {
            removed.remove(person.id)
            toasts.show(error.localizedDescription)
            return nil
        }
    }

    /// The person goes away and does not come back for naming, with Undo. True when it worked.
    @discardableResult
    func ignore(_ person: Person, engine: any RollEngineAPI, toasts: ToastCenter) async -> Bool {
        removed.insert(person.id)
        do {
            try await engine.setPersonHidden(id: person.id, hidden: true)
        } catch {
            removed.remove(person.id)
            toasts.show(error.localizedDescription)
            return false
        }
        toasts.show(person.name.map { "\($0) is ignored" } ?? "Ignored") { [weak self] in
            Task {
                do {
                    try await engine.setPersonHidden(id: person.id, hidden: false)
                    self?.removed.remove(person.id)
                } catch {
                    toasts.show(error.localizedDescription)
                }
            }
        }
        return true
    }
}
