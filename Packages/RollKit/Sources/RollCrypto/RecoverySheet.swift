import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// The printable recovery sheet for the recovery identity.
public enum RecoverySheet {
    /// Plain text for the sheet: the secret key, its recipient, the creation date (UTC) and how to
    /// decrypt a backup with the age CLI.
    public static func text(for identity: AgeIdentity, created: Date) -> String {
        let date = created.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
        return """
            Album paper key
            Created \(date) (UTC)

            This key decrypts all Album backups.
            Keep this sheet in a safe place away from your Mac.
            Anybody with this key can read your backups.

            Secret key:
            \(identity.bech32)

            Public key (recipient):
            \(identity.recipient.bech32)

            To decrypt a backup without Album:
            1. Install age from https://age-encryption.org.
            2. Put the secret key line in a file named key.txt.
            3. Run: age -d -i key.txt -o photo.jpg photo.jpg.age

            """
    }

    /// A QR code of the secret key (CIQRCodeGenerator, error correction level M), scaled up with
    /// nearest-neighbour sampling and surrounded by a white quiet zone of four modules.
    public static func qrCode(for identity: AgeIdentity) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(identity.bech32.utf8)
        filter.correctionLevel = "M"
        guard let code = filter.outputImage else { return nil }

        let scale: CGFloat = 10
        let quietZone = 4 * scale
        let scaled = code.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = scaled.extent.insetBy(dx: -quietZone, dy: -quietZone)
        let image = scaled.composited(over: CIImage(color: .white).cropped(to: extent))
        return CIContext().createCGImage(image, from: extent)
    }
}
