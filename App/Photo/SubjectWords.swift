/// Turns a subject ("dog", "snow") into the words that start a sentence: "A dog", "Snow".
///
/// Only things that a photo can be *of* are here. The classifier also finds "sky", "blue sky" or "frozen"; those would
/// read badly as the first words of a headline.
enum SubjectWords {
    static func headline(_ subject: String) -> String? {
        if plain.contains(subject) { return subject.prefix(1).uppercased() + subject.dropFirst() }
        guard countable.contains(subject) else { return nil }
        return (startsWithVowelSound(subject) ? "An " : "A ") + subject
    }

    /// The subject inside a sentence: "Photos with a dog", "with an otter", "with snow". When the lists do not know it, it
    /// has no article.
    static func inSentence(_ subject: String) -> String {
        if let words = several[subject] { return words }
        guard countable.contains(subject) || countableInSearch.contains(subject) else { return subject }
        return (startsWithVowelSound(subject) ? "an " : "a ") + subject
    }

    private static func startsWithVowelSound(_ word: String) -> Bool {
        word.first.map { "aeiou".contains($0) } ?? false
    }

    /// Without an article.
    private static let plain: Set<String> = [
        "food", "snow", "ice", "fireworks", "coffee", "tea", "wine", "red wine", "white wine", "sparkling wine", "beer",
        "pasta", "sushi", "seafood", "bread", "people", "water", "ruins", "sheep", "fish", "deer", "rocks",
    ]

    private static let countable: Set<String> = [
        // Animals
        "dog", "cat", "bird", "eagle", "owl", "parrot", "penguin", "gull", "heron", "duck", "swan", "pigeon", "dove",
        "flamingo", "hummingbird", "sparrow", "peacock", "pelican", "stork", "toucan", "woodpecker", "vulture", "puffin",
        "raven", "ostrich", "goldfish", "shark", "rabbit", "tortoise", "turtle", "lizard", "gecko", "iguana", "chameleon",
        "crocodile", "ladybug", "ant", "insect", "horse", "cow", "bear", "fox", "wolf", "squirrel",
        // Food
        "pizza", "salad", "hamburger", "sandwich", "soup", "steak", "dessert", "cocktail", "cake", "birthday cake",
        "wedding cake", "cupcake",
        // Places and nature
        "snowman", "glacier", "mountain", "hill", "cliff", "canyon", "volcano", "lake", "river", "waterfall", "creek",
        "harbour", "beach", "street", "skyscraper", "monument", "museum", "castle", "house", "barn", "sunset", "storm",
        "thunderstorm", "rainbow", "forest", "tree", "palm tree", "oak tree", "maple tree", "jungle", "garden", "park",
        "flower", "rose", "tulip", "sunflower", "daisy", "orchid", "lily", "bouquet", "pool", "library", "airport",
        "train station",
        // Things that move
        "car", "sportscar", "jeep", "convertible", "truck", "van", "bus", "motorcycle", "bicycle", "boat", "sailboat",
        "yacht", "canoe", "kayak", "rowboat", "cruise ship", "ferry", "airplane", "train", "streetcar", "hot air balloon",
        // People and days
        "crowd", "child", "baby", "wedding", "bride", "groom", "celebration", "concert", "singer", "bonfire", "candle",
        "guitar", "piano", "book", "tent", "gift", "balloon", "stuffed animal",
    ]

    /// Photos rarely have only one of them.
    private static let several = ["flower": "flowers", "mountain": "mountains"]

    /// Things that somebody looks for, but that do not say what a photo is of.
    private static let countableInSearch: Set<String> = [
        "city", "building", "bridge", "tower", "lighthouse", "windmill", "fountain", "statue", "road", "island", "farm", "door",
        "window", "plant", "animal", "butterfly", "bee", "dragonfly", "spider", "snail", "frog", "snake", "otter", "elephant",
        "lion", "tiger", "leopard", "cheetah", "giraffe", "zebra", "camel", "donkey", "goat", "pig", "koala", "kangaroo",
        "panda", "seal", "whale", "dolphin", "hedgehog", "hamster", "helicopter", "tractor", "scooter", "umbrella", "clock",
        "chair", "table", "bed", "sofa", "lamp", "computer", "laptop", "phone", "television", "camera",
    ]
}
