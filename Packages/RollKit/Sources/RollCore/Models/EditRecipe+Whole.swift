import Foundation

/// An edit that is read for a link. `JSONDecoder` alone leaves out a mask, a mixer or a preset that it cannot read, so that
/// the user keeps the rest of the edit. For others that is not good enough: a mask can cover something.
extension EditRecipe {
    /// Nil when a part of `text` cannot be read, or when a mask in it has no value for one of its fields.
    public init?(whole text: String) {
        let decoder = JSONDecoder()
        decoder.userInfo[.wholeEdit] = true
        guard let recipe = try? decoder.decode(EditRecipe.self, from: Data(text.utf8)) else { return nil }
        self = recipe
    }
}

extension CodingUserInfoKey {
    fileprivate static let wholeEdit = CodingUserInfoKey(rawValue: "wholeEdit")!
}

extension Decoder {
    /// Nothing may be left out (`EditRecipe.init(whole:)`).
    var needsWholeEdit: Bool { userInfo[.wholeEdit] as? Bool == true }

    /// What `read` gives, or `other` when that cannot be read and may be left out.
    func part<T>(or other: T, _ read: () throws -> T) throws -> T {
        do { return try read() } catch where !needsWholeEdit { return other }
    }
}

extension KeyedDecodingContainer {
    /// The value, or `other` when the text has none and it is not `needed`.
    func value<T: Decodable>(_ key: Key, or other: T, needed: Bool) throws -> T {
        try needed ? decode(T.self, forKey: key) : decodeIfPresent(T.self, forKey: key) ?? other
    }
}
