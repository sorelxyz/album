import Observation
import RollCore

/// The edit that ⌘C took, for ⌘V on other photos.
@MainActor
@Observable
final class EditClipboard {
    var recipe: EditRecipe?
}
