import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let showWindow = Notification.Name("LocalAIShowWindow")

    func applicationDidFinishLaunching(_ notification: Notification) {
        (UserDefaults.standard.string(forKey: "lai_ui_appearance").flatMap(Appearance.init) ?? .system).apply()
        if ServerManager.shared.needsSetup { NSApp.activate() }
    }

    /// Opening the app again while it runs.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NotificationCenter.default.post(name: Self.showWindow, object: nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ModelSetup.shared.cancelDownload()
        let manager = ServerManager.shared
        guard manager.stopOnQuit else { return .terminateNow }
        guard !manager.isQuitting else { return .terminateLater }
        manager.stopForQuit {
            // While it waits, AppKit runs the main loop in modal mode, where the main queue may not drain.
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { sender.reply(toApplicationShouldTerminate: true) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return .terminateLater
    }
}

@main
struct LocalAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var manager = ServerManager.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(manager: manager)
        } label: {
            Image(nsImage: menuBarStatusImage)
                .modifier(OpensOnRequest())
        }
        .menuBarExtraStyle(.window)

        Window("Local AI", id: "settings") {
            SettingsView(manager: manager)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .containerBackground(for: .window) { GlassBackdrop(status: manager.overallStatus) }
        }
        .defaultSize(width: 820, height: 640)
        // The menu bar icon is easy to miss, so a Mac with nothing set up starts with the window.
        .defaultLaunchBehavior(manager.needsSetup ? .presented : .suppressed)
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
            if manager.isQuitting {
                dotColor = .systemOrange
            } else if manager.overallStatus == .failed {
                dotColor = .systemRed
            } else if manager.mainStatus == .online || manager.routerStatus == .online || manager.embedderStatus == .online {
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

/// The menu bar icon is always there, so it can open the window for the app delegate.
private struct OpensOnRequest: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: AppDelegate.showWindow)) { _ in
            NSApp.activate()
            openWindow(id: "settings")
        }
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
    static let titles = ["full": "Full", "light": "Light", "max": "Max 32K"]
    // Only a tie-breaker when more than one preset matches the live state.
    @AppStorage("lai_ui_preset") private var selected = ""
    @AppStorage("lai_ui_theme") private var theme = Theme.glass
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var morph: Animation? { reduceMotion ? nil : .snappy(duration: 0.28) }

    var body: some View {
        let current = self.current
        let ids = ["full", "light", "max"]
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
        let matching = ["full", "light", "max"].filter(matches)
        return matching.contains(selected) ? selected : matching.first
    }

    private func matches(_ id: String) -> Bool {
        let m = manager
        let main = m.mainStatus != .offline
        let router = m.routerStatus != .offline
        let embedder = m.embedderStatus != .offline
        switch id {
        case "full":
            return m.routerEnabled && m.embedEnabled && m.mainKVSize == "24576" && !m.fullContext && main && router && embedder
        case "light":
            return m.routerEnabled && m.embedEnabled && !main && router && embedder
        case "max":
            return !m.routerEnabled && !m.embedEnabled && m.mainKVSize == "32768" && !m.fullContext && main
        default:
            return false
        }
    }

    private func segment(_ id: String, selected isSelected: Bool, union: String?) -> some View {
        let title = Self.titles[id] ?? id
        let accent = theme.accent.opacity(reduceTransparency ? 0.6 : 0.35)
        return Button {
            withAnimation(morph) {
                selected = id
                manager.switchPreset(id)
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
        case .failed: .red
        case .offline: .gray
        }
    }
}

extension ServerManager {
    func switchPreset(_ id: String) {
        // startMain() is a no-op on a running server, so a new KV size would silently not apply.
        let wasRunning = mainStatus != .offline
        let old = (mainKVSize, fullContext)
        applyPreset(id)
        if id != "light", wasRunning, (mainKVSize, fullContext) != old {
            statusMessage = "Stop and start Main Model to apply the new reading size"
        }
    }

    /// One state for the enabled servers: any failed, all online, all offline, or starting/partial.
    var overallStatus: ServerStatus {
        let all = [mainStatus] + (routerEnabled ? [routerStatus] : []) + (embedEnabled ? [embedderStatus] : [])
        if all.contains(.failed) { return .failed }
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
    var statusText: String?
    let onCopy: () -> Void
    let onStart: () -> Void
    let onStop: () -> Void
    @State private var hovering = false

    var body: some View {
        let endpoint = "http://\(host):\(port)\(path)"
        let action = status == .offline ? "Start" : "Stop"
        HStack(spacing: 8) {
            StatusDot(status: status)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.subheadline)
                Text(hovering ? "\(host):\(port)" : statusText ?? status.rawValue)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.default, value: statusText ?? status.rawValue)
            }
            .help(endpoint)
            Spacer()
            HStack(spacing: 0) {
                CopyButton(title: "Copy \(name) endpoint URL", text: { endpoint }, onCopy: onCopy)
                    .labelStyle(RowIcon(dimmed: !hovering))
                    .help("Copy \(endpoint)")
                Button(action: status == .offline ? onStart : onStop) {
                    Label("\(action) \(name)", systemImage: status == .offline ? "play.fill" : "stop.fill")
                        .labelStyle(RowIcon(dimmed: !hovering))
                }
                .help("\(action) \(name)")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Icon-only, fixed-size label so the whole glass half is clickable and the title stays spoken.
private struct RowIcon: LabelStyle {
    let dimmed: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .font(.caption)
            .opacity(dimmed ? 0.45 : 1)
            .frame(width: 30, height: 22)
            .contentShape(Capsule())
    }
}

struct MenuBarContentView: View {
    @ObservedObject var manager: ServerManager
    @ObservedObject private var setup = ModelSetup.shared
    @AppStorage("lai_ui_pane") private var pane = Pane.models
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(manager.headline)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .contentTransition(.numericText())
                    Text(setup.mainName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                PowerButton(manager: manager)
            }
            .padding(.horizontal, 4)
            .animation(reduceMotion ? nil : .snappy, value: manager.headline)

            VStack(spacing: 0) {
                serviceRow(
                    "Main Model", port: manager.mainPort, path: "/v1/chat/completions",
                    status: manager.mainStatus,
                    onStart: { manager.startMain() }, onStop: { manager.stopMain() })
                if manager.routerEnabled {
                    serviceRow(
                        "Router", port: manager.routerPort, path: "/v1/chat/completions",
                        status: manager.routerStatus,
                        onStart: { manager.startRouter() }, onStop: { manager.stopRouter() })
                }
                if manager.embedEnabled {
                    serviceRow(
                        "Embedder", port: manager.embedPort, path: "/v1/embeddings",
                        status: manager.embedderStatus,
                        onStart: { manager.startEmbedder() }, onStop: { manager.stopEmbedder() })
                }
                ForEach(Job.helpers.filter { setup.folder(for: $0) != nil }) { job in
                    let status = manager.jobStatus[job] ?? .stopped
                    // The helper never listens on the network, whatever the LAN setting is.
                    ServiceRow(
                        name: job.title, host: "127.0.0.1", port: manager.jobsPort, path: job.path,
                        status: status.server, statusText: status.title,
                        onCopy: { manager.statusMessage = "Copied \(job.title) endpoint" },
                        onStart: { manager.startJob(job) }, onStop: { manager.stopJob(job) })
                }
            }
            .padding(.vertical, 6)
            .glassCard()

            if !manager.statusMessage.isEmpty || lanAddress != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let lanAddress {
                        Text("Open to your network at \(lanAddress)").foregroundStyle(.orange)
                    }
                    if !manager.statusMessage.isEmpty {
                        Text(manager.statusMessage)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .contentTransition(.numericText())
                            .animation(.default, value: manager.statusMessage)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 4)
            }

            footer
        }
        .padding(16)
        .frame(width: 300)
        .onAppear { setup.rescan() }
        // Lets the popover grow and shrink smoothly when rows or the message appear.
        .animation(
            reduceMotion ? nil : .snappy(duration: 0.28),
            value: [manager.routerEnabled, manager.embedEnabled, manager.statusMessage.isEmpty, manager.allowLAN])
    }

    private var footer: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 8) {
                GlassIconButton(title: "Models", icon: Pane.models.icon) { open(.models) }
                GlassIconButton(title: "Settings", icon: Pane.general.icon) { open(.general) }
                    .keyboardShortcut(",", modifiers: .command)
                GlassIconButton(title: "Logs", icon: Pane.logs.icon) { open(.logs) }
                Spacer()
                Text(manager.memorySummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.default, value: manager.memorySummary)
                Menu {
                    Button("Start All") { manager.startStack() }
                    Button("Stop All") { manager.stopStack() }
                    Button("Refresh Status") { manager.refreshStatus() }
                    Divider()
                    Menu("Preset") {
                        ForEach(["full", "light", "max"], id: \.self) { id in
                            Button(PresetPicker.titles[id] ?? id) { manager.switchPreset(id) }
                        }
                    }
                    SavedPresetsMenu(manager: manager)
                    Divider()
                    Toggle("Stop Servers on Quit", isOn: $manager.stopOnQuit)
                    Button(manager.isQuitting ? "Stopping servers…" : "Quit Local AI") { NSApplication.shared.terminate(nil) }
                        .disabled(manager.isQuitting)
                } label: {
                    Label("More", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .glassEffect(.regular.interactive(), in: .circle)
                .help("More")
            }
        }
    }

    private var lanAddress: String? { manager.allowLAN ? manager.localIPAddress() : nil }

    private func open(_ target: Pane) {
        pane = target
        NSApp.activate()
        openWindow(id: "settings")
    }

    private func serviceRow(
        _ name: String, port: String, path: String, status: ServerStatus,
        onStart: @escaping () -> Void, onStop: @escaping () -> Void
    ) -> some View {
        ServiceRow(
            name: name, host: (manager.allowLAN ? manager.localIPAddress() : nil) ?? "127.0.0.1",
            port: port.trimmingCharacters(in: .whitespaces), path: path, status: status,
            onCopy: { manager.statusMessage = "Copied \(name) endpoint" },
            onStart: onStart, onStop: onStop)
    }
}
