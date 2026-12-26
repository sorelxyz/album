import AppKit
import RollEngine
import SwiftUI

/// "Space on this Mac": how much the originals may need here, and what is where.
@MainActor
@Observable
final class SpaceModel {
    /// The rows of the menu.
    enum Choice: Hashable {
        case all
        /// In GB (1,000,000,000 bytes, as the Finder counts).
        case limit(Int)
        /// Opens a field for another size.
        case other
    }

    /// Asked before originals leave this Mac.
    struct Question: Hashable {
        var gigabytes: Int
        var preview: SpacePreview

        /// Originals leave when the answer is yes, now or later.
        var isNeeded: Bool { preview.all > 0 || preview.waiting > 0 }

        /// A yes to `old` is no yes to this one: more leave, or they leave now and not later.
        func goesFurther(than old: Question) -> Bool {
            preview.all > old.preview.all || (preview.startsAtOnce && !old.preview.startsAtOnce)
        }
    }

    /// What the last choice waits for.
    enum Work { case asking, saving }

    static let steps = [10, 25, 50, 100, 250, 500]
    static let gigabyte: Int64 = 1_000_000_000
    static let largest = 100_000

    private(set) var status: SpaceStatus?
    private(set) var question: Question?
    /// The field for another size is open.
    private(set) var isTyping = false
    var typed = ""
    /// The engine did not do what was asked.
    private(set) var problem: String?
    /// The last choice, until it is saved or given up. The menu shows it: "Keep all originals" is then another choice, also
    /// when it is still the one that counts.
    private var pending: Choice?
    private(set) var work: Work?

    @ObservationIgnored private let engine: any RollEngineAPI
    /// Goes up with every choice and every answer. What waited meanwhile for an older one asks nothing and saves nothing.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var lastSave: Task<Void, Never>?

    init(engine: any RollEngineAPI) { self.engine = engine }

    /// The current limit in whole GB.
    var gigabytes: Int? { status?.limitBytes.map { Int((Double($0) / Double(Self.gigabyte)).rounded()) } }

    /// The usual sizes, and the one that is set.
    var choices: [Choice] {
        [.all] + (gigabytes.map { Set(Self.steps + [$0]).sorted() } ?? Self.steps).map(Choice.limit) + [.other]
    }

    var choice: Choice { isTyping ? .other : pending ?? gigabytes.map(Choice.limit) ?? .all }

    var typedGigabytes: Int? {
        Int(typed.trimmingCharacters(in: .whitespaces)).flatMap { (1...Self.largest).contains($0) ? $0 : nil }
    }

    // MARK: Status

    func load() async {
        guard let new = try? await engine.spaceStatus() else { return }
        if new != status { status = new }
    }

    /// Follows the engine until the page is gone.
    func follow() async {
        let events = engine.events()
        await load()
        // A recovery test can be what the originals wait for.
        for await event in events where [.spaceChanged, .assetsChanged, .recoveryChanged].contains(event) { await load() }
    }

    // MARK: Choices

    func choose(_ choice: Choice) async {
        switch choice {
        case .all:
            isTyping = false
            await save(nil, turn: begin(.all, .saving))
        case .limit(let gigabytes):
            isTyping = false
            await ask(gigabytes)
        case .other:
            begin()
            typed = gigabytes.map(String.init) ?? ""
            isTyping = true
        }
    }

    func useTyped() async {
        guard let typedGigabytes else { return }
        await ask(typedGigabytes)
    }

    /// `shown`: the question that the user saw. A yes counts only for its limit and its numbers.
    func answer(_ isYes: Bool, to shown: Question) async {
        guard question == shown else { return }
        if isYes { await ask(shown.gigabytes, yesTo: shown) } else { begin() }
    }

    /// Ends all that an earlier choice still waits for, and its question.
    @discardableResult
    private func begin(_ pending: Choice? = nil, _ work: Work? = nil) -> Int {
        turn += 1
        end(pending, work)
        return turn
    }

    private func end(_ pending: Choice? = nil, _ work: Work? = nil, problem: String? = nil) {
        (self.pending, self.work, self.problem, question) = (pending, work, problem, nil)
    }

    /// Nothing leaves without this question. It can be open for hours, so Album counts again after a yes.
    private func ask(_ gigabytes: Int, yesTo old: Question? = nil) async {
        let turn = begin(.limit(gigabytes), .asking)
        // The limit that is on its way to the engine is the one to compare with.
        await lastSave?.value
        guard turn == self.turn else { return }
        guard gigabytes != self.gigabytes else {
            isTyping = false
            return end()
        }
        do {
            let new = Question(
                gigabytes: gigabytes, preview: try await engine.previewOriginalsLimit(Int64(gigabytes) * Self.gigabyte))
            guard turn == self.turn else { return }
            guard old.map(new.goesFurther) ?? new.isNeeded else { return await save(gigabytes, turn: turn) }
            work = nil
            question = new
        } catch {
            guard turn == self.turn else { return }
            end(problem: SpaceTexts.notSaved(.limit(gigabytes), error))
        }
    }

    /// One after the other: two calls to the helper can overtake each other. "Keep all originals" is saved also when the
    /// user chose again meanwhile, because the next choice can end with "Cancel".
    private func save(_ gigabytes: Int?, turn: Int) async {
        let before = lastSave
        let save = Task {
            await before?.value
            guard gigabytes == nil || turn == self.turn else { return }
            let limit = gigabytes.map { Int64($0) * Self.gigabyte }
            var problem: String?
            do {
                try await engine.setOriginalsLimit(limit)
                status?.limitBytes = limit
            } catch {
                problem = SpaceTexts.notSaved(gigabytes.map(Choice.limit) ?? .all, error)
            }
            await load()
            if turn == self.turn {
                if problem == nil { isTyping = false }
                end(problem: problem)
            } else if gigabytes == nil, let problem {
                self.problem = problem
            }
        }
        lastSave = save
        await save.value
    }

    func retryCopies() async {
        do { try await engine.retrySmallCopies() } catch { problem = error.localizedDescription }
        await load()
    }
}

/// The words of "Space on this Mac".
enum SpaceTexts {
    static let about = "When this Mac needs the room, the originals that you did not use for the longest time can stay only in your two backup places. A small copy stays here, so you can still look at every photo and edit it."

    static func title(_ choice: SpaceModel.Choice) -> String {
        switch choice {
        case .all: "Keep all originals"
        case .limit(let gigabytes): "Keep up to \(gigabytes.formatted()) GB"
        case .other: "Another size…"
        }
    }

    static func work(_ work: SpaceModel.Work) -> String {
        switch work {
        case .asking: "Asking your backup places…"
        case .saving: "Saving…"
        }
    }

    static func notSaved(_ choice: SpaceModel.Choice, _ error: any Error) -> String {
        "“\(title(choice))” is not saved. \(error.localizedDescription)"
    }

    static func used(_ status: SpaceStatus) -> String {
        let used = Formats.bytes(status.usedBytes)
        return status.limitBytes.map { "\(used) of \(Formats.bytes($0))" } ?? used
    }

    static func onlyInBackup(_ status: SpaceStatus) -> String? {
        guard status.originalsOnlyInBackup > 0 || status.limitBytes != nil else { return nil }
        return status.originalsOnlyInBackup == 0 ? "None" : Formats.count(status.originalsOnlyInBackup, "original")
    }

    static func copies(_ status: SpaceStatus) -> String {
        let all = max(status.editingCopiesTotal, status.editingCopiesReady)
        guard all > 0 else { return "None yet" }
        let ready = status.editingCopiesReady == all
            ? "\(all.formatted()) ready" : "\(status.editingCopiesReady.formatted()) of \(all.formatted()) ready"
        return status.copiesBytes > 0 ? "\(ready), \(Formats.bytes(status.copiesBytes))" : ready
    }

    /// After "Keep all originals": the ones that left before do not come back by themselves.
    static func stillAway(_ status: SpaceStatus) -> String? {
        guard status.limitBytes == nil else { return nil }
        switch status.originalsOnlyInBackup {
        case 0: return nil
        case 1: return "No more originals leave this Mac. 1 original is still only in the backup. It comes back when you zoom in on it, save it as a JPG, or click “Download original” in its details."
        case let count: return "No more originals leave this Mac. \(count.formatted()) originals are still only in the backup. Each one comes back when you zoom in on it, save it as a JPG, or click “Download original” in its details."
        }
    }

    static func blocked(_ status: SpaceStatus) -> String? {
        status.blockedReason.map { "Nothing leaves this Mac yet. \($0)" }
    }

    static func alwaysHere(_ status: SpaceStatus) -> String? {
        switch status.originalsWithoutCopy {
        case 0: nil
        case 1: "1 original always stays, because a small copy of it would not look the same."
        case let count: "\(count.formatted()) originals always stay, because a small copy of them would not look the same."
        }
    }

    static func failedCopies(_ status: SpaceStatus) -> String? {
        guard let which = failed(status) else { return nil }
        return status.failedVideos + status.failedPhotos == 1
            ? "The small copy of \(which) did not work, so its original stays."
            : "The small copies of \(which) did not work, so their originals stay."
    }

    /// The button says only "Try again" to who sees the sentence before it.
    static func tryAgain(_ status: SpaceStatus) -> String {
        "Try again to make the small copies of \(failed(status) ?? "your photos")"
    }

    private static func failed(_ status: SpaceStatus) -> String? {
        let parts = [(status.failedVideos, "video"), (status.failedPhotos, "photo")]
            .filter { $0.0 > 0 }.map { Formats.count($0.0, $0.1) }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    static func damaged(_ status: SpaceStatus) -> String? {
        guard let first = status.damagedOriginals.first else { return nil }
        let count = status.damagedOriginals.count
        return count == 1
            ? "The file \(first) changed on this Mac after its import. Album leaves it as it is, and your backup has the original."
            : "\(count.formatted()) files changed on this Mac after their import, the first is \(first). Album leaves them as they are, and your backup has the originals."
    }

    /// Nothing is promised that cannot happen yet: what leaves now, what needs a small copy first, and what is in the way.
    static func question(_ question: SpaceModel.Question) -> (title: String, message: String, yes: String) {
        let preview = question.preview, isOne = preview.all == 1
        func originals(_ count: Int, _ bytes: Int64) -> String { "\(Formats.count(count, "original")) (\(Formats.bytes(bytes)))" }
        let all = "\(originals(preview.all, preview.allBytes)) \(isOne ? "leaves" : "leave") this Mac"
        let copies = preview.copiesBlock.map(copiesFirst)
        var parts: [String?] = []
        if let block = preview.block {
            parts = preview.all > 0
                ? ["\(block.message) \(block.isForUser ? "After that" : "Later"), up to \(all).", copies] : [block.message]
        } else if preview.all > 0, !preview.startsAtOnce {
            parts = [copies, "After that, up to \(all)."]
        } else if preview.leaving > 0, preview.afterCopies > 0 {
            let (now, later) = (preview.leaving, preview.afterCopies)
            parts = [
                "\(originals(now, preview.leavingBytes)) \(now == 1 ? "leaves" : "leave") now.",
                "\(later.formatted()) more (\(Formats.bytes(preview.afterCopiesBytes))) "
                    + (later == 1 ? "leaves after Album made its small copy." : "leave after Album made their small copies."), copies,
            ]
        } else if preview.afterCopies > 0 {
            parts = [copies ?? (isOne ? "Album makes its small copy first." : "Album makes their small copies first.")]
        }
        if preview.all > 0 {
            parts.append(isOne
                ? "It stays in both backup places and comes back when you need it. Its small copy stays here, so you can still look at it and edit it."
                : "They stay in both backup places and come back when you need them. Their small copies stay here, so you can still look at every photo and edit it.")
        }
        switch (preview.waiting, preview.all) {
        case (0, _): break
        case (1, 0): parts.append("1 original is not in both backup places yet. It can leave this Mac when both places have it.")
        case (let count, 0): parts.append("\(count.formatted()) originals are not in both backup places yet. They can leave this Mac when both places have them.")
        case (1, _): parts.append("1 more follows when both backup places have it.")
        case (let count, _): parts.append("\(count.formatted()) more follow when both backup places have them.")
        }
        let title = !preview.startsAtOnce ? "Nothing leaves yet" : preview.copiesBlock == nil ? all : "Up to \(all)"
        return (title, parts.compactMap(\.self).joined(separator: " "), "Keep up to \(question.gigabytes.formatted()) GB")
    }

    private static func copiesFirst(_ block: SpaceBlock) -> String {
        let first = "Album makes small copies first, and it"
        return switch block {
        case .waitsForPower: "\(first) waits until this Mac is on power and not hot."
        case .lowSpace(let gigabytes): "\(first) cannot do that now: this Mac has less than \(gigabytes) GB of free space."
        case .lowSpaceForVideos: "\(first) cannot do that for videos now: this Mac has less than 20 GB of free space."
        default: "\(first) cannot do that now. \(block.message)"
        }
    }
}

struct SpaceSettings: View {
    @Bindable var model: SpaceModel
    /// The folder with the originals.
    var originals: URL
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsNote(SpaceTexts.about)
            FormRow(label: "Originals") {
                ChoiceMenu(
                    label: "Space for originals", selection: Binding(get: { model.choice }, set: { choose($0) }),
                    choices: model.choices.map { ($0, SpaceTexts.title($0)) })
                    .disabled(model.status == nil)
            }
            if model.isTyping { typedRow }
            if let work = model.work { working(SpaceTexts.work(work)) }
            if let status = model.status { rows(status) }
            if let problem = model.problem { SettingsWarning(problem) }
            keptAt
        }
        .task { await model.follow() }
        .task {
            guard let ask = DevLaunchOptions.spaceAsk else { return }
            await model.load()
            await model.choose(Int(ask).map(SpaceModel.Choice.limit) ?? .other)
        }
        .onChange(of: model.isTyping) { _, isOpen in isTyping = isOpen }
        .background {
            if let question = model.question {
                SpaceQuestionAlert(question: question) { isYes in Task { await model.answer(isYes, to: question) } }.id(question)
            }
        }
    }

    private func choose(_ choice: SpaceModel.Choice) { Task { await model.choose(choice) } }

    private func working(_ text: String) -> some View {
        FormRow(label: "") {
            ProgressView().controlSize(.small)
            SettingsNote(text)
            Spacer(minLength: 0)
        }
    }

    private var typedRow: some View {
        FormRow(label: "") {
            TextField("75", text: $model.typed)
                .rollField()
                .frame(width: 90)
                .monospacedDigit()
                .focused($isTyping)
                .onSubmit { Task { await model.useTyped() } }
                .accessibilityLabel("Size in GB")
            Text("GB").font(.system(size: 13.5)).foregroundStyle(Color.rollInk)
            Button("Use this size") { Task { await model.useTyped() } }
                .help("Keep up to this many gigabytes of originals on this Mac")
                .buttonStyle(.roll(.primary))
                .disabled(model.typedGigabytes == nil)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func rows(_ status: SpaceStatus) -> some View {
        VStack(spacing: 0) {
            SettingsFact(label: "Used now", value: SpaceTexts.used(status))
            SettingsHairline()
            if let only = SpaceTexts.onlyInBackup(status) {
                SettingsFact(label: "Only in the backup", value: only)
                SettingsHairline()
            }
            SettingsFact(label: "Small copies", value: SpaceTexts.copies(status))
        }
        if let away = SpaceTexts.stillAway(status) { SettingsNote(away) }
        if let change = status.placeChange { SettingsNote(change) }
        if let blocked = SpaceTexts.blocked(status) { SettingsWarning(blocked) }
        if let wait = status.copiesWait { SettingsWarning(wait) }
        if let damaged = SpaceTexts.damaged(status) { SettingsWarning(damaged) }
        if let failed = SpaceTexts.failedCopies(status) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                SettingsNote(failed)
                Spacer(minLength: 0)
                Button("Try again") { Task { await model.retryCopies() } }.buttonStyle(.roll(small: true))
                    .help("Make these small copies again")
                    .accessibilityLabel(SpaceTexts.tryAgain(status))
            }
        }
        if let stays = SpaceTexts.alwaysHere(status) { SettingsNote(stays) }
    }

    /// The Finder shows the folder "Album". This one is only for who looks for the files themselves.
    private var keptAt: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsHairline()
            SettingsLine(title: "Where originals are kept", detail: (originals.path as NSString).abbreviatingWithTildeInPath) {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([originals]) }
                    .buttonStyle(.roll(small: true))
                    .help("Show this folder in the Finder")
                    .accessibilityLabel("Show the folder with the originals in the Finder")
            } content: {}
        }
    }
}

/// The alert of one question. SwiftUI changes the buttons of an open alert when its question changes, but not its text: a yes
/// would count for numbers that nobody saw. So each question has an alert of its own.
private struct SpaceQuestionAlert: View {
    var question: SpaceModel.Question
    var answer: (Bool) -> Void
    @State private var isOpen = false

    var body: some View {
        let texts = SpaceTexts.question(question)
        // The two buttons end it (Esc is Cancel): nothing else may count as an answer.
        Color.clear.alert(texts.title, isPresented: .constant(isOpen)) {
            Button(texts.yes) { answer(true) }
            Button("Cancel", role: .cancel) { answer(false) }
        } message: { Text(texts.message) }
            .task {
                // An alert that comes while another one still closes does not show.
                while NSApp.windows.contains(where: { $0.isVisible && $0.attachedSheet != nil }) {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                isOpen = true
            }
    }
}
