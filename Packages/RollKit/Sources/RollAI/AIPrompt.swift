import Foundation

/// The words that go to the image model around those of the person. The model draws the whole picture again, so the
/// prompt says in detail what must stay.
enum AIPrompt {
    static func text(instruction: String, hasMask: Bool) -> String {
        let wish = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        return hasMask ? painted(wish) : whole(wish)
    }

    private static func painted(_ wish: String) -> String {
        """
        Edit the first picture. It is a cut-out of a real photograph and will be put back into the photograph at exactly the same place.
        The second picture is a map with the same framing. White marks the only part that may change. Black must stay as it is. The map is not a part of the photograph: never draw it, its edge or its colours.

        The change, only in the white part:
        \(wish)

        Rules:
        - Change only what is asked, and only in the white part. Change nothing that is not asked for.
        - Keep everything else exactly as it is: every person, face, expression, hair, hand, body and piece of clothing, every object, every written word and the background.
        - Keep the light, shadows, white balance, colours, brightness, contrast, sharpness, blur, noise and grain of the photograph. Do not make it more beautiful, smoother, sharper or cleaner.
        - What is new must look as if the same camera took it in the same moment: the same direction of light, perspective, size, focus and grain, and it must continue without a visible border into what is around it.
        - When something is removed, also remove its shadow and its reflection in the white part, and show what would be behind it.
        - \(framing)
        """
    }

    private static func whole(_ wish: String) -> String {
        """
        Edit this real photograph.

        The change:
        \(wish)

        Rules:
        - Change only what is asked. When the change is about one thing, everything else stays exactly as it is. When it is about the whole photograph, such as the light, the weather, the season or the colours, change that and keep every person and object in its place, shape and size.
        - Keep every person the same person: face, expression, age, skin, hair, body, hands and clothing do not change, unless that is asked for.
        - If the change is not about light or colour, keep the light, shadows, white balance, colours, brightness and contrast.
        - Keep the sharpness, blur, noise and grain of the photograph. Do not make it more beautiful, smoother, sharper or cleaner. Do not add or remove anything that is not asked for.
        - What is new must look as if the same camera took it in the same moment. When something is removed, also remove its shadow and its reflection, and show what would be behind it.
        - \(framing)
        """
    }

    private static let framing = """
        Return one picture with exactly the same framing as the first picture: everything stays at the same place and in the same size, up to every edge. Do not crop, zoom, move, turn, mirror or extend it. Add no border, text or mark.
        """
}
