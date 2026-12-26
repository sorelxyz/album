import CryptoKit
import Foundation

public enum FaceModelError: Error, Equatable, Sendable, LocalizedError {
    /// The downloaded file is not the pinned model.
    case checksumMismatch
    case downloadFailed(String)
    /// The model file cannot be read, or uses an operation the embedder does not run.
    case invalidModel(String)
    /// This Mac has no Metal device to run the model on.
    case noMetalDevice

    public var errorDescription: String? {
        switch self {
        case .checksumMismatch: "The face model that was downloaded is not the expected file."
        case .downloadFailed(let detail): "The face model could not be downloaded: \(detail)"
        case .invalidModel(let detail): "The face model cannot be used: \(detail)"
        case .noMetalDevice: "This Mac has no graphics device for face recognition."
        }
    }
}

/// The AuraFace-v1 face embedding model (`glintr100.onnx`, Apache-2.0) from the official repository
/// `fal/AuraFace-v1` on Hugging Face, pinned to one commit and its SHA-256. It is downloaded on first
/// use and is never part of the app or the repository.
public enum FaceModelStore {
    public static let repository = "fal/AuraFace-v1"
    /// The repository commit (`/api/models/fal/AuraFace-v1/revision/main`, 2024-08-26).
    public static let commit = "af6d057c9b0ec4071d4c49c80e3539258798b609"
    /// The LFS object id (SHA-256) of `glintr100.onnx` at that commit.
    public static let sha256 = "a7933ea5330113b01c9b60351d8f4c33003f145d8470ac5f0e52ee2effe25c60"
    public static let byteCount: Int64 = 260_694_151
    public static let fileName = "auraface-v1-glintr100.onnx"

    public static var sourceURL: URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(commit)/glintr100.onnx")!
    }

    /// `<appSupport>/models/auraface-v1-glintr100.onnx`.
    public static func modelURL(appSupport: URL) -> URL {
        appSupport.appendingPathComponent("models", isDirectory: true).appendingPathComponent(fileName, isDirectory: false)
    }

    /// True when a file of the model's size is in place (`install` checks the hash).
    public static func isInstalled(appSupport: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: modelURL(appSupport: appSupport).path)
        return (attributes?[.size] as? NSNumber)?.int64Value == byteCount
    }

    /// The model file, checked against the pinned SHA-256. A missing or wrong file is downloaded
    /// again from `sourceURL`.
    public static func install(appSupport: URL, session: URLSession = .shared) async throws -> URL {
        let target = modelURL(appSupport: appSupport)
        if FileManager.default.fileExists(atPath: target.path) {
            if try await Task.detached(operation: { try sha256Hex(of: target) }).value == sha256 { return target }
            try? FileManager.default.removeItem(at: target)
        }
        try await install(from: sourceURL, expectedSHA256: sha256, to: target, session: session)
        return target
    }

    /// Downloads `source` to `<target>.partial`, checks its SHA-256, then renames it to `target`.
    static func install(
        from source: URL, expectedSHA256: String, to target: URL, session: URLSession = .shared
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = target.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        if source.isFileURL {
            try fm.copyItem(at: source, to: partial)
        } else {
            let downloaded: URL
            let response: URLResponse
            do {
                (downloaded, response) = try await session.download(from: source)
            } catch {
                throw FaceModelError.downloadFailed(error.localizedDescription)
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                try? fm.removeItem(at: downloaded)
                throw FaceModelError.downloadFailed("HTTP \(http.statusCode)")
            }
            try fm.moveItem(at: downloaded, to: partial)
        }
        let hash = try await Task.detached { try sha256Hex(of: partial) }.value
        guard hash == expectedSHA256 else {
            try? fm.removeItem(at: partial)
            throw FaceModelError.checksumMismatch
        }
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: partial, to: target)
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try handle.read(upToCount: 4 << 20), !block.isEmpty {
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
