import AppKit
import SwiftUI

/// App settings, in their own window (the router header's Settings button, ⌘, or the menu-bar menu).
struct SettingsView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var loginItem: LoginItem

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Image(systemName: "gearshape")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("SETTINGS")
                    .font(.system(.headline, design: .monospaced))
                    .kerning(1.5)
            }

            if router.separateSpacesOn {
                Panel { separateSpacesNotice }
            }

            if router.hasLid {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("When the lid is closed")
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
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
                }
            }
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Blackmagic Desktop Video")
                Panel {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            Text("Installed").foregroundStyle(.secondary)
                            Text(router.driverInstalled ? (router.installedDriverVersion ?? "unknown") : "not installed")
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(router.driverTooOld || !router.driverInstalled ? Theme.warning : Color.primary)
                        }
                        GridRow {
                            Text("This build needs").foregroundStyle(.secondary)
                            Text("\(router.requiredDriverVersion) or newer")
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Power and startup")
                Panel {
                    VStack(alignment: .leading, spacing: 10) {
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
            }
        }
        .padding(24)
        .frame(width: 560, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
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
}

/// Opens the Settings window and brings it to the front. The app has no Dock icon,
/// so without activating it the window can open behind other apps.
struct OpenSettingsButton<Label: View>: View {
    @Environment(\.openSettings) private var openSettings
    @ViewBuilder var label: Label

    var body: some View {
        Button {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        } label: {
            label
        }
    }
}
