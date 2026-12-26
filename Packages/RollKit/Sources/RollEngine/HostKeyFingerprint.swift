import CryptoKit
import Foundation

/// The SHA-256 fingerprint of an SSH host key, as OpenSSH prints it (`ssh-keygen -lf`).
public enum HostKeyFingerprint {
    /// `SHA256:<base64 of the SHA-256 of the key blob, without padding>` for an OpenSSH public key
    /// line (`ssh-ed25519 AAAA… [comment]`). Nil when the line has no valid base64 key blob.
    public static func sha256(openSSHPublicKey line: String) -> String? {
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2 else { return nil }
        var base64 = String(fields[1])
        // Tolerate a key written without its base64 padding.
        while base64.count % 4 != 0 { base64.append("=") }
        guard let blob = Data(base64Encoded: base64), !blob.isEmpty else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}
