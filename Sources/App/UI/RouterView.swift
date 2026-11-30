import AppKit
import SwiftUI

/// The main window: router matrix on top, virtual displays below.
struct RouterView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var loginItem: LoginItem

    var body: some View {
        VStack(spacing: 0) {
            header
            banners
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel("Router")
                        Panel { MatrixView() }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            SectionLabel("Virtual Displays")
                            Spacer()
                            Button {
                                router.addDisplay()
                            } label: {
                                Label("Add Display", systemImage: "plus")
                            }
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                            ForEach(router.state.displays) { config in
                                DisplayCard(config: config)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel("Settings")
                        Panel { settings }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Clicking empty space ends any text editing (macOS doesn't do this by itself).
                .background(
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
                )
            }
            Divider()
            footer
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Tally(color: Theme.onAir, lit: router.onAirCount > 0, size: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text("DECKLINK DISPLAY")
                    .font(.system(.headline, design: .monospaced))
                    .kerning(1.5)
                Text(headerStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: $router.identifyOutputs) {
                Label("Identify", systemImage: "rectangle.dashed.badge.record")
            }
            .toggleStyle(.button)
            .keyboardShortcut("i", modifiers: .command)
            .help("Show each display's name, outputs, format and color on its outputs (⌘I)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if router.separateSpacesOn {
                separateSpacesNotice
                Divider()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("When the lid is closed")
                    .font(.headline)
                Picker("When the lid is closed", selection: $router.lidClosedBehavior) {
                    ForEach(LidClosedBehavior.allCases) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text(router.lidClosedBehavior.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Toggle("Keep Mac awake while on air", isOn: $router.keepAwakeWhileOnAir)
                .help("Stops display sleep and the screen saver while any output is on air")
            Toggle("Launch at Login", isOn: Binding(get: { loginItem.isEnabled },
                                                    set: { loginItem.set($0) }))
            if let error = loginItem.lastError {
                Text(error).font(.caption).foregroundStyle(Theme.warning)
            }
        }
        .toggleStyle(.checkbox)
    }

    private var separateSpacesNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "rectangle.split.3x1")
                .foregroundStyle(router.hidesMenuBarOrDock ? Theme.warning : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("“Displays have separate Spaces” is on")
                    .font(.headline)
                Text("Every display gets its own menu bar, and the Dock follows the mouse to any display. Hiding them from outputs works, but they can flash on for a moment when macOS redraws them. To keep them off outputs completely, turn this off in Desktop & Dock (under Mission Control), then log out and back in. With it off, avoid the green full-screen button on other displays: it blanks the rest while it's full screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Desktop & Dock Settings") {
                    let urls = ["x-apple.systempreferences:com.apple.Desktop-Settings.extension",
                                "x-apple.systempreferences:com.apple.preference.dock"]
                    for string in urls {
                        if let url = URL(string: string), NSWorkspace.shared.open(url) { break }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(version) (\(build))" + (isInstalledCopy ? "" : " · development build")
    }

    private var isInstalledCopy: Bool {
        Bundle.main.bundlePath.hasPrefix("/Applications/")
    }

    private var headerStatus: String {
        if router.isSuspended { return "Paused for sleep" }
        if router.outputsFrozen { return "Holding outputs while displays change…" }
        if router.noPhysicalScreens {
            switch router.lidClosedBehavior {
            case .pauseAndSleep: return "Lid closed · outputs paused"
            case .cleanOutputs: return "Lid closed · control display is main, \(router.onAirCount) on air"
            case .clamshell: return "Lid closed · clamshell mode, \(router.onAirCount) on air"
            }
        }
        guard router.onAirCount > 0 else { return "No outputs on air" }
        var text = "\(router.onAirCount) output\(router.onAirCount == 1 ? "" : "s") on air"
        if router.genlockedCount > 0 { text += " · \(router.genlockedCount) genlocked" }
        if router.isKeepingAwake { text += " · keeping Mac awake" }
        return text
    }

    @ViewBuilder
    private var banners: some View {
        if !router.driverInstalled {
            Banner(icon: "exclamationmark.triangle.fill",
                   message: "Blackmagic Desktop Video isn't installed. Displays work, but nothing can be routed.")
        }
        if router.needsScreenRecordingPermission {
            Banner(icon: "lock.fill",
                   message: "Allow Screen Recording for DeckLink Display, then quit and reopen it.",
                   buttonTitle: "Open Privacy Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("Routes are saved and come back on launch. Closing this window keeps the app running in the menu bar.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(versionText)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isInstalledCopy ? Color.secondary : Theme.warning)
                .help(isInstalledCopy ? "Installed in Applications"
                                      : "Running from a build folder. Install with ./release.sh so Launch at Login stays reliable.")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }
}
