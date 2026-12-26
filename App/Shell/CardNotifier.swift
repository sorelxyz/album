import AppKit
import Foundation
import RollEngine
@preconcurrency import UserNotifications

/// The words the app uses for a camera card.
enum CardTexts {
    /// Marketing names of camera models, for the models whose EXIF name differs.
    private static let modelNames = [
        "DC-S5M2X": "LUMIX S5IIX",
        "DC-S5M2": "LUMIX S5II",
        "DC-S5": "LUMIX S5",
        "DC-S1": "LUMIX S1",
        "DC-S1R": "LUMIX S1R",
        "DC-S1H": "LUMIX S1H",
        "DC-S9": "LUMIX S9",
        "DC-GH6": "LUMIX GH6",
        "DC-GH7": "LUMIX GH7",
    ]

    /// "LUMIX S5IIX".
    static func name(_ card: CardSummary) -> String {
        if let name = modelNames[card.cameraModel] { return name }
        let model = card.cameraModel.trimmingCharacters(in: .whitespaces)
        let volume = ownName(card)
        // A card with only videos of an unknown maker has no model.
        guard !model.isEmpty else { return volume.isEmpty ? "Camera" : volume }
        if volume.isEmpty || model.localizedCaseInsensitiveContains(volume) { return model }
        return "\(volume) \(model)"
    }

    /// The name of the card itself, or "" for the names that cameras and Macs give to every card.
    private static func ownName(_ card: CardSummary) -> String {
        let volume = card.volumeName.trimmingCharacters(in: .whitespaces)
        return ["NO NAME", "UNTITLED"].contains(volume.uppercased()) ? "" : volume
    }

    /// The name on a camera, from the model in its files; nil when they have none.
    static func cameraName(_ model: String?) -> String? {
        let model = model?.trimmingCharacters(in: .whitespaces) ?? ""
        return model.isEmpty ? nil : modelNames[model] ?? model
    }

    /// The card's name in the sidebar: "LUMIX card". A card without a name of its own takes the camera's.
    static func tab(_ card: CardSummary) -> String {
        let volume = ownName(card)
        let brand = volume.isEmpty ? name(card).split(separator: " ").first.map(String.init) ?? "" : volume
        return brand.isEmpty ? "Card" : "\(brand) card"
    }

    /// "2 other files on the card are not imported", or nil when there are none. Roll imports only
    /// camera files in `DCIM`; the card is not clean while such files are on it.
    static func otherFilesLine(_ card: CardSummary?) -> String? {
        guard let count = card?.otherFileCount, count > 0 else { return nil }
        return count == 1
            ? "1 other file on the card is not imported"
            : "\(count.formatted()) other files on the card are not imported"
    }

    /// "LUMIX S5IIX card".
    static func title(_ card: CardSummary) -> String {
        "\(name(card)) card"
    }

    /// "29 new photos and videos, 11.5 GB. 6 older files are already in your library."
    static func body(_ card: CardSummary) -> String {
        let new = card.newCount == 1
            ? "1 new photo or video, \(Formats.bytes(card.newBytes))."
            : "\(card.newCount.formatted()) new photos and videos, \(Formats.bytes(card.newBytes))."
        switch card.alreadyBackedUpCount - card.deletedCount {
        case ...0: return new
        case 1: return new + " 1 older file is already in your library."
        case let older: return new + " \(older.formatted()) older files are already in your library."
        }
    }
}

/// Posts one macOS notification per inserted card ("LUMIX S5IIX card", counts, a Review
/// action) and opens the import review from it.
///
/// - The engine sends `.cardInserted` again with the same id when the counts change. The
///   notifier then updates the text of the notification that is still in Notification
///   Center (same identifier, no sound), and never posts a second one for that id.
/// - When notifications are denied or not available (an unsigned build can fail to get
///   them), it stays quiet: the rail's card tab and its count badge remain the signal. It
///   asks for permission at most once per launch.
@MainActor
final class CardNotifier: NSObject {
    nonisolated static let categoryID = "app.roll.card"
    nonisolated static let reviewActionID = "app.roll.card.review"
    nonisolated private static let cardIDKey = "cardID"

    private enum Authorization {
        case unknown, requesting, allowed, unavailable
    }

    private let environment: AppEnvironment
    private var loop: ObservationLoop?
    private var authorization = Authorization.unknown
    /// The summary that each card's notification shows now.
    private var posted: [String: CardSummary] = [:]
    /// Cards that arrived while permission was being asked.
    private var waiting: [CardSummary] = []

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init()
    }

    private var center: UNUserNotificationCenter { .current() }

    func start() {
        guard loop == nil else { return }
        center.delegate = self
        let review = UNNotificationAction(identifier: Self.reviewActionID, title: "Review", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.categoryID, actions: [review], intentIdentifiers: [])
        ])
        loop = ObservationLoop { [weak self] in
            guard let self else { return }
            sync(environment.cards)
        }
    }

    // MARK: Cards

    private func sync(_ cards: [CardSummary]) {
        let ids = Set(cards.map(\.id))
        let removed = posted.keys.filter { !ids.contains($0) }
        if !removed.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: removed.map(Self.identifier))
            for id in removed { posted.removeValue(forKey: id) }
        }
        waiting.removeAll { !ids.contains($0.id) }
        for card in cards {
            if let shown = posted[card.id] {
                if shown != card { update(card) }
            } else if card.newCount > 0 {
                post(card)
            }
        }
    }

    private func post(_ card: CardSummary) {
        switch authorization {
        case .allowed:
            posted[card.id] = card
            add(card, sound: true)
        case .unavailable:
            // The rail shows the card and its badge; nothing else to do.
            posted[card.id] = card
        case .requesting:
            waiting.removeAll { $0.id == card.id }
            waiting.append(card)
        case .unknown:
            waiting.append(card)
            authorize()
        }
    }

    /// Same card id, new counts: change the text of the notification in place. When the
    /// card has no new files left, the notification goes away.
    private func update(_ card: CardSummary) {
        posted[card.id] = card
        guard authorization == .allowed else { return }
        let identifier = Self.identifier(card.id)
        if card.newCount == 0 {
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let delivered = await center.deliveredNotifications().map(\.request.identifier)
            // Only replace a notification that is still there; never post it again.
            guard delivered.contains(identifier), posted[card.id] == card else { return }
            add(card, sound: false)
        }
    }

    private func add(_ card: CardSummary, sound: Bool) {
        let content = UNMutableNotificationContent()
        content.title = CardTexts.title(card)
        content.body = CardTexts.body(card)
        content.categoryIdentifier = Self.categoryID
        content.userInfo = [Self.cardIDKey: card.id]
        content.threadIdentifier = Self.categoryID
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: Self.identifier(card.id), content: content, trigger: nil)
        center.add(request) { error in
            guard error != nil else { return }
            // An unsigned build can refuse notifications: fall back to the rail badge.
            Task { @MainActor [weak self] in self?.authorization = .unavailable }
        }
    }

    private static func identifier(_ cardID: String) -> String {
        "card-\(cardID)"
    }

    // MARK: Permission

    private func authorize() {
        authorization = .requesting
        Task { [weak self] in
            guard let self else { return }
            let allowed = await requestPermission()
            authorization = allowed ? .allowed : .unavailable
            let cards = waiting
            waiting = []
            for card in cards { post(card) }
        }
    }

    private func requestPermission() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            do {
                return try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                return false
            }
        @unknown default:
            return false
        }
    }

    // MARK: Opening the review

    private func openReview(cardID: String) {
        NSApp.activate()
        NSApp.windows.first { $0.isVisible || $0.isMiniaturized }?.makeKeyAndOrderFront(nil)
        guard environment.cards.contains(where: { $0.id == cardID }) else { return }
        environment.route = .importReview(cardID: cardID)
    }
}

extension CardNotifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let cardID = response.notification.request.content.userInfo[Self.cardIDKey] as? String
        guard let cardID, action == Self.reviewActionID || action == UNNotificationDefaultActionIdentifier else { return }
        await MainActor.run { openReview(cardID: cardID) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
