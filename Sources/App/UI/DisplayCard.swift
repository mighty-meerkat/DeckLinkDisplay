import SwiftUI

/// How the Virtual Displays section shows its displays. Remembered between launches.
enum DisplaysLayout: String, CaseIterable, Identifiable {
    case grid, list
    var id: String { rawValue }
    var title: String { self == .grid ? "Grid" : "List" }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}

/// Settings for one virtual display: a card (grid view) or a compact row (list view).
struct DisplayCard: View {
    enum Style { case card, row }

    @EnvironmentObject private var router: Router
    let config: DisplayConfig
    var style: Style = .card

    @State private var draftName: String
    @FocusState private var nameFocused: Bool
    /// The name is plain text until clicked; only then is it a text field. That stops
    /// macOS focusing it when the window opens, and makes it obvious when you're editing.
    @State private var editingName = false
    @State private var confirmingDelete = false

    init(config: DisplayConfig, style: Style = .card) {
        self.config = config
        self.style = style
        _draftName = State(initialValue: config.name)
    }

    var body: some View {
        let status = router.displayStatus[config.id] ?? .init()

        Group {
            switch style {
            case .card: cardContent(status)
            case .row: rowContent(status)
            }
        }
        .onChange(of: nameFocused) { _, focused in
            if !focused, editingName { commitName() }   // clicked elsewhere: keep the edit
        }
        .onChange(of: config.name) { _, name in
            if !editingName { draftName = name }
        }
        .confirmationDialog("Remove \(config.name)?", isPresented: $confirmingDelete) {
            Button("Remove Display", role: .destructive) { router.removeDisplay(config.id) }
        } message: {
            Text("It disappears from System Settings and any outputs fed by it go idle.")
        }
    }

    // MARK: Shared pieces

    private func identity(_ status: Router.DisplayStatus) -> some View {
        HStack(spacing: 8) {
            Tally(color: Theme.onAir, lit: status.capturing)
            ColorChip(index: config.colorIndex) { index in
                router.updateDisplay(config.id) { $0.colorIndex = index }
            }
            nameView
        }
    }

    @ViewBuilder
    private var nameView: some View {
        if editingName {
            TextField("Display name", text: $draftName)
                .textFieldStyle(.roundedBorder)
                .font(.system(.headline, design: .monospaced))
                .focused($nameFocused)
                .onSubmit(commitName)
                .onExitCommand(perform: cancelRename)          // Esc
                .onAppear { nameFocused = true }
        } else {
            Button {
                draftName = config.name
                editingName = true
            } label: {
                Text(config.name)
                    .font(.system(.headline, design: .monospaced))
                    .lineLimit(1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to rename")
        }
    }

    private var deleteButton: some View {
        Button {
            confirmingDelete = true
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .help("Remove this display")
        .accessibilityLabel("Remove \(config.name)")
    }

    private var formatPicker: some View {
        Picker("Format", selection: formatBinding) {
            ForEach(router.formatGroups) { group in
                Section(group.name) {
                    ForEach(group.formats, id: \.modeID) { format in
                        Text(format.name).tag(format.modeID)
                    }
                }
            }
        }
    }

    private var audioPicker: some View {
        Picker("Audio", selection: audioBinding) {
            Text(AudioSource.off.title).tag(AudioSource.off.tag)
            Text(AudioSource.system.title).tag(AudioSource.system.tag)
            Section("Single app") {
                ForEach(audioApps, id: \.tag) { source in
                    Text(source.title).tag(source.tag)
                }
            }
        }
        .help("Embedded on every output this display feeds (48 kHz stereo)")
    }

    private var keepOffSummary: String {
        var parts: [String] = []
        if config.cleanup.hideMenuBar { parts.append("Menu bar") }
        if config.cleanup.hideDock { parts.append("Dock") }
        if config.cleanup.hideNotifications { parts.append("Notifications") }
        if config.cleanup.blackBackground { parts.append("Desktop") }
        return parts.isEmpty ? "Nothing" : parts.joined(separator: ", ")
    }

    /// A control with a small caption above it (list rows).
    private func captioned<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .kerning(1)
                .foregroundStyle(.secondary)
            content()
        }
    }

    // MARK: List row

    private func rowContent(_ status: Router.DisplayStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                identity(status)
                    .frame(minWidth: 200, maxWidth: 280, alignment: .leading)
                Text(statusLine(status))
                    .font(.caption)
                    .foregroundStyle(status.error == nil ? Color.secondary : Theme.warning)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                deleteButton
            }
            HStack(alignment: .bottom, spacing: 18) {
                captioned("Format") {
                    formatPicker
                        .labelsHidden()
                        .frame(width: 150)
                }
                .help("The video format sent to the DeckLink output")
                captioned("Audio") {
                    audioPicker
                        .labelsHidden()
                        .frame(width: 160)
                }
                captioned("Output") {
                    HStack(spacing: 12) {
                        Toggle("10-bit", isOn: tenBitBinding)
                            .help("Converts to 10-bit YUV on the GPU for smoother gradients")
                        Toggle("Cursor", isOn: cursorBinding)
                            .help("Show the mouse cursor on the output")
                    }
                    .frame(height: 22)
                }
                captioned("Keep off the output") {
                    Menu {
                        Toggle("Menu bar", isOn: cleanupBinding(\.hideMenuBar))
                        Toggle("Dock", isOn: cleanupBinding(\.hideDock))
                        Toggle("Notifications", isOn: cleanupBinding(\.hideNotifications))
                        Toggle("Desktop (black)", isOn: cleanupBinding(\.blackBackground))
                    } label: {
                        Text(keepOffSummary)
                    }
                    .fixedSize()
                }
                .help("Keep system UI off the output. Everything still shows on the Mac.")
                Spacer(minLength: 0)
            }
            .toggleStyle(.checkbox)
            .padding(.leading, 26)   // line up under the color chip

            if config.audio.isEnabled {
                HStack(spacing: 14) {
                    Stepper(value: audioDelayBinding, in: 0...500, step: 10) {
                        Text("Audio delay \(config.audioDelayMs) ms")
                            .font(.system(.callout, design: .monospaced))
                    }
                    .fixedSize()
                    Text(audioLine(status))
                        .font(.caption)
                        .foregroundStyle(status.audioError == nil ? Color.secondary : Theme.warning)
                        .lineLimit(1)
                }
                .padding(.leading, 26)
            }
        }
        .padding(.vertical, 10)
    }

    // MARK: Grid card

    private func cardContent(_ status: Router.DisplayStatus) -> some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    identity(status)
                    Spacer()
                    deleteButton
                }

                formatPicker

                Toggle("Show mouse cursor on output", isOn: cursorBinding)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Keep off the output")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            Toggle("Menu bar", isOn: cleanupBinding(\.hideMenuBar))
                                .help("The menu bar, its icons, and menus opened on this display")
                            Toggle("Dock", isOn: cleanupBinding(\.hideDock))
                        }
                        GridRow {
                            Toggle("Notifications", isOn: cleanupBinding(\.hideNotifications))
                                .help("Banners, alerts and desktop widgets")
                            Toggle("Desktop (black)", isOn: cleanupBinding(\.blackBackground))
                                .help("Wallpaper and desktop icons. Only app windows show, on pure black")
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .help("Only affects what goes out the DeckLink. Everything still shows on the Mac.")

                Toggle("10-bit output", isOn: tenBitBinding)
                    .help("Converts to 10-bit YUV on the GPU for smoother gradients. Outputs fed by this display restart briefly when you change it.")

                audioPicker

                if config.audio.isEnabled {
                    Stepper(value: audioDelayBinding, in: 0...500, step: 10) {
                        HStack {
                            Text("Audio delay")
                            Spacer()
                            Text("\(config.audioDelayMs) ms")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .help("Delays the sound to line it up with the picture. Use it if sound arrives before the picture.")
                    Text(audioLine(status))
                        .font(.caption)
                        .foregroundStyle(status.audioError == nil ? Color.secondary : Theme.warning)
                }

                Text(statusLine(status))
                    .font(.caption)
                    .foregroundStyle(status.error == nil ? Color.secondary : Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func commitName() {
        editingName = false
        let name = draftName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != config.name else { draftName = config.name; return }
        router.updateDisplay(config.id) { $0.name = name }   // re-creates the display under the new name
    }

    private func cancelRename() {
        draftName = config.name
        editingName = false
    }

    private var formatBinding: Binding<UInt32> {
        Binding(
            get: { config.format.modeID },
            set: { modeID in
                guard let format = router.availableFormats.first(where: { $0.modeID == modeID }) else { return }
                router.updateDisplay(config.id) { $0.format = format }
            }
        )
    }

    /// Running apps, plus the selected app even if it isn't running right now.
    private var audioApps: [AudioSource] {
        var apps = router.audioSourceApps
        if case .app = config.audio, !apps.contains(config.audio) {
            apps.insert(config.audio, at: 0)
        }
        return apps
    }

    private var audioBinding: Binding<String> {
        Binding(
            get: { config.audio.tag },
            set: { tag in
                let options = [AudioSource.off, .system] + audioApps
                guard let source = options.first(where: { $0.tag == tag }) else { return }
                router.updateDisplay(config.id) { $0.audio = source }
            }
        )
    }

    private func audioLine(_ status: Router.DisplayStatus) -> String {
        if let error = status.audioError { return error + " (retrying)" }
        if status.audio.isEnabled { return "Audio: \(status.audio.title) · 48 kHz stereo" }
        return "Audio: \(config.audio.title) · starts when this display is routed"
    }

    private var audioDelayBinding: Binding<Int> {
        Binding(
            get: { config.audioDelayMs },
            set: { value in router.updateDisplay(config.id) { $0.audioDelayMs = value } }
        )
    }

    private func cleanupBinding(_ key: WritableKeyPath<OutputCleanup, Bool>) -> Binding<Bool> {
        Binding(
            get: { config.cleanup[keyPath: key] },
            set: { value in router.updateDisplay(config.id) { $0.cleanup[keyPath: key] = value } }
        )
    }

    private var tenBitBinding: Binding<Bool> {
        Binding(
            get: { config.tenBit },
            set: { value in router.updateDisplay(config.id) { $0.tenBit = value } }
        )
    }

    private var cursorBinding: Binding<Bool> {
        Binding(
            get: { config.showsCursor },
            set: { value in router.updateDisplay(config.id) { $0.showsCursor = value } }
        )
    }

    private func statusLine(_ status: Router.DisplayStatus) -> String {
        if let error = status.error { return error }
        guard let id = status.cgDisplayID else { return "Not created yet" }

        var parts = ["Display \(id)", "\(config.format.displayWidth)×\(config.format.displayHeight)"]
        if let hz = status.refreshRate {
            parts.append(hz.rounded() == hz ? "\(Int(hz)) Hz" : String(format: "%.2f Hz", hz))
        }
        let feeds = router.state.routes.values.filter { $0 == config.id }.count
        parts.append(feeds == 0 ? "not routed" : "feeding \(feeds) output\(feeds == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }
}

/// The display's identification color. Click it for a popover of swatches.
/// (A popover rather than a menu: macOS menus can't show colored swatches.)
struct ColorChip: View {
    let index: Int
    let onPick: (Int) -> Void
    @State private var showing = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.display(index))
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.primary.opacity(0.25)))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Identification color: \(DisplayPalette.name(index)). Click to change.")
        .accessibilityLabel("Identification color: \(DisplayPalette.name(index))")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Identification color")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 8), count: 4), spacing: 8) {
                    ForEach(DisplayPalette.colors.indices, id: \.self) { i in
                        Button {
                            onPick(i)
                            showing = false
                        } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.display(i))
                                .frame(width: 32, height: 32)
                                .overlay {
                                    if i == index {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(.black.opacity(0.75))
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(DisplayPalette.colors[i].name)
                        .accessibilityLabel(DisplayPalette.colors[i].name + (i == index ? ", selected" : ""))
                    }
                }
            }
            .padding(14)
        }
    }
}
