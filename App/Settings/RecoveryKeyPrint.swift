import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import RollCrypto
import RollEngine
import SwiftUI

/// The recovery sheet: its text and QR code from `RecoverySheet` (RollCrypto).
///
/// `PreviewEngine` returns a placeholder that is not a real age key. For it, the text is
/// built in the same layout and the QR code holds the placeholder string.
enum RecoveryKeyText {
    static func sheet(kit: RecoveryKit, created: Date) -> (text: String, qr: CGImage?) {
        if let identity = try? AgeIdentity(bech32: kit.recoveryIdentityBech32) {
            return (RecoverySheet.text(for: identity, created: created), RecoverySheet.qrCode(for: identity))
        }
        let date = created.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
        let text = """
            Album paper key
            Created \(date) (UTC)

            This key decrypts all Album backups.
            Keep this sheet in a safe place away from your Mac.
            Anybody with this key can read your backups.

            Secret key:
            \(kit.recoveryIdentityBech32)

            Public key (recipient):
            \(kit.recoveryRecipient)

            To decrypt a backup without Album:
            1. Install age from https://age-encryption.org.
            2. Put the secret key line in a file named key.txt.
            3. Run: age -d -i key.txt -o photo.jpg photo.jpg.age

            """
        return (text, qrCode(kit.recoveryIdentityBech32))
    }

    private static func qrCode(_ message: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(message.utf8)
        filter.correctionLevel = "M"
        guard let code = filter.outputImage else { return nil }
        let scale: CGFloat = 10
        let scaled = code.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = scaled.extent.insetBy(dx: -4 * scale, dy: -4 * scale)
        let image = scaled.composited(over: CIImage(color: .white).cropped(to: extent))
        return CIContext().createCGImage(image, from: extent)
    }
}

/// Prints the recovery sheet with `NSPrintOperation`: the sheet text and the QR code, black
/// on white, on one page.
@MainActor
enum RecoveryKeyPrinter {
    static func print(text: String, qr: CGImage?) {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.topMargin = 48
        info.bottomMargin = 48
        info.leftMargin = 48
        info.rightMargin = 48
        info.horizontalPagination = .fit
        info.verticalPagination = .fit
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let size = NSSize(
            width: info.paperSize.width - info.leftMargin - info.rightMargin,
            height: info.paperSize.height - info.topMargin - info.bottomMargin)
        let page = NSHostingView(rootView: RecoveryPrintPage(text: text, qr: qr))
        page.frame = NSRect(origin: .zero, size: size)
        page.appearance = NSAppearance(named: .aqua)
        let operation = NSPrintOperation(view: page, printInfo: info)
        operation.jobTitle = "Album paper key"
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
    }
}

/// The printed page.
private struct RecoveryPrintPage: View {
    var text: String
    var qr: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.black)
                .fixedSize(horizontal: false, vertical: true)
            if let qr {
                Image(decorative: qr, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 200, height: 200)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white)
        .environment(\.colorScheme, .light)
    }
}
