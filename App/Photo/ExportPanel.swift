import RollCore
import SwiftUI

/// "Save as JPG" at the right of the window, with its own frame: for a page that has no `PhotoSidePanel`, such as the
/// library with chosen photos.
///
///     let model = ExportModel(assetIDs: ids, environment: environment) { close() }
///     ExportSidePanel(model: model, close: close)
struct ExportSidePanel: View {
    var model: ExportModel
    var close: () -> Void

    var body: some View {
        SidePanelFrame(label: PhotoPanelTab.export.rawValue, close: close) { ExportPanel(model: model) }
            .onDisappear { model.close() }
    }
}

/// A sentence that says what will happen, the sizes, the location; "Copy" and "Save" at the bottom.
struct ExportPanel: View {
    var model: ExportModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    headline
                    notes
                    if !(model.isLoaded && model.photos.isEmpty) {
                        ForEach(model.sizes, id: \.self) { size in
                            if size == .custom, model.size == .custom { customRow } else { row(size) }
                        }
                        Toggle(isOn: Binding(get: { model.keepsLocation }, set: { model.keepsLocation = $0 })) {
                            Text("Keep the location in the file").fontWeight(.semibold)
                        }
                        .toggleStyle(InkToggleStyle())
                        .padding(.top, 28)
                    }
                }
                .padding(EdgeInsets(top: 22, leading: 22, bottom: 18, trailing: 22))
                .disabled(model.work != nil)
            }
            .scrollIndicators(.never)
            footer
        }
        .task(id: ObjectIdentifier(model)) { await model.load() }
        .accessibilityActions {
            ForEach(ExportModel.usualFolders, id: \.self) { folder in
                Button("Save in \(folder.lastPathComponent)") { model.folder = folder }
            }
            Button("Choose a folder") { FolderMenu.choose(for: model) }
        }
    }

    // MARK: Headline

    private var headline: some View {
        HeadlineText(parts: model.photos.isEmpty && model.isLoaded ? [.init(text: "Nothing to save as JPG.")] : model.sentence) { part in
            guard model.work == nil else { return }
            // The size is the first link, the folder the second.
            if part == model.sentence.firstIndex(where: \.isLink), model.size != .custom {
                model.nextSize()
            } else {
                FolderMenu.open(for: model)
            }
        }
        .padding(.top, 2)
        .padding(.bottom, 22)
    }

    @ViewBuilder private var notes: some View {
        if let text = model.videoText { Text(text).foregroundStyle(Color.rollMuted).noteStyle() }
        if let text = model.errorText { Text(text).foregroundStyle(Color.rollInk).noteStyle() }
    }

    // MARK: Sizes

    private func row(_ size: ExportModel.Size) -> some View {
        let isOn = model.size == size
        return Button { model.size = size } label: {
            rowBody(size, isOn: isOn) {
                Text(model.pixelText(size)).foregroundStyle(Color.rollMuted)
            }
        }
        .buttonStyle(RowStyle(isOn: isOn))
        .padding(.horizontal, -14)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var customRow: some View {
        rowBody(.custom, isOn: true) {
            HStack(spacing: 6) {
                if let pixels = model.customPixels {
                    PixelField(label: "Width", value: Int(pixels.width), startsFocused: true) {
                        model.setCustom(width: $0)
                    } submit: {
                        model.save()
                    }
                    Text("×").accessibilityHidden(true)
                    PixelField(label: "Height", value: Int(pixels.height)) { model.setCustom(height: $0) } submit: { model.save() }
                } else {
                    PixelField(label: "Long side", value: model.longEdge(.custom) ?? 0, startsFocused: true) {
                        model.setCustom(longEdge: $0)
                    } submit: {
                        model.save()
                    }
                    Text("on the long side")
                }
            }
            .foregroundStyle(Color.rollMuted)
        }
        .background(RowStyle.background(isOn: true, isHot: false))
        .padding(.horizontal, -14)
        .accessibilityElement(children: .contain)
    }

    private func rowBody(_ size: ExportModel.Size, isOn: Bool, @ViewBuilder detail: () -> some View) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(size.title).fontWeight(.semibold).foregroundStyle(Color.rollInk)
                detail()
            }
            Spacer(minLength: 0)
            // The place stays while the file is made.
            Text(model.fileSizeText(size) ?? " ").foregroundStyle(Color.rollMuted).fixedSize()
        }
        .font(.system(size: 13.5))
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    // MARK: Bottom

    private var footer: some View {
        HStack(spacing: 8) {
            if model.work != nil {
                ProgressView().controlSize(.small)
                Text(model.progressText)
                    .font(.system(size: 13.5))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(Color.rollInk)
                Spacer(minLength: 0)
                Button("Cancel") { model.cancel() }.buttonStyle(.roll())
            } else {
                Button { model.copy() } label: { Text("Copy").frame(maxWidth: .infinity) }
                    .buttonStyle(.roll())
                Button { model.save() } label: { Text("Save").frame(maxWidth: .infinity) }
                    .buttonStyle(.roll(.primary))
            }
        }
        .disabled(model.work == nil && !model.canStart)
        .frame(height: 32)
        .padding(EdgeInsets(top: 12, leading: 20, bottom: 16, trailing: 20))
    }
}

private struct RowStyle: ButtonStyle {
    var isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        Hover { isHot in configuration.label.background(Self.background(isOn: isOn, isHot: isHot)) }
    }

    static func background(isOn: Bool, isHot: Bool) -> some View {
        RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
            .fill(isOn ? Color.rollFill : isHot ? .rollFill.opacity(0.55) : .clear)
    }

    private struct Hover<Content: View>: View {
        @ViewBuilder var content: (Bool) -> Content
        @State private var isHot = false

        var body: some View { content(isHot).onHover { isHot = $0 } }
    }
}

/// A number of pixels. While it is typed the other field follows, and this one is left as it is.
private struct PixelField: View {
    var label: String
    var value: Int
    var startsFocused = false
    var set: (Int) -> Void
    var submit: () -> Void

    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(label, text: $text)
            .textFieldStyle(.plain)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.rollInk)
            .frame(width: 46, height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.rollFill2))
            .focused($isFocused)
            .onAppear { text = String(value) }
            .takesFocus($isFocused, when: startsFocused)
            .onChange(of: text) { _, new in
                let digits = String(new.filter(\.isASCII).filter(\.isNumber).prefix(5))
                if digits != new { text = digits }
                if isFocused, let number = Int(digits), number != value { set(number) }
            }
            .onChange(of: value) { _, new in if !isFocused { text = String(new) } }
            // What was typed too small or too large turns into what will be saved.
            .onChange(of: isFocused) { _, focused in if !focused { text = String(value) } }
            .onSubmit(submit)
            .accessibilityLabel(label)
    }
}

/// The folders of the headline's word.
@MainActor
private enum FolderMenu {
    final class Item: NSMenuItem {
        private let run: @MainActor () -> Void

        init(_ title: String, isOn: Bool = false, run: @escaping @MainActor () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(pressed), keyEquivalent: "")
            target = self
            state = isOn ? .on : .off
        }

        @available(*, unavailable)
        required init(coder: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        @MainActor @objc private func pressed() { run() }
    }

    static func open(for model: ExportModel) {
        let menu = NSMenu()
        var folders = ExportModel.usualFolders
        if !folders.contains(where: { $0.path == model.folder.path }) { folders.append(model.folder) }
        for folder in folders {
            menu.addItem(Item(folder.lastPathComponent, isOn: folder.path == model.folder.path) { model.folder = folder })
        }
        menu.addItem(.separator())
        menu.addItem(Item("Choose a folder…") { choose(for: model) })
        // After the click that asked for it, and from the run loop: the app goes on while the menu is open.
        let point = NSEvent.mouseLocation
        let show: @MainActor () -> Void = { _ = menu.popUp(positioning: nil, at: point, in: nil) }
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(show) }
    }

    static func choose(for model: ExportModel) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = model.folder
        let take: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let url = panel.url { model.folder = url }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: take)
        } else {
            panel.begin(completionHandler: take)
        }
    }
}

private extension View {
    func noteStyle() -> some View {
        font(.system(size: 13.5))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 16)
    }
}
