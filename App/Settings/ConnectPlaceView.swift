import RollEngine
import SwiftUI

/// The three kinds of a backup place, as people know them.
enum PlaceChoice: CaseIterable, Hashable {
    case drive, storage, server

    init(_ kind: DestinationKind) {
        self = switch kind {
        case .local: .drive
        case .s3: .storage
        case .sftp: .server
        }
    }

    var kind: DestinationKind {
        switch self {
        case .drive: .local
        case .storage: .s3
        case .server: .sftp
        }
    }

    var title: String {
        switch self {
        case .drive: "A drive"
        case .storage: "Cloud storage"
        case .server: "My own server"
        }
    }

    var line: String {
        switch self {
        case .drive: "A disk that you plug into this Mac."
        case .storage: "Space that you rent by the month."
        case .server: "A NAS, or any computer with SFTP."
        }
    }

    var glyph: Glyph {
        switch self {
        case .drive: .drive
        case .storage: .cloud
        case .server: .server
        }
    }
}

/// The three cards: "Where does the copy go?". The same in the settings and in the first run.
struct PlaceCards: View {
    var chosen: PlaceChoice?
    /// In the middle of a page with a headline in the middle, else at the left like the text above them.
    var alignment: Alignment = .leading
    var choose: (PlaceChoice) -> Void

    @State private var width: CGFloat = 620

    /// Three cards beside each other need this much.
    private static let narrow: CGFloat = 500

    var body: some View {
        let isStacked = width < Self.narrow
        let layout = isStacked ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: width < 700 ? 12 : 16))
        layout {
            ForEach(PlaceChoice.allCases, id: \.self) { choice in
                PlaceCard(choice: choice, isChosen: choice == chosen, isFlat: isStacked, padding: width < 700 ? 20 : 26) { choose(choice) }
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }
}

private struct PlaceCard: View {
    var choice: PlaceChoice
    var isChosen: Bool
    /// One of three cards below each other: as wide as the page.
    var isFlat: Bool
    var padding: CGFloat
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if isFlat {
                    HStack(spacing: 18) {
                        GlyphIcon(choice.glyph, size: 30)
                        VStack(alignment: .leading, spacing: 3) { words }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        GlyphIcon(choice.glyph, size: 34)
                        Spacer(minLength: 0)
                        words
                    }
                    .frame(minWidth: 110, maxWidth: 218, minHeight: 148, maxHeight: 218, alignment: .topLeading)
                }
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(isChosen ? Color.rollOnInk : .rollInk)
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(isChosen ? Color.rollInk : hovering ? .rollFill2 : .rollFill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.touch.animation, value: isChosen)
        .animation(Motion.touch.animation, value: hovering)
        .help(choice.line)
        .accessibilityLabel(choice.title)
        .accessibilityHint(choice.line)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    @ViewBuilder private var words: some View {
        Text(choice.title)
            .font(.system(size: 20, weight: .bold))
            .tracking(-0.4)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        Text(choice.line)
            .font(.system(size: 14))
            .foregroundStyle(isChosen ? Color.rollOnInk.opacity(0.65) : .rollMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - The steps

extension DestinationForm {
    /// The last test went well.
    var isConnected: Bool {
        if case .connected = phase { return true }
        return false
    }

    /// Nothing in the answer is for the person: no tick to turn on, and no server key that is not trusted.
    var isConnectedWithoutHint: Bool {
        guard case .connected(_, let fingerprint) = phase else { return false }
        return !suggestsReading && (kind != .sftp || fingerprint != nil)
    }
}

/// Where the connection of a new place is. The form knows the place; this knows what the person did in this visit.
@MainActor
@Observable
final class ConnectFlow {
    enum Step: Equatable {
        case cards
        /// Cloud storage: who keeps the bucket?
        case provider
        case fields
        case connected
    }

    private var hasProvider = false
    /// The test went well while the person looked. One from before does not count.
    private(set) var isDone = false

    func step(_ choice: PlaceChoice?, _ form: DestinationForm) -> Step {
        guard let choice else { return .cards }
        if isDone { return .connected }
        return choice == .storage && provider(form) == nil ? .provider : .fields
    }

    /// The provider that the person chose. The form always has one, because it fills in its address.
    func provider(_ form: DestinationForm) -> DestinationForm.Provider? {
        hasProvider || form.isSaved || form.isChanged ? form.provider : nil
    }

    func begin(_ choice: PlaceChoice, _ form: DestinationForm) { form.choose(choice.kind) }

    func choose(_ provider: DestinationForm.Provider, _ form: DestinationForm) {
        // The same one again would take away an address that was typed.
        if provider != self.provider(form) { form.choose(provider) }
        hasProvider = true
    }

    /// The form has a new answer.
    func follow(_ form: DestinationForm) { isDone = form.isConnectedWithoutHint }
}

/// How to get what the fields ask for. Three steps, with the words of the place where they are done.
enum ConnectTexts {
    static func steps(_ choice: PlaceChoice, _ provider: DestinationForm.Provider, readsOnly: Bool) -> [String] {
        if readsOnly { return same(choice) }
        return switch choice {
        case .drive: [
            "Plug the drive into this Mac. It cannot be the disk with your library.",
            "Choose the drive. Album makes the folder “\(DrivePlaces.folderName)” on it, or takes a folder that you choose.",
            "Connect the drive again from time to time. New photos wait for it.",
        ]
        case .server: [
            "On the server, make a user only for Album, with a folder of its own. SFTP must be on.",
            "Type the address and the login of this user. The port is mostly 22.",
            "Test the connection. The server shows its key, and you say that it is the right one.",
        ]
        case .storage:
            switch provider {
            case .ovh: [
                "At OVHcloud, open Object Storage and create a bucket. If you want a delete lock, turn on versioning and Object Lock now. Later you cannot.",
                "Make an S3 user for this bucket. Copy its access key and its secret key.",
                "Album fills in the address of the region Virginia. For another region, copy the endpoint of your bucket.",
            ]
            case .aws: [
                "In the AWS console, open S3 and create a bucket. Leave all public access blocked.",
                "In IAM, make a user only for Album that can list, read, write and delete in this bucket. Create an access key for it.",
                "Copy the region of the bucket, for example eu-central-1, its name, and both parts of the key.",
            ]
            case .other: [
                "At your provider, create a bucket that is private.",
                "Create an access key that can list, read, write and delete only in this bucket.",
                "Copy the endpoint and the region from the page of the bucket. The endpoint starts with https://.",
            ]
            }
        }
    }

    /// The place has a backup already: the details are the ones of the other Mac.
    private static func same(_ choice: PlaceChoice) -> [String] {
        switch choice {
        case .drive: [
            "Plug in the drive that has your backup.",
            "Choose the same folder as on your old Mac. It is mostly “\(DrivePlaces.folderName)”.",
            "Album only looks in it. Nothing on the drive changes.",
        ]
        case .server: [
            "Take the same address, user name and folder as on your old Mac.",
            "Type the password again. It is not in your backup.",
            "Album only looks in the folder. Nothing on the server changes.",
        ]
        case .storage: [
            "Take the same endpoint, region and bucket as on your old Mac.",
            "Type the access key and the secret key, or make new ones at your provider.",
            "Album only looks in the bucket. Nothing in it changes.",
        ]
        }
    }

    /// Below the steps of a server: the one that needs more than a login.
    static let storageBox = "A Hetzner Storage Box: turn on SSH support and external reachability, make a sub-account, and use port 23."
}

// MARK: - The view

/// Connects one backup place: the three cards, then the fields of the chosen one, a test, and "Connected".
/// The settings and the first run show it; each has its own headline above it.
struct ConnectPlaceView: View {
    var form: DestinationForm
    var environment: AppEnvironment
    /// Nil shows the cards first.
    @Binding var choice: PlaceChoice?
    /// The place is tested and saved. Nil: the page around it has the button that goes on.
    var connected: (() -> Void)?

    @State private var flow = ConnectFlow()
    @State private var showsRest = false
    @State private var isNarrow = false

    /// How long "Connected" stays, in seconds.
    static let connectedStays = Motion.slow.duration * 2
    /// The fields and the how-to beside each other need this much.
    private nonisolated static let narrow: CGFloat = 520

    var body: some View {
        let step = flow.step(choice, form)
        Group {
            switch step {
            case .cards: PlaceCards(chosen: form.isSaved || form.isChanged ? PlaceChoice(form.kind) : nil) { choice = $0 }
            case .connected: ConnectedPlace(form: form)
            case .provider, .fields: if let choice { fields(of: choice, step) }
            }
        }
        .transition(.opacity)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.appear.animation, value: step)
        .onGeometryChange(for: Bool.self, of: { $0.size.width < Self.narrow }) { isNarrow = $0 }
        .onChange(of: choice, initial: true) {
            guard let choice else { return }
            flow.begin(choice, form)
            showTheKind()
        }
        // "Keep the place" brings the saved place back, and that can be of another kind.
        .onChange(of: form.kind) { showTheKind() }
        .onChange(of: form.phase) { flow.follow(form) }
        .task(id: environment.setup) { form.fillIfEmpty(from: environment.setup) }
        .task(id: flow.isDone) {
            guard flow.isDone else { return }
            AccessibilityNotification.Announcement("Connected").post()
            try? await Task.sleep(for: .seconds(Self.connectedStays))
            if !Task.isCancelled { connected?() }
        }
        .modifier(PlaceQuestionAlert(form: form, environment: environment))
    }

    /// The page is about the place in the form. While a test runs, the form keeps its kind, whatever card was taken.
    private func showTheKind() {
        let kind = PlaceChoice(form.kind)
        if choice != nil, choice != kind { choice = kind }
    }

    private func fields(of choice: PlaceChoice, _ step: ConnectFlow.Step) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { self.choice = nil } label: {
                HStack(spacing: 5) {
                    GlyphIcon(.back, size: 14)
                    Text("Choose another kind").font(.system(size: 13.5, weight: .medium))
                }
                .foregroundStyle(Color.rollMuted)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(form.phase == .working)
            .help("Go back to the three kinds of backup places")
            Text(choice.title)
                .font(.system(size: 22, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(Color.rollInk)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 14)
            if choice == .storage { providers.padding(.top, 16) }
            if step == .fields {
                let layout = isNarrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 28)) : AnyLayout(HStackLayout(alignment: .top, spacing: 44))
                layout {
                    typing(choice).frame(maxWidth: .infinity, alignment: .leading)
                    howTo(choice).frame(width: isNarrow ? nil : 214, alignment: .leading)
                }
                .padding(.top, 20)
            }
        }
    }

    private var providers: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Who keeps your bucket?").font(.system(size: 13.5)).foregroundStyle(Color.rollMuted)
            SegmentedPill(
                items: DestinationForm.Provider.allCases.map { (value: $0, title: $0.title) },
                selection: Binding(get: { flow.provider(form) }, set: { if let provider = $0 { flow.choose(provider, form) } }))
        }
        .disabled(form.phase == .working)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Provider")
        .help("Album then knows which fields you need")
    }

    private func typing(_ choice: PlaceChoice) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                DestinationFields(form: form, part: .needed)
                if choice == .storage {
                    Button(showsRest ? "Fewer choices" : "More choices") {
                        withAnimation(Motion.appear.animation) { showsRest.toggle() }
                    }
                    .buttonStyle(.roll(small: true))
                    .help("The storage class and the delete lock. Album filled in the usual ones.")
                    if showsRest { DestinationFields(form: form, part: .rest) }
                }
            }
            .environment(\.namesAreAbove, true)
            .disabled(form.phase == .working)
            HStack(spacing: 10) {
                if offersContinue, let connected {
                    Button("Continue", action: connected).buttonStyle(.roll(.primary)).help("The place is connected and saved")
                }
                DestinationButtons(form: form, environment: environment, isQuiet: form.isConnected && !form.isChanged || needsDrive)
            }
            .padding(.top, 6)
            DestinationAnswer(form: form, wait: environment.setupWait)
        }
    }

    /// "Continue" is there: it leads somewhere, and the place that was tested is the one in the fields.
    var offersContinue: Bool { connected != nil && form.isConnected && !form.isChanged }

    /// "Choose a drive…" is the next step, not "Save".
    private var needsDrive: Bool { form.kind == .local && form.driveFolder == nil && !form.isDevelopmentFolder }

    private func howTo(_ choice: PlaceChoice) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(choice == .drive ? "How it works" : "Where to find them")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.rollInk)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(ConnectTexts.steps(choice, form.provider, readsOnly: form.readsOnly).enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text("\(index + 1)").monospacedDigit().foregroundStyle(Color.rollInk)
                    Text(step).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if choice == .server, !form.readsOnly {
                Text(ConnectTexts.storageBox).lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(Color.rollMuted)
    }
}

/// The tick, and which place it is.
private struct ConnectedPlace: View {
    var form: DestinationForm

    @State private var isThere = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GlyphIcon(.tick, size: 30)
                .foregroundStyle(Color.rollOnInk)
                .frame(width: 60, height: 60)
                .background(Circle().fill(Color.rollInk))
                .scaleEffect(isThere || reducesMotion ? 1 : 0.6)
            Text("Connected")
                .font(.system(size: 22, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(Color.rollInk)
                .padding(.top, 18)
            Text([form.placeName, form.summary].filter { !$0.isEmpty }.joined(separator: ": "))
                .font(.system(size: 14))
                .foregroundStyle(Color.rollMuted)
                .padding(.top, 4)
        }
        .padding(.vertical, 24)
        .accessibilityElement(children: .combine)
        .onAppear { withAnimation(Motion.toss.animation(reduced: reducesMotion)) { isThere = true } }
    }
}
