import SwiftUI
import UniformTypeIdentifiers

/// The router's looks. Picked in the Router section's header; remembered between launches.
enum RouterLayout: String, CaseIterable, Identifiable {
    case buttons, flow, panel, grid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .buttons: return "Buttons"
        case .flow: return "Flow"
        case .panel: return "Panel"
        case .grid: return "Grid"
        }
    }

    var symbol: String {
        switch self {
        case .buttons: return "rectangle.grid.1x2"
        case .flow: return "point.topleft.down.to.point.bottomright.curvepath"
        case .panel: return "rectangle.split.2x1"
        case .grid: return "square.grid.3x3"
        }
    }

    var help: String {
        switch self {
        case .buttons: return "Each output has a button per display, lit in the display's color"
        case .flow: return "Displays and outputs joined by colored cables. Drag a display onto an output to route it"
        case .panel: return "Like a hardware router panel: pick an output, then its source"
        case .grid: return "The original crosspoint grid"
        }
    }
}

/// The Router section: layout switcher plus the chosen layout.
struct RouterSection: View {
    @EnvironmentObject private var router: Router
    @AppStorage("routerLayout") private var layoutRaw = RouterLayout.buttons.rawValue

    private var layout: RouterLayout { RouterLayout(rawValue: layoutRaw) ?? .buttons }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel("Router")
                Spacer()
                Picker("Router layout", selection: $layoutRaw) {
                    ForEach(RouterLayout.allCases) { option in
                        Label(option.title, systemImage: option.symbol)
                            .help(option.help)
                            .tag(option.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(layout.help)
            }
            Panel {
                if router.outputRows.isEmpty {
                    Text("No DeckLink outputs connected. Plug one in and it appears here.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                } else if router.state.displays.isEmpty {
                    Text("No virtual displays. Add one below.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    switch layout {
                    case .buttons: ButtonsRouterView()
                    case .flow: FlowRouterView()
                    case .panel: PanelRouterView()
                    case .grid: MatrixView()
                    }
                }
            }
        }
    }
}

// MARK: - Shared pieces

/// Output name with its tally, plus the clear/forget context menu.
struct OutputNameLabel: View {
    @EnvironmentObject private var router: Router
    let row: Router.OutputRow

    var body: some View {
        let phase = router.outputStatus[row.id]?.phase ?? .idle
        HStack(spacing: 8) {
            Tally(color: phase == .onAir ? Theme.onAir : Theme.warning, lit: phase != .idle)
            Text(row.name + (row.connected ? "" : " (offline)"))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(row.connected ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .contextMenu {
            if router.source(for: row.id) != nil {
                Button("Clear Route") { router.setRoute(outputID: row.id, displayID: nil) }
            }
            if !row.connected {
                Button("Forget This Output") { router.forgetOutput(row.id) }
            }
        }
    }
}

/// A display as a routable source: number, color, name (and format when large).
struct SourceButton: View {
    let number: Int
    let display: DisplayConfig
    let selected: Bool
    let enabled: Bool
    var large = false
    let action: () -> Void

    var body: some View {
        let color = Color.display(display.colorIndex)
        Button(action: action) {
            Group {
                if large {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(number)")
                            .font(.system(size: 22, weight: .heavy, design: .monospaced))
                        Text(display.name)
                            .font(.system(.callout, design: .monospaced).weight(.bold))
                            .lineLimit(1)
                        Text(display.format.name)
                            .font(.caption)
                            .opacity(0.8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
                    .padding(.horizontal, 14)
                } else {
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(selected ? Color.black : color)
                            .frame(width: 8, height: 8)
                        Text("\(number)")
                            .font(.system(.callout, design: .monospaced).weight(.heavy))
                        Text(display.name)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(width: 136, height: 36, alignment: .leading)
                    .padding(.horizontal, 10)
                }
            }
            .foregroundStyle(selected ? Color.black : Color.primary)
            .background(RoundedRectangle(cornerRadius: 3).fill(selected ? color : Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(selected ? color : Color.primary.opacity(0.15)))
            .shadow(color: selected ? color.opacity(0.55) : .clear, radius: 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .help(enabled ? "\(display.name) · \(display.format.name)"
                      : "This card can't output \(display.format.name) (in 10-bit, if that's on for this display)")
        .accessibilityLabel("\(display.name), \(display.format.name)" + (selected ? ", routed" : ""))
    }
}

/// OFF: no source, card released.
struct OffButton: View {
    let selected: Bool
    var large = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("OFF")
                .font(.system(large ? .body : .callout, design: .monospaced).weight(.bold))
                .frame(width: large ? nil : 54, height: large ? 84 : 36)
                .frame(maxWidth: large ? .infinity : nil)
                .foregroundStyle(selected ? Color.black : Color.secondary)
                .background(RoundedRectangle(cornerRadius: 3).fill(selected ? Color.white.opacity(0.85) : .clear))
                .overlay(RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(selected ? 0 : 0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("No source: the output goes idle and the card is free for other apps")
        .accessibilityLabel("Off" + (selected ? ", selected" : ""))
    }
}

// MARK: - B · Buttons

struct ButtonsRouterView: View {
    @EnvironmentObject private var router: Router

    var body: some View {
        let displays = router.state.displays
        VStack(alignment: .leading, spacing: 0) {
            // Legend: number → display
            HStack(spacing: 16) {
                ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.display(display.colorIndex))
                            .frame(width: 10, height: 10)
                        Text("\(index + 1) · \(display.name) · \(display.format.name)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.bottom, 10)

            ForEach(router.outputRows) { row in
                Divider()
                HStack(spacing: 14) {
                    OutputNameLabel(row: row)
                        .frame(width: 190, alignment: .leading)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                                SourceButton(number: index + 1,
                                             display: display,
                                             selected: router.source(for: row.id) == display.id,
                                             enabled: router.canRoute(outputID: row.id, to: display.id)) {
                                    router.setRoute(outputID: row.id, displayID: display.id)
                                }
                            }
                            OffButton(selected: router.source(for: row.id) == nil) {
                                router.setRoute(outputID: row.id, displayID: nil)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 2)
                    }
                    OutputStatusView(row: row)
                }
                .padding(.vertical, 6)
            }
        }
    }
}

// MARK: - D · Flow

private struct PortKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGPoint>] = [:]
    static func reduce(value: inout [String: Anchor<CGPoint>], nextValue: () -> [String: Anchor<CGPoint>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct FlowRouterView: View {
    @EnvironmentObject private var router: Router

    var body: some View {
        let displays = router.state.displays
        let rows = router.outputRows

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel("Displays (sources)")
                Spacer()
                SectionLabel("DeckLink outputs")
            }
            HStack(alignment: .center, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                        FlowDisplayNode(number: index + 1, display: display)
                            .anchorPreference(key: PortKey.self, value: .trailing) { ["d-\(display.id)": $0] }
                    }
                }
                .frame(width: 270)

                Spacer(minLength: 140)

                VStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { row in
                        FlowOutputNode(row: row)
                            .anchorPreference(key: PortKey.self, value: .leading) { ["o-\(row.id)": $0] }
                    }
                }
                .frame(width: 330)
            }
            .overlayPreferenceValue(PortKey.self) { anchors in
                GeometryReader { proxy in
                    // Cables (not clickable).
                    ForEach(rows) { row in
                        if let displayID = router.source(for: row.id),
                           let display = displays.first(where: { $0.id == displayID }),
                           let from = anchors["d-\(displayID)"], let to = anchors["o-\(row.id)"] {
                            let a = proxy[from], b = proxy[to]
                            let live = router.outputStatus[row.id]?.phase == .onAir
                            Path { path in
                                path.move(to: a)
                                path.addCurve(to: b,
                                              control1: CGPoint(x: a.x + (b.x - a.x) * 0.5, y: a.y),
                                              control2: CGPoint(x: b.x - (b.x - a.x) * 0.5, y: b.y))
                            }
                            .stroke(Color.display(display.colorIndex),
                                    style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: live ? [] : [6, 5]))
                            .allowsHitTesting(false)
                        }
                    }
                    // Output-end dots: disconnect that one output.
                    ForEach(rows) { row in
                        if let displayID = router.source(for: row.id),
                           let display = displays.first(where: { $0.id == displayID }),
                           let to = anchors["o-\(row.id)"] {
                            PortButton(color: Color.display(display.colorIndex),
                                       help: "Disconnect \(row.name)") {
                                router.setRoute(outputID: row.id, displayID: nil)
                            }
                            .position(proxy[to])
                        }
                    }
                    // Display-end dots: disconnect the display from everything it feeds.
                    ForEach(displays) { display in
                        let feeds = rows.filter { router.source(for: $0.id) == display.id }
                        if !feeds.isEmpty, let from = anchors["d-\(display.id)"] {
                            PortButton(color: Color.display(display.colorIndex),
                                       help: feeds.count == 1
                                           ? "Disconnect \(display.name) from \(feeds[0].name)"
                                           : "Disconnect \(display.name) from all \(feeds.count) outputs") {
                                router.clearRoutes(forDisplay: display.id)
                            }
                            .position(proxy[from])
                        }
                    }
                }
            }
            Text("Drag a display onto an output to connect it. Click a cable's dot to disconnect: the dot on an output disconnects that output, the dot on a display disconnects everything it feeds.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// A cable's end dot. Grows and shows ✕ on hover; click to disconnect.
private struct PortButton: View {
    let color: Color
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: hovering ? 18 : 10, height: hovering ? 18 : 10)
                if hovering {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.black)
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct FlowDisplayNode: View {
    @EnvironmentObject private var router: Router
    let number: Int
    let display: DisplayConfig

    var body: some View {
        let feeds = router.state.routes.values.filter { $0 == display.id }.count
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.display(display.colorIndex))
                .frame(width: 14, height: 14)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(number) · \(display.name)")
                    .font(.system(.callout, design: .monospaced).weight(.bold))
                    .lineLimit(1)
                Text("\(display.format.name) · \(feeds == 0 ? "not routed" : "feeds \(feeds)")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(height: 58)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.stroke))
        .contentShape(Rectangle())
        .draggable(display.id.uuidString) {
            Text(display.name)
                .font(.system(.callout, design: .monospaced).weight(.bold))
                .padding(8)
                .background(Color.display(display.colorIndex), in: RoundedRectangle(cornerRadius: 3))
                .foregroundStyle(.black)
        }
        .help("Drag onto an output to route \(display.name) to it")
    }
}

private struct FlowOutputNode: View {
    @EnvironmentObject private var router: Router
    let row: Router.OutputRow
    @State private var targeted = false

    var body: some View {
        let sourceID = router.source(for: row.id)
        let phase = router.outputStatus[row.id]?.phase ?? .idle
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                OutputNameLabel(row: row)
                Spacer(minLength: 4)
                // A text-labelled menu: macOS menus drop custom (shape) labels.
                Menu("Source") { sourceMenuItems(sourceID: sourceID) }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .font(.caption)
            }
            Text(subtitle(phase: phase, sourceID: sourceID))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(phase == .onAir ? Theme.onAir : Color.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 4).fill(targeted ? Color.primary.opacity(0.14) : Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 4)
            .strokeBorder(targeted ? Color.primary.opacity(0.7) : Theme.stroke,
                          style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: sourceID == nil && !targeted ? [5, 4] : [])))
        .contentShape(Rectangle())
        .contextMenu { sourceMenuItems(sourceID: sourceID) }
        .dropDestination(for: String.self) { items, _ in
            guard let text = items.first, let id = UUID(uuidString: text),
                  router.canRoute(outputID: row.id, to: id) else { return false }
            router.setRoute(outputID: row.id, displayID: id)
            return true
        } isTargeted: { targeted = $0 }
    }

    @ViewBuilder
    private func sourceMenuItems(sourceID: UUID?) -> some View {
        ForEach(Array(router.state.displays.enumerated()), id: \.element.id) { index, display in
            Button {
                router.setRoute(outputID: row.id, displayID: display.id)
            } label: {
                if sourceID == display.id { Image(systemName: "checkmark") }
                Text("\(index + 1) · \(display.name)  (\(display.format.name))")
            }
            .disabled(!router.canRoute(outputID: row.id, to: display.id))
        }
        Divider()
        Button("Off") { router.setRoute(outputID: row.id, displayID: nil) }
    }

    private func subtitle(phase: Router.OutputPhase, sourceID: UUID?) -> String {
        guard let sourceID, let display = router.state.displays.first(where: { $0.id == sourceID }) else {
            return "IDLE · drop a display here"
        }
        switch phase {
        case .onAir:
            let locked = router.outputStatus[row.id]?.reference?.outputLocked ?? false
            return "ON AIR · \(display.format.name)" + (locked ? " · GENLOCK" : "")
        case .offline: return "OFFLINE · \(display.name)"
        case .incompatible: return "CAN'T OUTPUT \(display.format.name)"
        case .error(let message): return message
        case .idle: return "STARTING · \(display.name)"
        }
    }
}

// MARK: - F · Panel

struct PanelRouterView: View {
    @EnvironmentObject private var router: Router
    @AppStorage("panelSelectedOutput") private var selectedRaw = ""

    var body: some View {
        let rows = router.outputRows
        let selected = rows.first { String($0.id) == selectedRaw } ?? rows[0]
        let displays = router.state.displays
        let columns = [GridItem(.adaptive(minimum: 170), spacing: 10)]

        VStack(alignment: .leading, spacing: 12) {
            SectionLabel("1 · Output")
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(rows) { row in
                    destinationButton(row, isSelected: row.id == selected.id)
                }
            }

            SectionLabel("2 · Source for \(selected.name)")
                .padding(.top, 6)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                    SourceButton(number: index + 1,
                                 display: display,
                                 selected: router.source(for: selected.id) == display.id,
                                 enabled: router.canRoute(outputID: selected.id, to: display.id),
                                 large: true) {
                        router.setRoute(outputID: selected.id, displayID: display.id)
                    }
                }
                OffButton(selected: router.source(for: selected.id) == nil, large: true) {
                    router.setRoute(outputID: selected.id, displayID: nil)
                }
            }

            OutputStatusView(row: selected)
                .padding(.top, 4)
        }
    }

    private func destinationButton(_ row: Router.OutputRow, isSelected: Bool) -> some View {
        let source = router.source(for: row.id).flatMap { id in router.state.displays.first { $0.id == id } }
        return Button {
            selectedRaw = String(row.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                OutputNameLabel(row: row)
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(source.map { Color.display($0.colorIndex) } ?? Color.primary.opacity(0.25))
                        .frame(width: 8, height: 8)
                    Text(source?.name ?? "Off")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(isSelected ? Color.primary.opacity(0.12) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 4)
                .strokeBorder(isSelected ? Color.primary : Theme.stroke, lineWidth: isSelected ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.name + (isSelected ? ", selected" : ""))
    }
}
