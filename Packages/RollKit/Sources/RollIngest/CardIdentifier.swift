import Foundation
import RollCore

/// A mounted volume that holds files from an allowed camera body.
public struct CameraCard: Sendable, Hashable {
    public var volume: MountedVolume
    public var cameraModel: String
    public var cameraSerial: String?

    public init(volume: MountedVolume, cameraModel: String, cameraSerial: String?) {
        self.volume = volume
        self.cameraModel = cameraModel
        self.cameraSerial = cameraSerial
    }
}

/// Recognises a camera card by the folders cameras write.
public enum CardIdentifier {
    /// Returns the card when `volume` has photos or videos where cameras put them (`DCFLayout`).
    ///
    /// An empty `allowedModels` takes every camera. A list of models takes only cards whose first readable photo was
    /// shot by one of them, and a card without a photo only when it has a `NNN_PANA` folder.
    /// `cameraModel` comes from the first photo that has one. A card with only videos has no cheap synchronous EXIF:
    /// it gets the maker its folders name (`LUMIX`, `Sony`), or an empty model, and no serial.
    public static func identify(_ volume: MountedVolume, allowedModels: Set<String> = []) -> CameraCard? {
        let files = DCFLayout.mediaFiles(onVolume: volume.url)
        guard !files.isEmpty else { return nil }
        let photos = files.filter { MediaTypes.kind(ofFileName: $0.lastPathComponent) == .photo }
        let headers = photos.lazy.compactMap(ImageHeader.init(url:))
        if !allowedModels.isEmpty, !photos.isEmpty {
            guard let probe = headers.first, let model = probe.model, allowedModels.contains(model) else { return nil }
            return CameraCard(volume: volume, cameraModel: model, cameraSerial: probe.serial)
        }
        if let probe = headers.first(where: { $0.model != nil }), let model = probe.model {
            return CameraCard(volume: volume, cameraModel: model, cameraSerial: probe.serial)
        }
        // Files that only have the names of photos are no sign of a camera.
        guard photos.count < files.count || headers.first != nil else { return nil }
        let maker = DCFLayout.maker(of: files)
        guard allowedModels.isEmpty || maker == DCFLayout.lumix else { return nil }
        return CameraCard(volume: volume, cameraModel: maker ?? "", cameraSerial: nil)
    }
}

/// Where cameras put their files: the folders of the DCF standard (Design rule for Camera File system) in `DCIM`, and
/// Sony's folder for videos.
enum DCFLayout {
    /// Sony cameras write their videos here, not in `DCIM`.
    static let sonyClips = "PRIVATE/M4ROOT/CLIP"
    static let lumix = "LUMIX"

    /// `100_PANA`, `100CANON`, `100MSDCF`, `10051224`: three digits and five characters. DJI names its folders
    /// `DJI_001` or `DJI_202612200712_001`.
    static func isFolderName(_ name: String) -> Bool {
        name.wholeMatch(of: /[0-9]{3}[A-Za-z0-9_]{5}|DJI_[0-9_]+/) != nil
    }

    /// `100_PANA`: the folder name LUMIX bodies use.
    static func isLumixFolderName(_ name: String) -> Bool {
        name.wholeMatch(of: /[0-9]{3}_PANA/) != nil
    }

    /// A photo or video by its extension: every maker has its own names. Hidden files and AppleDouble `._*` are none.
    static func isFileName(_ name: String) -> Bool {
        !name.hasPrefix(".") && MediaTypes.kind(ofFileName: name) != nil
    }

    /// The maker that the folders of these files name, when they do.
    static func maker(of files: [URL]) -> String? {
        let folders = Set(files.map { $0.deletingLastPathComponent().lastPathComponent })
        if folders.contains(where: isLumixFolderName) { return lumix }
        return folders.contains("CLIP") ? "Sony" : nil
    }

    /// Every media file of a camera on the volume, sorted by folder then file name. Folders that cannot
    /// be read are left out: for recognising a card only. Listing files for an import or a delete uses
    /// `readMediaFiles(onVolume:)`, which throws instead.
    static func mediaFiles(onVolume root: URL) -> [URL] {
        (try? listMediaFiles(onVolume: root, strict: false)) ?? []
    }

    /// Every media file of a camera on the volume, sorted by folder then file name. Throws when `DCIM`, a DCF folder
    /// in it or Sony's video folder cannot be read, so a scan never silently misses files, and when the volume has
    /// neither (a card pulled out).
    static func readMediaFiles(onVolume root: URL) throws -> [URL] {
        try listMediaFiles(onVolume: root, strict: true)
    }

    private static func listMediaFiles(onVolume root: URL, strict: Bool) throws -> [URL] {
        let fm = FileManager.default
        func names(in folder: URL) throws -> [String] {
            do {
                return try fm.contentsOfDirectory(atPath: folder.path).sorted()
            } catch {
                if strict { throw error }
                return []
            }
        }
        func isFolder(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        let dcim = root.appendingPathComponent("DCIM", isDirectory: true)
        let clips = root.appendingPathComponent(sonyClips, isDirectory: true)
        let hasClips = isFolder(clips)
        var folders: [URL] = []
        // A Sony card with only videos may have no DCIM. Any other card without one was pulled out.
        if isFolder(dcim) || !hasClips {
            folders = try names(in: dcim).filter(isFolderName)
                .map { dcim.appendingPathComponent($0, isDirectory: true) }.filter(isFolder)
        }
        if hasClips { folders.append(clips) }
        var result: [URL] = []
        for folder in folders {
            for name in try names(in: folder) where isFileName(name) {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                if fm.fileExists(atPath: url.path), !isFolder(url) { result.append(url) }
            }
        }
        return result
    }
}
