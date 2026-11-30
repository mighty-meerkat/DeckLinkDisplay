import SwiftUI

enum Theme {
    static let onAir = Color(red: 0.96, green: 0.20, blue: 0.17)
    static let warning = Color(red: 1.00, green: 0.62, blue: 0.10)
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let stroke = Color.primary.opacity(0.12)
    static let corner: CGFloat = 4
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    /// A display's identification color.
    static func display(_ index: Int) -> Color {
        let colors = DisplayPalette.colors
        return Color(hex: colors[((index % colors.count) + colors.count) % colors.count].hex)
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .kerning(1.4)
            .foregroundStyle(.secondary)
    }
}

/// Small square tally light.
struct Tally: View {
    let color: Color
    var lit: Bool = true
    var size: CGFloat = 10

    var body: some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(lit ? color : Color.secondary.opacity(0.25))
            .frame(width: size, height: size)
            .shadow(color: lit ? color.opacity(0.75) : .clear, radius: lit ? 5 : 0)
    }
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.corner).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.stroke))
    }
}

struct Banner: View {
    let icon: String
    let message: String
    var buttonTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Theme.warning)
            Text(message).font(.callout)
            Spacer()
            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Theme.warning.opacity(0.12))
    }
}
