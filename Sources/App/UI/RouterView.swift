import AppKit
import SwiftUI

/// The main window: router matrix on top, virtual displays below.
struct RouterView: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var loginItem: LoginItem
    @AppStorage("displaysLayout") private var displaysLayoutRaw = DisplaysLayout.grid.rawValue
    private var displaysLayout: DisplaysLayout { DisplaysLayout(rawValue: displaysLayoutRaw) ?? .grid }

    var body: some View {
        VStack(spacing: 0) {
            header
            banners
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    RouterSection()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            SectionLabel("Virtual Displays")
                            Spacer()
                            Picker("Display layout", selection: $displaysLayoutRaw) {
                                ForEach(DisplaysLayout.allCases) { option in
                                    Image(systemName: option.symbol)
                                        .help("\(option.title) view")
                                        .accessibilityLabel("\(option.title) view")
                                        .tag(option.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                            .help("Show displays as a grid or a list")
                            Button {
                                router.addDisplay()
                            } label: {
                                Label("Add Display", systemImage: "plus")
                            }
                        }
                        if displaysLayout == .list {
                            Panel {
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(router.state.displays.enumerated()), id: \.element.id) { index, config in
                                        if index > 0 { Divider() }
                                        DisplayCard(config: config, style: .row)
                                    }
                                }
                            }
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                                ForEach(router.state.displays) { config in
                                    DisplayCard(config: config)
                                }
                            }
                        }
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

            OpenSettingsButton {
                Label("Settings", systemImage: "gearshape")
                    .overlay(alignment: .topTrailing) {
                        // Amber dot: something in Settings needs attention.
                        if settingsNeedAttention {
                            Circle()
                                .fill(Theme.warning)
                                .frame(width: 7, height: 7)
                                .offset(x: 4, y: -3)
                        }
                    }
            }
            .keyboardShortcut(",", modifiers: .command)
            .help(settingsNeedAttention
                  ? "Settings (⌘,): “Displays have separate Spaces” is on, so the menu bar and Dock can flash onto outputs"
                  : "Settings (⌘,)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var settingsNeedAttention: Bool {
        router.separateSpacesOn && router.hidesMenuBarOrDock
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
        if router.realScreenLost {
            Banner(icon: "display.trianglebadge.exclamationmark",
                   message: "The Mac's real screen is gone (usually a monitor picked in Screen Mirroring). Fix it from Control Center → Screen Mirroring, or replug the monitor. Don't delete displays until it's back.",
                   buttonTitle: router.screenLostWarningHidden ? nil : "Hide warning on outputs") {
                router.hideScreenLostWarning()
            }
        }
        if !router.driverInstalled {
            Banner(icon: "exclamationmark.triangle.fill",
                   message: "Blackmagic Desktop Video isn't installed. Displays work, but nothing can be routed.")
        }
        if router.driverInstalled, router.driverTooOld {
            Banner(icon: "exclamationmark.triangle.fill",
                   message: "Desktop Video \(router.installedDriverVersion ?? "") is installed, but this build needs \(router.requiredDriverVersion) or newer. Cards won't appear until Desktop Video is updated.",
                   buttonTitle: "Get Desktop Video") {
                if let url = URL(string: "https://www.blackmagicdesign.com/support/family/capture-and-playback") {
                    NSWorkspace.shared.open(url)
                }
            }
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
