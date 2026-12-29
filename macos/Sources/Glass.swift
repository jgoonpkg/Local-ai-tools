import SwiftUI

/// The see-through window behind everything: material, plus a faint glow for the glass to bend.
struct GlassBackdrop: View {
    let status: ServerStatus
    @AppStorage("lai_ui_theme") private var theme = Theme.glass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let palette = theme.palette {
            ThemeBackdrop(palette: palette)
        } else if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                glow(status == .offline ? .indigo : status.color, at: .topTrailing)
                glow(.blue, at: .bottomLeading)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.8), value: status)
            .ignoresSafeArea()
        }
    }

    private func glow(_ color: Color, at corner: UnitPoint) -> some View {
        RadialGradient(colors: [color.opacity(0.22), .clear], center: corner, startRadius: 0, endRadius: 520)
    }
}

extension View {
    func glassCard(_ glass: Glass = .regular, radius: CGFloat = 22) -> some View {
        glassEffect(glass, in: .rect(cornerRadius: radius))
    }
}

/// A round, icon-only glass button. The title is spoken and shown as a tooltip.
struct GlassIconButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(title)
    }
}

/// Starts everything when all is off, stops everything otherwise.
struct PowerButton: View {
    @ObservedObject var manager: ServerManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let status = manager.overallStatus
        let off = status == .offline
        Button {
            if off { manager.startStack() } else { manager.stopStack() }
        } label: {
            Image(systemName: off ? "power" : "stop.fill")
                .font(.system(size: 19, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 52, height: 52)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect((off ? Glass.regular : .regular.tint(status.color.opacity(0.45))).interactive(), in: .circle)
        .animation(reduceMotion ? nil : .smooth, value: status)
        .disabled(manager.isQuitting)
        .help(off ? "Start all" : "Stop all")
        .accessibilityLabel(off ? "Start all servers" : "Stop all servers")
    }
}

extension ServerManager {
    var headline: String {
        if isQuitting { return "Stopping…" }
        switch overallStatus {
        case .online: return "Running"
        case .offline: return "Off"
        case .failed: return "Failed to load"
        case .loading:
            let starting =
                mainStatus == .loading || (routerEnabled && routerStatus == .loading) || (embedEnabled && embedderStatus == .loading)
            return starting ? "Starting…" : "Partly on"
        }
    }
}
