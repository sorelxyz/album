import Foundation

/// One face for matching: its embedding (L2-normalised) and when the photo was taken.
public struct FaceRecord: Sendable, Hashable {
    public var id: Int64?
    public var embedding: [Float]
    public var captureDate: Date
    /// The photo of the face: two faces in one photo are never one person.
    public var assetID: Int64?

    public init(id: Int64?, embedding: [Float], captureDate: Date, assetID: Int64? = nil) {
        self.id = id
        self.embedding = embedding
        self.captureDate = captureDate
        self.assetID = assetID
    }
}

/// A person's faces, for matching.
public struct PersonModel: Sendable, Hashable {
    public var id: Int64
    public var faces: [FaceRecord]

    public init(id: Int64, faces: [FaceRecord]) {
        self.id = id
        self.faces = faces
    }
}

/// Date-aware face matching. A baby's face changes month by month, so a new face is compared with
/// how the person looked around the same time, not with every face of them ever.
public enum FaceClusterer {
    /// The lowest cosine similarity between a face and a person's mean face that still matches.
    public static let threshold: Float = 0.45
    /// Faces within this time of the new face's capture date make the person's mean face.
    public static let window: TimeInterval = 180 * 86_400
    /// Without faces in the window, the person's faces nearest in time are used, at most this many.
    public static let fallbackCount = 20
    /// A person with fewer faces is not shown (see `Catalog.minimumFacesToShow`).
    public static let minimumFaces = 3
    /// A face under this capture quality never starts a new person (it can still join one).
    public static let minimumQualityToStart: Float = 0.3
    /// Two unnamed people whose date-aware mean faces are at least this similar are merged after a scan.
    public static let mergeThreshold: Float = 0.5

    public enum Decision: Equatable, Sendable {
        case person(Int64)
        case newPerson
        /// No match and too poor to start someone: the face is saved without a person.
        case none
    }

    /// `assign`, then the quality rule for a face that matches nobody.
    public static func decide(face: FaceRecord, quality: Float, people: [PersonModel]) -> Decision {
        if let id = assign(face: face, people: people) { return .person(id) }
        return quality >= minimumQualityToStart ? .newPerson : .none
    }

    /// Merges that join people who are one person split in two: (from, into) in order, each applied
    /// after the ones before it. Pass in `people` only people that may merge by themselves (unnamed, shown).
    /// A pair merges when the mean faces of both, around the smaller one's middle capture date, have a
    /// cosine of at least `mergeThreshold`, and no photo holds a face of each. The smaller person goes
    /// into the larger one (the lower id when they are the same size); the closest pair goes first.
    ///
    /// Somebody in `people` can also be a split of a person that the user ignores: they go into the ignored person,
    /// however large they are, so that the faces do not come back for naming. The ignored people never go into anybody,
    /// and they take no faces that look at least as much like somebody in `named`.
    public static func mergeSuggestions(
        _ people: [PersonModel], ignored: [PersonModel] = [], named: [PersonModel] = []
    ) -> [(from: Int64, into: Int64)] {
        var clusters = Dictionary((people + ignored).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ignoredIDs = Set(ignored.map(\.id))
        var photos = clusters.mapValues { Set($0.faces.compactMap(\.assetID)) }
        var scores: [Pair: Float] = [:]
        var merges: [(from: Int64, into: Int64)] = []

        func score(_ a: PersonModel, _ b: PersonModel) -> Float {
            let ignoredCount = (ignoredIDs.contains(a.id) ? 1 : 0) + (ignoredIDs.contains(b.id) ? 1 : 0)
            guard ignoredCount < 2, photos[a.id]!.isDisjoint(with: photos[b.id]!) else { return -1 }
            let similarity = dateAwareSimilarity(a, b)
            guard ignoredCount == 1, similarity >= mergeThreshold else { return similarity }
            let split = ignoredIDs.contains(a.id) ? b : a
            return named.contains { dateAwareSimilarity(split, $0) >= similarity } ? -1 : similarity
        }

        while true {
            let ids = clusters.keys.sorted()
            var best: (pair: Pair, score: Float)?
            for (index, a) in ids.enumerated() {
                for b in ids[(index + 1)...] {
                    let pair = Pair(a, b)
                    let value = scores[pair] ?? score(clusters[a]!, clusters[b]!)
                    scores[pair] = value
                    if value >= mergeThreshold, value > (best?.score ?? -.infinity) { best = (pair, value) }
                }
            }
            guard let best, let first = clusters[best.pair.low], let second = clusters[best.pair.high] else { break }
            let keepsFirst = ignoredIDs.contains(first.id)
                || (!ignoredIDs.contains(second.id) && first.faces.count >= second.faces.count)
            let (from, into) = keepsFirst ? (second.id, first.id) : (first.id, second.id)
            clusters[into]!.faces += clusters[from]!.faces
            photos[into]!.formUnion(photos[from]!)
            clusters[from] = nil
            photos[from] = nil
            scores = scores.filter { !$0.key.contains(from) && !$0.key.contains(into) }
            merges.append((from, into))
        }
        return merges
    }

    private struct Pair: Hashable {
        let low: Int64, high: Int64
        init(_ a: Int64, _ b: Int64) { (low, high) = a < b ? (a, b) : (b, a) }
        func contains(_ id: Int64) -> Bool { low == id || high == id }
    }

    /// Cosine of the two people's mean faces around the middle capture date of the one with fewer faces.
    static func dateAwareSimilarity(_ a: PersonModel, _ b: PersonModel) -> Float {
        let smaller = a.faces.count <= b.faces.count ? a : b
        let dates = smaller.faces.map(\.captureDate).sorted()
        guard !dates.isEmpty,
              let meanA = meanDirection(referenceFaces(of: a, near: dates[dates.count / 2])),
              let meanB = meanDirection(referenceFaces(of: b, near: dates[dates.count / 2]))
        else { return -1 }
        return cosine(meanA, meanB)
    }

    /// The person whose mean face (around the face's capture date) is most similar to the face, when
    /// that similarity is at least `threshold`; nil means a new person.
    public static func assign(face: FaceRecord, people: [PersonModel]) -> Int64? {
        var best: (id: Int64, score: Float)?
        for person in people {
            let reference = referenceFaces(of: person, near: face.captureDate)
            guard let mean = meanDirection(reference) else { continue }
            let score = cosine(face.embedding, mean)
            if score >= threshold, score > (best?.score ?? -.infinity) { best = (person.id, score) }
        }
        return best?.id
    }

    /// The person's faces within `window` of `date`, or else their `fallbackCount` faces nearest in time.
    static func referenceFaces(of person: PersonModel, near date: Date) -> [FaceRecord] {
        let near = person.faces.filter { abs($0.captureDate.timeIntervalSince(date)) <= window }
        if !near.isEmpty { return near }
        return Array(person.faces
            .sorted { abs($0.captureDate.timeIntervalSince(date)) < abs($1.captureDate.timeIntervalSince(date)) }
            .prefix(fallbackCount))
    }

    /// The normalised mean of the embeddings; nil when there are none (or they cancel out).
    static func meanDirection(_ faces: [FaceRecord]) -> [Float]? {
        guard let first = faces.first else { return nil }
        var sum = [Float](repeating: 0, count: first.embedding.count)
        for face in faces where face.embedding.count == sum.count {
            for index in sum.indices { sum[index] += face.embedding[index] }
        }
        let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return nil }
        return sum.map { $0 / norm }
    }

    /// Cosine similarity of two vectors.
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for index in a.indices {
            dot += a[index] * b[index]
            na += a[index] * a[index]
            nb += b[index] * b[index]
        }
        let norms = (na * nb).squareRoot()
        return norms > 0 ? dot / norms : -1
    }
}
