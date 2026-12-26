import RollEngine
import SwiftUI

/// "Share" of an album, over the whole window: what goes up and who can open it, then the link.
struct ShareSheet: View {
    var environment: AppEnvironment

    @State private var model: ShareSheetModel
    @FocusState private var typesPassword: Bool

    init(environment: AppEnvironment, prompt: SharePrompt) {
        self.environment = environment
        _model = State(initialValue: ShareSheetModel(prompt: prompt, center: environment.sharing))
    }

    var body: some View {
        ZStack {
            Color.rollBackground.opacity(0.72)
                .contentShape(Rectangle())
                .onTapGesture { model.requestClose() }
            VStack(alignment: .leading, spacing: 0) { page }
                .padding(24)
                .frame(width: 440, alignment: .leading)
                .rollPanel()
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Share")
                .accessibilityAddTraits(.isModal)
        }
        .task {
            await model.load()
            await DevLaunchOptions.prepare(model)
        }
        .onChange(of: model.share?.id, initial: true) { model.noteLink() }
        .task(id: model.needsAnswer) { await model.watchTheWait() }
        .onChange(of: model.isOver) { _, isOver in if isOver { model.closeAnyway() } }
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .loading:
            title(ShareTexts.title(model.name))
            if model.silence == nil { text("Looking…").padding(.bottom, 20) }
            silence
            buttons { closeButton("Close") }
        case .creating:
            title(ShareTexts.title(model.name))
            if model.silence == nil { text("Making the link…").padding(.bottom, 20) }
            silence
            buttons { closeButton("Close") }
        case .needsStorage: needsStorage
        case .form: form
        case .link: if let share = model.share { link(share) }
        case .closeQuestion: closeQuestion
        case .stopQuestion: if let share = model.share { stopQuestion(share) }
        case .stopping: if let share = model.share { stopping(share) }
        case .forgetQuestion: if let share = model.share { forgetQuestion(share) }
        }
    }

    // MARK: Before the link

    @ViewBuilder private var needsStorage: some View {
        title(ShareTexts.setUpTitle)
        text(ShareTexts.setUpMessage).padding(.bottom, 20)
        buttons {
            closeButton("Cancel")
            Button("Open settings") {
                model.closeAnyway()
                guard environment.route != .settings else { return }
                environment.shell.opensSharingSettings = true
                environment.route = .settings
            }
            .buttonStyle(.roll(.primary))
            .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var form: some View {
        title(ShareTexts.title(model.name))
        if let words = model.planWords {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    text(words)
                    if model.planProblem != nil {
                        Spacer(minLength: 0)
                        Button("Try again") { Task { await model.load() } }.buttonStyle(.roll(small: true, onPanel: true))
                    }
                }
                if !model.tooLarge.isEmpty { text(ShareTexts.tooLarge(model.tooLarge), color: .rollInk) }
            }
            .monospacedDigit()
            .padding(.bottom, 20)
        }
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Toggle(ShareTexts.rawSwitch, isOn: $model.allowsRAW).toggleStyle(InkToggleStyle())
                small(ShareTexts.rawNote).padding(.trailing, 48)
            }
            VStack(alignment: .leading, spacing: 10) {
                Toggle(ShareTexts.passwordSwitch, isOn: $model.usesPassword).toggleStyle(InkToggleStyle())
                if model.usesPassword { passwordField }
            }
        }
        .disabled(model.isWaiting)
        .padding(.bottom, 20)
        small(ShareTexts.encrypted).padding(.bottom, 20)
        failure
        silence
        buttons {
            if model.isWaiting, model.silence == nil { ProgressView().controlSize(.small) }
            // The link is made also when the sheet closes now.
            closeButton(model.isWaiting ? "Close" : "Cancel")
            Button("Create link") { Task { await model.create() } }
                .buttonStyle(.roll(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canCreate)
        }
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 8) {
            // In the open: the user has to copy it for other people anyway.
            TextField("At least 8 characters", text: $model.password)
                .rollField(onPanel: true)
                .focused($typesPassword)
                .accessibilityLabel("Password")
            HStack(spacing: 8) {
                if let problem = model.passwordProblem { small(problem, color: .rollInk) }
                Spacer(minLength: 0)
                Button("Suggest a password") { model.suggestPassword() }.buttonStyle(.roll(small: true, onPanel: true))
            }
        }
        .onAppear { if model.password.isEmpty { typesPassword = true } }
    }

    // MARK: The link

    @ViewBuilder private func link(_ share: ShareSummary) -> some View {
        title(share.title)
        ShareStatusLine(share: share).padding(.bottom, 14)
        ShareLinkRow(label: "Link", value: share.url.absoluteString) { ShareCenter.copy(share.url.absoluteString) }
        if let password = model.newPassword {
            ShareLinkRow(label: "Password", value: password.text) { model.copyPassword() }
                .padding(.top, 8)
            small(ShareTexts.passwordNote, color: .rollInk).padding(.top, 8)
        }
        VStack(alignment: .leading, spacing: 6) {
            small(ShareTexts.audience(share))
            if let raw = ShareTexts.raw(share) { small(raw) }
            if !share.leftOut.isEmpty { small(ShareTexts.leftOut(share.leftOut), color: .rollInk) }
            if !model.interrupted.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    small(ShareTexts.interrupted(model.interrupted), color: .rollInk)
                    if model.canRetryVideos {
                        Spacer(minLength: 0)
                        Button("Try again") { Task { await model.retryVideos() } }
                            .buttonStyle(.roll(small: true, onPanel: true))
                            .disabled(model.isWaiting)
                            .help("Album makes the video once more, after all other work")
                    }
                }
            }
            if let gone = ShareTexts.albumGone(share) { small(gone, color: .rollInk) }
        }
        .padding(.top, 14)
        .padding(.bottom, 20)
        if share.changesSince > 0 {
            HStack(spacing: 12) {
                Text(ShareTexts.changes(share.changesSince)).rollText().monospacedDigit().foregroundStyle(Color.rollInk)
                Spacer(minLength: 0)
                Button("Update link") { Task { await model.update() } }
                    .buttonStyle(.roll(onPanel: true))
                    .disabled(model.isWaiting)
                    .help("The link gets the photos that are in the album now")
            }
            .padding(.bottom, 20)
        }
        failure
        silence
        HStack(spacing: 8) {
            Button("Stop sharing…") { model.asksToStop = true }
                .buttonStyle(.roll(.plain, onPanel: true))
                .padding(.leading, -11)
                .disabled(model.isWaiting)
            Spacer()
            if case .failed = share.state, share.collection != nil, share.changesSince == 0 {
                Button(model.updateWord) { Task { await model.update() } }
                    .buttonStyle(.roll(onPanel: true))
                    .disabled(model.isWaiting)
            }
            Button("Done") { model.requestClose() }
                .buttonStyle(.roll(.primary))
                .keyboardShortcut(model.returnCloses ? .defaultAction : nil)
                .background(escapeCloses)
        }
    }

    @ViewBuilder private var closeQuestion: some View {
        title(ShareTexts.closeTitle)
        text(ShareTexts.closeMessage).padding(.bottom, 20)
        buttons {
            Button("Back") { model.asksToClose = false }
                .buttonStyle(.roll(.plain, onPanel: true))
                .keyboardShortcut(.cancelAction)
            Button("Close") { model.closeAnyway() }.buttonStyle(.roll(.primary))
        }
    }

    // MARK: Stop

    @ViewBuilder private func stopQuestion(_ share: ShareSummary) -> some View {
        title(ShareTexts.stopTitle(model.name))
        text(ShareTexts.stopMessage(share)).padding(.bottom, 20)
        failure
        silence
        buttons {
            Button(model.isWaiting ? "Close" : "Keep sharing") {
                model.isWaiting || model.prompt.asksToStop ? model.requestClose() : (model.asksToStop = false)
            }
            .buttonStyle(.roll(.plain, onPanel: true))
            .keyboardShortcut(.cancelAction)
            Button("Stop sharing") { Task { await model.stop() } }
                .buttonStyle(.roll(.primary))
                .disabled(model.isWaiting)
        }
    }

    @ViewBuilder private func stopping(_ share: ShareSummary) -> some View {
        title("Stopping the link")
        text(ShareTexts.stopping(share), color: share.problem == nil ? .rollMuted : .rollInk).padding(.bottom, 20)
        buttons {
            if share.problem == nil { ProgressView().controlSize(.small) }
            if model.canForget {
                Button("Forget this link…") { model.asksToForget = true }
                    .buttonStyle(.roll(.plain, onPanel: true))
                    .padding(.leading, -11)
            }
            Spacer()
            Button("Close") { model.requestClose() }
                .buttonStyle(.roll(onPanel: true))
                .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private func forgetQuestion(_ share: ShareSummary) -> some View {
        title(ShareTexts.forgetTitle(model.name))
        text(ShareTexts.forgetMessage(share)).padding(.bottom, 20)
        failure
        silence
        buttons {
            Button(model.isWaiting ? "Close" : "Back") {
                model.isWaiting ? model.requestClose() : (model.asksToForget = false)
            }
            .buttonStyle(.roll(.plain, onPanel: true))
            .keyboardShortcut(.cancelAction)
            Button("Forget link") { Task { await model.forget() } }
                .buttonStyle(.roll(.primary))
                .disabled(model.isWaiting)
        }
    }

    // MARK: Parts

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 22, weight: .bold))
            .tracking(-0.5)
            .foregroundStyle(Color.rollInk)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }

    private func text(_ text: String, color: Color = .rollMuted) -> some View {
        Text(text).rollText().foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    private func small(_ text: String, color: Color = .rollMuted) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var failure: some View {
        if let failure = model.failure { WarningNote(text: failure).padding(.bottom, 18) }
    }

    /// The engine does not answer what the sheet waits for.
    @ViewBuilder private var silence: some View {
        if let silence = model.silence {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                WarningNote(text: silence)
                Button("Try again") { Task { await model.tryAgain() } }.buttonStyle(.roll(small: true, onPanel: true))
            }
            .padding(.bottom, 18)
        }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) { content() }.frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func closeButton(_ word: String) -> some View {
        Button(word) { model.requestClose() }
            .buttonStyle(.roll(.plain, onPanel: true))
            .keyboardShortcut(.cancelAction)
    }

    /// "Done" has Return; Escape closes too.
    private var escapeCloses: some View {
        Button("") { model.requestClose() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
    }
}
