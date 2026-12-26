import Foundation

/// The rules for the password of a share. A person with the link can try passwords without a limit, so a short one is
/// refused, and so is one that the page's password field cannot take.
public enum SharePasswordRules {
    public enum Problem: Error, Equatable, Sendable {
        case tooShort
        /// People do not see a space at the start or at the end, and leave it out.
        case spaceAtTheEnds
        /// A line break, a tab or another control character.
        case cannotBeTyped
    }

    public static let minimumLength = 8

    /// What is wrong with `password`, or nil. The length counts the characters that people see.
    public static func check(_ password: String) -> Problem? {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < minimumLength { return .tooShort }
        if trimmed != password { return .spaceAtTheEnds }
        if password.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.newlines).contains($0) }) {
            return .cannotBeTyped
        }
        return nil
    }

    // MARK: - Suggestion

    static let suggestedWordCount = 7

    /// Two syllables of a consonant and a vowel, like "kanu". Only consonants that sound the same in most languages,
    /// and no words that mean something rude.
    static let words: [String] = {
        let syllables = "bdfgklmnprstvz".flatMap { consonant in "aeiou".map { "\(consonant)\($0)" } }
        let rude: Set<String> = [
            "bite", "buta", "dodo", "fota", "futa", "fute", "futu", "kaka", "kuka", "kulo", "mona", "nega", "nego", "niga",
            "nigo", "pedo", "pene", "pipi", "popo", "pula", "pupu", "puta", "puto", "suka", "teta", "tete", "zizi",
        ]
        return syllables.flatMap { first in syllables.map { first + $0 } }.filter { !rude.contains($0) }
    }()

    /// A new password of seven such words, like "kanu-tobi-lise-mora-peda-vilu-gaso": more than 85 bits, small letters
    /// only, easy to read aloud.
    public static func suggestion() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<suggestedWordCount).map { _ in words.randomElement(using: &generator)! }.joined(separator: "-")
    }
}
