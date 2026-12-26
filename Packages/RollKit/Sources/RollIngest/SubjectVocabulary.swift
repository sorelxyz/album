import Foundation

/// Maps Vision classification identifiers (`VNClassifyImageRequest` revision 2, 1303 labels)
/// to the short lowercase "Subjects" the app shows, and each subject to an SF Symbol.
public enum SubjectVocabulary {
    /// The subject for a Vision identifier, or nil for labels too generic to be useful
    /// (`outdoor`, `structure`, …). Unlisted identifiers pass through with `_` as a space.
    public static func normalize(_ visionIdentifier: String) -> String? {
        let id = visionIdentifier.lowercased().trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, !ignored.contains(id) else { return nil }
        if let alias = aliases[id] { return alias }
        return id.replacingOccurrences(of: "_", with: " ")
    }

    /// The SF Symbol for a subject; `sparkle` when there is no specific one.
    public static func symbolName(for subject: String) -> String {
        symbols[subject] ?? "sparkle"
    }

    // MARK: - Tables

    /// Generic or parent labels that would add noise (e.g. `feline` also fires for lions).
    static let ignored: Set<String> = [
        "outdoor", "structure", "material", "land", "textile", "wood_natural", "wood_processed",
        "raw_glass", "liquid", "machine", "conveyance", "container", "housewares",
        "consumer_electronics", "daytime", "light", "interior_room", "feline", "canine",
        "celestial_body", "celestial_body_other", "mammal", "arthropods", "ungulates",
        "decoration", "tool", "games", "recreation", "media", "document", "printed_page",
    ]

    static let aliases: [String: String] = {
        var map: [String: String] = [:]
        let dogs = [
            "dog", "australian_shepherd", "basenji", "basset", "beagle", "bernese_mountain", "bichon",
            "bulldog", "chihuahua", "collie", "corgi", "dachshund", "dalmatian", "doberman",
            "german_shepherd", "greyhound", "hound", "husky", "irish_wolfhound", "jack_russell_terrier",
            "malamute", "malinois", "mastiff", "newfoundland", "pitbull", "pomeranian", "poodle", "pug",
            "retriever", "ridgeback", "rottweiler", "saint_bernard", "schnauzer", "setter", "sheepdog",
            "spaniel", "terrier", "vizsla", "weimaraner",
        ]
        for id in dogs { map[id] = "dog" }
        for id in ["cat", "adult_cat", "kitten"] { map[id] = "cat" }
        for id in ["snow", "blizzard"] { map[id] = "snow" }
        for id in ["beach", "shore"] { map[id] = "beach" }
        for id in ["water", "water_body", "waterways"] { map[id] = "water" }
        for id in ["adult", "teen", "people"] { map[id] = "people" }
        for id in ["house_single", "domicile"] { map[id] = "house" }
        let renamed: [String: String] = [
            "cityscape": "city", "sunset_sunrise": "sunset", "alligator_crocodile": "crocodile",
            "coyote_wolf": "wolf", "cake_regular": "cake", "balloon_hotair": "hot air balloon",
            "train_real": "train", "basket_container": "basket", "bathroom_room": "bathroom",
            "kitchen_room": "kitchen", "interior_shop": "shop", "pot_cooking": "pot",
            "crane_construction": "crane", "cricket_sport": "cricket", "fencing_sport": "fencing",
            "squash_sport": "squash", "iron_clothing": "iron", "organ_instrument": "organ",
            "drone_machine": "drone", "submarine_water": "submarine", "straw_drinking": "straw",
            "straw_hay": "hay", "tea_drink": "tea", "jockey_horse": "jockey", "slide_toy": "slide",
            "swing_playground": "swing", "speakers_music": "speakers", "pepper_veggie": "pepper",
            "candy_other": "candy", "chair_other": "chair", "glove_other": "glove",
            "road_other": "road", "snake_other": "snake", "engine_vehicle": "engine",
            "automobile": "car", "stuffed_animals": "stuffed animal",
        ]
        map.merge(renamed) { _, new in new }
        return map
    }()

    static let symbols: [String: String] = {
        var map: [String: String] = [:]
        func set(_ symbol: String, _ subjects: [String]) {
            for subject in subjects { map[subject] = symbol }
        }
        set("dog", ["dog"])
        set("cat", ["cat"])
        set("bird", ["bird", "eagle", "owl", "parrot", "penguin", "gull", "heron", "duck", "swan", "pigeon",
                     "dove", "flamingo", "hummingbird", "sparrow", "raptor", "peacock", "pelican", "stork",
                     "toucan", "woodpecker", "vulture", "puffin", "raven", "sandpiper", "parakeet",
                     "cockatoo", "ostrich", "peregrine", "poultry"])
        set("fish", ["fish", "goldfish", "koi", "shark", "clownfish", "angelfish", "salmon", "trout", "tuna"])
        set("hare", ["rabbit"])
        set("tortoise", ["tortoise", "turtle"])
        set("lizard", ["lizard", "gecko", "iguana", "chameleon", "reptile", "crocodile"])
        set("ladybug", ["ladybug"])
        set("ant", ["ant", "insect"])
        set("pawprint", ["animal", "horse", "cow", "sheep", "deer", "bear", "fox", "wolf", "squirrel"])
        set("fork.knife", ["food", "pizza", "pasta", "salad", "sushi", "hamburger", "sandwich",
                           "soup", "steak", "meat", "seafood", "bread", "baked goods", "dessert"])
        set("cup.and.saucer", ["drink", "coffee", "tea"])
        set("wineglass", ["wine", "red wine", "white wine", "sparkling wine", "cocktail", "beer"])
        set("birthday.cake", ["cake", "birthday cake", "wedding cake", "cupcake"])
        set("carrot", ["vegetable", "carrot"])
        set("snowflake", ["snow", "snowman", "glacier", "ice", "frozen", "winter sport"])
        set("mountain.2", ["mountain", "hill", "cliff", "canyon", "volcano", "rocks"])
        set("water.waves", ["water", "ocean", "lake", "river", "waterfall", "creek", "underwater", "harbour"])
        set("beach.umbrella", ["beach", "sand"])
        set("building.2", ["city", "skyscraper", "building", "street", "alley"])
        set("building.columns", ["monument", "museum", "ruins", "castle"])
        set("house", ["house", "barn", "shed"])
        set("sunset", ["sunset"])
        set("sun.max", ["sun"])
        set("cloud", ["sky", "blue sky", "cloudy", "haze"])
        set("cloud.bolt", ["storm", "thunderstorm", "lightning"])
        set("rainbow", ["rainbow"])
        set("moon.stars", ["night sky", "aurora"])
        set("moon", ["moon"])
        set("tree", ["forest", "tree", "jungle", "evergreen", "palm tree", "oak tree", "maple tree", "sequoia"])
        set("leaf", ["plant", "grass", "foliage", "vegetation", "shrub", "garden", "ferns", "moss", "park"])
        set("camera.macro", ["flower", "blossom", "rose", "tulip", "sunflower", "daisy", "orchid", "lily",
                             "flower arrangement", "bouquet"])
        set("car", ["car", "vehicle", "suv", "sportscar", "jeep", "convertible", "truck", "van"])
        set("bus", ["bus"])
        set("motorcycle", ["motorcycle"])
        set("bicycle", ["bicycle", "cycling"])
        set("sailboat", ["boat", "sailboat", "yacht", "watercraft", "canoe", "kayak", "rowboat"])
        set("ferry", ["cruise ship", "ferry"])
        set("airplane", ["airplane", "aircraft", "airport"])
        set("train.side.front.car", ["train", "railroad", "train station"])
        set("tram", ["streetcar", "tramway"])
        set("person.2", ["people", "crowd"])
        set("figure.and.child.holdinghands", ["child", "baby"])
        set("heart", ["wedding", "bride", "groom"])
        set("sparkles", ["fireworks", "sparkler", "celebration"])
        set("flame", ["fire", "flame", "bonfire", "candle"])
        set("music.note", ["music", "concert", "guitar", "piano", "musical instrument", "singer"])
        set("figure.run", ["sport", "athletics", "workout"])
        set("figure.skiing.downhill", ["skiing"])
        set("figure.surfing", ["surfing"])
        set("figure.pool.swim", ["swimming", "pool"])
        set("book", ["book", "library"])
        set("tent", ["tent", "camping"])
        set("gift", ["gift"])
        set("balloon", ["balloon"])
        set("teddybear", ["stuffed animal"])
        return map
    }()
}
