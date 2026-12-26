import RollCore

/// How the groups of similar photos stand in the library: closed as one tile, or open in their place. Pure, for tests.
struct LibraryGroups: Equatable, Sendable {
    /// The number on a tile.
    struct Number: Equatable, Sendable {
        var count: Int
        var isOpen = false

        /// What a click on it does.
        var action: String { isOpen ? "Close the group" : "Show all \(count)" }
    }

    struct Tile {
        var asset: Asset
        /// The photo whose date says where the tile stands: the newest one of a group.
        var place: Asset
        var number: Number?
    }

    /// Every group, by each of its photos.
    private(set) var byPhoto: [Int64: PhotoGroup] = [:]
    /// The ids of the open ones.
    private(set) var open: Set<Int64> = []

    init(_ byPhoto: [Int64: PhotoGroup] = [:]) { self.byPhoto = byPhoto }

    /// False when nothing changes. A group that is gone is not open.
    mutating func setOpen(_ ids: Set<Int64>) -> Bool {
        let known = ids.isEmpty ? [] : ids.intersection(byPhoto.values.map(\.id))
        guard known != open else { return false }
        open = known
        return true
    }

    /// The tiles for all photos of the library. A closed group is its top photo in the place of its newest one; an open one
    /// is all of its photos there. An AI edit is in no group: it stands after its original, or after the closed group that
    /// hides it.
    func tiles(_ photos: [Asset]) -> [Tile] {
        guard !byPhoto.isEmpty else { return photos.map { Tile(asset: $0, place: $0) } }
        func group(of photo: Asset) -> PhotoGroup? { (photo.aiSourceID ?? photo.id).flatMap { byPhoto[$0] } }
        var members: [Int64: Asset] = [:], edits: [Int64: [Asset]] = [:]
        for photo in photos where group(of: photo) != nil {
            if let source = photo.aiSourceID {
                edits[source, default: []].append(photo)
            } else if let id = photo.id {
                members[id] = photo
            }
        }
        var tiles: [Tile] = [], placed = Set<Int64>()
        for photo in photos {
            guard let group = group(of: photo) else {
                tiles.append(Tile(asset: photo, place: photo))
                continue
            }
            guard placed.insert(group.id).inserted else { continue }
            // The two reads of the catalog are not one: a photo can be gone from the first.
            let here = group.members.compactMap { members[$0] }
            let isOpen = open.contains(group.id)
            let shown = isOpen || here.count < 2 ? here : [here.first { $0.id == group.top } ?? here[0]]
            let first = tiles.count
            func add(_ asset: Asset) { tiles.append(Tile(asset: asset, place: photo)) }
            for member in shown {
                add(member)
                member.id.flatMap { edits.removeValue(forKey: $0) }?.forEach(add)
            }
            for hidden in group.members { edits[hidden]?.forEach(add) }
            if here.count > 1 { tiles[first].number = Number(count: here.count, isOpen: isOpen) }
        }
        return tiles
    }
}
