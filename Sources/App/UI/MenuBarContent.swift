import AppKit
import SwiftUI

/// The menu-bar menu: quick routing per output, open the router, login item, quit.
struct MenuBarContent: View {
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var loginItem: LoginItem
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let rows = router.outputRows

        if rows.isEmpty {
            Text("No DeckLink outputs connected")
        }

        ForEach(rows) { row in
            Menu(title(for: row)) {
                Button {
                    router.setRoute(outputID: row.id, displayID: nil)
                } label: {
                    if router.source(for: row.id) == nil { Image(systemName: "checkmark") }
                    Text("Off")
                }
                Divider()
                ForEach(router.state.displays) { display in
                    Button {
                        router.setRoute(outputID: row.id, displayID: display.id)
                    } label: {
                        if router.source(for: row.id) == display.id { Image(systemName: "checkmark") }
                        Text("\(display.name)  (\(display.format.name))")
                    }
                    .disabled(!router.canRoute(outputID: row.id, to: display.id))
                }
            }
        }

        Divider()

        Toggle("Identify Outputs", isOn: $router.identifyOutputs)
            .keyboardShortcut("i")

        Button("Open Router…") {
            openWindow(id: "router")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut("r")

        Picker("When Lid Is Closed", selection: $router.lidClosedBehavior) {
            ForEach(LidClosedBehavior.allCases) { behavior in
                Text(behavior.title).tag(behavior)
            }
        }
        Toggle("Keep Mac Awake While On Air", isOn: $router.keepAwakeWhileOnAir)
        Toggle("Launch at Login", isOn: Binding(get: { loginItem.isEnabled },
                                                set: { loginItem.set($0) }))

        Divider()

        Button("Quit DeckLink Display") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func title(for row: Router.OutputRow) -> String {
        let phase = router.outputStatus[row.id]?.phase ?? .idle
        let glyph: String
        switch phase {
        case .onAir: glyph = "●"
        case .idle: glyph = "○"
        default: glyph = "◍"
        }
        let source = router.source(for: row.id).flatMap { router.displayName($0) } ?? "Off"
        let offline = row.connected ? "" : " (offline)"
        return "\(glyph)  \(row.name)\(offline)  ←  \(source)"
    }
}
