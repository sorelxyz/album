import Foundation
import RollEngine

/// The words about links. Pure, for tests.
///
/// The storage company also serves the page, so no text says that nobody else can see the photos.
enum ShareTexts {
    static let encrypted = "The files are encrypted. The key is in the link."
    static let rawSwitch = "People can download RAW files"
    static let rawNote = "RAW files show the whole picture, without your crop and edits. "
        + "RAW files contain the camera's serial number, and the location if the camera saved it."
    static let passwordSwitch = "Ask for a password"
    static let passwordNote = "Album does not save the password, so copy it now. Do not send it together with the link."
    static let setUpTitle = "Sharing needs a place first"
    static let allTooLarge = "All videos of this album are too large for a link."
    static let noAnswer = "Album's helper does not answer."
    static let notMade = "The link was not made. Try again."
    static let setUpMessage = "A shared album is on a small web page, in online storage of your own. You set it up once, in the settings."

    /// The engine did not say anything: what was asked can be done, or not.
    static func isSilence(_ error: any Error) -> Bool {
        switch error as? XPCEngineError {
        case .timedOut, .connection: true
        default: false
        }
    }

    static func problem(_ error: any Error) -> String { isSilence(error) ? noAnswer : error.localizedDescription }

    static func title(_ album: String) -> String { "Share \(album)" }

    /// "12 photos and 2 videos".
    static func contents(photos: Int, videos: Int) -> String {
        let parts = [photos > 0 ? Formats.count(photos, "photo") : nil, videos > 0 ? Formats.count(videos, "video") : nil]
        let known = parts.compactMap(\.self)
        return known.isEmpty ? "No photos" : known.joined(separator: " and ")
    }

    /// "12 photos and 2 videos, about 340 MB to upload".
    static func plan(_ plan: SharePlan, allowsRAW: Bool) -> String {
        let bytes = plan.bytes + (allowsRAW ? plan.rawBytes : 0)
        return "\(contents(photos: plan.photos, videos: plan.videos)), about \(Formats.bytes(bytes)) to upload"
    }

    static func names(_ names: [String]) -> String {
        let shown = names.count > 4 ? Array(names.prefix(3)) + ["\(names.count - 3) more"] : names
        guard let last = shown.last, shown.count > 1 else { return shown.first ?? "" }
        return shown.dropLast().joined(separator: ", ") + " and " + last
    }

    static func tooLarge(_ videos: [String]) -> String {
        "Too large for a link, so \(videos.count == 1 ? "it stays" : "they stay") out: \(names(videos))"
    }

    static func leftOut(_ files: [String]) -> String { "Not in the link: \(names(files))" }

    /// Videos that Album does not make again by itself, because the Mac could stop again.
    static func interrupted(_ videos: [String]) -> String {
        "Not in the link: \(names(videos)). This Mac or Album stopped while Album made \(videos.count == 1 ? "the video" : "these videos")."
    }

    static func changes(_ count: Int) -> String { "\(Formats.count(count, "change")) since you shared" }

    /// Who can open a link now. Album does not always know: an answer of the storage got lost, or another Mac made the link.
    private enum Reach { case open, maybe, closed }

    private static func reach(_ share: ShareSummary) -> Reach { share.isOpen ? .open : share.mayBeOpen ? .maybe : .closed }

    /// Another Mac left it, and it goes on only when the user wants it.
    static func isLeftOver(_ share: ShareSummary) -> Bool { [.user, .look].contains(share.waits) }

    /// What people can do with the link now.
    static func audience(_ share: ShareSummary) -> String {
        switch reach(share) {
        case .open:
            share.hasPassword
                ? "Everybody with the link and the password can see these photos."
                : "Everybody with the link can see these photos."
        case .maybe: "People may be able to open this link."
        case .closed: isLeftOver(share) ? "Nobody can open this link." : "The link opens when all files are there."
        }
    }

    /// nil when there is nothing to say about RAW files.
    static func raw(_ share: ShareSummary) -> String? {
        guard share.hasRAW else { return nil }
        return switch reach(share) {
        case .open: "People can download RAW files."
        case .maybe: "People may be able to download RAW files."
        case .closed: isLeftOver(share) ? nil : "People will be able to download RAW files."
        }
    }

    /// nil when the album is there. A link that another Mac left says it in its first line.
    static func albumGone(_ share: ShareSummary) -> String? {
        guard share.collection == nil, !isLeftOver(share) else { return nil }
        return "The album is gone. The link \(share.isOpen ? "still shows" : "will show") its photos."
    }

    /// What VoiceOver says about an album with a link.
    static func mark(_ share: ShareSummary) -> String {
        switch reach(share) {
        case .open: "shared with a link"
        case .maybe: "maybe shared with a link"
        case .closed: "has a link that nobody can open"
        }
    }

    static func copied(_ share: ShareSummary) -> String {
        guard reach(share) == .closed else { return "The link is copied" }
        return "The link is copied. " + (isLeftOver(share) ? "Nobody can open it." : "It opens when all files are there.")
    }

    /// What the link does now; nil when it is ready.
    static func progress(_ share: ShareSummary) -> String? {
        switch share.state {
        case .ready:
            return waits(share, started: true)
        case .preparing(let done, let total):
            guard let waits = waits(share, started: done > 0) else {
                return done == total ? "Finishing" : "\(done.formatted()) of \(total.formatted()) uploaded"
            }
            // Of a link that can be gone, nothing says how much of it is up.
            return done == 0 || share.waits == .look ? waits : "\(done.formatted()) of \(total.formatted()) uploaded. \(waits)"
        case .stopping: return "Deleting the files"
        case .failed(let problem):
            if isLeftOver(share) { return leftOver(share, problem) }
            return (share.isOpen ? "The link is not up to date. " : "") + problem + " "
                + (waits(share, started: true) ?? "Album tries again.")
        }
    }

    /// Is it complete? And what can the user do? It comes from an old Mac, or from this one before another Mac had the library.
    private static func leftOver(_ share: ShareSummary, _ problem: String) -> String {
        guard share.collection != nil else {
            return "This link is from before your library moved, and its album is gone. "
                + (waits(share, started: true) ?? "You can only stop it.")
        }
        if let look = waits(share, started: true) { return problem + " " + look }
        return switch reach(share) {
        case .open: "This link is from before your library moved. Update it or stop it."
        case .maybe: "Album does not know whether this link is complete. Update it or stop it."
        case .closed: problem
        }
    }

    /// Why nothing goes up now, in the words of the backup.
    private static func waits(_ share: ShareSummary, started: Bool) -> String? {
        switch share.waits {
        case .paused(let pause): BackupWords.reason(pause).map { $0.hasSuffix(".") ? $0 : $0 + "." }
        case .backup: started ? "Goes on after the backup." : "Starts after the backup."
        case .videos: "The videos wait while this Mac is hot or in Low Power Mode."
        case .backupPlace: "Waits until a backup place answers."
        case .look: "Album first looks whether this link still exists."
        case .listOfPhotos: "A photo is leaving this link. Its name and date stay there until a backup place answers."
        case .user, nil: nil
        }
    }

    /// One line for the settings.
    static func status(_ share: ShareSummary) -> String {
        switch share.state {
        case .ready: progress(share) ?? (share.changesSince > 0 ? changes(share.changesSince) : "Shared")
        case .stopping: stopWord(share)
        case .preparing, .failed: progress(share) ?? ""
        }
    }

    /// One or two words for a link that is being stopped.
    static func stopWord(_ share: ShareSummary) -> String {
        guard share.problem != nil else { return "Stopping" }
        return switch reach(share) {
        case .open: "Still public"
        case .maybe: "Maybe public"
        case .closed: "Not deleted yet"
        }
    }

    // MARK: The password

    static let closeTitle = "Close without the password?"
    static let closeMessage = "Album cannot show it again."

    static func quitTitle(_ count: Int) -> String { "Quit without the \(count == 1 ? "password" : "passwords")?" }

    static func quitMessage(_ albums: [String]) -> String {
        albums.count == 1
            ? "Nobody copied the password of the link to \(names(albums)). Album cannot show it again."
            : "Nobody copied the passwords of the links to \(names(albums)). Album cannot show them again."
    }

    static func quitButtons(_ count: Int) -> [String] {
        count == 1
            ? ["Copy password and quit", "Quit without it", "Cancel"]
            : ["Copy passwords and quit", "Quit without them", "Cancel"]
    }

    // MARK: Stop

    static func stopTitle(_ name: String) -> String { "Stop sharing \(name)?" }

    static func stopMessage(_ share: ShareSummary) -> String {
        reach(share) != .closed
            ? "Album deletes the page and all files of this link. After that nobody can open it, and you cannot take this back. The photos in your library stay."
            : "Album deletes the files that are already in the storage. The link never opens, and you cannot take this back. The photos in your library stay."
    }

    /// People may have it open until the last file is gone.
    static func stopping(_ share: ShareSummary) -> String {
        switch (share.problem, reach(share)) {
        case (nil, .open): "People can open the link until all files are deleted."
        case (nil, .maybe): "People may be able to open the link until all files are deleted."
        case (nil, .closed): "Album deletes the files that are already in the storage."
        case (let problem?, .open): "The link is still public. \(problem) Album tries again until the files are gone."
        case (let problem?, .maybe):
            "People may still be able to open the link. \(problem) Album tries again until the files are gone."
        case (let problem?, .closed): "Some files are still in the storage. \(problem) Album tries again until they are gone."
        }
    }

    static func forgetTitle(_ name: String) -> String { "Forget the link to \(name)?" }

    static func forgetMessage(_ share: ShareSummary) -> String {
        let rest = switch reach(share) {
        case .open: "people with the link can open it."
        case .maybe: "people with the link may be able to open it."
        case .closed: "they stay there. Nobody can open the link."
        }
        return "Album cannot remove the files of this link. If the storage still exists, \(rest) Forget it anyway?"
    }

    // MARK: Settings

    static let testDidNotEnd = "The test did not end. Test again."
    static let newAddress = "A new address changes your links. Links that you sent keep the old address."

    static func bucketOfLinks(_ bucket: String) -> String {
        "Your links are in the bucket “\(bucket)”. Enter its key to change or stop them."
    }

    static func stopped(_ name: String) -> String { "The link to \(name) is gone" }
}

/// The rights of the key for sharing, a file to import at OVHcloud: only this bucket, and all that a link needs.
enum SharePolicy {
    static let actions = [
        "s3:PutObject", "s3:PutObjectAcl", "s3:DeleteObject", "s3:ListBucket", "s3:ListBucketVersions",
        "s3:ListBucketMultipartUploads", "s3:AbortMultipartUpload",
    ]

    static func json(bucket: String) -> String {
        """
        {
          "Statement": [
            {
              "Sid": "AlbumSharing",
              "Effect": "Allow",
              "Action": [
        \(actions.map { "        \"\($0)\"" }.joined(separator: ",\n"))
              ],
              "Resource": [
                "arn:aws:s3:::\(bucket)",
                "arn:aws:s3:::\(bucket)/*"
              ]
            }
          ]
        }
        """
    }
}
