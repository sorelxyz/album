import CoreGraphics
import Foundation
import GRDB
import ImageIO
import RollCore
import RollIngest
import Synchronization
import UniformTypeIdentifiers

/// The library of the `PreviewEngine` for UI work: a copy of a sample catalog, made for this launch. The app shows the copy,
/// so favourites, AI edits, albums and deletes show at once, and the sample catalog stays as it is for the next launch and
/// for other builds.
///
/// Files of new AI edits go in the folder of the copy; their thumbnails go in the sample's `thumbs/` (their names are the
/// hash of the picture). The user's own library is refused as a sample, and a path in it is never read or written.
public final class PreviewLibrary: Sendable {
    /// The copy.
    public let catalogFile: URL
    let catalog: Catalog
    private let pipeline: ImportPipeline
    private let thumbnails: URL
    /// The backup that `letNewestWait` made; nil when every photo of the sample is in both clouds.
    private let waiting = Mutex<Bool?>(nil)

    public enum Failure: Error, Equatable {
        /// The path is in the user's own library or in the data of the installed app.
        case notASample(String)
    }

    /// The library that the variables `ROLL_DEV_CATALOG` and `ROLL_DEV_THUMBS` name; nil without them or when it cannot be
    /// used. It has a few favourites, two AI edits of one photo, and three groups. `ROLL_DEV_BACKUP=1` lets the newest photos
    /// wait for their backup, and with `live` the backup goes on (`PreviewEngine.followLibraryBackup`). `ROLL_DEV_MANY_PEOPLE=100`
    /// fills the People page with that many people (and a few faces without a name), made from the faces of the sample, and
    /// `ROLL_DEV_IGNORED=3` ignores the last three people. `ROLL_DEV_WAITING=1` makes no library: the app then reads the
    /// sample itself, and waits when that file is from an older version.
    public static func forUIWork(environment: [String: String] = ProcessInfo.processInfo.environment) async -> PreviewLibrary? {
        #if DEBUG
        guard environment["ROLL_DEV_WAITING"] != "1", let path = environment["ROLL_DEV_CATALOG"],
              FileManager.default.fileExists(atPath: path) else { return nil }
        let sample = URL(filePath: path)
        let thumbnails = environment["ROLL_DEV_THUMBS"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? sample.deletingLastPathComponent().appending(path: "thumbs", directoryHint: .isDirectory)
        guard let library = try? PreviewLibrary(copying: sample, thumbnails: thumbnails) else { return nil }
        await library.addExamples()
        if let backup = environment["ROLL_DEV_BACKUP"] { try? library.letNewestWait(goesOn: backup == "live") }
        if let count = environment["ROLL_DEV_MANY_PEOPLE"].flatMap(Int.init) { try? library.addPeople(upTo: count) }
        if environment["ROLL_DEV_AWAY"] != nil { try? library.letOriginalsLeave() }
        for person in (try? library.catalog.people())?.suffix(environment["ROLL_DEV_IGNORED"].flatMap(Int.init) ?? 0) ?? [] {
            try? library.catalog.setPersonHidden(id: person.id, hidden: true)
        }
        return library
        #else
        return nil
        #endif
    }

    public init(
        copying sample: URL, thumbnails: URL,
        to folder: URL = FileManager.default.temporaryDirectory.appending(path: "RollPreview/library-\(UUID().uuidString)")
    ) throws {
        for url in [sample, thumbnails, folder] where Self.isRealLibrary(url) { throw Failure.notASample(url.path) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        catalogFile = folder.appending(path: "catalog.sqlite")
        for suffix in ["", "-wal"] where FileManager.default.fileExists(atPath: sample.path + suffix) {
            try FileManager.default.copyItem(atPath: sample.path + suffix, toPath: catalogFile.path + suffix)
        }
        // Migrates the copy.
        catalog = try Catalog(path: catalogFile)
        self.thumbnails = thumbnails
        pipeline = ImportPipeline(
            catalog: catalog, libraryRoot: folder.appending(path: "Library"), thumbsRoot: thumbnails,
            staging: StagingStore(directory: folder.appending(path: "staging"), catalog: catalog), clock: { Date() },
            copySinkFactory: nil)
    }

    /// In the app support folder of Roll or in the library folder: neither is a sample.
    static func isRealLibrary(_ url: URL) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.resolvingSymlinksInPath().path
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        return ["Library/Application Support/Roll", "Pictures/Roll Library", ".Trash"].contains {
            path.hasPrefix("\(home)/\($0)".lowercased())
        }
    }

    // MARK: - Calls of the engine

    func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        try await pipeline.addAIEdit(sourceID: sourceID, imageFile: imageFile, prompt: prompt)
    }

    /// The file of an asset when it is on this Mac and not in the user's own library.
    func localFile(assetID: Int64) -> URL? {
        guard let path = try? catalog.asset(id: assetID)?.localPath else { return nil }
        let url = URL(filePath: path)
        return !Self.isRealLibrary(url) && FileManager.default.fileExists(atPath: path) ? url : nil
    }

    /// "Delete now": only in the copy of the catalog; no file goes to the Trash.
    func purge(ids: [Int64]?) throws -> Int {
        try catalog.purgeCandidates(ids: ids, deletedBefore: Date().addingTimeInterval(-30 * 86_400)).reduce(into: 0) { count, asset in
            guard let id = asset.id, try catalog.claimPurge(assetID: id, deletions: [], now: Date()) != nil else { return }
            try catalog.finishPurge(assetID: id)
            count += 1
        }
    }

    // MARK: - Examples

    /// A few favourites, groups of five, two and three photos, and two AI edits of one photo, when the sample has none.
    func addExamples() async {
        guard let photos = try? catalog.search(SearchQuery(tokens: [.kind(.photo)]), limit: 60) else { return }
        if (try? catalog.groups().isEmpty) == true {
            for range in [8..<13, 16..<18, 26..<29] where photos.count >= range.upperBound {
                try? catalog.groupPhotos(ids: photos[range].compactMap(\.id))
            }
        }
        if (try? catalog.count(SearchQuery(tokens: [.favourites]))) == 0 {
            let chosen = [1, 6, 7, 15, 24, 38].filter(photos.indices.contains).compactMap { photos[$0].id }
            _ = try? catalog.setFavourite(ids: chosen, isFavourite: true)
        }
        guard !photos.contains(where: \.isAIEdit),
              let (id, picture) = photos.dropFirst(3).lazy.compactMap({ photo in
                  photo.id.flatMap { id in self.largestThumbnail(photo).map { (id, $0) } }
              }).first
        else { return }
        let edits: [(prompt: String, light: CGColor)] = [
            ("Make it evening, with warm light", CGColor(srgbRed: 0.95, green: 0.62, blue: 0.4, alpha: 1)),
            ("Make it a night with a full moon", CGColor(srgbRed: 0.32, green: 0.42, blue: 0.75, alpha: 1)),
        ]
        for edit in edits {
            guard let file = try? Self.tinted(picture, edit.light, in: catalogFile.deletingLastPathComponent()) else { continue }
            _ = try? await addAIEdit(sourceID: id, imageFile: file, prompt: edit.prompt)
            try? FileManager.default.removeItem(at: file)
        }
        _ = try? catalog.releaseAIEdits(ids: nil)
    }

    private func largestThumbnail(_ asset: Asset) -> CGImage? {
        for tier in ThumbTier.allCases.sorted(by: { $0.rawValue > $1.rawValue }) {
            let url = ImportPipeline.thumbnailURL(root: thumbnails, contentHash: asset.contentHash, tier: tier)
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                return image
            }
        }
        return nil
    }

    /// The picture in another light. The same picture gives the same file, so the thumbnails do not grow with each launch.
    private static func tinted(_ image: CGImage, _ light: CGColor, in folder: URL) throws -> URL {
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        context.draw(image, in: frame)
        context.setBlendMode(.multiply)
        context.setFillColor(light)
        context.fill(frame)
        let url = folder.appending(path: "ai-\(UUID().uuidString).jpg")
        guard let result = context.makeImage(),
              let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(file, result, nil)
        guard CGImageDestinationFinalize(file) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    // MARK: - Space

    /// Every original is only in the backup (`PreviewEngine.away`), and all but the newest two have a small copy. This is in
    /// the copy of the catalog; no file is touched.
    func letOriginalsLeave() throws {
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET localPath = NULL, localVerified = 0") }
        for asset in try catalog.search(SearchQuery()).dropFirst(2) {
            guard let id = asset.id else { continue }
            try catalog.saveLocalCopy(LocalCopy(assetID: id, state: .ready, version: 1, build: "preview", updatedAt: Date()))
        }
    }

    // MARK: - A backup

    /// Nil without a backup; true when it goes on, false when it stays where it is (for a picture).
    var backupGoesOn: Bool? { waiting.withLock { $0 } }

    /// Adds people until the sample has `count` with a name and twelve without one. Each has a face of the sample as their
    /// picture (so faces repeat) and is in many photos or, like most, in a few.
    private func addPeople(upTo count: Int) throws {
        let faces = try catalog.people().compactMap { person in try person.coverFaceID.flatMap { try catalog.face(id: $0) } }
        let photos = try catalog.search(SearchQuery(tokens: [.kind(.photo)]), limit: 400).filter { !$0.isAIEdit }.compactMap(\.id)
        guard !faces.isEmpty, !photos.isEmpty else { return }
        let known = try catalog.people()
        let named = max(0, count - known.count { $0.name != nil }), unnamed = max(0, 12 - known.count { $0.name == nil })
        for index in 0..<(named + unnamed) {
            let face = faces[index % faces.count]
            let share = pow(Double(index < named ? index + 2 : 30), -0.6)
            let others = photos.filter { $0 != face.assetID }.prefix(max(2, Int(Double(photos.count) * share)))
            let person = try catalog.database.write { db in
                try db.execute(sql: "INSERT INTO person (name, createdAt) VALUES (NULL, ?)", arguments: [Date()])
                let person = db.lastInsertedRowID
                for asset in [face.assetID] + others {
                    // The best face, so the picture of the person, is the one of the sample.
                    try db.execute(sql: """
                        INSERT INTO face (assetID, personID, x, y, w, h, quality, embedding, captureDate, createdAt)
                        SELECT ?, ?, x, y, w, h, CASE WHEN assetID = ? THEN quality ELSE 0 END, embedding, captureDate, createdAt
                        FROM face WHERE id = ?
                        """, arguments: [asset, person, asset, face.id])
                    if asset == face.assetID {
                        try db.execute(
                            sql: "UPDATE person SET coverFaceID = ? WHERE id = ?", arguments: [db.lastInsertedRowID, person])
                    }
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO assetPerson (assetID, personID) VALUES (?, ?)", arguments: [asset, person])
                }
                return person
            }
            guard index < named else { continue }
            let name = Self.names[index % Self.names.count], round = index / Self.names.count
            _ = try catalog.renameOrMergePerson(id: person, name: round == 0 ? name : "\(name) \(round + 1)")
        }
    }

    private static let names = [
        "Sofia", "Matei", "Ilinca", "Vlad", "Teodora", "Theo", "Daria", "Andrei", "Irina", "Tudor", "Mara", "Victor", "Clara",
        "Horia", "Anton", "Sonia", "Petru", "Eva", "Filip", "Nora", "David", "Alma", "Iris", "Oana", "Paul", "Smaranda",
        "Toma", "Lia", "Cezar", "Zoe", "Bogdan", "Carmen", "Dinu", "Felicia", "George", "Hanna", "Iacob", "Jana", "Kira",
        "Leon", "Monica", "Nicu", "Olga", "Pia", "Rada", "Stan", "Tania", "Ursula", "Viorel", "Xenia", "Alexandru Constantin",
    ]

    /// The newest third of the photos is only on this Mac, and the next ones are in one cloud.
    func letNewestWait(goesOn: Bool = false) throws {
        waiting.withLock { $0 = goesOn }
        let photos = try catalog.backupOverview(destinationIDs: ["hot", "cold"]).photos.map(\.assetID)
        let third = photos.count / 3
        // The AI edits of `addExamples` have no jobs.
        for id in photos where try catalog.jobs(assetID: id).isEmpty {
            for cloud in ["hot", "cold"] {
                for role in [ObjectRole.original, .sidecar] {
                    _ = try catalog.enqueue(UploadJob(
                        assetID: id, role: role, destinationID: cloud, remoteKey: "preview-\(id)-\(role.rawValue)",
                        localFile: "preview", byteCount: 1, sha256Hex: "", crc64: 0, status: .verified))
                }
            }
        }
        try catalog.database.write { db in
            for (index, id) in photos.prefix(third * 3 / 2).enumerated() {
                try db.execute(
                    sql: "UPDATE uploadJob SET status = 'pending' WHERE assetID = ? AND (destinationID = 'cold' OR ?)",
                    arguments: [id, index < third])
            }
        }
    }

    /// The size of every photo in the numbers of the backup.
    private static let photoBytes: Int64 = 25_000_000

    /// The backup of the whole sample, as the engine would count it, with this speed for each cloud that still works.
    func backupProgress(bytesPerSecond: Double) throws -> BackupProgress {
        let (total, inHot, inCold) = try catalog.database.read { db in
            func verified(_ cloud: String) throws -> Int {
                try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM asset WHERE deletedAt IS NULL AND id IN (SELECT assetID FROM uploadJob
                        WHERE destinationID = ? AND status = 'verified' AND role = 'original')
                    """, arguments: [cloud]) ?? 0
            }
            return (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE deletedAt IS NULL") ?? 0, try verified("hot"), try verified("cold"))
        }
        func stage(_ done: Int) -> StageProgress {
            StageProgress(
                done: done, total: total, bytesDone: Int64(done) * Self.photoBytes, bytesTotal: Int64(total) * Self.photoBytes,
                bytesPerSecond: done < total ? bytesPerSecond : 0)
        }
        return BackupProgress(
            local: stage(total), hot: stage(inHot), cold: stage(inCold), files: [], pause: nil, filesTotal: total,
            filesSafe: try catalog.backupOverview(destinationIDs: ["hot", "cold"], limit: 0).inBothClouds)
    }

    /// Puts the oldest `count` photos that wait for this cloud in it. False when none waits.
    func finishUploads(_ count: Int, to cloud: String, now: Date = Date()) throws -> Bool {
        try catalog.database.write { db in
            let ids = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT assetID FROM uploadJob
                WHERE destinationID = ? AND status = 'pending' AND assetID IN (SELECT id FROM asset WHERE deletedAt IS NULL)
                ORDER BY assetID LIMIT ?
                """, arguments: [cloud, count])
            for id in ids {
                try db.execute(
                    sql: "UPDATE uploadJob SET status = 'verified', updatedAt = ? WHERE assetID = ? AND destinationID = ?",
                    arguments: [now, id, cloud])
            }
            return !ids.isEmpty
        }
    }
}
