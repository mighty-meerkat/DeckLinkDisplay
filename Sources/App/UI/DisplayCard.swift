import SwiftUI

/// Settings for one virtual display.
struct DisplayCard: View {
    @EnvironmentObject private var router: Router
    let config: DisplayConfig

    @State private var draftName: String
    @FocusState private var nameFocused: Bool
    @State private var confirmingDelete = false

    init(config: DisplayConfig) {
        self.config = config
        _draftName = State(initialValue: config.name)
    }

    var body: some View {
        let status = router.displayStatus[config.id] ?? .init()

        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Tally(color: Theme.onAir, lit: status.capturing)
                    TextField("Display name", text: $draftName)
                        .textFieldStyle(.plain)
                        .font(.system(.headline, design: .monospaced))
                        .focused($nameFocused)
                        .onSubmit(commitName)
                    Spacer()
                    Button {
                        confirmingDelete = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this display")
                }

                Picker("Format", selection: formatBinding) {
                    ForEach(router.formatGroups) { group in
                        Section(group.name) {
                            ForEach(group.formats, id: \.modeID) { format in
                                Text(format.name).tag(format.modeID)
                            }
                        }
                    }
                }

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
        .onChange(of: nameFocused) { _, focused in
            if !focused { commitName() }
        }
        .onChange(of: config.name) { _, name in
            draftName = name
        }
        .confirmationDialog("Remove \(config.name)?", isPresented: $confirmingDelete) {
            Button("Remove Display", role: .destructive) { router.removeDisplay(config.id) }
        } message: {
            Text("It disappears from System Settings and any outputs fed by it go idle.")
        }
    }

    private func commitName() {
        let name = draftName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { draftName = config.name; return }
        router.updateDisplay(config.id) { $0.name = name }   // re-creates the display under the new name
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
