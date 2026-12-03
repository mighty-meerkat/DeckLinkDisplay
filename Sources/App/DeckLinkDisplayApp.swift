import Accelerate   // unused here; makes Swift autolink Accelerate for DLOutput.mm's RGB→YUV path
import Metal        // same, for the 10-bit GPU converter
import SwiftUI

@main
struct DeckLinkDisplayApp: App {
    @StateObject private var router = Router()
    @StateObject private var loginItem = LoginItem()

    var body: some Scene {
        // Opens at launch. Closing it leaves the app running in the menu bar (no Dock icon).
        Window("DeckLink Display", id: "router") {
            RouterView()
                .environmentObject(router)
                .environmentObject(loginItem)
        }
        .defaultSize(width: 900, height: 660)

        // ⌘, from the router window, the header's Settings button, or the menu-bar menu.
        Settings {
            SettingsView()
                .environmentObject(router)
                .environmentObject(loginItem)
        }

        MenuBarExtra {
            MenuBarContent()
                .environmentObject(router)
                .environmentObject(loginItem)
        } label: {
            // 3×3 router grid: outlines when idle, crosspoints filled when anything is on air.
            Image(router.onAirCount > 0 ? "MenuBarOnAir" : "MenuBarIdle")
                .renderingMode(.template)
        }
    }
}
