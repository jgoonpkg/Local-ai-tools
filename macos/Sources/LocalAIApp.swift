import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var manager: ServerManager?
    func applicationWillTerminate(_ notification: Notification) {
        if let mgr = manager, mgr.stopOnQuit {
            mgr.stopStack(onlyIfStartedByApp: true)
        }
    }
}

@main
struct LocalAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var manager = ServerManager()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(manager: manager)
                .onAppear { delegate.manager = manager }
        } label: {
            Image(nsImage: menuBarStatusImage)
        }
        .menuBarExtraStyle(.window)

        Window("Local AI Stack Settings", id: "settings") {
            SettingsView(manager: manager)
        }
        .defaultSize(width: 820, height: 620)
        .commands {
            CommandGroup(replacing: .appSettings) { SettingsCommand() }
        }
    }

    private var menuBarStatusImage: NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            if let sym = NSImage(systemSymbolName: "cpu", accessibilityDescription: "Local AI") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
                let tinted = sym.withSymbolConfiguration(cfg)
                NSColor.labelColor.set()
                tinted?.draw(in: NSRect(x: 1, y: 2, width: 15, height: 15))
            }
            let dotColor: NSColor
            if manager.mainStatus == .online || manager.routerStatus == .online || manager.embedderStatus == .online {
                dotColor = .systemGreen
            } else if manager.mainStatus == .loading || manager.routerStatus == .loading || manager.embedderStatus == .loading {
                dotColor = .systemOrange
            } else {
                dotColor = .systemGray
            }
            dotColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: 15, y: 11, width: 6, height: 6)).fill()
            return true
        }
        img.isTemplate = false
        return img
    }
}

private struct SettingsCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            NSApp.activate()
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// Preset switcher shared by the menu bar and the General settings pane.
struct PresetPicker: View {
    @ObservedObject var manager: ServerManager
    // Only a tie-breaker when more than one preset matches the live state.
    @AppStorage("lai_ui_preset") private var selected = ""
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var morph: Animation? { reduceMotion ? nil : .snappy(duration: 0.28) }

    var body: some View {
        let current = self.current
        let ids = ["full", "light", "max"] + (manager.hasCustomProfile ? ["custom"] : [])
        let split = current.flatMap { ids.firstIndex(of: $0) } ?? ids.count
        return GlassEffectContainer(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                    // Unselected neighbours share one capsule; the selection splits off and morphs.
                    segment(id, selected: index == split, union: index == split ? nil : index < split ? "before" : "after")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preset")
        .animation(morph, value: current)
    }

    /// The preset the live config and server statuses correspond to, if any.
    private var current: String? {
        let matching = ["full", "light", "max", "custom"].filter(matches)
        return matching.contains(selected) ? selected : matching.first
    }

    private func matches(_ id: String) -> Bool {
        let m = manager
        let main = m.mainStatus != .offline, router = m.routerStatus != .offline, embedder = m.embedderStatus != .offline
        switch id {
        case "full":
            return m.routerEnabled && m.embedEnabled && m.mainKVSize == "24576" && main && router && embedder
        case "light":
            return m.routerEnabled && m.embedEnabled && !main && router && embedder
        case "max":
            return !m.routerEnabled && !m.embedEnabled && m.mainKVSize == "32768" && main
        default:
            guard let data = UserDefaults.standard.data(forKey: "lai_custom_profile"),
                  let p = try? JSONDecoder().decode(StackProfile.self, from: data) else { return false }
            return p.mainModel == m.mainModel && p.mainPort == m.mainPort && p.mainKVSize == m.mainKVSize
                && p.kvBits == m.kvBits && p.thinkingBudget == m.thinkingBudget && p.apcEnabled == m.apcEnabled
                && p.mainExtraFlags == m.mainExtraFlags && p.routerEnabled == m.routerEnabled
                && p.routerModel == m.routerModel && p.routerPort == m.routerPort
                && p.routerKVSize == m.routerKVSize && p.routerExtraFlags == m.routerExtraFlags
                && p.embedEnabled == m.embedEnabled && p.embedModel == m.embedModel
                && p.embedPort == m.embedPort && p.embedExtraFlags == m.embedExtraFlags && p.allowLAN == m.allowLAN
        }
    }

    private func apply(_ id: String) {
        // startMain() is a no-op on a running server, so a new KV size would silently not apply.
        let wasRunning = manager.mainStatus != .offline
        let oldKV = manager.mainKVSize
        manager.applyPreset(id)
        if id != "light", wasRunning, manager.mainKVSize != oldKV {
            manager.statusMessage = "Stop and start Main Model to apply the new KV size"
        }
    }

    private func segment(_ id: String, selected isSelected: Bool, union: String?) -> some View {
        let title = ["full": "Full", "light": "Light", "max": "Max 32K", "custom": "Custom"][id] ?? id
        let accent = Color.accentColor.opacity(reduceTransparency ? 0.6 : 0.35)
        return Button {
            withAnimation(morph) {
                selected = id
                if id == "custom" { manager.loadCustomProfile() } else { apply(id) }
            }
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(isSelected ? .regular.tint(accent).interactive() : .regular.interactive(), in: .capsule)
        .glassEffectID(isSelected ? "selection" : id, in: namespace)
        .glassEffectUnion(id: union, namespace: namespace)
        .glassEffectTransition(.matchedGeometry)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension ServerStatus {
    var color: Color {
        switch self {
        case .online: .green
        case .loading: .orange
        case .offline: .gray
        }
    }
}

extension ServerManager {
    /// One state for the enabled servers: all online, all offline, or starting/partial.
    var overallStatus: ServerStatus {
        let all = [mainStatus] + (routerEnabled ? [routerStatus] : []) + (embedEnabled ? [embedderStatus] : [])
        if all.allSatisfy({ $0 == .online }) { return .online }
        return all.allSatisfy({ $0 == .offline }) ? .offline : .loading
    }
}

struct StatusDot: View {
    let status: ServerStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "circle.fill")
            .font(.system(size: 8))
            .foregroundStyle(status.color)
            .symbolEffect(.pulse, isActive: status == .loading && !reduceMotion)
    }
}

/// Copies, then shows a checkmark briefly.
struct CopyButton: View {
    let title: String
    let text: () -> String
    var onCopy: () -> Void = {}
    @State private var copies = 0
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text(), forType: .string)
            copied = true
            copies += 1
            onCopy()
        } label: {
            Label(title, systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: reduceMotion ? 0 : copies)
        }
        .task(id: copies) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct ServiceRow: View {
    let name: String
    let host: String
    let port: String
    let path: String
    let status: ServerStatus
    let onCopy: () -> Void
    let onStart: () -> Void
    let onStop: () -> Void
    @State private var hovering = false
    @Namespace private var namespace

    var body: some View {
        let endpoint = "http://\(host):\(port)\(path)"
        let action = status == .offline ? "Start" : "Stop"
        HStack(spacing: 8) {
            StatusDot(status: status)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.subheadline)
                Text(hovering ? "\(host):\(port)" : ":\(port) · \(status.rawValue)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.default, value: status)
            }
            .help(endpoint)
            Spacer()
            GlassEffectContainer(spacing: 0) {
                HStack(spacing: 0) {
                    CopyButton(title: "Copy \(name) endpoint URL", text: { endpoint }, onCopy: onCopy)
                        .labelStyle(RowIcon(dimmed: !hovering))
                        .help("Copy \(endpoint)")
                        .modifier(RowGlass(namespace: namespace))
                    Button(action: status == .offline ? onStart : onStop) {
                        Label("\(action) \(name)", systemImage: status == .offline ? "play.fill" : "stop.fill")
                            .labelStyle(RowIcon(dimmed: false))
                    }
                    .help("\(action) \(name)")
                    .modifier(RowGlass(namespace: namespace))
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(hovering ? 0.5 : 0), in: .rect(corners: .concentric(minimum: 8), isUniform: true))
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
    }
}

/// Icon-only, fixed-size label so the whole glass half is clickable and the title stays spoken.
private struct RowIcon: LabelStyle {
    let dimmed: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.caption)
            .opacity(dimmed ? 0.6 : 1)
            .frame(width: 30, height: 22)
            .contentShape(Capsule())
    }
}

private struct RowGlass: ViewModifier {
    let namespace: Namespace.ID
    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .glassEffectUnion(id: "actions", namespace: namespace)
    }
}

struct MenuBarContentView: View {
    @ObservedObject var manager: ServerManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var actions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Local AI Stack")
                    .font(.headline)
                Spacer()
                Text(manager.memorySummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.default, value: manager.memorySummary)
                Button { manager.refreshStatus() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .help("Refresh server status")
                .accessibilityLabel("Refresh server status")
            }

            if manager.allowLAN, let ip = manager.localIPAddress() {
                Text("LAN Enabled · \(ip)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.orange)
            }

            Divider()

            serviceRow("Main Model", port: manager.mainPort, path: "/v1/chat/completions",
                       status: manager.mainStatus,
                       onStart: { manager.startMain() }, onStop: { manager.stopMain() })
            if manager.routerEnabled {
                serviceRow("Router", port: manager.routerPort, path: "/v1/chat/completions",
                           status: manager.routerStatus,
                           onStart: { manager.startRouter() }, onStop: { manager.stopRouter() })
            }
            if manager.embedEnabled {
                serviceRow("Embedder", port: manager.embedPort, path: "/v1/embeddings",
                           status: manager.embedderStatus,
                           onStart: { manager.startEmbedder() }, onStop: { manager.stopEmbedder() })
            }

            PresetPicker(manager: manager)

            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .contentTransition(.numericText())
                    .animation(.default, value: manager.statusMessage)
            }

            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 8) {
                    Button("Start All") { manager.startStack() }
                        .buttonStyle(.glassProminent)
                        .glassEffectID("start", in: actions)
                        .disabled(manager.mainStatus == .online && (!manager.routerEnabled || manager.routerStatus == .online) && (!manager.embedEnabled || manager.embedderStatus == .online))

                    Button("Stop All") { manager.stopStack() }
                        .buttonStyle(.glass)
                        .glassEffectID("stop", in: actions)
                        .disabled(manager.mainStatus == .offline && manager.routerStatus == .offline && manager.embedderStatus == .offline)

                    Spacer()

                    Button("Settings & Logs") {
                        NSApp.activate()
                        openWindow(id: "settings")
                    }
                    .buttonStyle(.glass)
                    .glassEffectID("settings", in: actions)
                    .keyboardShortcut(",", modifiers: .command)
                }
            }

            Divider()

            HStack {
                Toggle("Stop on quit", isOn: $manager.stopOnQuit)
                    .font(.caption)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320)
        // Lets the popover grow and shrink smoothly when rows or the message appear.
        .animation(reduceMotion ? nil : .snappy(duration: 0.28),
                   value: [manager.routerEnabled, manager.embedEnabled, manager.statusMessage.isEmpty, manager.allowLAN])
    }

    private func serviceRow(_ name: String, port: String, path: String, status: ServerStatus,
                            onStart: @escaping () -> Void, onStop: @escaping () -> Void) -> some View {
        ServiceRow(name: name, host: (manager.allowLAN ? manager.localIPAddress() : nil) ?? "127.0.0.1",
                   port: port.trimmingCharacters(in: .whitespaces), path: path, status: status,
                   onCopy: { manager.statusMessage = "Copied \(name) endpoint" },
                   onStart: onStart, onStop: onStop)
    }
}
