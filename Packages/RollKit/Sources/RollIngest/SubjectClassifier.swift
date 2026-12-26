import Foundation
import Vision

/// Finds the subjects of a photo with Vision's image classifier.
public enum SubjectClassifier {
    public static let minimumConfidence = 0.3
    public static let maximumCount = 8

    /// Subjects with confidence ≥ 0.3, highest first, at most 8, one entry per subject.
    /// Pass a thumbnail (for example the `.medium` tier); the request takes about 10 ms.
    public static func subjects(jpegData: Data) throws -> [(label: String, confidence: Double)] {
        let request = VNClassifyImageRequest()
        request.revision = VNClassifyImageRequestRevision2
        let handler = VNImageRequestHandler(data: jpegData, options: [:])
        try handler.perform([request])

        var best: [String: Double] = [:]
        for observation in request.results ?? [] {
            let confidence = Double(observation.confidence)
            guard confidence >= minimumConfidence,
                  let label = SubjectVocabulary.normalize(observation.identifier)
            else { continue }
            best[label] = max(best[label] ?? 0, confidence)
        }
        return best
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(maximumCount)
            .map { (label: $0.key, confidence: $0.value) }
    }
}
