import Foundation
import RollCrypto
import RollEngine

/// What a text in the key field is. One field takes either key; the app says what it sees before the user goes on.
enum KeyEntry: Equatable {
    case empty
    case passphrase
    case paperKey
    /// It starts like a paper key and has this many characters.
    case unfinishedPaperKey(Int)
    /// It has the length of a paper key, and its check at the end does not fit.
    case mistypedPaperKey

    /// `AGE-SECRET-KEY-1` and 58 characters.
    static let paperKeyLength = 74
    /// Its start in a text, with hyphens that keep it on one line.
    static let start = "AGE\u{2011}SECRET\u{2011}KEY\u{2011}1"

    init(_ text: String) {
        guard text.contains(where: { !$0.isWhitespace }) else {
            self = .empty
            return
        }
        guard case .paperKey(let key) = RecoveryKey.parse(text) else {
            self = .passphrase
            return
        }
        if key.count != Self.paperKeyLength {
            self = .unfinishedPaperKey(key.count)
        } else {
            self = (try? AgeIdentity(bech32: key)) == nil ? .mistypedPaperKey : .paperKey
        }
    }

    var isWhole: Bool { self == .passphrase || self == .paperKey }

    /// The line under the field; nil when there is nothing to say. A passphrase can be anything, so nothing is said about it.
    var hint: String? {
        switch self {
        case .empty, .passphrase: nil
        case .paperKey: "This is a paper key."
        case .unfinishedPaperKey(let count):
            "A paper key has \(Self.paperKeyLength) characters. This one has \(count)."
        case .mistypedPaperKey:
            "There is a typing mistake in this paper key. After \(Self.start) it never has a 1, a B, an I or an O."
        }
    }
}

/// The key fields of a page: one that takes either key, and a second one for a backup that needs both. The texts live
/// only here, until the page closes or the key worked. They are never printed, logged or saved.
struct TypedKeys: Equatable {
    var first = ""
    var second = ""
    private(set) var needsBoth = false

    /// What goes to the engine; nil while something is missing.
    var key: RecoveryKey? {
        guard needsBoth else { return KeyEntry(first).isWhole ? RecoveryKey.parse(first) : nil }
        guard KeyEntry(first).isWhole, KeyEntry(second).isWhole else { return nil }
        switch (RecoveryKey.parse(first), RecoveryKey.parse(second)) {
        case (.passphrase(let passphrase), .paperKey(let paperKey)), (.paperKey(let paperKey), .passphrase(let passphrase)):
            return .both(passphrase: passphrase, paperKey: paperKey)
        default: return nil
        }
    }

    /// The label of each field. With one field it is both names.
    var firstLabel: String { needsBoth ? (startsWithPaperKey ? "Paper key" : "Passphrase") : "Your key" }
    var secondLabel: String { startsWithPaperKey ? "Passphrase" : "Paper key" }
    private var startsWithPaperKey: Bool {
        switch KeyEntry(first) {
        case .paperKey, .unfinishedPaperKey, .mistypedPaperKey: true
        case .empty, .passphrase: false
        }
    }

    var hint: String? {
        guard needsBoth else { return KeyEntry(first).hint }
        for text in [first, second] {
            let entry = KeyEntry(text)
            if !entry.isWhole, let hint = entry.hint { return hint }
        }
        guard KeyEntry(first).isWhole, KeyEntry(second).isWhole, key == nil else { return nil }
        return "Type your passphrase in one field, and your paper key in the other."
    }

    /// The backup does not open with one key: the text that is there stays, and the page shows a second field.
    mutating func askForBoth() { needsBoth = true }

    mutating func clear() { self = TypedKeys() }
}

extension TypedKeys: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "TypedKeys(hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

extension RecoveryKey {
    var kind: RecoveryKeyKind {
        switch self {
        case .passphrase: .passphrase
        case .paperKey: .paperKey
        case .both: .both
        }
    }
}
