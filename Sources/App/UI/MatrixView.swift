import SwiftUI

/// XY router: DeckLink outputs (destinations) down the side, virtual displays
/// (sources) across the top. Each output takes one display; a display can feed many outputs.
struct MatrixView: View {
    @EnvironmentObject private var router: Router

    private let columnWidth: CGFloat = 104

    var body: some View {
        let displays = router.state.displays
        let rows = router.outputRows

        if rows.isEmpty {
            Text("No DeckLink outputs connected. Plug one in and it appears here.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 10) {
                    GridRow {
                        SectionLabel("Output ↓   Display →")
                            .frame(minWidth: 170, alignment: .leading)
                        ForEach(displays) { display in
                            VStack(spacing: 2) {
                                Rectangle()
                                    .fill(Color.display(display.colorIndex))
                                    .frame(height: 4)
                                    .padding(.bottom, 2)
                                Text(display.name)
                                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(display.format.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: columnWidth)
                        }
                        SectionLabel("Status")
                    }

                    Divider().gridCellUnsizedAxes(.horizontal)

                    ForEach(rows) { row in
                        GridRow {
                            outputLabel(row)
                            ForEach(displays) { display in
                                CrosspointButton(kind: kind(row: row, display: display),
                                                 formatName: display.format.name) {
                                    router.toggleRoute(outputID: row.id, displayID: display.id)
                                }
                                .frame(width: columnWidth)
                            }
                            OutputStatusView(row: row)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func outputLabel(_ row: Router.OutputRow) -> some View {
        let phase = router.outputStatus[row.id]?.phase ?? .idle
        return HStack(spacing: 8) {
            Tally(color: phase == .onAir ? Theme.onAir : Theme.warning,
                  lit: phase != .idle)
            Text(row.name)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(row.connected ? .primary : .secondary)
                .lineLimit(1)
        }
        .frame(minWidth: 170, alignment: .leading)
        .contentShape(Rectangle())
        // (Modifiers can't go on GridRow itself without breaking the grid, so the menu lives here.)
        .contextMenu {
            if router.source(for: row.id) != nil {
                Button("Clear Route") { router.setRoute(outputID: row.id, displayID: nil) }
            }
            if !row.connected {
                Button("Forget This Output") { router.forgetOutput(row.id) }
            }
        }
    }

    private func kind(row: Router.OutputRow, display: DisplayConfig) -> CrosspointButton.Kind {
        if router.source(for: row.id) == display.id {
            switch router.outputStatus[row.id]?.phase ?? .idle {
            case .onAir: return .onAir
            case .offline: return .offline
            case .incompatible: return .incompatible
            case .error: return .error
            case .idle: return .pending
            }
        }
        return router.canRoute(outputID: row.id, to: display.id) ? .available : .unavailable
    }
}

struct CrosspointButton: View {
    enum Kind { case available, unavailable, pending, onAir, offline, incompatible, error }

    let kind: Kind
    let formatName: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 3).fill(fill)
                RoundedRectangle(cornerRadius: 3).strokeBorder(stroke, lineWidth: 1.5)
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(symbolColor)
                }
            }
            .frame(width: 40, height: 28)
            .shadow(color: kind == .onAir ? Theme.onAir.opacity(0.7) : .clear, radius: 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(kind == .unavailable)
        .onHover { hovering = $0 }
        .help(help)
    }

    private var fill: Color {
        switch kind {
        case .onAir: return Theme.onAir
        case .pending, .error, .incompatible: return Theme.warning.opacity(0.25)
        case .offline: return .clear
        case .available: return Color.primary.opacity(hovering ? 0.16 : 0.07)
        case .unavailable: return Color.primary.opacity(0.03)
        }
    }

    private var stroke: Color {
        switch kind {
        case .onAir, .offline: return Theme.onAir
        case .pending, .error, .incompatible: return Theme.warning
        case .available: return Color.primary.opacity(hovering ? 0.35 : 0.15)
        case .unavailable: return Color.primary.opacity(0.06)
        }
    }

    private var symbol: String? {
        switch kind {
        case .unavailable: return "slash.circle"
        case .incompatible, .error: return "exclamationmark"
        case .offline: return "bolt.horizontal"
        default: return nil
        }
    }

    private var symbolColor: Color {
        switch kind {
        case .offline: return Theme.onAir
        case .unavailable: return .secondary.opacity(0.5)
        default: return Theme.warning
        }
    }

    private var help: String {
        switch kind {
        case .available: return "Route this display to this output"
        case .unavailable: return "This card can't output \(formatName) (in 10-bit, if that's turned on for this display)"
        case .pending: return "Starting…"
        case .onAir: return "On air. Click to clear."
        case .offline: return "Routed, but the device is unplugged. Resumes when it's reconnected."
        case .incompatible: return "This card can't output \(formatName). Click to clear."
        case .error: return "Couldn't start this output. Click to clear."
        }
    }
}

struct OutputStatusView: View {
    @EnvironmentObject private var router: Router
    let row: Router.OutputRow

    var body: some View {
        let status = router.outputStatus[row.id] ?? .init()
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(headline(status.phase))
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(color(status.phase))
                    .lineLimit(2)
                if let reference = status.reference, reference.hasReferenceInput {
                    ReferenceBadge(reference: reference, onAir: status.phase == .onAir)
                }
            }
            if let stats = status.stats {
                Text("Late \(stats.late) · Dropped \(stats.dropped)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(stats.late + stats.dropped > 0 ? Theme.warning : .secondary)
                Text(stats.path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                if stats.convertAverageMs > 0 {
                    Text(String(format: "GPU %.1f ms · max %.1f ms", stats.convertAverageMs, stats.convertMaxMs))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if stats.audioEnabled {
                    Text("Audio \(stats.audioBufferedFrames / 48) ms (target \(stats.audioTargetFrames / 48)) · trims \(stats.audioDrops) · pads \(stats.audioPads)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 280, alignment: .leading)
    }

    private func headline(_ phase: Router.OutputPhase) -> String {
        let format = router.source(for: row.id)
            .flatMap { id in router.state.displays.first { $0.id == id }?.format.name } ?? ""
        switch phase {
        case .idle: return "IDLE"
        case .onAir: return "ON AIR · \(format)"
        case .offline: return "OFFLINE · resumes when reconnected"
        case .incompatible: return "CAN'T OUTPUT \(format)"
        case .error(let message): return message
        }
    }

    private func color(_ phase: Router.OutputPhase) -> Color {
        switch phase {
        case .onAir: return Theme.onAir
        case .idle: return .secondary
        default: return Theme.warning
        }
    }
}

/// REF badge: green = genlocked, amber = reference present but not locked,
/// grey = no reference (free-running), blue-grey = reference present, output idle.
struct ReferenceBadge: View {
    let reference: DLReferenceStatus
    let onAir: Bool

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.15)))
            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(color.opacity(0.6)))
            .help(help)
    }

    private static let locked = Color(red: 0.25, green: 0.80, blue: 0.35)

    private var label: String {
        guard reference.signalPresent else { return "REF —" }
        if onAir { return reference.outputLocked ? "GENLOCK" : "REF ✕" }
        return "REF"
    }

    private var color: Color {
        guard reference.signalPresent else { return .secondary }
        if onAir { return reference.outputLocked ? Self.locked : Theme.warning }
        return .secondary
    }

    private var help: String {
        let signal = reference.signalName ?? "unknown format"
        guard reference.signalPresent else {
            return "No reference signal. The output is free-running on the card's own clock."
        }
        if !onAir { return "Reference present: \(signal)" }
        if reference.outputLocked { return "Genlocked to \(signal)" }
        return "Reference \(signal) is present but this output isn't locked to it. This usually means a frame-rate mismatch (for example 50 Hz reference with a 59.94 output), or the card's genlock setting in Desktop Video Setup."
    }
}
