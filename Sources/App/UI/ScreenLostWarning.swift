import AppKit
import SwiftUI

/// Shown on every virtual display when the Mac's real screen has vanished and one of our
/// virtual displays has become the only (main) screen. The usual cause is someone picking
/// the monitor in Control Center → Screen Mirroring, which turns it into a mirroring
/// target and takes it off the desktop. The panel is a window on the virtual display, so
/// it goes out on every output that display feeds: whoever is in the room sees it.
@MainActor
final class ScreenLostWarningController {
    private var panels: [CGDirectDisplayID: NSPanel] = [:]

    func sync(show: Bool, displays: [CGDirectDisplayID], onHide: @escaping () -> Void) {
        let wanted = show ? Set(displays) : []
        for (id, panel) in panels where !wanted.contains(id) {
            panel.orderOut(nil)
            panels[id] = nil
        }
        for id in wanted {
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }) else { continue }
            let frame = Self.panelFrame(on: screen)
            if let panel = panels[id] {
                if panel.frame != frame { panel.setFrame(frame, display: true) }
                continue
            }
            let panel = NSPanel(contentRect: frame,
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.level = .statusBar            // above apps, below menus and Control Center
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            panel.contentView = NSHostingView(rootView: ScreenLostWarningView(onHide: onHide))
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
            panels[id] = panel
        }
    }

    /// Centered, a little below the middle, so it stays clear of the menu bar and of
    /// Control Center (top right), which people need to reach to fix this.
    private static func panelFrame(on screen: NSScreen) -> NSRect {
        let f = screen.frame
        let width = min(900, f.width * 0.8)
        let height = min(430, f.height * 0.6)
        return NSRect(x: f.midX - width / 2,
                      y: f.minY + f.height * 0.42 - height / 2,
                      width: width, height: height)
    }
}

struct ScreenLostWarningView: View {
    let onHide: () -> Void

    var body: some View {
        GeometryReader { geo in
            let s = max(min(geo.size.width / 900, geo.size.height / 430), 0.55)
            VStack(alignment: .leading, spacing: 14 * s) {
                HStack(spacing: 12 * s) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(hex: 0xFFB020))
                    Text("The Mac's own screen is gone")
                }
                .font(.system(size: 34 * s, weight: .bold))

                Text("macOS took the real monitor off the desktop, so this output is now the Mac's main screen. This usually happens when the monitor is picked in Screen Mirroring.")
                    .font(.system(size: 19 * s))

                VStack(alignment: .leading, spacing: 6 * s) {
                    Text("To get it back:")
                        .font(.system(size: 19 * s, weight: .semibold))
                    Text("1.  Click Control Center (top right of this screen) → Screen Mirroring.")
                    Text("2.  Stop mirroring to the monitor, or choose Use as Extended Display.")
                    Text("3.  Still stuck? Unplug the monitor and plug it back in.")
                }
                .font(.system(size: 18 * s))

                Text("Don't delete this virtual display or quit DeckLink Display until the monitor is back. Right now it's the only screen the Mac has.")
                    .font(.system(size: 17 * s, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xFFB020))

                Spacer(minLength: 0)
                HStack {
                    Text("Menu bar, Dock and pointer are shown on the outputs until the monitor is back.")
                        .font(.system(size: 14 * s))
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer()
                    Button("Hide this message", action: onHide)
                        .controlSize(.large)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.white)
            .padding(30 * s)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16 * s)
                    .fill(Color.black.opacity(0.92))
                    .overlay(RoundedRectangle(cornerRadius: 16 * s)
                        .strokeBorder(Color(hex: 0xFFB020), lineWidth: 4 * s))
            )
        }
    }
}
