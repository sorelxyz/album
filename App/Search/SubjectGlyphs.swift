/// The icon of a subject in the search ("dog", "blue sky"). The words are those of `SubjectVocabulary`.
extension Glyph {
    /// A subject that has no icon of its own has the general one.
    static func subject(_ label: String) -> Glyph { ofSubject[label] ?? .eye }

    static let ofSubject: [String: Glyph] = {
        let groups: [(Glyph, [String])] = [
            (.dog, ["dog"]),
            (.cat, ["cat"]),
            (.bird, [
                "bird", "eagle", "owl", "parrot", "penguin", "gull", "heron", "swan", "pigeon", "dove", "flamingo",
                "hummingbird", "sparrow", "raptor", "peacock", "pelican", "stork", "toucan", "woodpecker", "vulture", "puffin",
                "raven", "sandpiper", "parakeet", "cockatoo", "ostrich", "peregrine", "poultry",
            ]),
            (.people, ["people", "crowd", "bride", "groom"]),
            (.child, ["child", "baby"]),
            (.flower, [
                "flower", "blossom", "rose", "tulip", "sunflower", "daisy", "orchid", "lily", "daffodil", "dahlia",
                "chrysanthemum", "marigold", "carnation", "petunia", "flower arrangement", "bouquet",
            ]),
            (.tree, [
                "tree", "forest", "jungle", "evergreen", "palm tree", "oak tree", "maple tree", "eucalyptus tree", "willow",
                "sequoia", "orchard", "park",
            ]),
            (.mountain, ["mountain", "hill", "cliff", "canyon", "volcano", "rocks", "hiking"]),
            (.water, ["water", "ocean", "lake", "river", "waterfall", "creek", "underwater", "harbour", "swimming", "pool"]),
            (.beach, ["beach", "sand", "sunbathing"]),
            (.sunset, ["sunset", "sun"]),
            (.cloud, ["sky", "blue sky", "cloudy", "haze"]),
            (.night, ["night sky", "moon", "aurora"]),
            (.snow, ["snow", "snowman", "snowball", "glacier", "ice", "iceberg", "frozen", "winter sport", "skiing", "snowboarding"]),
            (.food, [
                "food", "pizza", "pasta", "salad", "sushi", "hamburger", "sandwich", "soup", "steak", "meat", "seafood", "bread",
                "baked goods", "dessert", "cake", "birthday cake", "wedding cake", "cupcake", "fruit", "vegetable",
            ]),
            (.car, ["car", "vehicle", "suv", "sportscar", "jeep", "convertible", "limousine", "truck", "van"]),
            (.city, ["city", "skyscraper", "building", "street", "alley", "apartment", "tower"]),
            (.boat, [
                "boat", "sailboat", "yacht", "watercraft", "canoe", "kayak", "rowboat", "speedboat", "houseboat",
                "cruise ship",
            ]),
            (.bicycle, ["bicycle", "cycling", "tricycle"]),
        ]
        return groups.reduce(into: [:]) { glyphs, group in
            for label in group.1 { glyphs[label] = group.0 }
        }
    }()
}
