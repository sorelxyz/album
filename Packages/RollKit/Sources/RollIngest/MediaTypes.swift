import Foundation
import RollCore

/// The photo and video files Album takes, by their extension: one list for camera cards and dropped files.
public enum MediaTypes {
    /// The raw files of cameras that macOS decodes: Canon (CR2, CR3, CRW), Nikon (NEF, NEFX, NRW), Sony (ARW, AXR, SR2, SRF),
    /// Fujifilm (RAF), Olympus and OM (ORF, ORI), Panasonic (RW2, RAW), Leica (RWL, DNG), Pentax (PEF), Samsung (SRW),
    /// Hasselblad (3FR, FFF), Phase One (IIQ), Leaf (MOS), Minolta (MRW), Epson (ERF), Kodak (DCR). A few old Canon
    /// cameras name their raw files `TIF`; that name says nothing about a file, so it is not here.
    public static let rawExtensions: Set<String> = [
        "3FR", "ARW", "AXR", "CR2", "CR3", "CRW", "DCR", "DNG", "ERF", "FFF", "IIQ", "MOS", "MRW", "NEF", "NEFX", "NRW",
        "ORF", "ORI", "PEF", "RAF", "RAW", "RW2", "RWL", "SR2", "SRF", "SRW",
    ]
    /// Still images that ImageIO reads: raw files, JPEG, HEIF and TIFF.
    public static let photoExtensions: Set<String> = rawExtensions.union(["JPG", "JPEG", "HEIC", "HEIF", "HIF", "TIF", "TIFF"])
    /// Videos that AVFoundation reads.
    public static let videoExtensions: Set<String> = ["MOV", "MP4"]

    /// The kind of a file by its extension (any case); nil for a file Album does not take.
    public static func kind(ofFileName name: String) -> MediaKind? {
        let ext = (name as NSString).pathExtension.uppercased()
        if photoExtensions.contains(ext) { return .photo }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }
}
