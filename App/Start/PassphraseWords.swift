import Foundation
import RollEngine

/// The random passphrase: six different words of the EFF list (`PassphraseWords.credit.md`), with one space between them.
enum PassphraseWords {
    static let count = 6

    /// The words, read once, when the first one is needed.
    static let list: [String] = {
        guard let url = Bundle.main.url(forResource: "PassphraseWords", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return [] }
        return text.split(separator: "\n").map(String.init)
    }()
    private static let known = Set(list)

    /// Six words, all different. None when the list has fewer: never a short passphrase.
    static func six(from list: [String] = list) -> [String] {
        guard Set(list).count >= count else { return [] }
        var generator = SystemRandomNumberGenerator()
        var words: [String] = []
        while words.count < count {
            guard let word = list.randomElement(using: &generator) else { return [] }
            if !words.contains(word) { words.append(word) }
        }
        return words
    }

    /// The same words with another one at `index`, which is none of them.
    static func replacing(_ index: Int, in words: [String], from list: [String] = list) -> [String] {
        var generator = SystemRandomNumberGenerator()
        guard words.indices.contains(index), let word = list.filter({ !words.contains($0) }).randomElement(using: &generator)
        else { return words }
        var words = words
        words[index] = word
        return words
    }

    /// Six words of the list that somebody typed with capitals, or with more or other space than one space between them, as Album
    /// made them. Nil for every other text, and for one that is like that already.
    static func plainForm(_ typed: String) -> String? {
        let words = typed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count == count, words.allSatisfy(known.contains) else { return nil }
        let plain = words.joined(separator: " ")
        return plain == typed ? nil : plain
    }
}

/// Opens a backup with what somebody typed. The exact text goes first: it can be a passphrase of their own that only looks like the
/// six words. Only when the backup says that it is the wrong one, the plain form of the six words goes too.
@MainActor
enum TypedWords {
    static func open<Key: Sendable, Answer: Sendable>(_ typed: Key, plain: Key?, _ call: (Key) async throws -> Answer) async throws -> Answer {
        do {
            return try await call(typed)
        } catch EngineError.passphraseDoesNotMatch {
            guard let plain else { throw EngineError.passphraseDoesNotMatch }
            return try await call(plain)
        }
    }
}

extension RecoveryKey {
    /// The same key with the plain form of its six words; nil when there is no other form to try.
    var plainForm: RecoveryKey? {
        switch self {
        case .passphrase(let typed): PassphraseWords.plainForm(typed).map(RecoveryKey.passphrase)
        case .both(let typed, let paperKey): PassphraseWords.plainForm(typed).map { .both(passphrase: $0, paperKey: paperKey) }
        case .paperKey: nil
        }
    }
}
