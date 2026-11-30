import AppKit
import SwiftUI

/// What one display's ident shows.
struct OverlayInfo: Equatable, Identifiable {
    let id: UUID                        // display config id
    let cgDisplayID: CGDirectDisplayID
    let name: String
    let colorIndex: Int
    let outputs: [String]               // DeckLink outputs this display feeds
    let formatLine: String              // "1080p59.94 · 10-bit · Audio: Safari"
    let displayLine: String             // "Display 112 · 1920×1080 @ 60 Hz"
    let framesPerSecond: Double

    var outputLine: String {
        outputs.isEmpty ? "→ not routed" : "→ " + outputs.joined(separator: ", ")
    }
}

final class OverlayModel: ObservableObject {
    @Published var info: OverlayInfo
    init(info: OverlayInfo) { self.info = info }
}

/// Puts an ident overlay on each virtual display. The overlay is an ordinary window on
/// that display, so it's captured and appears on every output the display feeds, with
/// no change to the video path. Virtual displays have no physical screen, so nothing
/// shows on the Mac's own screens.
@MainActor
final class IdentifyOverlayController {
    private struct Entry {
        let cgDisplayID: CGDirectDisplayID
        let window: NSWindow
        let model: OverlayModel
    }

    private var entries: [UUID: Entry] = [:]

    func sync(enabled: Bool, infos: [OverlayInfo]) {
        guard enabled else {
            for entry in entries.values { entry.window.orderOut(nil) }
            entries.removeAll()
            return
        }

        let wanted = Dictionary(uniqueKeysWithValues: infos.map { ($0.id, $0) })
        for (id, entry) in entries where wanted[id]?.cgDisplayID != entry.cgDisplayID {
            entry.window.orderOut(nil)        // display removed or re-created
            entries[id] = nil
        }

        for info in infos {
            guard let screen = Self.screen(for: info.cgDisplayID) else { continue }   // not listed yet; next pass
            if let entry = entries[info.id] {
                if entry.model.info != info { entry.model.info = info }
                if entry.window.frame != screen.frame { entry.window.setFrame(screen.frame, display: true) }
                continue
            }
            let model = OverlayModel(info: info)
            let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            // Above the menu bar (and the app's menu-bar hiding, which leaves out menu layers only).
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.contentView = NSHostingView(rootView: IdentifyOverlayView(model: model))
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            entries[info.id] = Entry(cgDisplayID: info.cgDisplayID, window: window, model: model)
        }
    }

    private static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }
}

/// Full-frame ident: colored border, ident block top-left, frame clock bottom-right.
/// Sizes scale with the frame height, so it reads the same at SD and UHD.
struct IdentifyOverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        GeometryReader { geo in
            let info = model.info
            let s = max(geo.size.height / 1080, 0.4)
            let color = Color.display(info.colorIndex)

            ZStack {
                Rectangle()
                    .strokeBorder(color, lineWidth: 14 * s)

                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(color)
                        .frame(height: 8 * s)
                    VStack(alignment: .leading, spacing: 10 * s) {
                        HStack(spacing: 14 * s) {
                            Rectangle()
                                .fill(color)
                                .frame(width: 30 * s, height: 30 * s)
                            Text(info.name.uppercased())
                                .font(.system(size: 52 * s, weight: .bold, design: .monospaced))
                                .kerning(2 * s)
                        }
                        Text(info.outputLine)
                            .font(.system(size: 30 * s, weight: .semibold, design: .monospaced))
                        Text(info.formatLine)
                            .font(.system(size: 26 * s, weight: .regular, design: .monospaced))
                        Text(info.displayLine)
                            .font(.system(size: 20 * s, weight: .regular, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.7))
                    }
                    .padding(28 * s)
                }
                .foregroundStyle(.white)
                .background(Color.black.opacity(0.8))
                .fixedSize()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(48 * s)

                FrameClock(framesPerSecond: info.framesPerSecond, scale: s, color: color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(48 * s)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// HH:MM:SS:FF of the wall clock, redrawn every frame. A frozen number means a frozen output.
struct FrameClock: View {
    let framesPerSecond: Double
    let scale: CGFloat
    let color: Color

    var body: some View {
        TimelineView(.animation) { context in
            Text(timecode(context.date))
                .font(.system(size: 44 * scale, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 22 * scale)
                .padding(.vertical, 12 * scale)
                .background(Color.black.opacity(0.8))
                .overlay(alignment: .top) {
                    Rectangle().fill(color).frame(height: 6 * scale)
                }
        }
    }

    private func timecode(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let fps = max(1, Int(framesPerSecond.rounded()))
        let frame = min(fps - 1, Int(Double(parts.nanosecond ?? 0) / 1_000_000_000 * Double(fps)))
        return String(format: "%02d:%02d:%02d:%02d",
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, frame)
    }
}
