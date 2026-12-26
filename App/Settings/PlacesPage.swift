import RollEngine
import SwiftUI

/// "Backup places": the two places with their state, and the way to connect one that is still free.
struct PlacesPage: View {
    var environment: AppEnvironment
    var hot: DestinationForm
    var cold: DestinationForm
    @Bindable var pages: SettingsPages

    var body: some View {
        if let form = [hot, cold].first(where: { $0.id == pages.connecting }) {
            ConnectPlaceView(form: form, environment: environment, choice: $pages.choice) { end(form) }
                // The person can go back while "Connected" shows: the place is a line of the page then.
                .onDisappear { if form.isConnectedWithoutHint { form.phase = .idle } }
        } else {
            places
        }
    }

    private func end(_ form: DestinationForm) {
        withAnimation(Motion.appear.animation) {
            form.phase = .idle
            pages.choice = nil
        }
    }

    /// The first place that the engine does not have. Nobody knows while it gives no answer: a new place could then go over a saved one.
    static func free(_ forms: [DestinationForm], in environment: AppEnvironment) -> DestinationForm? {
        guard environment.knowsSetup, let setup = environment.setup else { return nil }
        return forms.first { !$0.isSaved && SetupCheck.settings($0.id, in: setup) == nil }
    }

    private var hasPlace: Bool { hot.isSaved || cold.isSaved }

    private var places: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsNote("Every photo goes to two places. When one breaks, the other one still has everything.")
                .padding(.bottom, hasPlace ? 10 : 0)
            DestinationsView(hot: hot, cold: cold, environment: environment, foldsSaved: true, showsFree: false)
            if let free = Self.free([hot, cold], in: environment) {
                if hasPlace { SettingsHairline() }
                Text(hasPlace ? "Where does the second copy go?" : "Where does the first copy go?")
                    .font(.system(size: 18, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(Color.rollInk)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 26)
                    .padding(.bottom, 16)
                PlaceCards(chosen: free.isChanged ? PlaceChoice(free.kind) : nil) { choice in
                    withAnimation(Motion.appear.animation) { pages.connect(free.id, choice) }
                }
            } else if let wait = environment.setupWait {
                SettingsNote(wait).padding(.top, 20)
            }
        }
    }
}
