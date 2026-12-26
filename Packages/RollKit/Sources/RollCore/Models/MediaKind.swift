/// The kind of a media file. This is the one media type shared by every module.
public enum MediaKind: String, Codable, Sendable, Hashable {
    case photo
    case video
}
