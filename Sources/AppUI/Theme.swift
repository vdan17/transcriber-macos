import SwiftUI
import AppKit

/// One warm accent (violet → pink) used for the hero icon, primary buttons and progress bars.
enum Brand {
    static let violet = Color(red: 0.49, green: 0.36, blue: 0.98)
    static let pink = Color(red: 0.93, green: 0.37, blue: 0.62)
    static let gradient = LinearGradient(colors: [violet, pink], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let horizontal = LinearGradient(colors: [violet, pink], startPoint: .leading, endPoint: .trailing)
}

/// Window background: the system colour with a faint violet/pink glow at the top.
struct AppBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            RadialGradient(colors: [Brand.violet.opacity(scheme == .dark ? 0.22 : 0.10), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 520)
            RadialGradient(colors: [Brand.pink.opacity(scheme == .dark ? 0.16 : 0.08), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 460)
        }
        .ignoresSafeArea()
    }
}

/// Soft card used for options and job rows.
struct CardBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var radius: CGFloat = 14

    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.75))
                .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.06), radius: 8, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.07))
        )
    }
}

extension View {
    func card(radius: CGFloat = 14) -> some View { modifier(CardBackground(radius: radius)) }
}

/// Filled gradient capsule: the one primary action of a screen or row.
struct BrandButtonStyle: ButtonStyle {
    var large = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: large ? 15 : 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, large ? 24 : 14)
            .padding(.vertical, large ? 10 : 6)
            .background(Capsule().fill(Brand.horizontal))
            .shadow(color: Brand.violet.opacity(0.35), radius: large ? 8 : 4, y: 2)
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// Small borderless icon button with a round hover highlight.
struct IconButton: View {
    let systemName: String
    let help: String
    var restingOpacity: Double = 1
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.10 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(restingOpacity)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Thin rounded progress bar; with `value == nil` a soft highlight slides along it.
struct ProgressCapsule: View {
    let value: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                if let value {
                    Capsule().fill(Brand.horizontal)
                        .frame(width: max(6, geo.size.width * min(max(value, 0), 1)))
                        .animation(.snappy, value: value)
                } else {
                    TimelineView(.animation) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let phase = (t / 1.5).truncatingRemainder(dividingBy: 1)
                        let w = geo.size.width * 0.35
                        Capsule().fill(Brand.horizontal)
                            .frame(width: w)
                            .offset(x: (geo.size.width + w) * phase - w)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 5)
    }
}
